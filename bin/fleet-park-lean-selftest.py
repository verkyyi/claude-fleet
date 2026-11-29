#!/usr/bin/env python3
# selftest-entry
"""What a parked window costs while it waits, on fleet-park-selftest.py's own
fixture (class Park: fleet-session-wrap.sh, fleet-park-page.py, fleet_session_gate.py
and fleet-status-7501.py on an isolated tmux socket).

An entry of its own: these legs sit out real seconds — the page's 3 s hot window,
the 5 s the old poll took — and fleet-park-selftest.py runs under the train's
per-test budget and BREAK-IT `park-all-origins`' 60 s bound (#5673 put them there
and two trains were cut short on that file). BREAK-IT `park-holds-procs` ·
`park-wake-unseen` hold this one.
"""
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import unittest
from unittest.mock import patch

BIN = Path(__file__).resolve().parent
sys.path.insert(0, str(BIN))
spec = importlib.util.spec_from_file_location('park_fixture', BIN / 'fleet-park-selftest.py')
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)
gate = fixture.gate
# never bound at module level: unittest would collect Park's 36 tests here too
P = fixture.Park


@unittest.skipUnless(shutil.which('tmux'), 'tmux absent')
class Lean(unittest.TestCase):
    setUp, cleanup, tm, set, opt, fake, wait = P.setUp, P.cleanup, P.tm, P.set, P.opt, P.fake, P.wait

    def tree(self):
        """The command line of every process under the pane's own."""
        rows = subprocess.run(['ps', '-A', '-o', 'pid=,ppid=,command='], capture_output=True, text=True).stdout
        kids = {}
        for row in rows.splitlines():
            f = row.split(None, 2)
            if len(f) == 3:
                kids.setdefault(f[1], []).append((f[0], f[2]))
        out, todo = [], [self.opt('pane_pid')]
        while todo:
            for pid, cmd in kids.get(todo.pop(), []):
                out.append(cmd)
                todo.append(pid)
        return out

    def test_parked_window_keeps_no_guard_and_forks_nothing(self):
        # BREAK-IT park-holds-procs: a parked window kept the wrapper's Ctrl+Z
        # guard (a second shell and a `sleep 60` respawned every minute) and its
        # hold page forked a tmux client every 5 s — ~200 parked windows forked 40
        # times a second doing nothing. Parked = the wrapper and the page, no
        # fork while it waits; the guard is back with the agent on a wake.
        shim = self.root / 'tools'
        shim.mkdir()
        log = self.root / 'pane-tmux.log'
        tmux = shim / 'tmux'
        # only what the PANE's processes run (the fixture itself has no TMUX_PANE)
        tmux.write_text('#!/bin/sh\n[ -z "${TMUX_PANE:-}" ] || echo "$*" >> ' + str(log) + '\nexec ' + shutil.which('tmux') + ' "$@"\n')
        tmux.chmod(0o755)
        self.env['PATH'] = str(shim) + os.pathsep + self.env.get('PATH', '')
        self.fake()
        self.wait(lambda: any('sleep 60' in c for c in self.tree()))
        wraps = sum('fleet-session-wrap.sh' in c for c in self.tree())
        with patch.dict(os.environ, self.env):
            self.assertTrue(gate.park(self.fid)['ok'])
        self.wait(lambda: self.opt('@park_held'))
        time.sleep(3.5)   # past the page's fast start window
        held = self.tree()
        self.assertFalse([c for c in held if 'sleep 60' in c], 'the Ctrl+Z guard still paces a parked window')
        self.assertEqual(sum('fleet-session-wrap.sh' in c for c in held), wraps - 1, held)
        self.assertEqual([c for c in held if 'fleet-session-wrap.sh' not in c and 'fleet-park-page.py' not in c], [],
                         'a parked window keeps more than its wrapper and its page')
        self.assertEqual(sum('fleet-park-page.py' in c for c in held), 1, held)
        calls = log.read_text().count('\n')
        time.sleep(6.5)   # the old page polled tmux every 5 s
        self.assertEqual(log.read_text().count('\n'), calls,
                         'a parked window forked while nothing happened: ' + log.read_text().splitlines()[-1])
        self.assertEqual(self.tree(), held)
        with patch.dict(os.environ, self.env):
            result = gate.wake(self.fid, why='消息')
        self.assertTrue(result.get('ok'), result)
        self.wait(lambda: self.opt('@park_relay'))
        self.assertEqual(self.opt('@cc_session_id'), self.sid)
        self.wait(lambda: any('sleep 60' in c for c in self.tree()))
        self.assertEqual(sum('fleet-session-wrap.sh' in c for c in self.tree()), wraps,
                         'the woken agent runs without its Ctrl+Z guard')

    def late_stamp(self, poll):
        """A parked window whose wake stamp lands after the page's hot window: the
        seed's own write no longer covers it."""
        self.env['FLEET_PARK_WAKE_POLL_SECS'] = poll
        self.fake()
        with patch.dict(os.environ, self.env):
            self.assertTrue(gate.park(self.fid)['ok'])
            seed = gate.wake_path(self.fid, 'late')
        self.wait(lambda: self.opt('@park_held'))
        seed.write_text('late words')
        time.sleep(3.5)
        self.set('@park_wake', str(seed))
        return seed

    def test_wake_stamp_past_the_hot_window_is_poked(self):
        # BREAK-IT park-wake-unseen: the page asks tmux only when its directory
        # moved, so a stamp that lands seconds after the seed (a loaded tmux
        # server) would wait for the safety poll — the gate moves the directory
        # once more AFTER the stamp.
        seed = self.late_stamp('60')
        time.sleep(1.5)
        self.assertTrue(seed.exists(), 'the page polled tmux with nothing telling it to')
        with patch.dict(os.environ, self.env):
            gate.wake_poke(self.fid)
        self.wait(lambda: self.opt('@park_relay'))
        self.assertIn('late words', (self.root / 'launch-args').read_text())
        self.assertEqual(self.opt('@cc_session_id'), self.sid)
        self.assertIn('wake_poke(w["fid"])', (BIN / 'fleet_session_gate.py').read_text(),
                      'wake_request no longer tells the page after its stamp')

    def test_unpoked_wake_stamp_is_found_by_the_safety_poll(self):
        # …and a waker that never pokes (an older gate still in some process's
        # memory) is still heard, by the page's own slow poll.
        self.late_stamp('1')
        self.wait(lambda: self.opt('@park_relay'))
        self.assertIn('late words', (self.root / 'launch-args').read_text())
        self.assertEqual(self.opt('@cc_session_id'), self.sid)


del P

if __name__ == '__main__':
    unittest.main()
