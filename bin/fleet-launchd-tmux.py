#!/usr/bin/env python3
"""Start new macOS fleet servers in Aqua; never replace a live server (T1332).

With no desktop (`gui/<uid>` absent — a login that nobody signed in to after a
reboot) the start refuses, unless the login allows a Background start
(FLEET_TMUX_BACKGROUND=1): then the server is started here, in the caller's
Background domain, with the same conf, nofile limit and environment allowlist.
Desktop work from such a server goes through bin/fleet-gui-run.py once the login
has a desktop; nothing is restarted for it."""
import fcntl
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import time

# The server's own open-file limit (fleet-lib.sh FLEET_TMUX_NOFILE, the daemons'
# number): macOS's default 256 runs out under a burst of hook jobs and tmux paints
# "'…' returned 1" over the pane.
NOFILE = 65536


def run(argv):
    return subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True,
                          text=True, timeout=10)


def alive(sock):
    # list-sessions returns nonzero for a resident server with no sessions.
    return run(['tmux', '-L', sock, '-N', 'show-options', '-s', 'exit-empty']).returncode == 0


def server_env():
    # Deliberate allowlist: no worker credentials, tokens, TMUX or pane binding
    # may enter a plist or the environment of another session's server.
    return {k: os.environ[k] for k in ('HOME', 'USER', 'LOGNAME', 'PATH', 'LANG',
            'LC_ALL', 'TMPDIR', 'TMUX_TMPDIR', 'FLEET_CONF_DIR') if k in os.environ}


def background_allowed():
    """The login's switch (conf/fleet.conf.reference FLEET_TMUX_BACKGROUND, a
    global key fleet-lib.sh exports). Off unless exactly 1."""
    return os.environ.get('FLEET_TMUX_BACKGROUND', '0').strip() == '1'


def gui_domain():
    return os.environ.get('FLEET_GUI_DOMAIN') or 'gui/%d' % os.getuid()


def gui_present():
    try:
        return run(['launchctl', 'print', gui_domain()]).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def job(label, tmux, sock, conf, log):
    env = server_env()
    return {'Label': label, 'ProgramArguments': [tmux, '-D', '-L', sock, '-f', conf],
            'EnvironmentVariables': env, 'RunAtLoad': True,
            'LimitLoadToSessionType': 'Aqua', 'ProcessType': 'Interactive',
            'SoftResourceLimits': {'NumberOfFiles': NOFILE},
            'HardResourceLimits': {'NumberOfFiles': NOFILE},
            'StandardOutPath': log, 'StandardErrorPath': log}


def stale(plist):
    """An existing plist written before the nofile limit (or unreadable)."""
    try:
        with plist.open('rb') as f:
            have = plistlib.load(f)
    except (OSError, ValueError, plistlib.InvalidFileException):
        return True
    return (have.get('SoftResourceLimits') or {}).get('NumberOfFiles') != NOFILE


def running(printed):
    """`launchctl print` names a pid only while the job's process runs; output
    with no `state =` line is unknown and counts as running (never booted out)."""
    lines = [line.strip() for line in (printed or '').splitlines()]
    if not any(line.startswith('state = ') for line in lines):
        return True
    return any(line.startswith('pid = ') or line == 'state = running' for line in lines)


def real_tmux():
    # A worker's safety shim must not be the resident LaunchAgent executable.
    found = shutil.which('tmux')
    if found and Path(found).parent.name != 'tmux-shim':
        return found
    for directory in os.environ.get('PATH', '').split(os.pathsep):
        p = Path(directory) / 'tmux'
        if p.parent.name != 'tmux-shim' and p.is_file() and os.access(p, os.X_OK):
            # Keep managed symlinks: resolving pins a version the updater prunes.
            return os.path.abspath(p)
    raise RuntimeError('tmux executable not found')


def state_root():
    root = Path(os.environ.get('FLEET_CONF_DIR', str(Path.home() / '.config/claude-fleet'))) / 'launchd-tmux'
    root.mkdir(parents=True, exist_ok=True, mode=0o700)
    return root


def label_of(sock, conf):
    identity = os.environ.get('TMUX_TMPDIR', '/tmp') + '/' + sock + '/' + conf
    return 'com.claude-fleet.tmux.' + hashlib.sha256(identity.encode()).hexdigest()[:20]


def raise_nofile():
    """In the server's child before exec: the same limit the LaunchAgent sets
    (never past the hard limit; 10240 where macOS refuses more)."""
    import resource
    try:
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        want = NOFILE if hard == resource.RLIM_INFINITY else min(NOFILE, hard)
        if soft != resource.RLIM_INFINITY and soft < want:
            for n in (want, 10240):
                if soft < n <= want:
                    try:
                        resource.setrlimit(resource.RLIMIT_NOFILE, (n, hard))
                        return
                    except (ValueError, OSError):
                        continue
    except Exception:  # noqa: BLE001 - a limit never stops the server
        pass


def wait_alive(sock, proc=None, secs=10):
    deadline = time.monotonic() + secs
    while time.monotonic() < deadline:
        if alive(sock):
            return True
        if proc is not None and proc.poll() is not None:
            return alive(sock)
        time.sleep(0.1)
    return False


def background(sock, conf):
    """Start the server HERE (the caller's Background domain), as fleet did before
    T1332 and as the servers that ran 42 days without a desktop did: `tmux -D` in
    its own session, the LaunchAgent's conf / nofile / environment allowlist.
    Serialised per server: a second caller waits and then finds it alive. tmux -D
    itself connects first under tmux's own lock, so a live server is never
    replaced. Marks the server `@launchd_start background` (fleet-tmux-domain)."""
    root = state_root()
    label = label_of(sock, conf)
    log = root / (label + '.background.log')
    with (root / (label + '.lock')).open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if alive(sock):
            return
        with log.open('ab') as out:
            os.chmod(log, 0o600)
            out.write(('%s start %s in Background: %s unavailable, FLEET_TMUX_BACKGROUND=1\n'
                       % (time.strftime('%Y-%m-%dT%H:%M:%S%z'), sock, gui_domain())).encode())
            out.flush()
            proc = subprocess.Popen([real_tmux(), '-D', '-L', sock, '-f', conf], env=server_env(),
                                    stdin=subprocess.DEVNULL, stdout=out, stderr=out,
                                    start_new_session=True, close_fds=True, preexec_fn=raise_nofile)
        if not wait_alive(sock, proc):
            raise RuntimeError('Background start of %s did not create its socket; inspect %s (no server was killed)' % (sock, log))
    run(['tmux', '-L', sock, '-N', 'set-option', '-g', '@launchd_start', 'background'])
    print('fleet launchd: %s unavailable; started %s in Background (FLEET_TMUX_BACKGROUND=1) — '
          'desktop work goes through fleet gui-run once this login has a desktop' % (gui_domain(), sock),
          file=sys.stderr)


def ensure(sock, conf):
    if alive(sock):
        return  # Existing Background servers need an operator-approved migration.
    domain = gui_domain()
    if run(['launchctl', 'print', domain]).returncode:
        if background_allowed():
            return background(sock, conf)
        raise RuntimeError('%s unavailable; sign in to this macOS account graphically before starting fleet; '
                           'no Background fallback (FLEET_TMUX_BACKGROUND=1 allows one)' % domain)
    label = label_of(sock, conf)
    target = domain + '/' + label
    root = state_root()
    plist = root / (label + '.plist')
    printed = run(['launchctl', 'print', target])
    if not printed.returncode and stale(plist) and not running(printed.stdout):
        # A job loaded from an older plist (no nofile limit) whose server is not
        # running: reload it so the next server carries the limit. A job with a
        # live process is never booted out (that would kill its server).
        run(['launchctl', 'bootout', target])
        printed = run(['launchctl', 'print', target])
    if printed.returncode:
        # Atomic and private; the only files we create are below launchd-tmux.
        temp = root / (label + '.%d.tmp' % os.getpid())
        try:
            with temp.open('xb') as f:
                os.chmod(temp, 0o600)
                plistlib.dump(job(label, real_tmux(), sock, conf, str(root / (label + '.log'))), f)
            temp.replace(plist)
        finally:
            temp.unlink(missing_ok=True)
        result = run(['launchctl', 'bootstrap', domain, str(plist)])
        if result.returncode and run(['launchctl', 'print', target]).returncode:
            raise RuntimeError('bootstrap %s failed: %s' % (domain, result.stderr.strip()))
    else:
        # No -k: an already running job is never terminated. A deliberately
        # stopped server can start again without booting out a launchd service.
        run(['launchctl', 'kickstart', target])
    if wait_alive(sock):
        return
    raise RuntimeError('%s did not create its socket; inspect %s (no server was killed)' % (target, root / (label + '.log')))


def switch_on():
    """The switch as the login sets it. A stamp runs inside the server, whose
    environment is the allowlist above: ask fleet-lib.sh (it sources the login's
    conf and exports the global keys) when the environment does not say."""
    if 'FLEET_TMUX_BACKGROUND' in os.environ:
        return background_allowed()
    lib = Path(__file__).resolve().parent / 'fleet-lib.sh'
    try:
        out = subprocess.run(['bash', '-c', '. "$1" >/dev/null 2>&1; printf %s "${FLEET_TMUX_BACKGROUND:-0}"', '_', str(lib)],
                             stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.TimeoutExpired):
        return False
    return out.strip() == '1'


def stamp():
    """Called BY tmux/run-shell or a pane, never by a background collector.

    @launchd_warning — the domain when it is not Aqua and not allowed (an alarm).
    @launchd_info    — a Background server the login allows (FLEET_TMUX_BACKGROUND=1):
                       said, not alarmed.
    @launchd_desktop — 1/0: does this login have a desktop (gui/<uid>) now; the
                       spinner keeps it fresh (tmux-spinner.py desktop_check)."""
    if sys.platform != 'darwin' or not os.environ.get('TMUX'):
        return
    try:
        manager = run(['launchctl', 'managername']).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        manager = 'unknown'
    if manager not in ('Aqua', 'Background', 'LoginWindow', 'System', 'StandardIO'):
        manager = 'unknown'
    warning = '' if manager == 'Aqua' else 'launchd: ' + manager
    info = ''
    if manager == 'Background' and switch_on():
        warning, info = '', 'launchd: Background (FLEET_TMUX_BACKGROUND=1)'
    # Repeated stamps preserve consent; any observed domain change retires it.
    ack = run(['tmux', 'show-options', '-gqv', '@launchd_warning_ack']).stdout.strip()
    if ack and ack != warning:
        run(['tmux', 'set-option', '-gu', '@launchd_warning_ack'])
    run(['tmux', 'set-option', '-g', '@launchd_info', info])
    run(['tmux', 'set-option', '-g', '@launchd_desktop', '1' if manager == 'Aqua' or gui_present() else '0'])
    run(['tmux', 'set-option', '-g', '@launchd_warning', warning])


def main():
    try:
        if sys.argv[1:] == ['--stamp']:
            stamp()
        elif len(sys.argv) == 3:
            ensure(sys.argv[1], sys.argv[2])
        else:
            raise RuntimeError('usage: fleet-launchd-tmux.py <socket> <config> | --stamp')
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as e:
        print('fleet launchd: %s' % e, file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
