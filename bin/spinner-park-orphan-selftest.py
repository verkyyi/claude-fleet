#!/usr/bin/env python3
# selftest-entry
"""A timer contract whose window is gone costs the spinner no process while it waits.

Drives bin/tmux-spinner.py (park_timers / park_orphans / live_fids) and the real
bin/fleet_park_wake.py tick through bin/fleet_session_gate.py on an isolated tmux
socket and a sandbox FLEET_CONF_DIR. No model, no live login.

A contract ($FLEET_CONF_DIR/wake/<fid>.json) whose session never came back keeps
`next` in the past for good. The spinner asked for a sweep every 5 s for it — a
python plus, per contract on the login, a bash that sources fleet-lib.sh and scans
every fleet — and each sweep stopped at «no window» after reading the task fence.
Measured on the busy machine 2026-11-29: one such contract, 15 days old, five
contracts, 12 sweeps a minute.

  A. skipped — once a sweep has answered «orphan» for every due contract, the
               next passes start NO process (the PATH counter stays at 0) while
               the windows and the fence stay as they were.
  B. window  — the session's window comes back (restore): the very next pass
               sweeps. A contract WITH a window is spinner-park-held-selftest.py's:
               swept every pass (the 5 s clock) unless that sweep itself said it
               moved nothing — here the window runs no conversation yet — and
               then again the moment the window says something new.
  C. stop    — a durable task stop lands in the fence: the very next pass sweeps
               and the contract is revoked (next = 0), as before.
  D. unsure  — a configured fleet this spinner has no transport to: every pass
               sweeps, as before.
  E. net     — FLEET_PARK_ORPHAN_SECS past: one sweep again; 0 = never skip.
  F. said    — the skip needs the sweep's OWN word: without wake/.orphans naming
               the contract (a revoke it could not finish) every pass sweeps.
  G. cold    — no healthy session waits on the skipped sweep. A session holding a
               timer contract is never cold-parked (bin/fleet-cleanup-idle.py cool():
               «a park holding a timer contract stays warm» — the window stays), so
               a contract with no window is a leftover or a window on its way back;
               and the OLD 5 s sweep (FLEET_PARK_ORPHAN_SECS=0) fired nothing for
               one either: tick stops at the missing window before it reads the
               contract — no delivery, no launch, the contract byte for byte. The
               moment the window is back the next pass sweeps (B), and with
               FLEET_PARK_HELD_SECS=0 every pass after it.
"""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
BIN = Path(__file__).resolve().parent
sys.path.insert(0, str(BIN))

FID = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee'
OTHER = 'bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee'
SID = '11111111-2222-4333-8444-555555555555'


def module(name, file):
    spec = importlib.util.spec_from_file_location(name, BIN / file)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


class Orphan(unittest.TestCase):
    def setUp(self):
        if not shutil.which('tmux'):
            self.skipTest('tmux not installed')
        self.root = Path(tempfile.mkdtemp(prefix='fleet-orphan-')).resolve()
        self.label = 'orph-%d-%s' % (os.getpid(), self.root.name[-6:])
        self.conf = self.root / 'conf'
        (self.conf / 'fleets' / self.label).mkdir(parents=True)
        (self.conf / 'fleets' / self.label / 'conf').write_text('')
        (self.conf / 'wake').mkdir()
        self.env = dict(os.environ, FLEET_CONF_DIR=str(self.conf), FLEET_SKIP_GLOBAL_CONF='1',
                        FLEET_PS_CACHE_DIR=str(self.root / 'ps'), HOME=str(self.root / 'home'),
                        FLEET_ID_PUSH='0')
        for key in ('TMUX', 'TMUX_PANE', 'CCQUOTA_FLEET', 'FLEET_SESSION', 'FLEET_PARK_ORPHAN_SECS',
                    'FLEET_PARK_HELD_SECS', 'FLEET_GATE_LOCATE_NATIVE', 'FLEET_GATE_DIR', 'FLEET_GATE_NOW',
                    'FLEET_GATE_QUEUE_SECS', 'FLEET_GATE_ACCEPT_CMD', 'FLEET_GATE_CODEX',
                    'FLEET_GATE_WIN_CMD', 'FLEET_GATE_TMUX'):
            self.env.pop(key, None)
        (self.root / 'home').mkdir()
        self.tm('new-session', '-d', '-s', self.label, '-n', 'home', 'sleep 300')
        self.addCleanup(self.cleanup)
        self.spawned = []
        self.spinners = []

    def cleanup(self):
        for s in self.spinners:
            s.close()
        self.tm('kill-server', check=False)
        shutil.rmtree(self.root, ignore_errors=True)

    def tm(self, *args, check=True):
        return subprocess.run(['tmux', '-L', self.label, *args], env=self.env, capture_output=True,
                              text=True, timeout=10, check=check).stdout.strip()

    def contract(self, fid=FID, due=-1000):
        at = int(time.time()) + due
        path = self.conf / 'wake' / (fid + '.json')
        path.write_text(json.dumps(dict(
            v=1, fid=fid, sid=SID, agent='claude', phase='active', parked=False, native=[], next=at,
            jobs=[dict(id='wakeup:1', kind='wakeup', expr='', until=at + 900, next=at, recurring=False,
                       created=at - 1800, prompt='look again')])))
        return path

    def spinner(self, **env):
        mod = module('orphan_spinner_%d' % len(self.spinners), 'tmux-spinner.py')
        real = mod.subprocess.Popen
        outer = self

        def counted(argv, *a, **kw):
            if 'fleet_park_wake.py' in ' '.join(map(str, argv)):
                outer.spawned.append(list(argv))
            return real(argv, *a, **kw)
        with patch.dict(os.environ, dict(self.env, **env), clear=True):
            s = mod.Spinner()
            s.discover()
        s._popen = counted
        s._mod = mod
        s._env = dict(self.env, **env)
        self.spinners.append(s)
        self.assertIn(self.label, s.controls, 'the spinner holds a transport to the fixture fleet')
        return s

    def passes(self, s, n=1):
        """n park_timers passes, each after the last sweep ended → sweeps started."""
        before = len(self.spawned)
        for _ in range(n):
            with patch.dict(os.environ, s._env, clear=True), patch.object(s._mod.subprocess, 'Popen', s._popen):
                s.park_timers()
            if s.timer_child is not None:
                s.timer_child.wait(timeout=30)
        return len(self.spawned) - before

    def said(self):
        try:
            return json.loads((self.conf / 'wake' / '.orphans').read_text())['fids']
        except (OSError, ValueError, KeyError):
            return None

    def test_a_orphan_costs_nothing_while_nothing_changes(self):
        path = self.contract()
        self.contract(OTHER, due=3600)   # a healthy contract, not due: untouched
        before = path.read_text()
        s = self.spinner()
        self.assertEqual(self.passes(s), 1, 'A: the first pass sweeps (somebody must look once)')
        self.assertEqual(self.said(), [FID, OTHER], 'A: the sweep (every contract, as before) names the windowless ones')
        # the PATH counter: nothing at all is executed by the next passes
        cnt = self.root / 'cnt'
        cnt.mkdir()
        log = self.root / 'cnt.log'
        (cnt / 'count').write_text('#!/bin/sh\necho "${0##*/}" >> "$CNT_LOG"\nexit 0\n')
        (cnt / 'count').chmod(0o755)
        for name in ('python3', 'bash', 'sh', 'tmux', 'awk', 'git', os.path.basename(sys.executable)):
            if not (cnt / name).exists():
                os.symlink(cnt / 'count', cnt / name)
        s._env = dict(s._env, PATH=str(cnt) + os.pathsep + s._env['PATH'], CNT_LOG=str(log))
        self.assertEqual(self.passes(s, 12), 0, 'A: a minute of passes (12) starts no sweep')
        self.assertFalse(log.exists(), 'A: …and no other process either: %s' % (log.read_text() if log.exists() else ''))
        self.assertEqual(path.read_text(), before, 'A: the contract is untouched (restore still owns it)')

    def test_b_the_window_coming_back_is_swept_at_once_and_every_pass(self):
        self.contract()
        s = self.spinner()
        self.assertEqual(self.passes(s, 3), 1, 'B: an orphan — one sweep, then none')
        win = self.tm('new-window', '-d', '-P', '-F', '#{window_id}', '-t', self.label + ':', '-n', 'back', 'sleep 300')
        self.tm('set-option', '-w', '-t', win, '@fleet_id', FID)
        self.assertEqual(self.passes(s), 1, 'B: its window is back — the very next pass sweeps')
        self.assertEqual(self.passes(s, 2), 0, 'B: that sweep said the window runs no conversation yet — held')
        self.tm('set-option', '-w', '-t', win, '@cc_session_id', SID)
        self.assertEqual(self.passes(s), 1, 'B: the window says something new — the next pass sweeps')
        old = self.spinner(FLEET_PARK_HELD_SECS='0')
        self.assertEqual(self.passes(old, 3), 3, 'B: FLEET_PARK_HELD_SECS=0 — a contract with a window is swept every pass, the 5 s clock as before')
        self.tm('kill-window', '-t', win)
        self.assertEqual(self.passes(s, 3), 1, 'B: gone again — one sweep says so, then none')

    def test_c_a_task_stop_is_revoked_on_the_next_pass(self):
        from fleet_task_execution import ExecutionFence
        path = self.contract()
        s = self.spinner()
        self.assertEqual(self.passes(s, 3), 1)
        snapshot = dict(task_ref='T72', task_fid='33333333-3333-4333-8333-333333333333',
                        generation=1, binding_generation=1, attempt_id='task:T72:g1',
                        operation_id='op-start', execution_endpoint='node-a',
                        execution_owner='44444444-4444-4444-8444-444444444444/' + FID, cancel_request='')
        with patch.dict(os.environ, self.env, clear=True):
            fence = ExecutionFence()
            fence.bind(snapshot, authorized=True)
        self.assertEqual(self.passes(s), 1, 'C: the fence changed (a binding) — the next pass sweeps')
        self.assertGreater(json.loads(path.read_text())['next'], 0, 'C: a binding with no stop revokes nothing')
        with patch.dict(os.environ, self.env, clear=True):
            fence.request_stop('T72', 'op-stop', generation=2)
        self.assertEqual(self.passes(s), 1, 'C: the stop landed — the next pass sweeps')
        after = json.loads(path.read_text())
        self.assertEqual(after['next'], 0, 'C: the stop revoked the schedule')
        self.assertEqual(after.get('attention'), 'task_execution_refused')
        self.assertEqual(after['jobs'][0]['prompt'], 'look again', 'C: the words are kept')
        self.assertEqual(self.passes(s, 3), 0, 'C: nothing is due any more')

    def test_d_a_fleet_with_no_transport_keeps_the_old_clock(self):
        self.contract()
        (self.conf / 'fleets' / 'down-fleet').mkdir()
        (self.conf / 'fleets' / 'down-fleet' / 'conf').write_text('')   # configured, its server not up
        s = self.spinner()
        self.assertNotIn('down-fleet', s.controls)
        self.assertEqual(self.passes(s, 3), 3, 'D: cannot say «no window» for every fleet — every pass sweeps')

    def test_e_the_safety_net_and_the_switch(self):
        self.contract()
        s = self.spinner()
        self.assertEqual(self.passes(s, 3), 1)
        s.orphan_until = s._mod.clock() - 1          # FLEET_PARK_ORPHAN_SECS went by
        self.assertEqual(self.passes(s, 3), 1, 'E: the net sweeps once, then quiet for another period')
        self.assertGreater(s.orphan_until - s._mod.clock(), 290, 'E: the period is 300 s by default')
        off = self.spinner(FLEET_PARK_ORPHAN_SECS='0')
        self.assertEqual(self.passes(off, 3), 3, 'E: FLEET_PARK_ORPHAN_SECS=0 — every pass sweeps (the old behaviour)')

    def test_f_only_the_sweeps_own_word_skips(self):
        self.contract()
        s = self.spinner()
        self.assertEqual(self.passes(s), 1)
        (self.conf / 'wake' / '.orphans').write_text(json.dumps(dict(fids=[])))   # a sweep that could not say so
        self.assertEqual(self.passes(s), 1, 'F: not named an orphan by the last sweep — swept again')
        self.assertEqual(self.said(), [FID], 'F: …and that sweep says it again')
        self.assertEqual(self.passes(s, 2), 0)
        (self.conf / 'wake' / '.orphans').unlink()
        self.assertEqual(self.passes(s), 1, 'F: no word at all — swept')

    def test_g_no_healthy_session_waits_on_the_skipped_sweep(self):
        path = self.contract()
        before = path.read_text()
        # 1. the old clock, three sweeps over a due contract with no window: nothing fires
        old = self.spinner(FLEET_PARK_ORPHAN_SECS='0')
        self.assertEqual(self.passes(old, 3), 3)
        self.assertEqual(path.read_text(), before, 'G: the old sweep never touched a windowless contract')
        gate_dir = self.conf / 'session-gate' / FID     # fleet_session_gate.fid_dir: its deliveries and seeds
        self.assertEqual(sorted(p.name for p in gate_dir.glob('*')) if gate_dir.exists() else [], [],
                         'G: …and delivered nothing')
        self.assertEqual(self.said(), [FID], 'G: every one of those sweeps stopped at the missing window')
        # 2. a parked window that holds a contract is kept warm: cool() leaves the window
        idle = module('orphan_idle', 'fleet-cleanup-idle.py')
        win = self.tm('new-window', '-d', '-P', '-F', '#{window_id}', '-t', self.label + ':', '-n', 'parked', 'sleep 300')
        self.tm('set-option', '-w', '-t', win, '@fleet_id', FID)
        with patch.dict(os.environ, self.env, clear=True):
            c = idle.Cleaner.__new__(idle.Cleaner)
            c.why = ''
            with patch.object(idle.Cleaner, 'park_live', return_value=False):
                self.assertFalse(c.cool(win, {'@fleet_id': FID, '@worktree': ''}), 'G: a park with a timer contract is not cooled')
        self.assertEqual(c.why, 'timer')
        self.assertIn(win, self.tm('list-windows', '-t', self.label, '-F', '#{window_id}').split(), 'G: its window stays')
        # 3. …so its timer is swept: at once by the new spinner, and on the 5 s
        #    clock whenever the sweep does not itself say it moved nothing
        s = self.spinner()
        self.assertEqual(self.passes(s), 1, 'G: a contract with a window — swept on the first pass')
        s = self.spinner(FLEET_PARK_HELD_SECS='0')
        self.assertEqual(self.passes(s, 3), 3, 'G: a contract with a window — every pass sweeps')


if __name__ == '__main__':
    unittest.main(verbosity=2)
