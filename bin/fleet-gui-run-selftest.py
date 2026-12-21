#!/usr/bin/env python3
# selftest-entry
"""fleet-gui-run.py — the desktop bridge for a Background-started server (R2).

A. no desktop        — exit 69, one line saying so, nothing bootstrapped
B. the bridge        — a fake `launchctl` that runs the job as launchd would (its
                       own session, the plist's argv): stdout / stderr / stdin are
                       the caller's own, the exit status comes back (also 127 for
                       a missing command and 128+N for a signal), the cwd and the
                       environment arrive — over the socket, never in the plist —
                       and the job is booted out, nothing left behind
C. signals           — Ctrl+C on the caller reaches the command; the caller
                       killed outright ⇒ the command stops and the job boots itself out
D. desktop appears   — a server started in Background (FLEET_TMUX_BACKGROUND=1),
                       then the domain appears: a pane of THAT server runs through
                       the bridge, and the server's pid never changed
F. reachable      — `fleet gui-run` inside an agent session (bin/session-shim/fleet on
                       the PATH bin/fleet-session-wrap.sh gives the agent); other words
                       go to the login's own `fleet`
E. real launchd      — macOS only: the same round trip through the real launchd,
                       into `user/<uid>` (a machine without a desktop has no gui/<uid>)
"""
import importlib.util
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

BIN = Path(__file__).resolve().parent
GUI = BIN / 'fleet-gui-run.py'

FAKE = r'''#!/usr/bin/env python3
import os, plistlib, signal, subprocess, sys
d = os.environ['FAKE_LAUNCHD']
doms = os.environ.get('FAKE_DOMAINS', '').split()
a = sys.argv[1:]
open(os.path.join(d, 'calls'), 'a').write(' '.join(a) + '\n')
if a[:1] == ['managername']:
    print(os.environ.get('FAKE_MANAGER', 'Background')); sys.exit(0)
if a[:1] == ['print']:
    sys.exit(0 if a[1] in doms else 113)
if a[:1] == ['bootstrap']:
    if a[1] not in doms:
        print('Bootstrap failed: 5: Input/output error', file=sys.stderr); sys.exit(5)
    job = plistlib.load(open(a[2], 'rb'))
    open(os.path.join(d, 'plist-' + job['Label']), 'wb').write(open(a[2], 'rb').read())
    out = open(job.get('StandardOutPath', '/dev/null'), 'ab')
    p = subprocess.Popen(job['ProgramArguments'], stdin=subprocess.DEVNULL, stdout=out, stderr=out,
                         start_new_session=True, env=dict(os.environ, XPC_SERVICE_NAME=job['Label']))
    open(os.path.join(d, 'job-' + job['Label']), 'w').write(str(p.pid)); sys.exit(0)
if a[:1] == ['bootout']:
    f = os.path.join(d, 'job-' + a[1].split('/')[-1])
    if not os.path.exists(f):
        sys.exit(3)
    pid = int(open(f).read()); os.unlink(f)
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        pass
    sys.exit(0)
sys.exit(64)
'''


class Fake:
    def __init__(self, d, domains, manager='Background'):
        self.dir = Path(d)
        (self.dir / 'bin').mkdir()
        shim = self.dir / 'bin' / 'launchctl'
        shim.write_text(FAKE)
        shim.chmod(0o755)
        self.env = dict(os.environ, PATH=str(self.dir / 'bin') + os.pathsep + os.environ['PATH'],
                        FAKE_LAUNCHD=str(self.dir), FAKE_DOMAINS=domains, FAKE_MANAGER=manager,
                        FLEET_GUI_DOMAIN='gui/4242', TMPDIR=str(self.dir))
        self.env.pop('TMUX', None)

    def calls(self):
        try:
            return (self.dir / 'calls').read_text().splitlines()
        except OSError:
            return []

    def jobs(self):
        return sorted(p.name for p in self.dir.glob('job-*'))


def gui(env, *args, **kw):
    return subprocess.run([sys.executable, str(GUI), *args], env=env, capture_output=True, text=True, timeout=60, **kw)


class GuiRun(unittest.TestCase):
    def test_a_no_desktop(self):
        with tempfile.TemporaryDirectory(prefix='fgr.') as d:
            f = Fake(d, '')
            r = gui(f.env, '--', 'sh', '-c', 'echo ran > %s/ran' % d)
            self.assertEqual(r.returncode, 69, r.stderr)
            self.assertIn('no desktop session', r.stderr)
            self.assertIn('gui/4242', r.stderr)
            self.assertFalse(Path(d, 'ran').exists())
            self.assertFalse(any(c.startswith('bootstrap') for c in f.calls()))
            r = gui(f.env, '--check')
            self.assertEqual((r.returncode, r.stdout.strip()), (69, 'desktop: unavailable (gui/4242 does not exist)'))
            self.assertEqual(gui(f.env).returncode, 2)

    def test_b_bridge(self):
        with tempfile.TemporaryDirectory(prefix='fgr.') as d:
            f = Fake(d, 'gui/4242')
            env = dict(f.env, SECRET_PROBE='s3cr3t-value')
            self.assertEqual(gui(env, '--check').returncode, 0)
            work = Path(d, 'cwd')
            work.mkdir()
            r = gui(env, '--', 'sh', '-c', 'cat; echo "out $(pwd) $SECRET_PROBE ${XPC_SERVICE_NAME:-none}"; echo err >&2; exit 7',
                    input='from-stdin\n', cwd=str(work))
            self.assertEqual(r.returncode, 7, r.stderr)
            self.assertEqual(r.stdout.splitlines()[0], 'from-stdin')
            # the caller's cwd and environment; the job's own launchd identity kept
            self.assertEqual(r.stdout.splitlines()[1].split()[:3], ['out', os.path.realpath(work), 's3cr3t-value'])
            self.assertTrue(r.stdout.splitlines()[1].split()[3].startswith('com.claude-fleet.gui-run.'))
            self.assertEqual(r.stderr.strip(), 'err')
            for plist in Path(d).glob('plist-*'):
                self.assertNotIn(b's3cr3t-value', plist.read_bytes())
                job = plistlib.loads(plist.read_bytes())
                self.assertEqual(job['LimitLoadToSessionType'], 'Aqua')
                self.assertNotIn('EnvironmentVariables', job)
            r = gui(env, '--', 'no-such-command-fgr')
            self.assertEqual(r.returncode, 127)
            r = gui(env, '--', 'sh', '-c', 'kill -TERM $$')
            self.assertEqual(r.returncode, 128 + signal.SIGTERM)
            self.assertEqual(f.jobs(), [])
            self.assertEqual(len([c for c in f.calls() if c.startswith('bootstrap')]),
                             len([c for c in f.calls() if c.startswith('bootout')]))
            self.assertEqual(list(Path(d).glob('fleet-gui-run.*')), [])
            # already in the desktop: run directly, no job at all
            before = len(f.calls())
            r = gui(dict(env, FAKE_MANAGER='Aqua'), '--', 'sh', '-c', 'echo direct')
            self.assertEqual((r.returncode, r.stdout.strip()), (0, 'direct'))
            self.assertFalse(any(c.startswith('bootstrap') for c in f.calls()[before:]))

    def test_c_signals(self):
        with tempfile.TemporaryDirectory(prefix='fgr.') as d:
            f = Fake(d, 'gui/4242')
            mark = Path(d, 'mark')
            script = 'echo $$ > %s; trap "echo got-int; exit 5" INT; while :; do sleep 0.1; done' % mark
            p = subprocess.Popen([sys.executable, str(GUI), '--', 'sh', '-c', script], env=f.env,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            for _ in range(100):
                if mark.exists() and mark.read_text().strip():
                    break
                time.sleep(.1)
            p.send_signal(signal.SIGINT)
            out, err = p.communicate(timeout=20)
            self.assertEqual(p.returncode, 5, err)
            self.assertIn('got-int', out)
            # the caller killed outright: the command stops, the job boots itself out
            mark.unlink()
            p = subprocess.Popen([sys.executable, str(GUI), '--', 'sh', '-c', 'echo $$ > %s; exec sleep 300' % mark],
                                 env=f.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            for _ in range(100):
                if mark.exists() and mark.read_text().strip():
                    break
                time.sleep(.1)
            child = int(mark.read_text())
            p.kill()
            p.wait()
            for _ in range(100):
                try:
                    os.kill(child, 0)
                except OSError:
                    break
                time.sleep(.1)
            else:
                self.fail('the command outlived its caller')
            for _ in range(50):
                if not f.jobs():
                    break
                time.sleep(.1)
            self.assertEqual(f.jobs(), [])
            self.assertEqual(list(Path(d).glob('fleet-gui-run.*')), [])

    @unittest.skipUnless(shutil.which('tmux'), 'tmux unavailable')
    def test_d_desktop_appears_server_kept(self):
        spec = importlib.util.spec_from_file_location('gui_tmux', BIN / 'fleet-launchd-tmux.py')
        m = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(m)
        with tempfile.TemporaryDirectory(prefix='fgr.') as d:
            f = Fake(d, '')   # no desktop yet
            sock = 'fgrd%d' % os.getpid()
            env = dict(f.env, TMUX_TMPDIR=d, FLEET_CONF_DIR=d, FLEET_TMUX_BACKGROUND='1')
            conf = Path(d, 'server.conf')
            conf.write_text('')
            tmux = m.real_tmux()

            def T(*args):
                return subprocess.run([tmux, '-L', sock, '-N', *args], env=env, capture_output=True, text=True).stdout.strip()
            try:
                r = subprocess.run([sys.executable, str(BIN / 'fleet-launchd-tmux.py'), sock, str(conf)], env=env,
                                   capture_output=True, text=True, timeout=30)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn('started %s in Background' % sock, r.stderr)
                pid = T('display-message', '-p', '#{pid}')
                # the server's environment is the allowlist: hand the panes the fake launchd
                for k in ('FAKE_LAUNCHD', 'FAKE_MANAGER', 'FLEET_GUI_DOMAIN'):
                    T('set-environment', '-g', k, env[k])
                T('set-environment', '-g', 'FAKE_DOMAINS', '')
                # a session on that server asks for the desktop: none yet
                probe = Path(d, 'probe.sh')
                probe.write_text('#!/bin/sh\n"%s" "%s" -- sh -c "echo desk-ok" > "$1" 2>&1\necho "rc=$?" >> "$1"\nexec sleep 60\n'
                                 % (sys.executable, GUI))
                probe.chmod(0o755)
                T('new-session', '-d', '-s', 'w', '-x', '200', '-y', '20', '%s %s/one' % (probe, d))
                self.wait_file(Path(d, 'one'), 'rc=')
                self.assertIn('rc=69', Path(d, 'one').read_text())
                self.assertIn('no desktop session', Path(d, 'one').read_text())
                # the desktop appears (someone signs in): the same server, a new command
                T('set-environment', '-g', 'FAKE_DOMAINS', 'gui/4242')
                T('new-window', '-d', '%s %s/two' % (probe, d))
                self.wait_file(Path(d, 'two'), 'rc=')
                self.assertEqual(Path(d, 'two').read_text().split(), ['desk-ok', 'rc=0'])
                self.assertEqual(T('display-message', '-p', '#{pid}'), pid)
            finally:
                subprocess.run([tmux, '-L', sock, 'kill-server'], env=env, capture_output=True)

    def wait_file(self, path, word):
        for _ in range(200):
            if path.exists() and word in path.read_text():
                return
            time.sleep(.1)
        self.fail('%s never said %s: %r' % (path, word, path.read_text() if path.exists() else None))

    def test_f_reachable_from_a_session(self):
        """An agent session reaches it as `fleet gui-run` (bin/session-shim/fleet on
        the PATH fleet-session-wrap.sh hands the agent) even where the login has no
        `fleet` of its own; any other word goes to the `fleet` the PATH had."""
        with tempfile.TemporaryDirectory(prefix='fgr.') as d:
            f = Fake(d, '')
            out = Path(d, 'out')
            launch = Path(d, 'launch.sh')
            launch.write_text('#!/bin/sh\n{ command -v fleet; fleet gui-run --check; echo "rc=$?"; fleet ls -x; echo "rc=$?"; } > %s 2>&1\n' % out)
            launch.chmod(0o755)
            other = Path(d, 'other')
            other.mkdir()
            (other / 'fleet').write_text('#!/bin/sh\necho "the login\'s fleet: $*"\nexit 3\n')
            (other / 'fleet').chmod(0o755)
            env = {k: v for k, v in f.env.items() if not k.startswith('TMUX')}
            env.update(HOME=d, FLEET_CONF_DIR=d, FLEET_SKIP_GLOBAL_CONF='1', FLEET_WRAP_LAUNCH=str(launch), FLEET_MCP='0',
                       PATH=str(Path(d, 'bin')) + ':' + str(other) + ':/usr/bin:/bin')
            r = subprocess.run(['bash', str(BIN / 'fleet-session-wrap.sh')], env=env, stdin=subprocess.DEVNULL,
                               capture_output=True, text=True, timeout=60)
            self.assertEqual(r.returncode, 0, r.stderr)
            lines = out.read_text().splitlines()
            self.assertEqual(lines[0], str(BIN / 'session-shim' / 'fleet'))
            self.assertEqual(lines[1:3], ['desktop: unavailable (gui/4242 does not exist)', 'rc=69'])
            self.assertEqual(lines[3:5], ["the login's fleet: ls -x", 'rc=3'])
            self.assertTrue(os.access(BIN / 'fleet', os.X_OK))   # the fallback with no other fleet

    @unittest.skipUnless(sys.platform == 'darwin' and shutil.which('launchctl'), 'macOS launchd only')
    def test_e_real_launchd(self):
        dom = 'user/%d' % os.getuid()
        if subprocess.run(['launchctl', 'print', dom], capture_output=True).returncode:
            self.skipTest(dom + ' unavailable')
        env = dict(os.environ, FLEET_GUI_DOMAIN=dom)
        env.pop('TMUX', None)
        if subprocess.run(['launchctl', 'managername'], capture_output=True, text=True).stdout.strip() == 'Aqua':
            self.skipTest('already in Aqua: gui-run runs directly')
        r = gui(env, '--', 'sh', '-c', 'cat; launchctl managername; exit 3', input='hello\n')
        self.assertEqual(r.returncode, 3, r.stderr)
        self.assertEqual(r.stdout.split(), ['hello', 'Background'])
        listed = subprocess.run(['launchctl', 'print', dom], capture_output=True, text=True).stdout
        self.assertNotIn('com.claude-fleet.gui-run.', listed)


if __name__ == '__main__':
    unittest.main()
