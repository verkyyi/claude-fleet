#!/usr/bin/env python3
# selftest-entry  (run-selftests.sh runs this file by its shebang; T525)
"""Real isolated tmux panes + a fake Claude registry: the native-truth reconcile (#806)."""
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

BIN = (Path(sys.argv.pop(1)) if len(sys.argv) > 1 and os.path.isdir(sys.argv[1]) else Path(__file__).absolute().parent).absolute()
MOD = runpy.run_path(str(BIN / 'fleet-state-reconcile.py'))
LIVE = MOD['reconcile'].__globals__   # run_path returns a copy; patch the functions' real globals


class ReconcileTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix='fleet-reconcile-test-')
        cls.root = Path(cls.tmp.name).resolve()
        cls.socket = 'reconcile-test-' + str(os.getpid())
        cls.bin = cls.root / 'bin'; cls.bin.mkdir()
        shutil.copyfile(BIN / 'fleet-state-reconcile.py', cls.bin / 'fleet-state-reconcile.py')
        for name in ('fleet_ps.py', 'fleet_tick_lock.py'):
            shutil.copyfile(BIN / name, cls.bin / name)
        shutil.copyfile(BIN / 'fleet-input.py', cls.bin / 'fleet-input.py')
        # The retired screen classifier (issue #2543): a planted copy proves the
        # reconcile no longer hands a demoted window to it.
        fake = cls.bin / 'classify-sessions.sh'
        fake.write_text('#!/bin/bash\nprintf "%s %s\\n" "${CLASSIFY_SOCK:-}" "$*" >> ' + str(cls.root / 'classify.log') + '\n')
        fake.chmod(0o755)
        # A process whose comm is an agent name, so "an agent is under the pane" is testable.
        # A symlink, not a copy: macOS refuses to run a copied platform binary, and
        # ps reports the symlink's own name as comm on both platforms.
        for name in ('claude', 'codex'):
            os.symlink(shutil.which('sleep'), cls.root / name)
        # tool_call_in_flight (issue #1880) sources the lib beside the script; the
        # fleet's MCP server with one call in flight is a fake fleet-mcp.py that
        # runs its tool as a child, the way bin/fleet-mcp.py runs every tool.
        shutil.copyfile(BIN / 'fleet-lib.sh', cls.bin / 'fleet-lib.sh')
        shutil.copyfile(BIN / 'fleet-client-core.sh', cls.bin / 'fleet-client-core.sh')
        (cls.root / 'fleet-mcp.py').write_text(
            'import signal, subprocess, sys, time\n'
            "child = subprocess.Popen(['sleep', '300'])\n"
            'def bye(*_):\n    child.kill(); sys.exit(0)\n'
            'signal.signal(signal.SIGTERM, bye); signal.signal(signal.SIGHUP, bye)\n'
            "open(sys.argv[1], 'w').write(str(child.pid))\n"
            'child.wait(); time.sleep(300)\n')
        cls.registry = cls.root / 'sessions'; cls.registry.mkdir()
        cls.cache = cls.root / 'cache'; cls.log = cls.root / 'reconcile.log'
        cls.tm('-f', '/dev/null', 'new-session', '-d', '-s', cls.socket, '-x', '80', '-y', '24', 'sleep 300')

    @classmethod
    def tearDownClass(cls):
        subprocess.run(['tmux', '-L', cls.socket, 'kill-server'], stderr=subprocess.DEVNULL)
        subprocess.run(['pkill', '-f', str(cls.root / 'fleet-mcp.py')], stderr=subprocess.DEVNULL)
        cls.tmp.cleanup()

    @classmethod
    def tm(cls, *args):
        return subprocess.check_output(['tmux', '-L', cls.socket, *args], text=True, stderr=subprocess.PIPE).strip()

    def setUp(self):
        for f in self.registry.glob('*'): f.unlink()
        for f in (self.root / 'classify.log', self.log): f.unlink(missing_ok=True)
        shutil.rmtree(self.cache, ignore_errors=True)
        self.ps_cache = self.root / ('ps-cache-' + self._testMethodName)
        from unittest.mock import patch
        cache_env = patch.dict(os.environ, FLEET_PS_CACHE_DIR=str(self.ps_cache))
        cache_env.start(); self.addCleanup(cache_env.stop)
        self.windows = []

    def tearDown(self):
        for wid in self.windows: self.tm('kill-window', '-t', wid)

    def argv(self, *extra):
        return ['--cache-dir', str(self.cache), '--registry', str(self.registry), '--log', str(self.log),
                '--idle-secs', '5', '--exited-secs', '60', *extra, '--', self.socket]

    def run_cli(self, *extra):
        p = subprocess.run(['python3', str(self.bin / 'fleet-state-reconcile.py'), *self.argv(*extra)],
                           text=True, capture_output=True, timeout=60,
                           env=dict(os.environ, FLEET_PS_CACHE_DIR=str(self.ps_cache)))
        self.assertEqual(p.returncode, 0, p.stderr)
        return p

    def window(self, state='working', age=300, command='sleep 300', raw='1', **opts):
        wid = self.tm('new-window', '-d', '-P', '-F', '#{window_id}', '-t', self.socket, '-c', str(self.root), 'exec ' + command)
        self.windows.append(wid)
        options = {'@claude_state': state, '@claude_state_ts': str(int(time.time() - age)), '@cc_agent': 'claude'}
        if raw: options['@raw'] = raw
        options.update(opts)
        for key, value in options.items(): self.tm('set-option', '-w', '-t', wid, key, value)
        pane = self.tm('display-message', '-p', '-t', wid, '#{pane_id}')
        return wid, pane

    def record(self, wid, pane, status='idle', since=None, pid=None, started=None, view=None):
        # Claude records startedAt (ms) and procStart (UTC text); ps prints lstart in
        # local time, so the fixture writes what the TUI would, from this process's ps row.
        # view=<id>: the client it started under was a viewer's grouped session (#1880).
        pid = pid or os.getpid()
        if started is None:
            lstart = subprocess.run(['ps', '-p', str(pid), '-o', 'lstart='], text=True, capture_output=True).stdout
            started = time.mktime(time.strptime(' '.join(lstart.split()), MOD['LSTART'])) if lstart.strip() else time.time()
        data = {'pid': str(pid), 'sessionId': 'aaaaaaaa-0000-4000-8000-000000000000',
                'startedAt': str(int(started * 1000)), 'procStart': time.strftime(MOD['LSTART'], time.gmtime(started)),
                'tmux': '%s%s:%s.%s' % (self.socket, '@view-' + view if view else '', wid, pane), 'status': status,
                'statusUpdatedAt': str(int((since if since is not None else time.time() - 10) * 1000))}
        (self.registry / ('%s.json' % pid)).write_text(json.dumps(data))

    def state(self, wid):
        return self.tm('display-message', '-p', '-t', wid, '#{@claude_state}|#{@claude_needs}|#{@claude_state_ts}').split('|')

    def heartbeat(self):
        return dict(line.split('=', 1) for line in (self.cache / 'reconcile.heartbeat').read_text().splitlines() if '=' in line)

    def test_native_idle_after_the_stamp_demotes(self):
        wid, pane = self.window(**{'@claude_needs': 'ask'})
        self.record(wid, pane, status='idle', since=time.time() - 10)
        before = int(time.time()); self.run_cli()
        state, needs, ts = self.state(wid)
        self.assertEqual((state, needs), ('done', ''))
        self.assertGreaterEqual(int(ts), before)
        time.sleep(.3)
        self.assertFalse((self.root / 'classify.log').exists(), 'the reconcile still launched the screen classifier')
        self.assertIn('native idle', self.log.read_text())
        self.assertEqual((self.heartbeat()['working'], self.heartbeat()['demoted']), ('1', '1'))

    def test_busy_fresh_or_shell_records_and_fresh_stamps_are_left_alone(self):
        cases = [dict(status='busy'), dict(status='idle', since=time.time() - 1), dict(status='shell'),
                 dict(status='idle', since=time.time() - 600, age=2)]   # a turn the TUI has not marked yet
        for kw in cases:
            with self.subTest(**kw):
                self.setUp()
                wid, pane = self.window(age=kw.pop('age', 300))
                self.record(wid, pane, **kw)
                self.run_cli()
                self.assertEqual(self.state(wid)[0], 'working')
                self.assertEqual(self.heartbeat()['demoted'], '0')
                self.tearDown(); self.windows = []

    def test_idle_before_an_old_working_stamp_is_a_misread_promotion(self):
        # The classifier flipped done -> working from a screen after Claude had
        # already stopped: the TUI is idle since BEFORE the stamp, and stays so.
        wid, pane = self.window(age=120)
        self.record(wid, pane, status='idle', since=time.time() - 600)
        self.run_cli()
        self.assertEqual(self.state(wid)[0], 'done')
        self.assertIn('native idle', self.log.read_text())

    def test_dead_or_reused_pid_falls_back_to_the_exited_rule(self):
        wid, pane = self.window(age=300)
        self.record(wid, pane, status='idle', pid=999999, started=978307200)
        self.run_cli()
        self.assertEqual(self.state(wid)[0], 'done'); self.assertIn('exited', self.log.read_text())
        wid, pane = self.window(age=300)
        self.record(wid, pane, status='idle', started=978307200)   # our pid, a start from 2001
        self.run_cli()
        self.assertEqual(self.state(wid)[0], 'working')  # newer than the census: unknown
        for sample in self.ps_cache.glob('*.json'):
            data = json.loads(sample.read_text()); data['at'] = 0
            sample.write_text(json.dumps(data))
        self.run_cli()
        self.assertEqual(self.state(wid)[0], 'done')
        wid, pane = self.window(age=10)                                            # too fresh to call exited
        self.run_cli()
        self.assertEqual(self.state(wid)[0], 'working')

    def test_no_record_live_process_demotes_only_on_a_provably_empty_prompt(self):
        # A3: a live Claude process (comm 'claude') with no registry record falls
        # back to the screen. An empty prompt past the grace is demoted; the
        # blank-screen counterpart (test_an_agent_process_without_a_record...) is
        # snapshot 'unknown' and stays working, so the fallback can never guess.
        drawn = "sh -c 'printf \"\\033[2J\\033[H> \"; exec %s 300'" % (self.root / 'claude')
        wid, pane = self.window(age=300, command=drawn)
        until = time.time() + 5
        while time.time() < until and MOD['INPUT']['snapshot'](self.socket, pane, agent='claude').get('state') != 'empty':
            time.sleep(0.1)
        self.assertEqual(MOD['INPUT']['snapshot'](self.socket, pane, agent='claude').get('state'), 'empty')
        self.run_cli()
        self.assertEqual(self.state(wid)[0], 'done')
        self.assertIn('prompt idle', self.log.read_text())

    def test_a_record_under_a_view_session_name_is_this_window(self):
        # Issue #1880: Claude recorded `<fleet>@view-<id>:@N.%P` because a viewer's
        # grouped session was the active client. Found all the same: busy keeps the
        # window (a bare `sleep` pane would otherwise read exited), idle demotes.
        wid, pane = self.window(age=300)
        self.record(wid, pane, status='busy', view='mbp-1')
        self.run_cli()
        self.assertEqual(self.state(wid)[0], 'working')
        self.record(wid, pane, status='idle', since=time.time() - 60, view='mbp-1')
        self.run_cli()
        self.assertEqual(self.state(wid)[0], 'done')
        self.assertIn('native idle', self.log.read_text())

    def test_a_fleet_tool_call_in_flight_is_never_demoted(self):
        # Issue #1880: a long `await` / `pr_verdict --wait` leaves no hook stamp and
        # an empty input line — the no-record screen rule read exactly that as idle
        # 84 s into a live call. The fleet MCP server's live child says otherwise;
        # once the call returns, the same rule decides as before.
        pidfile = self.root / 'call.pid'; pidfile.unlink(missing_ok=True)
        drawn = ("sh -c 'printf \"\\033[2J\\033[H> \"; python3 %s %s & exec %s 300'"
                 % (self.root / 'fleet-mcp.py', pidfile, self.root / 'claude'))
        wid, pane = self.window(age=300, command=drawn)
        until = time.time() + 5
        while time.time() < until and not (pidfile.is_file() and pidfile.read_text()
                                           and MOD['INPUT']['snapshot'](self.socket, pane, agent='claude').get('state') == 'empty'):
            time.sleep(0.1)
        self.assertEqual(MOD['INPUT']['snapshot'](self.socket, pane, agent='claude').get('state'), 'empty')
        self.run_cli()
        self.assertEqual(self.state(wid)[0], 'working')
        self.assertIn('kept working (fleet tool call in flight; was: prompt idle', self.log.read_text())
        self.assertEqual(self.heartbeat().get('kept'), '1')
        call = int(pidfile.read_text())
        os.kill(call, 15)
        until = time.time() + 5
        while time.time() < until and call in MOD['process_tree']():
            time.sleep(0.1)
        self.run_cli()
        self.assertEqual(self.state(wid)[0], 'done')
        self.assertIn('prompt idle', self.log.read_text())

    def test_an_agent_process_without_a_record_is_not_exited(self):
        wid, _ = self.window(age=3000, command=str(self.root / 'claude') + ' 300')
        self.run_cli()
        self.assertEqual(self.state(wid)[0], 'working')
        wid, _ = self.window(age=3000, command=str(self.root / 'codex') + ' 300', **{'@cc_agent': 'codex'})
        self.run_cli()
        self.assertEqual(self.state(wid)[0], 'working')   # legacy Codex: no identity, still running

    def test_panels_transitions_and_other_states_are_untouched(self):
        for opts in ({'@hub': '1'}, {'state': 'done'}, {'raw': ''}):
            with self.subTest(**opts):
                state = opts.pop('state', 'working'); raw = opts.pop('raw', '1')
                wid, pane = self.window(state=state, raw=raw, **opts)
                self.record(wid, pane, status='idle', since=time.time() - 10)
                self.run_cli()
                self.assertEqual(self.state(wid)[0], state)
        self.assertFalse(self.log.exists())

    def test_dry_run_reports_without_writing(self):
        wid, pane = self.window()
        self.record(wid, pane, status='idle', since=time.time() - 10)
        p = self.run_cli('--dry-run')
        self.assertIn('would demote', p.stdout)
        self.assertEqual(self.state(wid)[0], 'working')
        self.assertFalse((self.cache / 'reconcile.heartbeat').exists()); self.assertFalse(self.log.exists())

    def test_bound_codex_thread_idle_demotes_in_process(self):
        identity = json.dumps({'remote': 'unix:///nowhere/worker.sock', 'session_id': 'thread-1'})
        wid, _ = self.window(age=300, command=str(self.root / 'codex') + ' 300', **{'@cc_agent': 'codex', '@codex_identity': identity})
        seen = []
        def fake(identity, state_ts):
            seen.append((identity['session_id'], state_ts)); return (True, time.time() - 10)
        with patch.dict(LIVE, codex_idle=fake), patch.object(sys, 'argv', ['x', *self.argv()]):
            self.assertEqual(MOD['main'](), 0)
        self.assertEqual(self.state(wid)[0], 'done'); self.assertIn('codex thread idle', self.log.read_text())
        self.assertEqual(seen[0][0], 'thread-1')
        wid, _ = self.window(age=300, command=str(self.root / 'codex') + ' 300', **{'@cc_agent': 'codex', '@codex_identity': identity})
        with patch.dict(LIVE, codex_idle=lambda i, ts: (False, 0)), patch.object(sys, 'argv', ['x', *self.argv()]):
            self.assertEqual(MOD['main'](), 0)
        self.assertEqual(self.state(wid)[0], 'working')

    def rung_lines(self):
        return [l for l in self.log.read_text().splitlines() if ' rung_health ' in l] if self.log.exists() else []

    def test_three_contradictions_each_log_one_event_and_the_higher_rung_wins(self):
        # #1270: hook says working (stamp past its 15s trust), tmux has seen the
        # pane silent > 1s, and the registry disagrees three ways. Ages are picked
        # so the pre-#1270 rules would NOT decide: idle is inside the 5s grace,
        # gone is inside the 60s exited grace.
        idle_w, pane = self.window(age=30)     # its own live pid: a record file is named by pid
        self.record(idle_w, pane, status='idle', since=time.time() - 1,
                    pid=int(self.tm('display-message', '-p', '-t', idle_w, '#{pane_pid}')))
        gone_w, pane = self.window(age=30); self.record(gone_w, pane, status='idle', pid=999999, started=978307200)
        busy_w, pane = self.window(age=30); self.record(busy_w, pane, status='busy')
        time.sleep(2.2)
        self.run_cli('--tmux-idle-secs', '1')
        self.assertEqual([self.state(w)[0] for w in (idle_w, gone_w, busy_w)], ['done', 'done', 'working'])
        lines = self.rung_lines()
        self.assertEqual(len(lines), 3, lines)
        for wid, says, verdict in ((idle_w, 'idle', 'done'), (gone_w, 'gone', 'done'), (busy_w, 'busy', 'working')):
            [line] = [l for l in lines if ' window=%s ' % wid in l]
            self.assertRegex(line, r' rung_health window=%s hook=working tmux_idle=\d+s registry=%s .*-> %s$' % (wid, says, verdict))
        hb = self.heartbeat()
        self.assertEqual((hb['contested'], hb['rung_health'], hb['demoted']), ('3', '3', '2'))
        # The busy contradiction persists: counted live, logged once.
        self.run_cli('--tmux-idle-secs', '1')
        self.assertEqual(len(self.rung_lines()), 3)
        self.assertEqual((self.heartbeat()['contested'], self.heartbeat()['rung_health']), ('1', '0'))
        self.assertEqual(self.state(busy_w)[0], 'working')

    def test_no_contradiction_decides_exactly_as_before(self):
        # A pane tmux saw active, or a hook stamp still inside its trust window,
        # is not a contradiction: no event, and the pre-#1270 verdicts stand.
        fresh_idle, pane = self.window(age=30); self.record(fresh_idle, pane, status='idle', since=time.time() - 1)
        settled, pane = self.window(age=300); self.record(settled, pane, status='idle', since=time.time() - 10)
        self.run_cli()                                    # default 10s tmux bar: both panes just drew
        self.assertEqual((self.state(fresh_idle)[0], self.state(settled)[0]), ('working', 'done'))
        self.assertIn('native idle', self.log.read_text())
        self.assertEqual(self.rung_lines(), [])
        self.assertEqual(self.heartbeat()['contested'], '0')
        self.setUp()
        trusted, pane = self.window(age=3); self.record(trusted, pane, status='idle', since=time.time() - 1)
        time.sleep(2.2)
        self.run_cli('--tmux-idle-secs', '1')             # silent pane, but the stamp is ~5s old: trusted
        self.assertEqual(self.state(trusted)[0], 'working')
        self.assertEqual(self.rung_lines(), [])

    def test_the_agents_own_fresh_report_outranks_native_idle(self):
        # issue #2537: the agent said `working` itself within 120 s (OSC 7501) — the
        # registry's idle, a guess at this rung, never demotes it. Silent past the
        # primary window, or its last word the relay's `exited`, and the rule is back.
        now = int(time.time())
        cases = [(now - 10, '{"state":"working"}', 'working'),
                 (now - 300, '{"state":"working"}', 'done'),
                 (now - 10, '{"state":"exited","rc":0}', 'done')]
        for ts, status, want in cases:
            with self.subTest(ts=now - ts, status=status):
                self.setUp()
                wid, pane = self.window(**{'@agent_status_ts': str(ts), '@agent_status': status,
                                           '@claude_state_src': '7501'})
                self.record(wid, pane, status='idle', since=time.time() - 60)
                self.run_cli()
                self.assertEqual(self.state(wid)[0], want)
                if want == 'done':
                    self.assertEqual(self.tm('display-message', '-p', '-t', wid, '#{@claude_state_src}'), 'classifier')
                    self.assertRegex(self.log.read_text(), r'working -> done \(.*\) source=7501')
                else:
                    self.assertEqual(self.heartbeat()['primary_kept'], '1')
                self.tearDown(); self.windows = []

    def test_every_window_says_where_its_state_came_from(self):
        # issue #2537: the report names each agent window's source, and the
        # heartbeat counts the primary's coverage over the live Claude windows.
        self.window(state='done', **{'@claude_state_src': '7501', '@agent_status_ts': str(int(time.time()))})
        self.window(state='done', **{'@claude_state_src': '7501'})
        self.window(state='needs', **{'@claude_state_src': 'hook'})
        self.window(state='looping', **{'@claude_state_src': 'carried'})
        self.window(state='done')                                       # never labelled
        self.window(state='done', **{'@cc_agent': 'codex', '@claude_state_src': 'hook'})
        self.window(state='exited', **{'@claude_state_src': 'wrapper'})  # no agent: not counted
        self.run_cli()
        hb = self.heartbeat()
        self.assertEqual(hb['src'], '-:1,7501:2,carried:1,hook:2')
        self.assertEqual(hb['primary'], '2/5')
        rows = [r.split('\t') for r in (self.cache / 'reconcile.sources').read_text().splitlines()[1:]]
        self.assertEqual(len(rows), 6)
        self.assertEqual(sorted((r[3], r[4], r[5]) for r in rows)[:2], [('done', '-', 'none'), ('done', '7501', 'fresh')])

    def test_disabled_threshold_is_a_no_op(self):
        wid, pane = self.window()
        self.record(wid, pane, status='idle', since=time.time() - 10)
        self.run_cli('--idle-secs', '0')
        self.assertEqual(self.state(wid)[0], 'working')

    def test_the_window_read_is_one_tmux_client_whatever_the_window_count(self):
        # Load: a display-message per window was 50 tmux clients a tick at 50
        # windows. The read is ONE list-windows, and every row is byte for byte
        # what the per-window read (the old implementation, kept here) printed.
        made = [self.window(state=st, **opts)[0] for st, opts in (
            ('working', {}), ('done', {'@claude_state_src': '7501', '@agent_status_ts': '1759000000'}),
            ('needs', {'@issue': '12', '@hub': '1'}), ('looping', {'@cc_agent': 'codex'}))]
        self.tm('rename-window', '-t', made[0], 'a|b c')   # the name is the LAST field: a `|` in it stays
        real, calls = LIVE['tm'], []
        def counting(session, *args, **kw):
            calls.append(args[0]); return real(session, *args, **kw)
        with patch.dict(LIVE, tm=counting):
            rows = LIVE['window_rows'](self.socket)
        self.assertEqual(calls, ['list-windows'], 'fork budget: one tmux client a fleet, not one a window')
        keys = ('pane', 'pane_pid', 'dead', 'state', 'state_ts', 'agent', 'hub', 'issue', 'raw', 'activity',
                'src', 'status_ts', 'name')
        old = []
        for wid in real(self.socket, 'list-windows', '-t', self.socket, '-F', '#{window_id}').splitlines():
            fields = real(self.socket, 'display-message', '-p', '-t', wid,
                          '#{pane_id}|#{pane_pid}|#{pane_dead}|#{@claude_state}|#{@claude_state_ts}|'
                          '#{@cc_agent}|#{@hub}|#{@issue}|#{@raw}|#{window_activity}|'
                          '#{@claude_state_src}|#{@agent_status_ts}|#{window_name}').split('|', 12)
            old.append(dict(zip(keys, fields), window=wid))
        self.assertEqual(rows, old)
        self.assertEqual([r['name'] for r in rows if r['window'] == made[0]], ['a|b c'])
        self.assertGreaterEqual(len(rows), 5)


if __name__ == '__main__': unittest.main(verbosity=2)
