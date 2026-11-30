#!/usr/bin/env python3
# selftest-entry
"""The state service's three fault drills (BREAK-IT state-writer-killed,
state-server-restarted, state-events-dropped), on the fixture of
fleet-state-snapshot-selftest.py: the real spinner, an isolated tmux socket
directory, a sandbox FLEET_CONF_DIR.

  E. killed    — the writer is killed -9 → both readers say stale at once (its
                 process is gone), and by the heartbeat alone within the bound.
  F. restart   — the tmux server is restarted → the snapshot says «down» at once,
                 never the dead server's windows as live, and comes back for the
                 new server.
  G. dropped   — the subscription is taken off (events dropped) → the snapshot is
                 wrong until the full read; that read repairs it and the
                 comparator records the mismatch — the field's name, no value.
"""
import importlib.util
import os
from pathlib import Path
import re
import sys
import time
import unittest

sys.dont_write_bytecode = True
BIN = Path(__file__).resolve().parent
sys.path.insert(0, str(BIN))
import fleet_state_snapshot as snap  # noqa: E402

_spec = importlib.util.spec_from_file_location('snapshot_selftest', BIN / 'fleet-state-snapshot-selftest.py')
base = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(base)


class Faults(base.Fixture):
    def test_writer_killed(self):
        proc = self.spinner()
        self.equal('E: live')
        proc.kill()
        proc.wait()
        self.assertEqual(self.load()[1], 'writer', 'E: writer killed -9 — the Python reader says stale at once')
        self.assertEqual(self.bash_load().strip(), 'stale writer', 'E: and the bash reader')
        text = self.state('snapshot').read_text()
        beat = int(re.search(r'^heartbeat (\d+)$', text, re.M).group(1))
        # the heartbeat rule on its own (the writer's pid taken by a live process)
        self.state('snapshot').write_text(re.sub(r'(?m)^writer \d+$', 'writer %d' % os.getpid(), text))
        time.sleep(max(0, beat + snap.STALE + 1 - time.time()))
        self.assertEqual(int(re.search(r'^heartbeat (\d+)$', self.state('snapshot').read_text(), re.M).group(1)), beat,
                         'E: nobody stamps a dead writer\'s heartbeat')
        self.assertEqual(self.load()[1], 'old', 'E: the heartbeat went stale within the bound (%ss)' % snap.STALE)
        self.assertEqual(self.bash_load().strip(), 'stale old', 'E: the bash reader says stale too')

    def test_server_restarted(self):
        self.spinner()
        self.equal('F: live')
        old = {row['pane_pid'] for row in self.load()[0]}
        self.tm('kill-server')
        seen = []

        def down():
            rows, why = self.load()
            seen.append(why if rows is None else 'rows')
            return rows is None
        self.wait('F: the snapshot still describes the dead server', down, 3)
        self.assertIn(seen[-1], ('down', 'old'), 'F: the snapshot says its server is gone: %s' % seen[-1])
        self.assertIn('status down', self.state('snapshot').read_text())
        time.sleep(1)
        self.server()
        end = time.time() + 25
        while time.time() < end:
            rows, _ = self.load()
            if rows is not None:
                self.assertFalse(old & {row['pane_pid'] for row in rows}, 'F: a live snapshot of the dead server')
                break
            time.sleep(.05)
        self.equal('F: the service reattached to the new server', seconds=25)
        self.assertEqual(self.book()['connects'], '2', 'F: one reconnect')
        self.assertEqual(self.book()['starts'], '1', 'F: the service itself did not restart')

    def test_events_dropped(self):
        self.spinner(FLEET_STATE_COMPARE_SECS='9999', FLEET_STATE_FULL_SECS='6')
        self.equal('G: live')
        time.sleep(1.5)   # past the subscriptions' first push (tmux's one-second check)
        client = [line for line in self.tm('list-clients', '-F', '#{client_name}\t#{client_flags}').splitlines()
                  if 'control-mode' in line][0].split('\t')[0]
        self.tm('refresh-client', '-t', client, '-B', snap.SUB)   # the subscription is gone: its events are dropped
        self.tm('set-option', '-w', '-t', self.FLEET + ':w1', '@task_line', 'a change nobody was told about')
        time.sleep(2.5)
        rows, why = self.load()
        self.assertIsNotNone(rows, why)
        self.assertTrue(rows != self.direct(), 'G: the drop is real — the snapshot is wrong and still says live')
        self.equal('G: the full read repaired it', seconds=12)
        self.wait('G: the comparator recorded the mismatch', lambda: self.book().get('mismatches') == '1', 5)
        log = self.state('compare.log').read_text()
        self.assertRegex(log, r'kind=exec result=mismatch windows=2 fields=@task_line ', 'G: by the field\'s name')
        self.assertNotIn('nobody was told', log, 'G: never its value')
        # the watch was set again: the next change needs no full read
        self.tm('set-option', '-w', '-t', self.FLEET + ':w1', '@task_line', 'told again')
        self.equal('G: the subscription is back', seconds=4)
        self.assertEqual(self.book()['mismatches'], '1')


if __name__ == '__main__':
    unittest.main(verbosity=2)
