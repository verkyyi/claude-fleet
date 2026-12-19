#!/usr/bin/env python3
# selftest-entry
"""已收起's closed IDs: 恢复 reopens this machine's own through fleet-id.sh reopen,
every other closed row says why it cannot, and no probe is listed.

  A  fleet-id.sh reopen --check: `ok` when --exec would spawn, the refusal (rc 1)
     when the conversation is gone — and --check never spawns
  B  a ledger row of this machine, no task: 恢复 on its page and in its menu;
     grey with the reason when the check refuses
  C  恢复 runs fleet-id.sh reopen <ID> --exec, then the 看台 goes to the window
     carrying that @fleet_id; a refusal is said, nothing gone to
  D  a task's closed row reopens its conversation only (#5396); a row that names
     no session says so instead of being empty
  E  board_apply: the hub's closed probe rows are left out; a closed row is
     `home` only when its machine and login are these; it carries the hub's
     history.resume_id
  F  another machine's closed row: 恢复（在 <machine> 上） — ONE hub write,
     worker_resume on <its fleet UUID>/<fid> through fleet-row-remote.sh, then the
     看台 goes to the window the hub lists for that ID; the node's refusal said
     verbatim; nothing listed in time = sent, «restoring on <machine>»; grey when
     the machine is lost, the hub silent, or no worker_id can be named
  G  an ended opener — a closed session (a task's too) the hub lists outside
     已收起, in the group of the sessions it opened that still work
     (`ended_opener`, task PV5W): 恢复 from its own machine (fleet-id.sh reopen)
     and from another one (worker_resume there), the task record untouched; a
     refusal still greys it; a lifted row whose window is still up keeps 进入
"""
import json
import os
import re
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import fleet_view as view

BIN = Path(__file__).resolve().parent
FID = '11111111-1111-4111-8111-111111111111'
MU = '44444444-4444-4444-8444-444444444444'
NAT = '22222222-2222-4222-8222-222222222222'


def ledger_row(**kw):
    row = dict(kind='sess', target='id:' + FID, fid=FID, gone=True, ledger=True, far=True, record_only=True,
               home=True, sec='gone', state='exited', text='hello', machine='mac-a', login='alice')
    row.update(kw)
    return row


def projdir(cwd):
    """Claude Code's project-dir name for a cwd (fleet_transcript_dir's rule)."""
    return re.sub('[^A-Za-z0-9]', '-', str(cwd))


class ReopenCheckTests(unittest.TestCase):
    """A: the road itself, in a sandbox (a ledger, a transcript, a fake spawner)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        t = Path(self.tmp.name)
        (t / 'conf/ids').mkdir(parents=True)
        # where the spawner looks: a no-repo session ran in $HOME (Claude's own encoding)
        self.proj = t / 'home/.claude/projects' / projdir(t / 'home')
        self.proj.mkdir(parents=True)
        (t / 'conf/ids' / (FID + '.ndjson')).write_text(''.join(json.dumps(e) + '\n' for e in (
            dict(ev='opened', agent='claude', title='hello', id=FID, seq=1, ts=1700000000),
            dict(ev='native', agent='claude', native=NAT, trigger='startup', source='startup', seg=1, id=FID,
                 seq=2, ts=1700000001),
            dict(ev='closed', reason='exited', id=FID, seq=3, ts=1700000100))))
        (self.proj / (NAT + '.jsonl')).write_text(json.dumps(
            dict(type='user', sessionId=NAT, cwd='/tmp/x', message=dict(role='user', content='hi'))) + '\n')
        self.spawned = t / 'spawned'
        spawn = t / 'spawn'
        spawn.write_text('#!/bin/sh\necho "$*" > "%s"\n' % self.spawned)
        spawn.chmod(0o755)
        self.env = dict(PATH='/usr/bin:/bin:' + os.environ.get('PATH', ''), HOME=str(t / 'home'),
                        FLEET_CONF_DIR=str(t / 'conf'), FLEET_ID_PUSH='0', FLEET_ID_SPAWN=str(spawn))

    def reopen(self, *flags):
        return subprocess.run(['bash', str(BIN / 'fleet-id.sh'), 'reopen', FID] + list(flags), env=self.env,
                              capture_output=True, text=True, timeout=60)

    def test_check_says_ok_and_spawns_nothing(self):
        p = self.reopen('--check')
        self.assertEqual((p.returncode, p.stdout.strip()), (0, 'ok'), p.stderr)
        self.assertFalse(self.spawned.exists(), '--check must not spawn')
        p = self.reopen('--exec')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn('--resume %s' % NAT, self.spawned.read_text())
        self.assertIn('--fid %s' % FID, self.spawned.read_text())

    def test_check_refuses_with_the_reason_when_the_conversation_is_gone(self):
        (self.proj / (NAT + '.jsonl')).unlink()
        p = self.reopen('--check')
        self.assertEqual(p.returncode, 1)
        self.assertIn('Native file not located', p.stderr)
        self.assertFalse(self.spawned.exists())
        p = self.reopen('--check', '--rebuild')
        self.assertEqual(p.returncode, 1, '--rebuild never stands in for a missing conversation')


class ColdPlacementTests(ReopenCheckTests):
    """A hook-only ledger still has the cooler's exact FID/native placement."""

    def setUp(self):
        super().setUp()
        self.env['FLEET_ID_LIVE_CMD'] = ':'
        root = Path(self.tmp.name)
        self.wt = root / 'repo-scratch-116'
        self.wt.mkdir()
        ledger = root / 'conf/ids' / (FID + '.ndjson')
        events = [json.loads(line) for line in ledger.read_text().splitlines()][:2]
        events[0]['lazy'] = True
        ledger.write_text(''.join(json.dumps(e) + '\n' for e in events))
        transcript = (self.proj / (NAT + '.jsonl')).read_text()
        (self.proj / (NAT + '.jsonl')).unlink()
        self.proj = root / 'home/.claude/projects' / projdir(self.wt)
        self.proj.mkdir(parents=True)
        (self.proj / (NAT + '.jsonl')).write_text(transcript)
        self.cold = root / 'conf/session-gate' / FID / 'cold.json'
        self.cold.parent.mkdir(parents=True)
        self.record = dict(fid=FID, sid=NAT, agent='claude', session='test',
                           repo='o/r', worktree=str(self.wt))
        self.cold.write_text(json.dumps(self.record))

    def test_exec_keeps_exact_identity_and_placement(self):
        p = self.reopen('--exec')
        self.assertEqual(p.returncode, 0, p.stderr)
        args = self.spawned.read_text()
        for value in ('--fid ' + FID, '--resume ' + NAT, '--repo o/r', '--worktree ' + str(self.wt)):
            self.assertIn(value, args)
        self.assertNotIn('--no-repo', args)

    def test_cold_record_for_another_native_or_agent_is_not_a_receipt(self):
        for key, value in (('fid', MU), ('sid', MU), ('agent', 'codex')):
            self.cold.write_text(json.dumps(dict(self.record, **{key: value})))
            p = self.reopen('--check')
            self.assertNotEqual(p.returncode, 0, (key, p.stdout))
            self.assertFalse(self.spawned.exists())

    def test_explicit_no_repo_ledger_is_not_overridden(self):
        ledger = Path(self.tmp.name) / 'conf/ids' / (FID + '.ndjson')
        events = [json.loads(line) for line in ledger.read_text().splitlines()]
        events[0].pop('lazy')
        ledger.write_text(''.join(json.dumps(e) + '\n' for e in events))
        self.assertNotEqual(self.reopen('--check').returncode, 0)

    def test_conflicting_ledger_placement_is_not_overridden(self):
        ledger = Path(self.tmp.name) / 'conf/ids' / (FID + '.ndjson')
        events = [json.loads(line) for line in ledger.read_text().splitlines()]
        events[0]['repo'] = 'other/repo'
        ledger.write_text(''.join(json.dumps(e) + '\n' for e in events))
        p = self.reopen()
        self.assertEqual(p.returncode, 0, p.stderr)
        plan = json.loads(p.stdout)
        self.assertEqual(plan['repo'], 'other/repo')
        self.assertFalse(plan['worktree'])


class RebuildTests(unittest.TestCase):
    """A': a scratch worktree the reaper removed, its conversation whole — --rebuild
    makes it again at the same path, off the old branch when origin has it."""

    def git(self, *a, cwd=None):
        subprocess.run(['git', '-c', 'user.email=t@t', '-c', 'user.name=t'] + list(a), cwd=cwd, check=True,
                       capture_output=True, timeout=60)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        t = Path(self.tmp.name).resolve()
        self.git('init', '-q', '--bare', '-b', 'master', str(t / 'origin.git'))
        self.main = t / 'proj/repo'
        self.git('clone', '-q', str(t / 'origin.git'), str(self.main))
        (self.main / 'a').write_text('master\n')
        self.git('add', 'a', cwd=self.main)
        self.git('commit', '-qm', 'one', cwd=self.main)
        self.git('push', '-q', 'origin', 'master', cwd=self.main)
        self.git('checkout', '-qb', 'feat', cwd=self.main)
        (self.main / 'a').write_text('feat\n')
        self.git('commit', '-qam', 'feat', cwd=self.main)
        self.git('push', '-q', 'origin', 'feat', cwd=self.main)
        self.git('checkout', '-q', 'master', cwd=self.main)
        conf = t / 'conf'
        (conf / 'fleets/fs/repos').mkdir(parents=True)
        (conf / 'fleets/fs/conf').write_text('')
        (conf / 'fleets/fs/repos/o-r.conf').write_text(
            'FLEET_REPO="o/r"\nFLEET_MAIN="%s"\nFLEET_BASE_BRANCH=master\n' % self.main)
        (conf / 'fleets/fs/repos/.order').write_text('o-r\n')
        (conf / 'ids').mkdir()
        self.wt = t / 'proj/repo-scratch-3'
        (conf / 'ids' / (FID + '.ndjson')).write_text(''.join(json.dumps(e) + '\n' for e in (
            dict(ev='opened', agent='claude', title='hello', id=FID, repo='o/r', worktree=str(self.wt), seq=1,
                 ts=1700000000),
            dict(ev='native', agent='claude', native=NAT, trigger='startup', source='startup', seg=1, id=FID,
                 seq=2, ts=1700000001),
            dict(ev='closed', reason='exited', id=FID, seq=3, ts=1700000100))))
        self.proj = t / 'home/.claude/projects' / projdir(self.wt)
        self.proj.mkdir(parents=True)
        self.spawned = t / 'spawned'
        spawn = t / 'spawn'
        spawn.write_text('#!/bin/sh\necho "$*" > "%s"\n' % self.spawned)
        spawn.chmod(0o755)
        # Only the foreground rebuild is under test. A detached base refresh
        # can still write Python caches into the temporary HOME during cleanup.
        self.env = dict(PATH='/usr/bin:/bin:' + os.environ.get('PATH', ''), HOME=str(t / 'home'),
                        FLEET_CONF_DIR=str(conf), FLEET_SESSION='fs', FLEET_ID_PUSH='0', FLEET_WORKTREE_CLONE_BG='0',
                        FLEET_ID_SPAWN=str(spawn), FLEET_WORKTREE_ROOT='', GIT_TERMINAL_PROMPT='0')

    def transcript(self, branch):
        (self.proj / (NAT + '.jsonl')).write_text(json.dumps(
            dict(type='user', sessionId=NAT, cwd=str(self.wt), gitBranch=branch,
                 message=dict(role='user', content='hi'))) + '\n')

    def reopen(self, *flags):
        return subprocess.run(['bash', str(BIN / 'fleet-id.sh'), 'reopen', FID] + list(flags), env=self.env,
                              capture_output=True, text=True, timeout=120)

    def test_rebuilds_off_the_base_when_its_branch_never_reached_origin(self):
        self.transcript('scratch-3')
        p = self.reopen('--check')
        self.assertEqual(p.returncode, 1)
        self.assertIn('Recorded worktree is gone', p.stderr)
        p = self.reopen('--check', '--rebuild')
        self.assertEqual((p.returncode, p.stdout.strip()), (0, 'ok rebuild master'), p.stderr)
        self.assertFalse(self.wt.exists(), '--check makes nothing')
        p = self.reopen('--exec', '--rebuild')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual((self.wt / 'a').read_text(), 'master\n')
        self.assertIn('restore-11111111', subprocess.run(['git', '-C', str(self.wt), 'branch', '--show-current'],
                                                         capture_output=True, text=True).stdout)
        self.assertIn('made again off origin/master', p.stderr)
        self.assertIn('--worktree %s' % self.wt, self.spawned.read_text())
        self.assertIn('--fid %s' % FID, self.spawned.read_text())

    def test_rebuilds_on_its_own_branch_when_it_is_still_here(self):
        # its own branch survived the worktree (a cold park's release, a hand
        # clear): the worktree comes back ON it, nothing it committed lost
        self.transcript('feat')
        p = self.reopen('--check', '--rebuild')
        self.assertEqual(p.stdout.strip(), 'ok rebuild own feat', p.stderr)
        p = self.reopen('--exec', '--rebuild')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual((self.wt / 'a').read_text(), 'feat\n')
        self.assertEqual(subprocess.run(['git', '-C', str(self.wt), 'branch', '--show-current'],
                                        capture_output=True, text=True).stdout.strip(), 'feat')

    def test_rebuilds_off_its_branch_on_origin_when_not_here(self):
        self.git('branch', '-q', '-D', 'feat', cwd=self.main)
        self.transcript('feat')
        p = self.reopen('--check', '--rebuild')
        self.assertEqual(p.stdout.strip(), 'ok rebuild feat', p.stderr)
        p = self.reopen('--exec', '--rebuild')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual((self.wt / 'a').read_text(), 'feat\n')

    def test_refuses_a_worktree_that_was_not_a_scratch_or_issue(self):
        led = Path(self.env['FLEET_CONF_DIR']) / 'ids' / (FID + '.ndjson')
        led.write_text(led.read_text().replace('repo-scratch-3', 'repo-feature-x'))
        self.transcript('scratch-3')
        p = self.reopen('--check', '--rebuild')
        self.assertEqual(p.returncode, 1)
        self.assertIn('was not a scratch or issue worktree', p.stderr)


class PanelTests(unittest.TestCase):
    def setUp(self):
        view._REOPEN.clear()
        self.addCleanup(view._REOPEN.clear)
        for name, value in (('ui_lang', 'en'), ('say', lambda key, *a: ' '.join((key,) + tuple(map(str, a))))):
            p = patch.object(view, name, return_value=value) if name == 'ui_lang' else patch.object(view, name, value)
            p.start()
            self.addCleanup(p.stop)

    def test_B_own_ledger_row_offers_restore(self):
        row = ledger_row()
        self.assertTrue(view.reopen_row(row))
        self.assertEqual([a['id'] for a, _ in view.menu_of(row)], ['resume'])
        with patch.object(view, 'reopen_why', return_value=''):
            self.assertEqual([(a['id'], why) for a, _, why in view.page_of(row)], [('resume', '')])
        with patch.object(view, 'reopen_why', return_value="Can't restore: worktree is gone"):
            self.assertEqual([(a['id'], why) for a, _, why in view.page_of(row)],
                             [('resume', "Can't restore: worktree is gone")])
        # a ledger row made here (no hub row): far is False, home by default
        local = ledger_row(far=False, record_only=False)
        local.pop('home')
        self.assertTrue(view.reopen_row(local))

    def test_B_check_reason_is_asked_once(self):
        calls = []

        def run(argv, **kw):
            calls.append(argv)
            return subprocess.CompletedProcess(argv, 1, '', 'Native file not located\n')
        with patch.object(view.subprocess, 'run', side_effect=run):
            why = view.reopen_why(ledger_row())
            self.assertEqual(why, "Can't restore: Native file not located")
            view.reopen_why(ledger_row())
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][-4:], ["reopen", FID, "--check", "--rebuild"])

    def test_C_restore_runs_the_reopen_road_and_goes_there(self):
        row = ledger_row()
        runs = []

        def run(argv, **kw):
            runs.append(argv)
            return subprocess.CompletedProcess(argv, 0, '', '')
        with patch.object(view.subprocess, 'run', side_effect=run), \
                patch.object(view, 'act_env', return_value={}), \
                patch.object(view, 'tm', return_value=(0, '@7\tother\n@9\t' + FID)), \
                patch.object(view, 'go', return_value=0) as go:
            rc, said, went = view.act_run(None, 'v', 'fleet', view.ACTION['resume'], row, '')
        self.assertEqual((rc, went), (0, True))
        self.assertEqual(runs[0][-4:], ["reopen", FID, "--exec", "--rebuild"])
        self.assertEqual(go.call_args.args[2], '@9')
        with patch.object(view.subprocess, 'run',
                          return_value=subprocess.CompletedProcess([], 1, '', 'Recorded worktree is gone\n')), \
                patch.object(view, 'act_env', return_value={}), patch.object(view, 'go') as go:
            rc, said, went = view.act_run(None, 'v', 'fleet', view.ACTION['resume'], row, '')
        self.assertEqual((rc, went), (1, False))
        self.assertIn('Recorded worktree is gone', said)
        go.assert_not_called()

    def test_D_task_rows_reopen_the_conversation_only(self):
        for task in (ledger_row(task='T42'),
                     dict(ledger_row(task='T42', far=False, ledger=False, record_only=False),
                          target='landed:scratch:scratch-3@o/r')):
            self.assertTrue(view.reopen_row(task), task['target'])
            self.assertEqual([a['id'] for a, _ in view.menu_of(task)], ['resume'])
            with patch.object(view, 'reopen_check', return_value=('', 'master')):
                page = view.page_of(task)
            self.assertEqual(page[0][2], '')
            self.assertIn('worktree rebuilt from master', page[0][1])
            self.assertIn('conversation only, task unchanged', page[0][1])
            runs = []
            with patch.object(view.subprocess, 'run', side_effect=lambda argv, **kw: runs.append(argv) or
                              subprocess.CompletedProcess(argv, 0, '', '')), \
                    patch.object(view, 'act_env', return_value={}), patch.object(view, 'tm', return_value=(0, '')), \
                    patch.object(view, 'continue_task', side_effect=AssertionError('no task write')):
                self.assertEqual(view.act_run(None, 'v', 'fleet', view.ACTION['resume'], task, '')[0], 0)
            self.assertEqual(runs[0][-4:], ['reopen', FID, '--exec', '--rebuild'])

    def test_D_unrecorded_rows_say_why(self):
        bare = dict(ledger_row(task='T42', far=False, ledger=False), target='landed:scratch:scratch-3@o/r', fid='')
        self.assertFalse(view.reopen_row(bare))
        self.assertEqual(view.page_of(bare)[0][2], 'No session is recorded for this row — nothing to reopen')
        with patch.object(view.subprocess, 'run', side_effect=AssertionError('nothing to launch')):
            self.assertEqual(view.act_run(None, 'v', 'fleet', view.ACTION['resume'], bare, '')[0], 1)

    def test_E_board_drops_probes_and_marks_home(self):
        board = {'rows': [
            dict(id=FID, group='gone', title='hello', machine='mac-a', login='alice', tag='ended'),
            dict(id=NAT, group='gone', title='Controlled acceptance only. Reply exactly OK', machine='mac-a',
                 login='alice', tag='ended'),
            dict(id='33333333-3333-4333-8333-333333333333', group='gone', title='x', machine='mac-b',
                 login='alice', tag='ended')]}
        groups, gone = view.board_apply(board, {g: [] for g in view.GROUPS}, [], [], 'mac-a', 'alice')
        self.assertEqual([e['fid'] for e in gone], [FID, '33333333-3333-4333-8333-333333333333'])
        self.assertEqual([e['home'] for e in gone], [True, False])
        board['rows'][2]['history'] = dict(id=board['rows'][2]['id'], status='offline_unknown',
                                           resume_id=MU + '/33333333-3333-4333-8333-333333333333')
        _, gone = view.board_apply(board, {g: [] for g in view.GROUPS}, [], [], 'mac-a', 'alice')
        self.assertEqual(gone[1]['resume_id'], MU + '/33333333-3333-4333-8333-333333333333')


class FarRestoreTests(unittest.TestCase):
    """F: another machine's closed session, restored from this panel."""

    def setUp(self):
        view._REOPEN.clear()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.g = Path(self.tmp.name)
        for p in (patch.object(view, 'ui_lang', return_value='en'),
                  patch.object(view, 'say', lambda key, *a: ' '.join((key,) + tuple(map(str, a)))),
                  patch.object(view, 'dash_global', return_value=self.g),
                  patch.object(view, 'hub_stale', return_value=False),
                  patch.dict(os.environ, FLEET_VIEW_FAR_REOPEN_SECS='0')):
            p.start()
            self.addCleanup(p.stop)

    def far(self, **kw):
        row = ledger_row(home=False, machine='mac-b', login='bob', resume_wid=MU + '/' + FID)
        row.update(kw)
        return row

    def test_page_offers_restore_on_that_machine(self):
        row = self.far()
        self.assertFalse(view.reopen_row(row))
        self.assertTrue(view.far_reopen_row(row))
        self.assertEqual([a['id'] for a, _ in view.menu_of(row)], ['resume'])
        with patch.object(view.subprocess, 'run', side_effect=AssertionError('no remote --check')):
            self.assertEqual([(a['id'], label, why) for a, label, why in view.page_of(row)],
                             [('resume', 'view_act_restore (on mac-b)', '')])
        self.assertEqual(view.page_of(self.far(lost=True))[0][2], 'view_lost_act_fmt mac-b')
        with patch.object(view, 'hub_stale', return_value=True):
            self.assertIn('hub is not answering', view.page_of(row)[0][2])
        self.assertIn('restore it from that machine', view.page_of(self.far(resume_wid=''))[0][2])
        bare = self.far(fid='', target='landed:scratch:scratch-3@o/r', task='T42')
        self.assertFalse(view.far_reopen_row(bare))
        self.assertEqual(view.page_of(bare)[0][2], 'No session is recorded for this row — nothing to reopen')

    def test_the_worker_id_is_the_identity_form(self):
        row = self.far(resume_wid='')
        self.assertEqual(view.far_reopen_wid('fl', dict(row, worker_id=MU + '/' + FID)), MU + '/' + FID)
        self.assertEqual(view.far_reopen_wid('fl', dict(row, worker_id=MU + '/issue-7', resume_id=MU + '/' + FID)),
                         MU + '/' + FID)
        # nothing on the row: the fleet UUID of that machine and login off the hub's rows
        self.assertEqual(view.far_reopen_wid('fl', row), '')
        other = '55555555-5555-4555-8555-555555555555'
        (self.g / 'remote_fl').write_text('#ts\x1f1\n' + 'wid:%s/issue-3\x1fmac-b\n' % MU
                                          + 'wid:%s/issue-4\x1fmac-c\n' % other)
        (self.g / 'fleet_logins').write_text('%s\tbob\n%s\tbob\n' % (MU, other))
        self.assertEqual(view.far_reopen_wid('fl', row), MU + '/' + FID)
        # two fleets of that machine answer: none named, never a guess
        (self.g / 'remote_fl').write_text('wid:%s/issue-3\x1fmac-b\nwid:%s/issue-4\x1fmac-b!\n' % (MU, other))
        self.assertEqual(view.far_reopen_wid('fl', row), '')
        (self.g / 'fleet_logins').write_text('%s\tbob\n%s\tcarol\n' % (MU, other))
        self.assertEqual(view.far_reopen_wid('fl', row), MU + '/' + FID)

    def run_act(self, row, proc, board=None):
        runs = []

        def run(argv, **kw):
            runs.append((argv, kw.get('env') or {}))
            return proc
        with patch.object(view.subprocess, 'run', side_effect=run), \
                patch.object(view, 'act_env', return_value={}), patch.object(view, 'hub_reread'), \
                patch.object(view, 'board_read', return_value=board), \
                patch.object(view, 'go', return_value=0) as go:
            out = view.act_run(None, 'v', 'fl', view.ACTION['resume'], row, '')
        return out, runs, go

    def test_restore_sends_worker_resume_and_goes_there(self):
        live = {'rows': [dict(id=FID, group='work', worker_id=MU + '/scratch-9', machine='mac-b', login='bob')]}
        ok = subprocess.CompletedProcess([], 0, 'Restore hello on mac-b: done\n', '')
        (rc, said, went), runs, go = self.run_act(self.far(task='T42'), ok, live)
        self.assertEqual((rc, went), (0, True), said)
        self.assertEqual(len(runs), 1)
        self.assertEqual(runs[0][0][-3:], ['resume', 'fl', 'wid:%s/%s' % (MU, FID)])
        self.assertTrue(runs[0][0][1].endswith('fleet-row-remote.sh'))
        self.assertEqual((runs[0][1]['FLEET_REMOTE_SAY'], runs[0][1]['FLEET_REMOTE_ROW_NODE']), ('print', 'mac-b'))
        self.assertEqual(go.call_args.args[2], MU + '/scratch-9')
        self.assertEqual(go.call_args.args[5], {'machine': 'mac-b', 'login': 'bob'})
        # not listed in time: sent, and said where it is being restored
        (rc, said, went), _, go = self.run_act(self.far(), ok, {'rows': [dict(id=FID, group='gone')]})
        self.assertEqual((rc, went), (0, False))
        self.assertIn('restoring on mac-b', said)
        go.assert_not_called()

    def test_refusal_is_said_verbatim_and_lost_sends_nothing(self):
        no = subprocess.CompletedProcess([], 1, 'Restore hello on mac-b: refused — NOT_RESUMABLE: Native file '
                                                'not located\n', '')
        (rc, said, went), _, go = self.run_act(self.far(), no)
        self.assertEqual((rc, went), (1, False))
        self.assertIn('NOT_RESUMABLE: Native file not located', said)
        go.assert_not_called()
        (rc, said, _), runs, _ = self.run_act(self.far(lost=True), no)
        self.assertEqual((rc, runs), (1, []))
        self.assertEqual(said, 'view_lost_act_fmt mac-b')


class EndedOpenerTests(unittest.TestCase):
    """G: a closed session listed outside 已收起 because sessions it opened still work."""

    def setUp(self):
        view._REOPEN.clear()
        self.addCleanup(view._REOPEN.clear)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        for p in (patch.object(view, 'ui_lang', return_value='en'),
                  patch.object(view, 'say', lambda key, *a: ' '.join((key,) + tuple(map(str, a)))),
                  patch.object(view, 'dash_global', return_value=Path(self.tmp.name)),
                  patch.object(view, 'hub_stale', return_value=False),
                  patch.dict(os.environ, FLEET_VIEW_FAR_REOPEN_SECS='0')):
            p.start()
            self.addCleanup(p.stop)

    @staticmethod
    def board(**kw):
        # the hub's row: a task's session that exited on its own (no cancel_request),
        # lifted into 排队中 by the session it opened — no worker_id, its history's
        # resume_id the identity form on its own machine
        row = dict(id=FID, group='queue', tag='ended_no_result', ended_opener=True, task='T42', task_id=FID,
                   machine='mac-a', login='alice', title='hello', generation=1,
                   history=dict(id=FID, status='offline_unknown', resume_id=MU + '/' + FID))
        row.update(kw)
        return {'rows': [row]}

    def applied(self, here, gone=(), **kw):
        groups, gone = view.board_apply(self.board(**kw), {g: [] for g in view.GROUPS}, [],
                                        [dict(g) for g in gone], here, 'alice')
        rows = [e for g in view.GROUPS for e in groups[g]] + gone
        self.assertEqual(len(rows), 1)
        return rows[0]

    def test_home_offers_restore_through_the_reopen_road(self):
        local = ledger_row(far=False, record_only=False, task='T42')
        local.pop('home')
        for gone in ((), (local,)):
            for task in ('T42', ''):
                row = self.applied('mac-a', gone, task=task)
                self.assertEqual((row['group'], row['target'], row.get('gone')), ('queue', 'id:' + FID, None))
                self.assertTrue(view.closed_row(row))
                self.assertTrue(view.reopen_row(row), (gone, task))
                self.assertEqual([a['id'] for a, _ in view.menu_of(row)], ['resume', 'archive'])
                with patch.object(view, 'reopen_check', return_value=('', '')):
                    page = view.page_of(row)
                self.assertEqual([(a['id'], why) for a, _, why in page], [('resume', ''), ('archive', '')])
                if task:
                    self.assertIn('conversation only, task unchanged', page[0][1])
        # its reopen refuses: grey with the reason, never a broken action
        with patch.object(view, 'reopen_why', return_value="Can't restore: Native file not located"):
            self.assertEqual(view.page_of(row)[0][2], "Can't restore: Native file not located")
        # 恢复 runs fleet-id.sh reopen --exec on that ID; the record is not touched
        runs = []
        with patch.object(view.subprocess, 'run', side_effect=lambda argv, **kw: runs.append(argv) or
                          subprocess.CompletedProcess(argv, 0, '', '')), \
                patch.object(view, 'act_env', return_value={}), patch.object(view, 'tm', return_value=(0, '')), \
                patch.object(view, 'continue_task', side_effect=AssertionError('no task write')):
            self.assertEqual(view.act_run(None, 'v', 'fleet', view.ACTION['resume'],
                                          self.applied('mac-a'), '')[0], 0)
        self.assertEqual(runs[0][-4:], ['reopen', FID, '--exec', '--rebuild'])

    def test_far_viewer_offers_restore_on_its_machine(self):
        row = self.applied('mac-b')
        self.assertEqual((row['far'], row['home'], row['resume_id']), (True, False, MU + '/' + FID))
        row.update(view.facts('fl', row))
        self.assertEqual(row['resume_wid'], MU + '/' + FID)
        self.assertFalse(view.reopen_row(row))
        self.assertTrue(view.far_reopen_row(row))
        self.assertEqual([a['id'] for a, _ in view.menu_of(row)], ['resume', 'archive'])
        with patch.object(view.subprocess, 'run', side_effect=AssertionError('no remote --check')):
            self.assertEqual([(a['id'], label, why) for a, label, why in view.page_of(row)],
                             [('resume', 'view_act_restore (on mac-a)', ''), ('archive', 'Archive', '')])
        runs = []
        ok = subprocess.CompletedProcess([], 0, 'Restore hello on mac-a: done\n', '')
        with patch.object(view.subprocess, 'run', side_effect=lambda argv, **kw: runs.append(argv) or ok), \
                patch.object(view, 'act_env', return_value={}), patch.object(view, 'hub_reread'), \
                patch.object(view, 'board_read', return_value=None), \
                patch.object(view, 'continue_task', side_effect=AssertionError('no task write')):
            rc, said, went = view.act_run(None, 'v', 'fl', view.ACTION['resume'], row, '')
        self.assertEqual(rc, 0, said)
        self.assertEqual(len(runs), 1)
        self.assertEqual(runs[0][-3:], ['resume', 'fl', 'wid:%s/%s' % (MU, FID)])

    def test_a_lifted_row_with_its_window_up_keeps_its_window_actions(self):
        # an exited agent's window still up (the live row, its worker_id): not a
        # record row — 进入 stays, 恢复 is not forced on it
        row = self.applied('mac-b', tag='exited', state='exited', worker_id=MU + '/' + FID, task='')
        self.assertEqual(row['target'], MU + '/' + FID)
        self.assertFalse(view.closed_row(row))
        self.assertIn('enter', [a['id'] for a, _ in view.menu_of(row)])
        # the hub's 已收起 row is not an ended opener, whatever the field says
        self.assertFalse(self.applied('mac-a', group='gone')['ended_opener'])


if __name__ == '__main__':
    unittest.main()
