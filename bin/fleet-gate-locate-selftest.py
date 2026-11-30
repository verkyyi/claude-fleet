#!/usr/bin/env python3
# selftest-entry
"""The gate finds a session's window in its own process — and finds what bash found.

bin/fleet_session_gate.py locate() used to start `bash -c '. fleet-lib.sh;
fleet_id_window <id>'` for every look at a window: the whole library sourced,
fleet_sockets' has-session per fleet, fleet_lw's scan through awk, a grep / paste
count — 19 processes on an empty login, 44 on a busy one, once per timer contract
per sweep and several times per sentence. locate_native() asks the same question
with one tmux per fleet. This drives both on isolated tmux sockets and a sandbox
FLEET_CONF_DIR (FLEET_GATE_LOCATE_NATIVE=0 is the old road) and holds them to one
answer; fleet_labels() is held to bin/fleet-client-core.sh fleet_each_conf.

  A. same     — every identity, both roads, one answer: a window on the first
                fleet, on the second, on none; an identity two windows of one
                fleet carry (refused there, found on the next fleet that has it
                once); a window seen through a view session (once); a window
                only a view-named session holds (never); a fleet configured but
                down; malformed identities.
  B. confs    — the fleets asked, in order, are fleet_each_conf's: new layout
                first, a dotted name and the machine's own config stranded
                under fleets/ skipped, a legacy flat conf only when no new one
                replaces it, fleet.conf / shell.conf / hub-defaults.conf never.
  C. nothing  — neither road writes: the conf tree and every window's options
                are as they were.
  D. cost     — the new road starts one process per fleet asked, each a tmux,
                and stops at the fleet that answers.
  E. window   — gate.window(): the same facts on both roads.
"""
import importlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
BIN = Path(__file__).resolve().parent
sys.path.insert(0, str(BIN))

ONE = 'aaaaaaaa-0000-4ccc-8ddd-000000000001'     # one window, fleet a
TWO = 'aaaaaaaa-0000-4ccc-8ddd-000000000002'     # one window, fleet b
TWICE = 'aaaaaaaa-0000-4ccc-8ddd-000000000003'   # two windows on a — nowhere else
SPLIT = 'aaaaaaaa-0000-4ccc-8ddd-000000000004'   # two windows on a, one on b
VIEWED = 'aaaaaaaa-0000-4ccc-8ddd-000000000005'  # one window on a, also listed by a view session
VIEWONLY = 'aaaaaaaa-0000-4ccc-8ddd-000000000006'  # only in a session named like a view
NONE = 'aaaaaaaa-0000-4ccc-8ddd-000000000009'
ASKED = [ONE, TWO, TWICE, SPLIT, VIEWED, VIEWONLY, NONE, '', 'not-an-id', ONE.upper(), ONE + '\n', ONE[:-1]]


class Locate(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not shutil.which('tmux') or not shutil.which('bash'):
            raise unittest.SkipTest('tmux / bash not installed')
        cls.root = Path(tempfile.mkdtemp(prefix='fleet-locate-')).resolve()
        tag = '%d-%s' % (os.getpid(), cls.root.name[-5:])
        cls.a, cls.b, cls.down = 'loc-a-' + tag, 'loc-b-' + tag, 'loc-down-' + tag
        cls.conf = cls.root / 'conf'
        for name in (cls.a, cls.b, cls.down, 'dotted.name'):
            (cls.conf / 'fleets' / name).mkdir(parents=True)
            (cls.conf / 'fleets' / name / 'conf').write_text('FLEET_SESSION=%s\n' % name)
        (cls.conf / 'fleets' / 'stranded').mkdir()
        (cls.conf / 'fleets' / 'stranded' / 'conf').write_text("# claude-fleet — this machine's ONE config file\n")
        (cls.conf / 'fleets' / 'no-conf').mkdir()
        for name in ('fleet', 'shell', 'hub-defaults', 'legacy-only', cls.a):
            (cls.conf / (name + '.conf')).write_text('')
        (cls.root / 'home').mkdir()
        cls.env = dict(os.environ, FLEET_CONF_DIR=str(cls.conf), FLEET_SKIP_GLOBAL_CONF='1', HOME=str(cls.root / 'home'))
        for key in ('TMUX', 'TMUX_PANE', 'FLEET_SESSION', 'FLEET_GATE_WIN_CMD', 'FLEET_GATE_TMUX', 'FLEET_GATE_LOCATE_NATIVE'):
            cls.env.pop(key, None)
        cls.wins = {}
        for label in (cls.a, cls.b):
            cls.tm(label, 'new-session', '-d', '-s', label, '-n', 'home', 'sleep 300')
        for label, name, fid in ((cls.a, 'one', ONE), (cls.b, 'two', TWO), (cls.a, 'twice-1', TWICE), (cls.a, 'twice-2', TWICE),
                                 (cls.a, 'split-1', SPLIT), (cls.a, 'split-2', SPLIT), (cls.b, 'split-3', SPLIT),
                                 (cls.a, 'viewed', VIEWED)):
            win = cls.tm(label, 'new-window', '-d', '-P', '-F', '#{window_id}', '-t', label + ':', '-n', name, 'sleep 300')
            cls.tm(label, 'set-option', '-w', '-t', win, '@fleet_id', fid)
            cls.tm(label, 'set-option', '-w', '-t', win, '@cc_session_id', 'sid-' + name)
            cls.wins[name] = win
        # a person looking: a grouped view session lists every window of fleet a a second time
        cls.tm(cls.a, 'new-session', '-d', '-t', cls.a, '-s', cls.a + '@view-k3')
        # …and a session merely NAMED like a view, with a window of its own
        cls.tm(cls.a, 'new-session', '-d', '-s', 'x@view-own', '-n', 'own', 'sleep 300')
        own = cls.tm(cls.a, 'list-windows', '-t', '=x@view-own', '-F', '#{window_id}')
        cls.tm(cls.a, 'set-option', '-w', '-t', own, '@fleet_id', VIEWONLY)
        with patch.dict(os.environ, cls.env, clear=True):
            cls.gate = importlib.import_module('fleet_session_gate')

    @classmethod
    def tearDownClass(cls):
        for label in (getattr(cls, 'a', ''), getattr(cls, 'b', '')):
            if label:
                subprocess.run(['tmux', '-L', label, 'kill-server'], capture_output=True, timeout=10)
        shutil.rmtree(getattr(cls, 'root', ''), ignore_errors=True)

    @classmethod
    def tm(cls, label, *args):
        return subprocess.run(['tmux', '-L', label, *args], env=cls.env, capture_output=True, text=True,
                              timeout=10, check=True).stdout.strip()

    def ask(self, fid, native, call=None):
        env = dict(self.env, FLEET_GATE_LOCATE_NATIVE='1' if native else '0')
        with patch.dict(os.environ, env, clear=True):
            return (call or self.gate.locate)(fid)

    def state(self):
        tree = sorted((str(p.relative_to(self.conf)), p.stat().st_mtime_ns, p.stat().st_size) for p in self.conf.rglob('*'))
        windows = {label: self.tm(label, 'list-windows', '-a', '-F',
                                  '#{session_name} #{window_id} #{window_name} #{@fleet_id} #{@cc_session_id} #{@born} #{@parked}')
                   for label in (self.a, self.b)}
        return tree, windows

    def test_a_both_roads_answer_the_same(self):
        expected = {ONE: (self.a, self.wins['one']), TWO: (self.b, self.wins['two']), TWICE: None,
                    SPLIT: (self.b, self.wins['split-3']), VIEWED: (self.a, self.wins['viewed']), VIEWONLY: None, NONE: None}
        for fid in ASKED:
            old, new = self.ask(fid, False), self.ask(fid, True)
            self.assertEqual(new, old, 'A: %r — the new road answers what bash fleet_id_window answered' % fid)
            self.assertEqual(new, expected.get(fid), 'A: %r' % fid)

    def test_b_the_fleets_asked_are_fleet_each_confs(self):
        p = subprocess.run(['bash', '-c', '. "$1/fleet-client-core.sh"; fleet_each_conf', '_', str(BIN)],
                           env=self.env, capture_output=True, text=True, timeout=30, check=True)
        shell = [line.split('\t')[0] for line in p.stdout.splitlines()]
        with patch.dict(os.environ, self.env, clear=True):
            mine = self.gate.fleet_labels()
        self.assertEqual(mine, shell, 'B: fleet_labels is fleet_each_conf, in its order')
        self.assertEqual(sorted(mine), sorted([self.a, self.b, self.down, 'legacy-only']),
                         'B: a dotted name, a stranded machine config, a reserved conf and a replaced legacy conf are not fleets')
        with patch.dict(os.environ, dict(self.env, FLEET_CONF_DIR=str(self.root / 'nowhere')), clear=True):
            self.assertEqual(self.gate.fleet_labels(), [], 'B: no conf directory, no fleet')
            self.assertIsNone(self.gate.locate(ONE))

    def test_c_neither_road_writes(self):
        before = self.state()
        for fid in ASKED:
            self.ask(fid, True)
        self.assertEqual(self.state(), before, 'C: the new road changed nothing on disk or on a window')
        for fid in ASKED:
            self.ask(fid, False)
        self.assertEqual(self.state(), before, 'C: …and neither did the old one (so there is no write to carry over)')

    def test_d_one_tmux_a_fleet(self):
        real, started = subprocess.Popen, []

        def counted(argv, *a, **kw):
            started.append([str(x) for x in argv])
            return real(argv, *a, **kw)
        order = None
        with patch.dict(os.environ, self.env, clear=True):
            order = self.gate.fleet_labels()
        for fid, fleets in ((ONE, order.index(self.a) + 1), (TWO, order.index(self.b) + 1), (NONE, len(order))):
            del started[:]
            with patch.object(subprocess, 'Popen', counted):
                self.ask(fid, True)
            self.assertEqual(len(started), fleets, 'D: one process per fleet asked, stopping at the answer: %s' % started)
            self.assertTrue(all(argv[0] == 'tmux' for argv in started), 'D: each a tmux: %s' % started)
        del started[:]
        with patch.object(subprocess, 'Popen', counted):
            self.ask(ONE, False)
        self.assertEqual([argv[0] for argv in started], ['bash'], 'D: the old road is the bash that sources fleet-lib.sh')

    def test_e_the_windows_facts_are_the_same(self):
        for fid in (ONE, TWO, SPLIT, VIEWED, TWICE, NONE):
            old, new = self.ask(fid, False, self.gate.window), self.ask(fid, True, self.gate.window)
            self.assertEqual(new, old, 'E: %s — window() reads the same window, the same facts' % fid)
        self.assertEqual(self.ask(ONE, True, self.gate.window)['cc_sid'], 'sid-one')


if __name__ == '__main__':
    unittest.main(verbosity=2)
