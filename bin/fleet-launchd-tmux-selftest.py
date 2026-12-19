#!/usr/bin/env python3
# selftest-entry
"""GUI launch routing, isolated from the login's real launchd and tmux."""
import importlib.util
import base64
import json
import os
import re
from pathlib import Path
import subprocess
import shutil
import shlex
import time
import sys
import tempfile
import unittest
from unittest.mock import patch

BIN = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('gui_tmux', BIN / 'fleet-launchd-tmux.py')
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
sys.path.insert(0, str(BIN))
spec = importlib.util.spec_from_file_location('topbar', BIN / 'fleet-topbar.py')
tb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tb)


def fake_run(manager, gui=False, ack='', calls=None):
    """A stand-in for m.run inside a stamp: launchctl answers as told, tmux
    reads give the acknowledgement, writes are recorded."""
    def run(argv):
        if calls is not None:
            calls.append(list(argv))
        if argv[:2] == ['launchctl', 'managername']:
            if isinstance(manager, Exception):
                raise manager
            return subprocess.CompletedProcess(argv, 0, manager + '\n', '')
        if argv[:2] == ['launchctl', 'print']:
            return subprocess.CompletedProcess(argv, 0 if gui else 113, '', '')
        if argv[:3] == ['tmux', 'show-options', '-gqv']:
            return subprocess.CompletedProcess(argv, 0, ack + '\n', '')
        return subprocess.CompletedProcess(argv, 0, '', '')
    return run


def stamped(calls):
    return {c[3]: c[4] for c in calls if c[:3] == ['tmux', 'set-option', '-g']}


class LaunchTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which('tmux'), 'tmux unavailable')
    def test_real_resident_server_and_no_autostart(self):
        # Only this test's private socket; no managed socket is ever addressed.
        with tempfile.TemporaryDirectory(prefix='fleet-gui-real.') as d:
            sock = str(Path(d) / 'server')
            tmux = m.real_tmux()
            proc = subprocess.Popen([tmux, '-D', '-S', sock, '-f', '/dev/null'],
                                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL)
            try:
                for _ in range(100):
                    result = subprocess.run([tmux, '-S', sock, '-N', 'show-options', '-s', 'exit-empty'], capture_output=True)
                    if result.returncode == 0:
                        break
                    time.sleep(.02)
                self.assertEqual(result.returncode, 0)
                self.assertIn(b'off', result.stdout)
                subprocess.run([tmux, '-S', sock, '-N', 'new-session', '-d', '-s', 'isolated', 'sleep 30'], check=True)
                self.assertIsNone(proc.poll())
                def T(*args):
                    return subprocess.run([tmux, '-S', sock, *args], capture_output=True, text=True, check=True).stdout.strip()
                win = T('display-message', '-p', '#{window_id}')
                T('rename-window', '-t', win, 'test')
                T('set-option', '-w', '-t', win, '@ctx_left', '62')
                T('set-option', '-w', '-t', win, '@model', 'Opus')
                T('set-option', '-w', '-t', win, '@effort', 'high')
                env = dict(os.environ, HOME=d, FLEET_CONF_DIR=d, FLEET_SKIP_GLOBAL_CONF='1')
                # Run the doctor's real domain section against this socket only.
                docbin = Path(d) / 'bin'
                docbin.mkdir()
                (docbin / 'fleet-lib.sh').write_text('fleet_sockets() { echo isolated; }\n')
                shim = docbin / 'tmux'
                shim.write_text('#!/bin/sh\nshift 2\nexec '+shlex.quote(tmux)+' -S '+shlex.quote(sock)+' "$@"\n')
                shim.chmod(0o755)
                doctor_block = (BIN / 'fleet-doctor.sh').read_text().split('# --- launchd-domain:', 1)[1].split('# --- hub-image', 1)[0]
                doctor_block = doctor_block.split('\n', 1)[1]
                def doctor():
                    return subprocess.run(['bash', '-c', 'conf_dir=$FLEET_CONF_DIR; warn() { printf "%s %s\\n" "$1" "$2"; }; pass() { printf "PASS %s %s\\n" "$1" "$2"; };\n'+doctor_block,
                                           str(docbin / 'fleet-doctor.sh')], capture_output=True, text=True, check=True,
                                          env=dict(env, PATH=str(docbin)+os.pathsep+env['PATH'])).stdout
                def render(cols=80, lang='en', *extra):
                    bar = subprocess.run([sys.executable, str(BIN / 'fleet-topbar.py'), 'render', '--node',
                                          'sock='+sock, 'w='+win, 'cw='+str(cols), 'vl=1:'+lang, *extra],
                                         capture_output=True, text=True, check=True, env=env).stdout.strip()
                    if not extra and cols == 80:
                        self.assertIn('62%', bar)
                    if extra:
                        self.assertIn('50%', bar)
                    T('set-option', '-w', '-t', win, '@test_render', bar)
                    return re.sub(r'#\[[^]]*\]', '', T('display-message', '-p', '-t', win, '#{E:@test_render}'))
                def stamp(domain, allowed='0', gui=False):
                    def run(argv):
                        if argv[:2] == ['launchctl', 'print']:
                            return subprocess.CompletedProcess(argv, 0 if gui else 113, '')
                        if argv[0] == 'launchctl':
                            return subprocess.CompletedProcess(argv, 0, domain+'\n')
                        return subprocess.run([tmux, '-S', sock, *argv[1:]], capture_output=True, text=True, check=True)
                    with patch.object(m.sys, 'platform', 'darwin'), patch.dict(os.environ, {'TMUX': sock+',1,0', 'FLEET_TMUX_BACKGROUND': allowed}), \
                         patch.object(m, 'run', side_effect=run):
                        m.stamp()
                for lang, tag in [('en', '⚠ launchd:BG'), ('zh', '⚠ 后台域')]:
                    T('set-option', '-g', '@launchd_warning', '')
                    baseline = render(80, lang)
                    narrow = render(20, lang)
                    stamp('Background')
                    plain = render(80, lang)
                    self.assertIn(tag, plain)
                    self.assertIn('tokenman', plain)
                    self.assertIn('Opus high', plain)
                    self.assertEqual(plain.replace(tag, '').replace(' · ', ' ').split(), baseline.replace(' · ', ' ').split())
                    self.assertLessEqual(tb.cells(plain), 80)
                    self.assertEqual(render(20, lang), narrow)
                    T('set-option', '-g', '@launchd_warning_ack', 'launchd: Background')
                    stamp('Background')  # Session start / config reload preserves acknowledgement.
                    self.assertEqual(render(80, lang), baseline)
                    self.assertEqual(T('show-options', '-gqv', '@launchd_warning'), 'launchd: Background')
                    self.assertIn('launchd: Background', doctor())
                    stamp('System')
                    self.assertEqual(T('show-options', '-gqv', '@launchd_warning_ack'), '')
                    self.assertIn('⚠ launchd:SYS', render(80, lang))
                    stamp('Aqua')
                    self.assertEqual(render(80, lang), baseline)
                    self.assertEqual(doctor(), '')
                    stamp('Background')
                    self.assertIn(tag, render(80, lang))
                    # Switch on (FLEET_TMUX_BACKGROUND=1): said in the free space, not alarmed;
                    # the doctor passes and names the desktop it reads live.
                    stamp('Background', allowed='1')
                    said = render(80, lang)
                    self.assertNotIn(tag, said)
                    self.assertIn({'en': 'BG start·no desktop', 'zh': '后台启动·无桌面'}[lang], said)
                    self.assertEqual(said.replace({'en': 'BG start·no desktop', 'zh': '后台启动·无桌面'}[lang], '').replace(' · ', ' ').split(),
                                     baseline.replace(' · ', ' ').split())
                    T('set-option', '-g', '@launchd_desktop', '1')  # the spinner's refresh once a desktop appears
                    self.assertIn({'en': 'BG start·desktop', 'zh': '后台启动·桌面可用'}[lang], render(80, lang))
                    self.assertEqual(render(20, lang), narrow)
                    self.assertIn('PASS launchd 后台启动（开关允许）', doctor())
                    stamp('Background')
                    self.assertIn(tag, render(80, lang))
                # Upload progress must still own the line while the warning is set.
                T('set-option', '-w', '-t', win, '@view_upload_id', 'test')
                T('set-option', '-w', '-t', win, '@view_upload_gen', 'gen')
                state = dict(id='test', generation='gen', window=win, phase='uploading', until=time.time()+60,
                             done=50, total=100, name='file.txt')
                upload = base64.b64encode(json.dumps(state).encode()).decode()
                line = render(80, 'en', 'up='+upload)
                self.assertIn('Uploading', line)
                self.assertIn('50', line)
                self.assertIn('cancel', line)
                self.assertNotIn('launchd', line)
            finally:
                subprocess.run([tmux, '-S', sock, 'kill-server'], capture_output=True)
                proc.wait(timeout=5)
            result = subprocess.run([tmux, '-S', sock, '-N', 'new-session', '-d'], capture_output=True)
            self.assertNotEqual(result.returncode, 0)

    @unittest.skipUnless(shutil.which('tmux'), 'tmux unavailable')
    def test_switch_on_starts_in_background_and_never_replaces(self):
        """R1/R4: switch on, no gui/<uid> ⇒ a real server on an isolated socket, from
        the given conf, with the nofile limit; a second ensure (and a racing one)
        never starts another; sessions open on it; switch off ⇒ refuse as before."""
        with tempfile.TemporaryDirectory(prefix='fleet-bg.') as d:
            conf = Path(d) / 'server.conf'
            conf.write_text('set -g @conf_marker from-fleet-conf\n')
            sock = 'bgtest%d' % os.getpid()
            env = {'TMUX_TMPDIR': d, 'FLEET_CONF_DIR': d, 'FLEET_TMUX_BACKGROUND': '1',
                   'FLEET_GUI_DOMAIN': 'gui/%d' % (2**31 - 7)}   # a domain no machine has
            tmux = m.real_tmux()
            real_run = m.run

            def run(argv):   # no launchctl on Linux: the gui domain is absent everywhere
                if argv[0] == 'launchctl' and not shutil.which('launchctl'):
                    return subprocess.CompletedProcess(argv, 113, '', 'no launchctl')
                return real_run(argv)

            def T(*args):
                return subprocess.run([tmux, '-L', sock, '-N', *args], capture_output=True, text=True,
                                      env=dict(os.environ, **env)).stdout.strip()
            saved = os.environ.pop('TMUX', None)
            try:
                with patch.dict(os.environ, env), patch.object(m, 'run', side_effect=run):
                    # switch off: refused, nothing started
                    with patch.dict(os.environ, {'FLEET_TMUX_BACKGROUND': '0'}):
                        with self.assertRaisesRegex(RuntimeError, 'no Background fallback'):
                            m.ensure(sock, str(conf))
                    self.assertFalse(m.alive(sock))
                    # switch on: two racing callers, one server
                    import threading
                    errors = []
                    def go():
                        try:
                            m.ensure(sock, str(conf))
                        except Exception as e:  # noqa: BLE001
                            errors.append(e)
                    threads = [threading.Thread(target=go) for _ in range(3)]
                    for t in threads:
                        t.start()
                    for t in threads:
                        t.join(30)
                    self.assertEqual(errors, [])
                    self.assertTrue(m.alive(sock))
                    pid = T('display-message', '-p', '#{pid}')
                    self.assertTrue(pid.isdigit(), pid)
                    self.assertEqual(T('show-options', '-gqv', '@conf_marker'), 'from-fleet-conf')
                    self.assertEqual(T('show-options', '-gqv', '@launchd_start'), 'background')
                    servers = subprocess.run(['pgrep', '-f', '%s -D -L %s ' % (tmux, sock)], capture_output=True, text=True).stdout.split()
                    self.assertEqual(servers, [pid])
                    limits = Path('/proc/%s/limits' % pid)
                    if limits.exists():
                        line = next(x for x in limits.read_text().splitlines() if x.startswith('Max open files'))
                        self.assertGreaterEqual(int(line.split()[3]), 1024, line)
                    else:
                        T('new-session', '-d', '-s', 'probe', 'sh -c "ulimit -Sn > %s/nofile"' % d)
                        for _ in range(50):
                            if Path(d, 'nofile').exists() and Path(d, 'nofile').read_text().strip():
                                break
                            time.sleep(.1)
                        self.assertGreaterEqual(int(Path(d, 'nofile').read_text().split()[0]), 1024)
                    # no secret, no pane binding enters the server's environment
                    with patch.dict(os.environ, {'GH_TOKEN': 'secret-x', 'FLEET_WORKER_CRED': 'secret-y'}):
                        m.ensure(sock, str(conf))   # alive: a no-op
                    self.assertNotIn('secret', T('show-environment', '-g'))
                    # a session opens on it (what fleet-restore / fleet-up do next)
                    T('new-session', '-d', '-s', 'restored', 'sleep 60')
                    self.assertIn('restored', T('list-sessions', '-F', '#{session_name}'))
                    # ensure again: never replaced
                    m.ensure(sock, str(conf))
                    self.assertEqual(T('display-message', '-p', '#{pid}'), pid)
                    log = next(Path(d, 'launchd-tmux').glob('*.background.log'))
                    self.assertIn('FLEET_TMUX_BACKGROUND=1', log.read_text())
                    self.assertEqual(oct(log.stat().st_mode & 0o777), '0o600')
            finally:
                subprocess.run([tmux, '-L', sock, 'kill-server'], capture_output=True, env=dict(os.environ, **env))
                if saved is not None:
                    os.environ['TMUX'] = saved

    @unittest.skipUnless(sys.platform == 'darwin' and shutil.which('tmux') and shutil.which('launchctl'), 'macOS only')
    def test_restore_road_end_to_end(self):
        """The road fleet-restore / fleet-up take (fleet_server_new_session) with the
        real launchd and the real fleet server conf, on an isolated socket: off ⇒
        refused, no server; on ⇒ a Background server carrying the fleet's key tables."""
        with tempfile.TemporaryDirectory(prefix='fleet-bge.') as d:
            sock = 'bge%d' % os.getpid()
            env = {k: v for k, v in os.environ.items() if k not in ('TMUX', 'TMUX_PANE')}
            env.update(TMUX_TMPDIR=d, FLEET_CONF_DIR=d, FLEET_SKIP_GLOBAL_CONF='1',
                       FLEET_GUI_DOMAIN='gui/%d' % (2**31 - 7))
            road = '. "$1"; fleet_server_new_session "$2" -d -s restored "sleep 60"'
            tmux = m.real_tmux()

            def T(*args):
                return subprocess.run([tmux, '-L', sock, '-N', *args], env=env, capture_output=True, text=True).stdout.strip()
            try:
                r = subprocess.run(['bash', '-c', road, '_', str(BIN / 'fleet-lib.sh'), sock], capture_output=True, text=True,
                                   env=dict(env, FLEET_TMUX_BACKGROUND='0'), timeout=60)
                self.assertNotEqual(r.returncode, 0)
                self.assertIn('no Background fallback', r.stderr)
                self.assertEqual(T('list-sessions'), '')
                r = subprocess.run(['bash', '-c', road, '_', str(BIN / 'fleet-lib.sh'), sock], capture_output=True, text=True,
                                   env=dict(env, FLEET_TMUX_BACKGROUND='1'), timeout=60)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn('restored', T('list-sessions', '-F', '#{session_name}'))
                self.assertIn('fleet-view', T('list-keys', '-T', 'fleet-view'))   # conf/tmux-view.conf is live
                self.assertEqual(T('show-options', '-gqv', '@launchd_start'), 'background')
            finally:
                subprocess.run([tmux, '-L', sock, 'kill-server'], env=env, capture_output=True)

    @unittest.skipUnless(shutil.which('tmux'), 'tmux unavailable')
    def test_render_transport_never_starts_a_server(self):
        """The 2026-12-18 leak: the spinner's control client (attach-session is a
        start-server command) started a bare Background server from the default
        conf. With -N it fails and leaves no server."""
        sys.path.insert(0, str(BIN))
        spec = importlib.util.spec_from_file_location('render_watch', BIN / 'fleet-render-watch.py')
        rw = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(rw)
        with tempfile.TemporaryDirectory(prefix='fleet-rw.') as d:
            sock = 'rwtest%d' % os.getpid()
            saved = os.environ.pop('TMUX', None)
            try:
                # A person's conf that keeps an empty server (exit-empty off) is what
                # made a started-by-accident server stay: without -N this test reds.
                Path(d, '.tmux.conf').write_text('set -s exit-empty off\n')
                with patch.dict(os.environ, {'TMUX_TMPDIR': d, 'HOME': d, 'XDG_CONFIG_HOME': d}):
                    with self.assertRaises(Exception):
                        rw.Control(sock)
                    time.sleep(.3)
                    self.assertFalse(m.alive(sock))
                    self.assertFalse(Path(d, 'tmux-%d' % os.getuid(), sock).exists() and m.alive(sock))
            finally:
                subprocess.run([m.real_tmux(), '-L', sock, 'kill-server'], capture_output=True, env=dict(os.environ, TMUX_TMPDIR=d))
                if saved is not None:
                    os.environ['TMUX'] = saved

    def test_shim_resolution_keeps_the_managed_symlink(self):
        with tempfile.TemporaryDirectory(prefix='fleet-gui-tool.') as d:
            root = Path(d)
            shim = root / 'tmux-shim'
            stable = root / 'stable-bin'
            shim.mkdir(); stable.mkdir()
            binary = root / 'version-tmux'
            binary.write_text('#!/bin/sh\nexit 0\n')
            binary.chmod(0o755)
            (shim / 'tmux').symlink_to(binary)
            (stable / 'tmux').symlink_to(binary)
            with patch.dict(os.environ, {'PATH': str(shim)+os.pathsep+str(stable)}):
                self.assertEqual(m.real_tmux(), str(stable / 'tmux'))

    def test_existing_server_is_never_restarted(self):
        with patch.object(m, 'alive', return_value=True), patch.object(m, 'run') as run:
            m.ensure('isolated', '/dev/null')
            run.assert_not_called()

    def test_missing_gui_refuses_without_start(self):
        # Switch off (the default): today's behaviour, byte for byte — one probe, no start.
        with patch.dict(os.environ, {'FLEET_TMUX_BACKGROUND': '0'}), patch.object(m, 'background') as bg, \
             patch.object(m, 'alive', return_value=False), patch.object(m, 'run', return_value=subprocess.CompletedProcess([], 1, '', '')) as run:
            with self.assertRaisesRegex(RuntimeError, 'gui/'):
                m.ensure('isolated', '/dev/null')
            self.assertEqual(run.call_count, 1)
            self.assertEqual(run.call_args.args[0][:2], ['launchctl', 'print'])
            bg.assert_not_called()
        with patch.dict(os.environ, {}, clear=False), patch.object(m, 'background') as bg, \
             patch.object(m, 'alive', return_value=False), patch.object(m, 'run', return_value=subprocess.CompletedProcess([], 1, '', '')):
            os.environ.pop('FLEET_TMUX_BACKGROUND', None)
            with self.assertRaisesRegex(RuntimeError, 'no Background fallback'):
                m.ensure('isolated', '/dev/null')
            bg.assert_not_called()

    def test_switch_on_with_gui_still_goes_to_aqua(self):
        with patch.dict(os.environ, {'FLEET_TMUX_BACKGROUND': '1'}), patch.object(m, 'background') as bg, \
             patch.object(m, 'alive', side_effect=[False, True]), patch.object(m, 'run', return_value=subprocess.CompletedProcess([], 0)) as run, \
             tempfile.TemporaryDirectory(prefix='fleet-gui-test.') as d, patch.dict(os.environ, {'FLEET_CONF_DIR': d}):
            m.ensure('isolated', '/conf')
            bg.assert_not_called()
            self.assertEqual(run.call_args.args[0][:2], ['launchctl', 'kickstart'])

    def test_plist_foreground_and_no_secrets(self):
        with patch.dict(os.environ, {'FLEET_WORKER_CRED': 'secret', 'GH_TOKEN': 'secret'}):
            p = m.job('test-label', '/real/tmux', 'isolated', '/conf', '/log')
        self.assertIn('-D', p['ProgramArguments'])
        self.assertEqual(p['LimitLoadToSessionType'], 'Aqua')
        self.assertNotIn('KeepAlive', p)
        self.assertNotIn('secret', str(p))
        self.assertNotIn('TMUX', p['EnvironmentVariables'])

    def test_bootstrap_then_wait_no_kill(self):
        with tempfile.TemporaryDirectory(prefix='fleet-gui-test.') as d, patch.dict(os.environ, {'FLEET_CONF_DIR': d}), patch.object(m, 'alive', side_effect=[False, True]), patch.object(m.shutil, 'which', return_value='/real/tmux'), patch.object(m, 'run', side_effect=[subprocess.CompletedProcess([], 0), subprocess.CompletedProcess([], 1), subprocess.CompletedProcess([], 0)]) as run:
            m.ensure('isolated', '/conf')
            calls = [c.args[0] for c in run.call_args_list]
            self.assertEqual(calls[-1][:2], ['launchctl', 'bootstrap'])
            self.assertFalse(any('bootout' in c or '-k' in c for c in calls))
            self.assertTrue(list(Path(d).rglob('*.plist')))

    def test_plist_raises_nofile(self):
        p = m.job('test-label', '/real/tmux', 'isolated', '/conf', '/log')
        self.assertEqual(p['SoftResourceLimits'], {'NumberOfFiles': 65536})
        self.assertEqual(p['HardResourceLimits'], {'NumberOfFiles': 65536})

    def test_old_plist_reloaded_only_when_not_running(self):
        # A job loaded from a plist without the nofile limit, its server gone:
        # booted out and bootstrapped from a new plist. With a pid: kickstart only.
        idle = 'gui/1/x = {\n\tstate = not running\n}\n'
        busy = 'gui/1/x = {\n\tstate = running\n\tpid = 4242\n}\n'
        for printed, want_bootout in [(idle, True), (busy, False), ('', False)]:
            with tempfile.TemporaryDirectory(prefix='fleet-gui-test.') as d, patch.dict(os.environ, {'FLEET_CONF_DIR': d}), \
                 patch.object(m, 'alive', side_effect=[False, True]), patch.object(m.shutil, 'which', return_value='/real/tmux'):
                gone = {'v': False}
                def run(argv):
                    if argv[:2] == ['launchctl', 'bootout']:
                        gone['v'] = True
                        return subprocess.CompletedProcess(argv, 0, '')
                    if argv[:2] == ['launchctl', 'print'] and argv[2].count('/') > 1:
                        return subprocess.CompletedProcess(argv, 1 if gone['v'] else 0, printed)
                    return subprocess.CompletedProcess(argv, 0, '')
                with patch.object(m, 'run', side_effect=run) as r:
                    m.ensure('isolated', '/conf')
                calls = [c.args[0][:2] for c in r.call_args_list]
                self.assertEqual(['launchctl', 'bootout'] in calls, want_bootout, (printed, calls))
                self.assertNotIn('-k', [a for c in r.call_args_list for a in c.args[0]])
                if want_bootout:
                    self.assertEqual(calls[-1], ['launchctl', 'bootstrap'])
                    plist = next(Path(d).rglob('*.plist'))
                    self.assertFalse(m.stale(plist))
                else:
                    self.assertEqual(calls[-1], ['launchctl', 'kickstart'])

    def test_probe_error_is_visible(self):
        calls = []
        with patch.object(m.sys, 'platform', 'darwin'), patch.dict(os.environ, {'TMUX': '/isolated,1,0'}), \
             patch.object(m, 'run', side_effect=fake_run(OSError('unavailable'), calls=calls)) as run:
            m.stamp()
            self.assertEqual(run.call_args.args[0][-1], 'launchd: unknown')
            self.assertEqual(stamped(calls)['@launchd_info'], '')

    def test_loaded_service_kickstart_never_kills(self):
        with tempfile.TemporaryDirectory(prefix='fleet-gui-test.') as d, patch.dict(os.environ, {'FLEET_CONF_DIR': d}), patch.object(m, 'alive', side_effect=[False, True]), patch.object(m, 'run', return_value=subprocess.CompletedProcess([], 0)) as run:
            m.ensure('isolated', '/conf')
            self.assertEqual(run.call_args.args[0][:2], ['launchctl', 'kickstart'])
            self.assertNotIn('-k', run.call_args.args[0])

    def test_server_probe_reports_background_and_clears_aqua(self):
        for manager, warning in [('Background', 'launchd: Background'), ('Aqua', '')]:
            calls = []
            with patch.object(m.sys, 'platform', 'darwin'), patch.dict(os.environ, {'TMUX': '/isolated,1,0', 'FLEET_TMUX_BACKGROUND': '0'}), \
                 patch.object(m, 'run', side_effect=fake_run(manager, calls=calls)) as run:
                m.stamp()
                self.assertEqual(run.call_args.args[0][-1], warning)
                self.assertEqual(stamped(calls)['@launchd_info'], '')

    def test_allowed_background_is_said_not_alarmed(self):
        # Switch on (R3): no alarm, an info line, and the desktop as launchd says now.
        for gui, desk in [(False, '0'), (True, '1')]:
            calls = []
            with patch.object(m.sys, 'platform', 'darwin'), patch.dict(os.environ, {'TMUX': '/isolated,1,0', 'FLEET_TMUX_BACKGROUND': '1'}), \
                 patch.object(m, 'run', side_effect=fake_run('Background', gui=gui, ack='launchd: Background', calls=calls)):
                m.stamp()
            got = stamped(calls)
            self.assertEqual(got['@launchd_warning'], '')
            self.assertIn('Background', got['@launchd_info'])
            self.assertEqual(got['@launchd_desktop'], desk)
            self.assertIn(['tmux', 'set-option', '-gu', '@launchd_warning_ack'], calls)  # a changed word retires consent
        # Switch off: exactly the alarm of before.
        calls = []
        with patch.object(m.sys, 'platform', 'darwin'), patch.dict(os.environ, {'TMUX': '/isolated,1,0', 'FLEET_TMUX_BACKGROUND': '0'}), \
             patch.object(m, 'run', side_effect=fake_run('Background', calls=calls)):
            m.stamp()
        self.assertEqual(stamped(calls)['@launchd_warning'], 'launchd: Background')

    def test_switch_read_from_the_login_conf(self):
        # Inside the server the environment is the allowlist: the stamp asks fleet-lib.sh.
        with tempfile.TemporaryDirectory(prefix='fleet-gui-conf.') as d:
            Path(d, 'fleet.conf').write_text('FLEET_TMUX_BACKGROUND=1\n')
            env = {k: v for k, v in os.environ.items() if k not in ('FLEET_TMUX_BACKGROUND', 'FLEET_SKIP_GLOBAL_CONF')}
            env.update(FLEET_CONF_DIR=d, HOME=d)
            with patch.dict(os.environ, env, clear=True):
                self.assertTrue(m.switch_on())
                Path(d, 'fleet.conf').write_text('FLEET_TMUX_BACKGROUND=0\n')
                self.assertFalse(m.switch_on())

    def test_tag_never_displaces_normal_content(self):
        rec = dict(title='A long session title with 中文', pr='#123✓', ctx_left=62,
                   model='Opus', effort='high', tokens_today=123456, node='peer')
        with tempfile.TemporaryDirectory() as d, patch.dict(os.environ, {'HOME': d, 'FLEET_CONF_DIR': d, 'FLEET_SKIP_GLOBAL_CONF': '1'}):
            for width in (20, 40, 45, 79, 80, 100, 139, 140, 180, 240):
                for trouble in ('', 'down'):
                    baseline, bg = tb.layout(rec, width, down=trouble, upstream='Upstream reset')
                    tagged, tag_bg = tb.layout(rec, width, down=trouble, upstream='Upstream reset', launchd='⚠ launchd:BG')
                    content = lambda parts: [(t, c, r) for t, c, r in parts if t.strip() and 'launchd:BG' not in t]
                    self.assertEqual(content(tagged), content(baseline))
                    self.assertEqual(sum(tb.cells(t) for t, _, _ in tagged), sum(tb.cells(t) for t, _, _ in baseline))
                    self.assertEqual(bg, tag_bg)


if __name__ == '__main__':
    unittest.main()
