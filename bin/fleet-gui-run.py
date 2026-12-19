#!/usr/bin/env python3
"""fleet gui-run — run one command in this login's desktop (macOS `gui/<uid>`).

    fleet gui-run [--timeout SECS] -- <command> [args…]
    fleet gui-run --check

A fleet tmux server started without a desktop (FLEET_TMUX_BACKGROUND=1,
bin/fleet-launchd-tmux.py) runs every session in launchd's Background domain:
no WindowServer, no pasteboard, no LaunchServices (`open`), no unlocked login
keychain. Once the login has a desktop — someone signed in graphically, at the
machine or over Screen Sharing — this runs a command THERE, with nothing
restarted: a one-shot LaunchAgent is bootstrapped into `gui/<uid>` (the same
call fleet-launchd-tmux.py makes for the server), it connects back over a
private unix socket, receives the caller's own stdin / stdout / stderr
(SCM_RIGHTS — a terminal stays a terminal), its argv, working directory and
environment (over the socket: never written to a file, so a credential in the
environment never lands on disk), runs the command and returns its exit status.
A signal to this process (Ctrl+C, a kill) is forwarded to the command; this
process gone ⇒ the command is stopped. The job is booted out at the end.

Already in the desktop (Aqua) or not macOS ⇒ the command runs directly.
No desktop ⇒ exit 69 and one line saying so; nothing is started.

Exit: the command's status (128+N for signal N) · 69 no desktop · 70 the bridge
failed (the line says why; nothing is left running) · 2 usage.
FLEET_GUI_DOMAIN overrides the domain (selftests point it at `user/<uid>`, or at a
fake launchctl on Linux: a domain set means the launchd road on any platform).
"""
import json
import os
from pathlib import Path
import plistlib
import secrets
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

EX_NODESK = 69
EX_BRIDGE = 70
# The caller's launchd/XPC identity: the desktop job keeps its own.
DROP_ENV = ('XPC_SERVICE_NAME', 'XPC_FLAGS', 'LaunchInstanceID', 'SECURITYSESSIONID',
            '__CFBundleIdentifier', 'OSLogRateLimit')


def launchd_road():
    return sys.platform == 'darwin' or bool(os.environ.get('FLEET_GUI_DOMAIN'))


def say(msg):
    print('fleet gui-run: ' + msg, file=sys.stderr, flush=True)


def launchctl(*args):
    return subprocess.run(['launchctl', *args], stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, timeout=15)


def domain():
    return os.environ.get('FLEET_GUI_DOMAIN') or 'gui/%d' % os.getuid()


def manager():
    try:
        return launchctl('managername').stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return 'unknown'


def present():
    try:
        return launchctl('print', domain()).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def no_desktop():
    say('this login (%s) has no desktop session now — %s does not exist. This tmux server runs in '
        "launchd's Background domain (FLEET_TMUX_BACKGROUND=1), where windowed apps, `open`, the "
        'pasteboard and the login keychain do not work. Headless work (Chrome/Chromium --headless, '
        'Playwright headless, curl, git, the fleet credential proxy) works without it. A desktop '
        'appears when someone signs in to this macOS account graphically (at the machine or over '
        'Screen Sharing); no fleet restart is needed after that.' % (os.environ.get('USER', '?'), domain()))
    return EX_NODESK


# ---- the wire: a 4-byte length + JSON, the first frame carrying 3 fds ----------
def send_msg(sock, obj, fds=None):
    data = json.dumps(obj).encode()
    frame = struct.pack('!I', len(data)) + data
    if fds:
        socket.send_fds(sock, [frame[:4]], fds)
        sock.sendall(frame[4:])
    else:
        sock.sendall(frame)


def recv_exact(sock, n):
    buf = b''
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError
        buf += chunk
    return buf


def recv_msg(sock, want_fds=0):
    fds = []
    if want_fds:
        head, fds, _, _ = socket.recv_fds(sock, 4, want_fds)
        if len(head) < 4:
            head += recv_exact(sock, 4 - len(head))
    else:
        head = recv_exact(sock, 4)
    (n,) = struct.unpack('!I', head)
    return json.loads(recv_exact(sock, n)), fds


# ---- inside: the LaunchAgent in the desktop ---------------------------------------
def leave(path, target):
    """The caller is gone (killed outright: its finally never ran): its private
    directory and this one-shot job go too."""
    shutil.rmtree(os.path.dirname(path), ignore_errors=True)
    launchctl('bootout', target)  # ends this process too
    return 0


def inside(path, target):
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        conn.connect(path)
        req, fds = recv_msg(conn, 3)
    except (EOFError, OSError, ValueError):
        return leave(path, target)
    if len(fds) != 3:
        send_msg(conn, {'rc': EX_BRIDGE})
        return EX_BRIDGE
    env = {k: v for k, v in os.environ.items()}
    env.update({k: v for k, v in req['env'].items() if k not in DROP_ENV})
    try:
        child = subprocess.Popen(req['argv'], cwd=req.get('cwd') or None, env=env,
                                 stdin=fds[0], stdout=fds[1], stderr=fds[2])
    except OSError as e:
        os.write(fds[2], ('fleet gui-run: %s: %s\n' % (req['argv'][0], e.strerror or e)).encode())
        send_msg(conn, {'rc': 127 if isinstance(e, FileNotFoundError) else 126})
        return 0
    for fd in fds:
        os.close(fd)
    try:
        send_msg(conn, {'pid': child.pid})
        while True:
            r, _, _ = select.select([conn], [], [], 0.2)
            if r:
                msg, _ = recv_msg(conn)
                if 'signal' in msg:
                    try:
                        child.send_signal(int(msg['signal']))
                    except (OSError, ValueError):
                        pass
            rc = child.poll()
            if rc is not None:
                try:
                    send_msg(conn, {'rc': rc})
                except OSError:
                    pass
                return 0
    except (EOFError, OSError, ValueError):
        stop(child)  # the caller is gone: so is its command
        return leave(path, target)


def stop(child):
    try:
        child.terminate()
        child.wait(timeout=5)
    except subprocess.TimeoutExpired:
        child.kill()
    except OSError:
        pass


# ---- outside: the caller ----------------------------------------------------------
def bridge(argv, timeout):
    base = os.environ.get('TMPDIR') or '/tmp'
    if len(base) > 60:  # sun_path holds 104 bytes on macOS
        base = '/tmp'
    work = Path(tempfile.mkdtemp(prefix='fleet-gui-run.', dir=base))  # 0700
    path = str(work / 's')
    label = 'com.claude-fleet.gui-run.%d.%s' % (os.getpid(), secrets.token_hex(4))
    dom = domain()
    target = dom + '/' + label
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    booted = False
    try:
        listener.bind(path)
        os.chmod(path, 0o600)
        listener.listen(1)
        job = {'Label': label,
               'ProgramArguments': [sys.executable, str(Path(__file__).resolve()), '--inside', path, target],
               'RunAtLoad': True, 'ProcessType': 'Interactive',
               'LimitLoadToSessionType': 'Aqua' if dom.startswith('gui/') else 'Background',
               'StandardOutPath': str(work / 'job.log'), 'StandardErrorPath': str(work / 'job.log')}
        with (work / 'job.plist').open('xb') as f:
            plistlib.dump(job, f)
        res = launchctl('bootstrap', dom, str(work / 'job.plist'))
        if res.returncode:
            if not present():
                return no_desktop()
            say('bootstrap %s failed: %s' % (dom, (res.stderr or res.stdout).strip()))
            return EX_BRIDGE
        booted = True
        listener.settimeout(timeout)
        try:
            conn, _ = listener.accept()
        except socket.timeout:
            say('the desktop job did not start within %ss (%s): %s' % (timeout, target, tail(work / 'job.log')))
            return EX_BRIDGE
        conn.settimeout(None)
        send_msg(conn, {'argv': argv, 'cwd': os.getcwd(), 'env': dict(os.environ)}, fds=[0, 1, 2])
        pending = []

        def forward(signum, _frame):
            pending.append(signum)
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT):
            signal.signal(sig, forward)
        while True:
            while pending:
                try:
                    send_msg(conn, {'signal': int(pending.pop(0))})
                except OSError:
                    break
            r, _, _ = select.select([conn], [], [], 0.2)
            if not r:
                continue
            try:
                msg, _ = recv_msg(conn)
            except (EOFError, OSError, ValueError):
                say('the desktop job ended without a status: %s' % tail(work / 'job.log'))
                return EX_BRIDGE
            if 'rc' in msg:
                rc = int(msg['rc'])
                return rc if rc >= 0 else 128 - rc
    finally:
        listener.close()
        if booted:
            try:
                launchctl('bootout', target)
            except (OSError, subprocess.TimeoutExpired):
                pass
        shutil.rmtree(work, ignore_errors=True)


def tail(log):
    try:
        return ' | '.join(log.read_text(errors='replace').strip().splitlines()[-3:]) or '(no output)'
    except OSError:
        return '(no log)'


def main(args):
    if args[:1] == ['--inside'] and len(args) == 3:
        return inside(args[1], args[2])
    timeout = 20.0
    if args[:1] == ['--timeout'] and len(args) > 1:
        try:
            timeout = float(args[1])
        except ValueError:
            say('--timeout takes seconds')
            return 2
        args = args[2:]
    if args == ['--check']:
        if not launchd_road():
            print('desktop: not macOS — commands run directly')
            return 0
        if manager() == 'Aqua':
            print('desktop: this process is already in it (Aqua)')
            return 0
        if present():
            print('desktop: available (%s) — fleet gui-run -- <command> runs there' % domain())
            return 0
        print('desktop: unavailable (%s does not exist)' % domain())
        return EX_NODESK
    if args[:1] == ['--']:
        args = args[1:]
    if not args or args[0].startswith('-'):
        say('usage: fleet gui-run [--timeout SECS] -- <command> [args…] | --check')
        return 2
    if not launchd_road() or manager() == 'Aqua':
        try:
            os.execvp(args[0], args)
        except OSError as e:
            say('%s: %s' % (args[0], e.strerror or e))
            return 127 if isinstance(e, FileNotFoundError) else 126
    if not present():
        return no_desktop()
    return bridge(args, timeout)


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
