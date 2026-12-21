#!/usr/bin/env python3
# selftest-entry
"""A due timer contract whose window is there but cannot take it costs no process while it waits.

Drives bin/tmux-spinner.py (park_timers / park_orphans / park_windows / park_files)
and the real bin/fleet_park_wake.py tick through bin/fleet_session_gate.py
(locate_native) on an isolated tmux socket and a sandbox FLEET_CONF_DIR, on the
fixture of bin/spinner-park-orphan-selftest.py. The mod is FLEET_GATE_ACCEPT_CMD
(a script that accepts and records the sentence). No model, no live login.

A contract ($FLEET_CONF_DIR/wake/<fid>.json) stays due — `next` in the past —
whenever the sweep cannot move it: the window runs another conversation (a
/clear), the gate refuses the session (exited, an older mod), the delivery was
returned (queued too long, a wake that never came up), it waits behind a running
turn, its park never finished, the task fence refuses it. The spinner asked for
a sweep every 5 s for each: a python, and per contract on the login a bash that
sourced fleet-lib.sh to find the window (19 processes on an empty login, 44 on
a busy one), then a tmux — for the same answer every time.

  A. held    — once a sweep has answered `held` for the due contract, a minute of
               passes (12) starts NO process while the contract, the gate's
               records, the fence and the window's options stay as they were.
               The old clock (FLEET_PARK_HELD_SECS=0) is 12 sweeps.
  B. wakes   — the delay a hold adds to a wake is zero passes: the pass after
               the window says something new (its conversation, its state, the
               mod), the sweep runs and the sentence is delivered — for each
               kind of hold (conversation · refused:exited · refused:old_version
               · busy · phase · fence · ledger).
  C. until   — a hold the clock ends is swept again when it does: a returned
               one when the gate forgets it. A timer queued behind a running
               turn has NO deadline (BREAK-IT park-early-wake-loses-loop): past
               the queue's horizon it is still queued, still held, never
               returned `expired` — the window's state moving ends that hold.
  D. unheld  — what this proof cannot see is swept every pass, as before: a
               Codex session still coming up (`checking`), a fleet with no
               transport, a word the last sweep did not write.
  E. net     — FLEET_PARK_HELD_SECS (60) past: one sweep again; 0 = every pass.
  F. same    — the old road (a sweep every pass, the window found by bash
               fleet_id_window) and the new one leave the same contract, the
               same gate records, the same window options, the same logs and
               the same sentences at the mod, for every kind of hold.
  G. cost    — one sweep over a held contract starts 2 processes a window read,
               each a tmux, none a shell (the old road: a bash per read, ≥19
               processes each): 2 for another conversation or a fence, 8 for a
               gate refusal, at most 18 for the sweep that queues a sentence.
"""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
BIN = Path(__file__).resolve().parent
sys.path.insert(0, str(BIN))
_spec = importlib.util.spec_from_file_location('held_fixture', BIN / 'spinner-park-orphan-selftest.py')
fixture = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(fixture)

FID, SID = fixture.FID, fixture.SID
ELSE = '99999999-2222-4333-8444-555555555555'
READY = {'@cc_session_id': SID, '@mod_accept': 'idle.v2', '@claude_state': 'done'}


class Held(fixture.Orphan):
    def setUp(self):
        super().setUp()
        (self.conf / 'logs').mkdir()
        self.accepted = self.root / 'accepted.log'
        mod = self.root / 'accept'
        mod.write_text('#!%s\nimport json, os, sys\nreq = json.load(sys.stdin)\n'
                       'open(os.environ["HELD_ACCEPTED"], "a").write(req["text"] + "\\n")\n'
                       'print(json.dumps(dict(state="accepted", nonce=req["nonce"], '
                       'delivery_id=req["delivery_id"], turn_id="t-1")))\n' % sys.executable)
        mod.chmod(0o755)
        self.env.update(FLEET_GATE_ACCEPT_CMD=str(mod), HELD_ACCEPTED=str(self.accepted))
        self.win = None

    # ---- the fixture's hands ---------------------------------------------------
    def window(self, **options):
        self.win = self.tm('new-window', '-d', '-P', '-F', '#{window_id}', '-t', self.label + ':', '-n', 'work', 'sleep 300')
        self.options(**dict({'@fleet_id': FID}, **options))
        return self.win

    def options(self, **options):
        for key, value in options.items():
            if value is None:
                self.tm('set-option', '-wu', '-t', self.win, key)
            else:
                self.tm('set-option', '-w', '-t', self.win, key, value)

    def word(self):
        try:
            return (json.loads((self.conf / 'wake' / '.orphans').read_text()).get('held') or {}).get(FID, {})
        except (OSError, ValueError):
            return {}

    def record(self):
        rows = [json.loads(p.read_text()) for p in sorted((self.conf / 'session-gate' / FID).glob('*.json'))]
        rows = [r for r in rows if r.get('delivery')]   # the gate keeps other books beside its deliveries
        return rows[-1] if rows else {}

    def settle(self, s, kind, most=3):
        """Passes until the sweep's word is `kind` and one pass sweeps nothing → sweeps it took."""
        sweeps = 0
        for _ in range(most + 1):
            n = self.passes(s)
            sweeps += n
            if not n:
                break
        self.assertEqual(self.word().get('held'), kind, 'the sweep names the hold: %s' % self.word())
        self.assertLessEqual(sweeps, most, '%s: held after at most %d sweeps' % (kind, most))
        return sweeps

    def tripwire(self, s):
        """Anything executed through PATH from now on is written down (and not run)."""
        cnt, log = self.root / 'cnt', self.root / 'cnt.log'
        cnt.mkdir(exist_ok=True)
        (cnt / 'count').write_text('#!/bin/sh\necho "${0##*/}" >> "$CNT_LOG"\nexit 0\n')
        (cnt / 'count').chmod(0o755)
        for name in ('python3', 'bash', 'sh', 'tmux', 'awk', 'git', os.path.basename(sys.executable)):
            if not (cnt / name).exists():
                os.symlink(cnt / 'count', cnt / name)
        kept = dict(s._env)
        s._env = dict(s._env, PATH=str(cnt) + os.pathsep + s._env['PATH'], CNT_LOG=str(log))
        return kept, log

    def delivered(self, s, why):
        self.assertEqual(self.passes(s), 1, '%s: the very next pass sweeps — no pass is added to the wake' % why)
        self.assertEqual(self.record().get('state'), 'sent', '%s: …and the sentence is delivered: %s' % (why, self.record()))
        self.assertEqual(self.accepted.read_text(), 'look again\n', '%s: once, the contract\'s own words' % why)
        after = json.loads((self.conf / 'wake' / (FID + '.json')).read_text())
        self.assertEqual(after['next'], 0, '%s: the one-shot is consumed' % why)
        self.assertEqual(self.passes(s, 3), 0, '%s: nothing is due any more' % why)

    # ---- A ----------------------------------------------------------------------
    def test_a_a_held_contract_costs_nothing_while_nothing_changes(self):
        path = self.contract()
        self.window(**{'@cc_session_id': ELSE, '@mod_accept': 'idle.v2', '@claude_state': 'done'})
        before = path.read_text()
        s = self.spinner()
        self.assertEqual(self.settle(s, 'conversation'), 1, 'A: one sweep says so')
        kept, log = self.tripwire(s)
        self.assertEqual(self.passes(s, 12), 0, 'A: a minute of passes (12) starts no sweep')
        self.assertFalse(log.exists(), 'A: …and no other process either: %s' % (log.read_text() if log.exists() else ''))
        s._env = kept
        self.assertEqual(path.read_text(), before, 'A: the contract is untouched')
        self.assertFalse(self.accepted.exists(), 'A: nothing was said to another conversation')
        old = self.spinner(FLEET_PARK_HELD_SECS='0')
        self.assertEqual(self.passes(old, 12), 12, 'A: the old clock — 12 sweeps a minute for the same answer')
        self.assertEqual(path.read_text(), before, 'A: …which changed nothing either')

    # ---- B ----------------------------------------------------------------------
    def test_b_conversation_back_is_delivered_on_the_next_pass(self):
        self.contract()
        self.window(**dict(READY, **{'@cc_session_id': ELSE}))
        s = self.spinner()
        self.settle(s, 'conversation')
        self.options(**{'@cc_session_id': SID})
        self.delivered(s, 'B conversation')

    def test_b_exited_then_resumed_is_delivered_on_the_next_pass(self):
        self.contract()
        self.window(**dict(READY, **{'@claude_state': 'exited'}))
        s = self.spinner()
        self.settle(s, 'refused:exited')
        self.assertEqual(self.record(), {}, 'B: a refusal writes no record')
        self.assertEqual(self.passes(s, 12), 0, 'B: a minute held')
        self.options(**{'@claude_state': 'done', '@claude_state_ts': str(int(time.time()))})
        self.delivered(s, 'B exited')

    def test_b_old_mod_then_new_is_delivered_on_the_next_pass(self):
        self.contract()
        self.window(**dict(READY, **{'@mod_accept': 'idle.v1'}))
        s = self.spinner()
        self.settle(s, 'refused:old_version')
        self.assertEqual(self.passes(s, 12), 0, 'B: a minute held')
        self.options(**{'@mod_accept': 'idle.v2'})
        self.delivered(s, 'B old_version')

    def test_b_busy_then_idle_is_delivered_on_the_next_pass(self):
        self.contract()
        self.window(**dict(READY, **{'@claude_state': 'working', '@claude_state_ts': '1'}))
        s = self.spinner()
        self.settle(s, 'busy')
        row = self.record()
        self.assertEqual((row.get('state'), row.get('why'), row.get('tries')), ('queued', 'busy', 0),
                         'B: queued behind the turn, nothing posted')
        self.assertEqual(self.word().get('until', 0), 0, 'B: a queued timer has no deadline, it waits for idle')
        self.assertEqual(self.passes(s, 12), 0, 'B: a minute held')
        self.options(**{'@claude_state': 'done', '@claude_state_ts': str(int(time.time()))})
        self.delivered(s, 'B busy')

    def test_b_asking_then_answered_is_delivered_on_the_next_pass(self):
        self.contract()
        self.window(**dict(READY, **{'@claude_state': 'needs', '@claude_needs': 'ask'}))
        s = self.spinner()
        self.settle(s, 'busy')
        self.assertEqual(self.record().get('why'), 'asking')
        self.options(**{'@claude_state': 'done', '@claude_needs': ''})
        self.delivered(s, 'B asking')

    def test_b_agent_word_alone_frees_a_busy_hold(self):
        self.contract()
        # a fresh word: a turn the hooks have not caught up with (a stale one behind
        # an ended turn is a background job — the mod is asked, test_b_stale_word…)
        t = int(time.time())
        self.window(**dict(READY, **{'@agent_status': json.dumps(dict(state='working', kind='', ts=t))}))
        s = self.spinner()
        self.settle(s, 'busy')
        self.options(**{'@agent_status': json.dumps(dict(state='working', kind='', ts=t + 1))})
        self.assertEqual(self.passes(s, 3), 0, 'B: the relay re-stamping the same word is not news')
        self.options(**{'@agent_status': json.dumps(dict(state='idle', kind='', ts=t + 2))})
        self.delivered(s, 'B agent word')

    def test_b_stale_word_behind_an_ended_turn_asks_the_mod(self):
        # BREAK-IT park-early-wake-loses-loop: the turn ended (looping) and 7501
        # has said «working · 1 shell still running» for hours — a background job,
        # not a turn. The round goes to the mod at once, as Claude Code's own
        # timer would fire; never held busy behind the shell.
        self.contract()
        self.window(**dict(READY, **{'@claude_state': 'looping', '@agent_status': json.dumps(
            dict(state='working', kind='', msg='1 shell still running', ts=int(time.time()) - 3600))}))
        s = self.spinner()
        self.delivered(s, 'B stale word')

    def test_b_park_finished_is_swept_on_the_next_pass(self):
        path = self.contract()
        r = json.loads(path.read_text())
        r.update(phase='prepared', parked=True)
        path.write_text(json.dumps(r))
        self.window(**dict(READY, **{'@parked': '1', '@park_relay': '1'}))
        s = self.spinner()
        self.settle(s, 'phase')
        self.assertEqual(self.passes(s, 12), 0, 'B: a minute held')
        self.assertEqual(json.loads(path.read_text())['phase'], 'prepared', 'B: a live park is never undone by the sweep')
        # the wrapper's acknowledgement: the relay is gone, @park_held is stamped — the sweep activates it
        self.options(**{'@park_relay': None, '@park_held': '1'})
        self.assertEqual(self.passes(s), 1, 'B phase: the very next pass sweeps')
        self.assertEqual(json.loads(path.read_text())['phase'], 'active', 'B phase: …and the contract is active')

    def test_b_fence_cleared_is_delivered_on_the_next_pass(self):
        self.contract()
        self.window(**dict(READY, **{'@task_execution': json.dumps(dict(task_ref='T1'))}))
        s = self.spinner()
        self.settle(s, 'fence')
        self.assertEqual(self.passes(s, 12), 0, 'B: a minute held')
        self.options(**{'@task_execution': None})
        self.delivered(s, 'B fence')

    def test_b_a_ledger_given_back_is_swept_on_the_next_pass(self):
        path = self.contract()
        ledger = self.root / 'loop' / 'state.json'
        ledger.parent.mkdir()
        book = dict(status='active', thread_id=SID, agent='claude', park_fid=fixture.OTHER,
                    schedule=dict(next_run_at=int(time.time()) - 500, prompt='look again'))
        ledger.write_text(json.dumps(book))
        r = json.loads(path.read_text())
        r.update(ledger=str(ledger), jobs=[], next=0)
        path.write_text(json.dumps(r))
        self.window(**READY)
        s = self.spinner()
        self.settle(s, 'ledger')            # due by the ledger's clock, but the ledger is another park's to deliver
        self.assertEqual(self.passes(s, 12), 0, 'B: a minute held')
        self.assertEqual(json.loads(ledger.read_text()), book, 'B: the ledger is untouched')
        ledger.write_text(json.dumps(dict(book, park_fid=FID)))
        self.assertEqual(self.passes(s), 1, 'B ledger: the ledger changed hands — the very next pass sweeps')
        self.assertNotEqual(self.word().get('held'), 'ledger', 'B ledger: …and is no longer held for it')

    # ---- C ----------------------------------------------------------------------
    def test_c_the_clock_ends_a_hold_when_it_would_have_changed_the_answer(self):
        path = self.contract()
        self.window(**dict(READY, **{'@claude_state': 'working'}))
        s = self.spinner(FLEET_GATE_QUEUE_SECS='2')
        self.settle(s, 'busy')
        self.assertEqual(self.word().get('until', 0), 0, 'C: a queued timer has no deadline')
        time.sleep(3.1)                     # past the queue's horizon
        self.assertEqual(self.passes(s, 12), 0, 'C: a minute held — the horizon ends nothing for a timer')
        row = self.record()
        self.assertEqual(row.get('state'), 'queued', 'C: …and the round is never returned expired: %s' % row)
        self.assertFalse(json.loads(path.read_text()).get('attention'), 'C: no attention on the contract')
        # the mod goes away under the queued round: the gate gives it back
        self.options(**{'@mod_accept': None})
        self.assertEqual(self.passes(s), 1, 'C: the window changed — the next pass sweeps')
        self.settle(s, 'returned')
        row = self.record()
        self.assertEqual((row.get('state'), row.get('why')), ('returned', 'old_version'), 'C: returned: %s' % row)
        self.assertEqual(json.loads(path.read_text()).get('attention'), 'old_version', 'C: attention is on the contract')
        until = self.word()['until']
        self.assertAlmostEqual(until, row['returned_at'] + 3600, delta=1, msg='C: held until the gate forgets the returned record')
        self.assertEqual(self.passes(s, 12), 0, 'C: a minute held — a returned timer is not asked again every pass')
        park_log = (self.conf / 'logs' / 'park.ndjson').read_text()
        self.assertEqual(park_log.count('"fail"'), 1, 'C: the failure is logged once: %s' % park_log)
        with patch.object(s._mod.time, 'time', return_value=until + 1):
            self.assertEqual(self.passes(s), 1, 'C: that hour past — the next pass sweeps')

    # ---- D ----------------------------------------------------------------------
    def test_d_what_cannot_be_seen_keeps_the_old_clock(self):
        path = self.contract()
        r = json.loads(path.read_text())
        r['agent'] = 'codex'
        path.write_text(json.dumps(r))
        seam = self.root / 'codex.py'
        seam.write_text('def identity(pane, sock):\n    return None\n\ndef client(remote):\n    raise OSError\n')
        self.window(**{'@cc_agent': 'codex', '@codex_session_id': SID, '@claude_state': 'done'})
        s = self.spinner(FLEET_GATE_CODEX=str(seam))
        self.assertEqual(self.passes(s, 4), 4, 'D: a Codex server still coming up (`checking`) — every pass sweeps')
        self.assertEqual(self.word(), {}, 'D: …and no hold is said for it')

    def test_d_a_fleet_with_no_transport_keeps_the_old_clock(self):
        self.contract()
        self.window(**dict(READY, **{'@cc_session_id': ELSE}))
        (self.conf / 'fleets' / 'down-fleet').mkdir()
        (self.conf / 'fleets' / 'down-fleet' / 'conf').write_text('')
        s = self.spinner()
        self.assertEqual(self.passes(s, 3), 3, 'D: one fleet cannot be read — every pass sweeps')

    def test_d_only_the_last_sweeps_own_word_holds(self):
        self.contract()
        self.window(**dict(READY, **{'@cc_session_id': ELSE}))
        s = self.spinner()
        self.settle(s, 'conversation')
        word = self.conf / 'wake' / '.orphans'
        said = word.read_text()
        word.write_text(json.dumps(dict(fids=[], held={})))
        self.assertEqual(self.passes(s), 1, 'D: not named held by the last sweep — swept again')
        self.assertEqual(self.passes(s), 0)
        # a sweep that died before it wrote: the word on disk is an earlier sweep's
        word.write_text(said)
        s.sweep_at = time.time() + 30
        self.assertEqual(self.passes(s), 1, 'D: the word is older than the sweep it would speak for — swept')
        word.unlink()
        self.assertEqual(self.passes(s), 1, 'D: no word at all — swept')

    # ---- E ----------------------------------------------------------------------
    def test_e_the_safety_net_and_the_switch(self):
        self.contract()
        self.window(**dict(READY, **{'@cc_session_id': ELSE}))
        s = self.spinner()
        self.settle(s, 'conversation')
        left = s.orphan_until - s._mod.clock()
        self.assertTrue(50 < left <= 60, 'E: a held window is asked again within 60 s whatever happens (%s)' % left)
        s.orphan_until = s._mod.clock() - 1
        self.assertEqual(self.passes(s, 3), 1, 'E: the net sweeps once, then quiet for another period')
        short = self.spinner(FLEET_PARK_HELD_SECS='7')
        self.passes(short)
        self.assertLessEqual(short.orphan_until - short._mod.clock(), 7, 'E: FLEET_PARK_HELD_SECS is the period')
        off = self.spinner(FLEET_PARK_HELD_SECS='0')
        self.assertEqual(self.passes(off, 3), 3, 'E: FLEET_PARK_HELD_SECS=0 — every pass sweeps (the old behaviour)')

    # ---- F ----------------------------------------------------------------------
    def left_behind(self):
        """Everything a sweep can leave: contract, gate records and seeds, window options, logs, the mod's inbox."""
        gate_dir = self.conf / 'session-gate' / FID
        records = []
        for p in sorted(gate_dir.glob('*')) if gate_dir.is_dir() else []:
            if p.suffix == '.json':
                row = json.loads(p.read_text())
                for clock in ('at', 'last', 'deadline', 'returned_at', 'sent_at', 'nonce', 'token'):   # clocks and random ids
                    row.pop(clock, None)
                records.append(row)
            else:
                records.append(p.name)
        logs = {}
        for p in sorted((self.conf / 'logs').glob('*')):
            if p.name == 'spinner.heartbeat':
                continue  # the spinner's own clock, written when the fixture builds one
            lines = p.read_text().splitlines()
            if p.suffix == '.ndjson':
                logs[p.name] = [json.dumps({k: v for k, v in json.loads(line).items() if k not in ('ts', 'secs')},
                                           sort_keys=True) for line in lines]
            else:
                logs[p.name] = [line.split(' ', 1)[-1] for line in lines]   # its leading timestamp aside
        word = {}
        try:
            word = json.loads((self.conf / 'wake' / '.orphans').read_text())
        except (OSError, ValueError):
            pass
        contract = json.loads((self.conf / 'wake' / (FID + '.json')).read_text())
        return dict(contract=contract, records=records, logs=logs, orphans=word.get('fids'),
                    options=sorted(self.tm('show-options', '-w', '-t', self.win).splitlines()),
                    accepted=self.accepted.read_text() if self.accepted.exists() else '',
                    wake_dir=sorted(p.name for p in (self.conf / 'wake').glob('*') if not p.name.startswith('.')))

    def test_f_old_road_and_new_leave_the_same_things(self):
        kinds = {
            'conversation': dict(READY, **{'@cc_session_id': ELSE}),
            'refused:exited': dict(READY, **{'@claude_state': 'exited'}),
            'refused:old_version': dict(READY, **{'@mod_accept': 'idle.v1'}),
            'busy': dict(READY, **{'@claude_state': 'working'}),
            'fence': dict(READY, **{'@task_execution': json.dumps(dict(task_ref='T1'))}),
            'phase': dict(READY, **{'@parked': '1', '@park_relay': '1'}),
            'delivered': dict(READY),
        }
        for kind, options in kinds.items():
            seen = {}
            for road, env in (('old', dict(FLEET_PARK_HELD_SECS='0', FLEET_GATE_LOCATE_NATIVE='0')), ('new', {})):
                shutil.rmtree(self.conf / 'session-gate', ignore_errors=True)
                shutil.rmtree(self.conf / 'global', ignore_errors=True)
                for p in list((self.conf / 'wake').iterdir()) + list((self.conf / 'logs').iterdir()):
                    p.unlink()
                self.accepted.unlink(missing_ok=True)
                path = self.contract()
                at = json.loads(path.read_text())
                at.update(next=1000, jobs=[dict(at['jobs'][0], next=1000, until=1900, created=100)])
                if kind == 'phase':
                    at.update(phase='prepared', parked=True)
                path.write_text(json.dumps(at))
                self.window(**options)
                s = self.spinner(**env)
                sweeps = self.passes(s, 6)
                seen[road] = self.left_behind()
                seen[road + ' sweeps'] = sweeps
                self.tm('kill-window', '-t', self.win)
            if kind == 'delivered':
                self.assertEqual(seen['old']['accepted'], 'look again\n', 'F: the fixture does deliver')
            else:
                self.assertEqual(seen['old sweeps'], 6, 'F %s: the old road sweeps every pass' % kind)
                self.assertLessEqual(seen['new sweeps'], 2, 'F %s: the new road stops asking' % kind)
            for part in seen['old']:
                if not part.endswith(' sweeps'):
                    self.assertEqual(seen['new'][part], seen['old'][part],
                                     'F %s: both roads leave the same %s behind' % (kind, part))

    # ---- G ----------------------------------------------------------------------
    def test_g_one_sweep_over_a_held_contract_is_a_few_tmux_and_no_shell(self):
        import fleet_park_wake as wake
        kinds = {
            'conversation': dict(READY, **{'@cc_session_id': ELSE}),
            'refused:exited': dict(READY, **{'@claude_state': 'exited'}),
            'busy': dict(READY, **{'@claude_state': 'working'}),
            'fence': dict(READY, **{'@task_execution': json.dumps(dict(task_ref='T1'))}),
        }
        real = subprocess.Popen
        for kind, options in kinds.items():
            shutil.rmtree(self.conf / 'session-gate', ignore_errors=True)
            self.contract()
            self.window(**options)
            for road, env in (('new', {}), ('old', dict(FLEET_GATE_LOCATE_NATIVE='0'))):
                started = []

                def counted(argv, *a, **kw):
                    started.append([str(x) for x in argv])
                    return real(argv, *a, **kw)
                with patch.dict(os.environ, dict(self.env, **env), clear=True), patch.object(subprocess, 'Popen', counted):
                    with open(os.devnull, 'w') as quiet, patch.object(sys, 'stdout', quiet):
                        said = wake.tick(FID)
                self.assertEqual((said or {}).get('held'), kind, 'G %s (%s road): held' % (kind, road))
                shells = [argv for argv in started if os.path.basename(argv[0]) in ('bash', 'sh')]
                if road == 'new':
                    self.assertLessEqual(len(started), 2 * 9, 'G %s: at most 18 processes besides the sweep: %s' % (kind, started))
                    self.assertEqual(shells, [], 'G %s: none of them a shell' % kind)
                    self.assertTrue(all(os.path.basename(argv[0]) == 'tmux' for argv in started), 'G %s: each one tmux' % kind)
                else:
                    self.assertTrue(shells and all('fleet_id_window' in ' '.join(argv) for argv in shells),
                                    'G %s: the old road asks a bash for every lookup' % kind)
            self.tm('kill-window', '-t', self.win)


# the fixture's own legs are spinner-park-orphan-selftest.py's to run, not this file's
for _name in dir(fixture.Orphan):
    if _name.startswith('test_') and _name not in Held.__dict__:
        setattr(Held, _name, None)


if __name__ == '__main__':
    unittest.main(verbosity=2)
