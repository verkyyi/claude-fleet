#!/usr/bin/env python3
# selftest-entry
"""Drive fleet_session_gate.py, fleet-cleanup-idle.sh / .py, fleet-session-wrap.sh and
fleet-status-7501.py and fleet-park-page.py on an isolated tmux socket: one window / fid / conversation,
real process exit, every origin, drafts / watched / jobs / legacy wrapper held.
The native prompt proof is replaced only for the fake assistant (no model).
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
import hashlib
from unittest.mock import patch

BIN = Path(__file__).resolve().parent
sys.path.insert(0, str(BIN))


def module(name, file):
    spec = importlib.util.spec_from_file_location(name, BIN / file)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


import fleet_session_gate as gate
reap = module('park_reap', 'fleet-cleanup-idle.py')


@unittest.skipUnless(shutil.which('tmux'), 'tmux absent')
class Park(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix='fleet-park-'))
        # kill-server returns before the old listener has fully gone away. Each
        # case needs its own socket so the next start cannot race that shutdown.
        self.label = 'park-' + str(os.getpid()) + '-' + self.root.name[-8:]
        self.env = dict(os.environ, FLEET_PS_CACHE_DIR=str(self.root / 'ps-cache'),
                        FLEET_CONF_DIR=str(self.root / 'conf'),
                        FLEET_GATE_WAKE_SECS='3', FLEET_GATE_PARK_SECS='3',
                        FLEET_GATE_BG_CMD='false', FLEET_PARK_MEM_FREE='50',
                        FLEET_WAKE_SLOT_DIR=str(self.root / 'slots'), FLEET_WAKE_ADMIT_CMD='true',
                        FLEET_ID_PUSH='0', FLEET_SKIP_GLOBAL_CONF='1')
        self.env.pop('CCQUOTA_FLEET', None)
        self.env.pop('TMUX', None)
        self.env.pop('TMUX_PANE', None)
        self.tm('new-session', '-d', '-s', 'test', 'sleep 120')
        self.addCleanup(self.cleanup)

    def cleanup(self):
        self.tm('kill-server', check=False)
        shutil.rmtree(self.root, ignore_errors=True)

    def tm(self, *args, check=True):
        return subprocess.run(['tmux', '-L', self.label, *args], env=self.env,
                              capture_output=True, text=True, timeout=10, check=check).stdout.strip()

    def set(self, key, value):
        self.tm('set-option', '-w', '-t', self.win, key, value)

    def opt(self, key):
        return self.tm('display-message', '-p', '-t', self.win, '#{' + key + '}')

    def fake(self, agent='claude'):
        self.fid = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee'
        self.sid = '11111111-2222-4333-8444-555555555555'
        fake = self.root / 'fake.py'
        fake.write_text(r'''import os,sys,tty,json
from pathlib import Path
agent=sys.argv[1]
Path(sys.argv[2]).write_text(json.dumps(sys.argv[3:]))
print('\x1b[2J\x1b[Hlast answer: preserved\r\nsecond line: 中文',flush=True)
print('fake ready\x1b]7501;state=idle:app='+agent+'\x1b\\',flush=True)
tty.setraw(0)
os.write(1,b'\r\n\xe2\x80\xba ')
b=b''
while True:
 c=os.read(0,4096)
 if not c: break
 b+=c
 if (b'\x1b[200~/exit\x1b[201~\r' if agent=='codex' else b'/exit\r') in b:
  dialog=Path(sys.argv[2]).with_name('exit-dialog')
  if dialog.exists():
   # Claude's native exit dialog for pending timers (T1385): Enter = exit,
   # Esc = stay at an empty prompt.
   os.write(1,b'\x1b[2J\x1b[H'+dialog.read_text().replace('\n','\r\n').encode())
   k=os.read(0,16)
   if k.startswith(b'\x1b'):
    os.write(1,b'\x1b[2J\x1b[Hstayed\r\n\xe2\x80\xba ')
    Path(sys.argv[2]).with_name('exit-dialog-esc').write_text('1')
    b=b''
    continue
  print('\x1b[2J\x1b[Hagent exit screen',flush=True)
  break
 os.write(1,c)
''')
        record = self.root / 'record.py'
        record.write_text('import json,sys\nfrom pathlib import Path\n'
                          'with Path(__file__).with_name("argv").open("a") as f: f.write(json.dumps(sys.argv[1:])+"\\n")\n')
        launch = self.root / 'launch'
        launch.write_text('#!/bin/bash\n' +
                          'printf "%s\\n" "$@" >> ' + str(self.root / 'launch-args') + '\n' +
                          'tmux set-option -w -t "$TMUX_PANE" @claude_state done\n' +
                          'tmux set-option -w -t "$TMUX_PANE" @cc_agent ' + agent + '\n' +
                          'tmux set-option -w -t "$TMUX_PANE" ' + ('@codex_session_id' if agent == 'codex' else '@cc_session_id') + ' ' + self.sid + '\n' +
                          'python3 ' + str(record) + ' "$@"\n' +
                          '[ ! -f ' + str(self.root / 'fail') + ' ] || { echo resume-failed; exit 1; }\n' +
                          'exec python3 ' + str(BIN / 'fleet-status-7501.py') + ' relay -- python3 ' + str(fake) + ' ' + agent + ' ' + str(self.root / 'argv.json') + ' "$@"\n')
        launch.chmod(0o755)
        self.env['FLEET_WRAP_LAUNCH'] = str(launch)
        loc = self.root / 'locate'
        loc.write_text('#!/bin/sh\ntmux display-message -p -t "$TMUX_PANE" "' + self.label + '\t#{window_id}"\n')
        loc.chmod(0o755)
        self.env['FLEET_GATE_WIN_CMD'] = str(loc)
        # new-window inherits its server environment; pass only fixture settings.
        import shlex
        cmd = 'env ' + ' '.join(shlex.quote(k + '=' + v) for k, v in self.env.items()
                               if (k.startswith('FLEET_') or k == 'PATH') and 'CRED' not in k and 'ASSERT' not in k) + ' bash ' + shlex.quote(str(BIN / 'fleet-session-wrap.sh'))
        self.win = self.tm('new-window', '-d', '-P', '-F', '#{window_id}', '-t', 'test', cmd)
        self.set('@fleet_id', self.fid)
        self.set('@fleet_role', 'worker')
        loc = self.root / 'locate'
        loc.write_text('#!/bin/sh\nprintf "' + self.label + '\\t' + self.win + '\\n"\n')
        loc.chmod(0o755)
        self.env['FLEET_GATE_WIN_CMD'] = str(loc)
        probe = self.root / 'proof'
        probe.write_text('#!/bin/sh\necho \'{"ok":true}\'\n')
        probe.chmod(0o755)
        self.env['FLEET_GATE_PARK_PROBE_CMD'] = str(probe)
        self.wait(lambda: self.opt('@park_relay') and self.opt('@codex_session_id' if agent == 'codex' else '@cc_session_id'))
        if agent == 'codex':
            native = self.root / 'native.py'
            native.write_text('''import json
from pathlib import Path
def identity(pane, socket):
 return dict(session_id=%r, remote='unix:///fake-codex.sock')
class client:
 def __init__(self, remote): pass
 def close(self): pass
 def call(self, method, params):
  if method=='thread/read': return dict(thread=dict(id=%r,status=dict(type='idle')))
  if method=='thread/queue/list': return dict(data=[])
  raise ValueError(method)
''' % (self.sid, self.sid))
            self.env['FLEET_GATE_CODEX'] = str(native)
            self.env.pop('FLEET_GATE_PARK_PROBE_CMD')
            self.wait(lambda: '›' in self.tm('capture-pane', '-p', '-t', self.win))

    def test_codex_same_thread_and_paste_exit(self):
        self.fake('codex')
        before = self.opt('pane_pid')
        with patch.dict(os.environ, self.env):
            result = gate.park(self.fid)
        self.assertTrue(result.get('ok'), result)
        self.assertTrue(self.opt('@park_held'))
        self.assertFalse(self.opt('@park_relay'))
        self.assertEqual(self.opt('@codex_session_id'), self.sid)
        self.assertEqual(self.opt('@fleet_id'), self.fid)
        self.assertEqual(self.opt('pane_pid'), before)
        seed = self.root / 'seed'
        seed.write_text('continue this conversation')
        with patch.dict(os.environ, self.env):
            result = gate.wake(self.fid, seed_file=str(seed), why='message')
        self.assertTrue(result.get('ok'), result)
        self.wait(lambda: self.opt('@park_relay'))
        self.assertEqual(self.opt('@codex_session_id'), self.sid)
        self.assertEqual(self.opt('@fleet_id'), self.fid)
        argv = json.loads((self.root / 'argv.json').read_text())
        self.assertEqual(argv, ['--agent', 'codex', 'resume', self.sid, 'continue this conversation'])

    def test_codex_looping_without_mod_status_uses_native_idle_proof(self):
        # Drive fleet_session_gate.py against the real wrapper/relay. A native
        # Fleet loop has a ledger and a looping state, but no Claude mod status.
        self.fake('codex')
        self.set('@claude_state', 'looping')
        self.set('@agent_status', '')
        self.set('@loop', '')
        native = Path(self.env['FLEET_GATE_CODEX'])
        idle = native.read_text()
        native.write_text(idle.replace("type='idle'", "type='active'"))
        with patch.dict(os.environ, self.env):
            self.assertEqual(gate.park(self.fid).get('why'), 'not_idle')
            self.assertFalse(self.opt('@parked'))
            native.write_text(idle)
            result = gate.park(self.fid)
            self.assertTrue(result.get('ok'), result)
        self.assertEqual(self.opt('@codex_session_id'), self.sid)

    def test_parked_resume_does_not_reenter_initial_loop_bridge(self):
        # Drive fleet-session-wrap.sh with the transfer launch environment.
        # The first bridge may run once; the wake resumes under the gate owner.
        self.env.update(FLEET_LOOP_SPEC='initial-spec', FLEET_LOOP_AGENT='codex',
                        FLEET_LOOP_RECORD='initial-record', FLEET_HANDOFF_MANIFEST='retained-manifest')
        self.fake('codex')
        launch = self.root / 'launch'
        guard = ('[ -z "${FLEET_LOOP_SPEC:-}${FLEET_LOOP_AGENT:-}${FLEET_LOOP_RECORD:-}" ] || '
                 '{ echo "loop bridge already exists"; exit 1; }\n'
                 '[ "$FLEET_HANDOFF_MANIFEST" = retained-manifest ] || exit 2\n')
        launch.write_text(launch.read_text().replace('#!/bin/bash\n', '#!/bin/bash\n' + guard))
        with patch.dict(os.environ, self.env):
            result = gate.park(self.fid)
            self.assertTrue(result.get('ok'), result)
            result = gate.wake(self.fid, why='timer')
            self.assertTrue(result.get('ok'), result)
        self.assertEqual(self.opt('@codex_session_id'), self.sid)
        self.assertTrue(self.opt('@park_relay'))

    def test_codex_old_relay_holds_without_typing(self):
        self.fake('codex')
        with patch.dict(os.environ, self.env), patch.object(gate, 'relay_request', return_value=dict(ok=True, generation=0)):
            self.assertEqual(gate.park(self.fid).get('why'), 'old_relay')
        self.assertFalse(self.opt('@parked'))
        self.assertTrue(self.opt('@park_relay'))

    def test_codex_ledger_without_native_mark_requires_timer_handover(self):
        self.fake('codex')
        import fleet_park_wake as wake
        manifest = self.root / 'transfer/manifest.json'
        ledger = manifest.parent / 'loop/state.json'
        ledger.parent.mkdir(parents=True)
        manifest.write_text('{}')
        ledger.write_text(json.dumps(dict(status='active', thread_id=self.sid)))
        self.set('@handoff_manifest', str(manifest))
        self.assertFalse(self.opt('@loop'))
        with patch.dict(os.environ, self.env), patch.object(wake, 'export', side_effect=ValueError('handover unavailable')):
            self.assertEqual(gate.park(self.fid).get('why'), 'wake_contract')
        self.assertTrue(self.opt('@park_relay'))
        self.assertFalse(self.opt('@parked'))

    def test_codex_prompt_and_native_queue_hold(self):
        self.fake('codex')
        with patch.dict(os.environ, self.env):
            w = gate.window(self.fid)
            self.assertTrue(gate.park_proof(w).get('ok'))
            native = Path(self.env['FLEET_GATE_CODEX'])
            original = native.read_text()
            for old, new in (("type='idle'", "type='active'"),
                             ('data=[]', "data=[{'id':'queued'}]"),
                             ("session_id=" + repr(self.sid), "session_id='different'")):
                native.write_text(original.replace(old, new))
                self.assertFalse(gate.park_proof(w).get('ok'), new)
            native.write_text(original)
            self.tm('send-keys', '-t', self.win, '-l', 'unfinished draft')
            self.wait(lambda: 'unfinished draft' in self.tm('capture-pane', '-p', '-t', self.win))
            self.assertEqual(gate.park_proof(w).get('why'), 'draft')
            self.assertFalse(self.opt('@parked'))

    def parked(self):
        self.fake()
        self.set('@fleet_role', 'worker')
        self.set('@worktree', str(self.root))
        with patch.dict(os.environ, self.env):
            self.assertTrue(gate.park(self.fid).get('ok'))

    def test_parked_peer_first_turn(self):
        # Drive fleet-peer-send.sh -> fleet_agent_deliver -> fleet_park_wake,
        # fleet_session_gate.py and the real fleet-session-wrap.sh.
        self.parked()
        p = subprocess.run(['bash', str(BIN / 'fleet-peer-send.sh'), '-L', self.label,
                            self.win, 'wake peer: first sentence'], env=self.env,
                           capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn('sent →', p.stdout)
        self.assertIn('wake peer: first sentence', (self.root / 'launch-args').read_text())
        self.assertEqual(self.opt('@cc_session_id'), self.sid)
        self.assertEqual(self.opt('@fleet_id'), self.fid)
        rows = [json.loads(l) for l in (self.root / 'conf/logs/park.ndjson').read_text().splitlines()]
        self.assertEqual(rows[-1]['why'], '消息')

    def test_retired_report_queue_never_wakes(self):
        # Both a newly attempted report and an old on-disk report are retired
        # before the parked recipient's gate, with their payloads preserved.
        self.parked()
        args = (self.root / 'launch-args').read_bytes()
        log = self.root / 'conf/logs/park.ndjson'
        before = log.read_bytes()
        queue = ['bash', str(BIN / 'fleet-peer-queue.sh')]
        p = subprocess.run(queue + ['put', '-L', self.label, '--kind', 'report',
                            '--rid', 'fixture:report', '--to-fid', self.fid],
                           input='child result: complete', env=self.env,
                           capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 2, p.stdout + p.stderr)
        self.assertIn('RETIRED', p.stdout)
        directory = self.root / 'conf/fleets' / self.label / 'peer-queue'
        backlog = {'rid': 'fixture:old-report', 'kind': 'report',
                   'to_fid': self.fid, 'to_key': '', 'to': self.fid,
                   'created': int(time.time()), 'text': 'old result: preserved'}
        (directory / 'old.json').write_text(json.dumps(backlog))
        p = subprocess.run(queue + ['drain', '-L', self.label], env=self.env,
                           capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn('delivered 0', p.stdout)
        self.assertFalse(list(directory.glob('*.json')))
        preserved = [json.loads(f.read_text()) for f in directory.glob('*.retired')]
        self.assertEqual({r['text'] for r in preserved},
                         {'child result: complete', 'old result: preserved'})
        book = self.root / 'conf/fleets' / self.label / 'delivery.ndjson'
        rows = [json.loads(line) for line in book.read_text().splitlines()]
        self.assertEqual({r['rid'] for r in rows}, {'fixture:report', 'fixture:old-report'})
        self.assertTrue(all(r['state'] == 'FAILED' and 'RETIRED' in r['detail'] for r in rows))
        self.assertEqual((self.root / 'launch-args').read_bytes(), args)
        self.assertEqual(log.read_bytes(), before)
        self.assertTrue(self.opt('@parked'))
        self.assertEqual(self.opt('@cc_session_id'), self.sid)
        self.assertEqual(self.opt('@fleet_id'), self.fid)

    def test_parked_message_queue_drain(self):
        # Ordinary queued messages still wake the same native conversation.
        self.parked()
        queue = ['bash', str(BIN / 'fleet-peer-queue.sh')]
        p = subprocess.run(queue + ['put', '-L', self.label, '--kind', 'message',
                            '--rid', 'fixture:message', '--to-fid', self.fid],
                           input='ordinary message: continue', env=self.env,
                           capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stderr)
        p = subprocess.run(queue + ['drain', '-L', self.label], env=self.env,
                           capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn('delivered 1', p.stdout)
        self.assertIn('ordinary message: continue', (self.root / 'launch-args').read_text())
        book = self.root / 'conf/fleets' / self.label / 'delivery.ndjson'
        self.assertEqual(json.loads(book.read_text().splitlines()[-1])['state'], 'DELIVERED')
        rows = [json.loads(l) for l in (self.root / 'conf/logs/park.ndjson').read_text().splitlines()]
        self.assertEqual(rows[-1]['why'], '消息')
        self.assertEqual(self.opt('@cc_session_id'), self.sid)
        self.assertEqual(self.opt('@fleet_id'), self.fid)

    def test_question_is_never_parked(self):
        self.fake()
        self.set('@claude_state', 'needs')
        self.set('@claude_needs', 'ask')
        self.set('@claude_state_ts', str(int(time.time()) - 3600))
        with patch.dict(os.environ, self.env):
            result = gate.park(self.fid)
        self.assertFalse(result['ok'], result)
        self.assertEqual(result['why'], 'asking')
        self.assertFalse(self.opt('@parked'))
        self.assertTrue(self.opt('@park_relay'))

    def dialog_transcript(self):
        path = self.root / 'question.jsonl'
        path.write_text(json.dumps({'message': {'content': [{
            'type': 'tool_use', 'id': 'question-1', 'name': 'AskUserQuestion',
            'input': {'questions': [{'question': 'Pick a colour', 'header': 'Colour',
                                    'options': [{'label': 'Blue'}, {'label': 'Red'}]}]}
        }]}}) + '\n')
        return path

    def test_waiting_session_parks_keeps_question_and_reply_wakes(self):
        self.fake()
        self.wait(lambda: self.opt('@claude_state_src') == '7501')
        self.set('@claude_state', 'needs')
        self.set('@claude_needs', 'blocked')
        self.set('@claude_needs_detail', 'Which colour should we use?')
        self.set('@agent_status', json.dumps({'state': 'blocked'}))
        self.set('@reap_policy', 'keep')
        with patch.dict(os.environ, self.env):
            result = gate.park(self.fid)
        self.assertTrue(result.get('ok'), result)
        self.assertTrue(self.opt('@park_held'))
        self.assertEqual(self.opt('@park_waiting'), '1')
        self.assertEqual(self.opt('@claude_needs_detail'), 'Which colour should we use?')
        self.assertEqual(self.opt('@reap_policy'), 'keep')
        self.assertEqual(self.opt('@claude_state'), 'needs')
        self.tm('send-keys', '-t', self.win, '-l', 'Use blue')
        self.tm('send-keys', '-t', self.win, 'Enter')
        self.wait(lambda: self.opt('@park_relay') and not self.opt('@park_held'))
        self.assertEqual(self.opt('@cc_session_id'), self.sid)
        self.assertIn('Use blue', (self.root / 'launch-args').read_text())

    def test_dialog_guard_all_park_routes(self):
        # A native question can outlive a stale done stamp. Both the timer and
        # memory-pressure driver must reach the same refusal, even after 30m.
        from types import SimpleNamespace
        self.fake()
        # The relay endpoint precedes the first asynchronous 7501 state write.
        # Wait for that writer before setting the dialog, or its startup idle
        # can erase the test's ask/needs stamps under CI load.
        self.wait(lambda: self.opt('@claude_state_src') == '7501')
        transcript = self.dialog_transcript()
        original = transcript.read_bytes()
        cases = [('needs', 'ask', '', ''), ('done', 'ask', '', ''),
                 ('done', 'permission', '', ''), ('native', '', '', '')]
        for state, needs, word, loop in cases:
            for via in ('idle', 'memory', 'driver-idle', 'driver-memory'):
                with self.subTest(state=state, needs=needs, word=word, loop=loop, via=via):
                    self.set('@claude_state', 'done' if state == 'native' else state)
                    self.set('@claude_needs', needs)
                    self.set('@agent_status', json.dumps({'state': word}))
                    self.set('@loop', loop)
                    self.set('@claude_state_ts', str(int(time.time()) - 3601))
                    exits = []

                    def relay(w, request):
                        if request['op'] == 'exit':
                            exits.append(request)
                            return {'ok': False, 'why': 'test_no_exit'}
                        return {'ok': True, 'generation': 1}

                    with patch.dict(os.environ, self.env), \
                            patch.object(gate, 'claude_transcript', return_value=transcript if state == 'native' else None), \
                            patch.object(gate, 'relay_request', side_effect=relay):
                        if via.startswith('driver-'):
                            args = SimpleNamespace(socket_name=self.label, session='test',
                                                   window_repo=False, repo='', dry_run=False)
                            driver = reap.Cleaner(args)
                            driver.now = int(time.time())
                            driver._mem = (via == 'driver-memory', '')
                            driver._park_watched = set()
                            snap = driver.snapshot(self.win)

                            def run_gate(*argv):
                                self.assertIn('park', argv)
                                result = gate.park(self.fid, why=argv[-1])
                                self.assertEqual(result.get('why'), 'asking', result)
                                return json.dumps(result)

                            with patch.object(driver, 'busy', return_value=False), \
                                    patch.object(reap, 'run', side_effect=run_gate):
                                self.assertFalse(driver.web_park(self.win, snap))
                        else:
                            result = gate.park(self.fid, why=via)
                            self.assertFalse(result['ok'], result)
                            self.assertEqual(result.get('why'), 'asking', result)
                    self.assertEqual(exits, [], '/exit must never be injected into a choice')
                    self.assertFalse(self.opt('@parked'))
                    self.assertTrue(self.opt('@park_relay'))
                    self.assertEqual(transcript.read_bytes(), original, 'question/options changed')

    def test_dialog_appears_after_native_proof(self):
        self.fake()
        self.wait(lambda: self.opt('@claude_state_src') == '7501')
        transcript = self.root / 'question.jsonl'
        with patch.dict(os.environ, self.env), \
                patch.object(gate, 'claude_transcript', return_value=transcript), \
                patch.object(gate, 'relay_request', return_value={'ok': True, 'generation': 1}) as relay:
            def proof(w):
                self.dialog_transcript()
                return {'ok': True}
            with patch.object(gate, 'park_proof', side_effect=proof):
                result = gate.park(self.fid, why='memory')
        self.assertFalse(result['ok'], result)
        self.assertFalse(any(c.args[1]['op'] == 'exit' for c in relay.call_args_list),
                         '/exit reached a question opened during the idle proof')
        self.assertFalse(self.opt('@parked'))
        self.assertTrue(self.opt('@park_relay'))

    def test_dialog_appears_during_timer_export(self):
        import fleet_park_wake
        self.fake()
        self.wait(lambda: self.opt('@claude_state_src') == '7501')
        transcript = self.root / 'question.jsonl'
        with patch.dict(os.environ, self.env), \
                patch.object(gate, 'claude_transcript', return_value=transcript), \
                patch.object(gate, 'relay_request', return_value={'ok': True, 'generation': 1}) as relay, \
                patch.object(fleet_park_wake, 'export', side_effect=lambda fid: self.dialog_transcript()):
            result = gate.park(self.fid, why='memory')
        self.assertFalse(result['ok'], result)
        self.assertFalse(any(c.args[1]['op'] == 'exit' for c in relay.call_args_list),
                         '/exit reached a question opened while exporting timers')
        self.assertFalse(self.opt('@parked'))
        self.assertTrue(self.opt('@park_relay'))

    def test_local_child_report_never_wakes_parent(self):
        # Old --win hook calls are inert, even with a live historical parent.
        self.parked()
        args = (self.root / 'launch-args').read_bytes()
        log = self.root / 'conf/logs/park.ndjson'
        before = log.read_bytes()
        self.tm('rename-session', '-t', 'test', self.label)
        self.set('@issue', '42')
        child = self.tm('new-window', '-d', '-P', '-F', '#{window_id}', 'sleep 60')
        for k, v in (('@issue', '43'), ('@origin', 'issue-42'), ('@origin_fid', self.fid)):
            self.tm('set-option', '-w', '-t', child, k, v)
        p = subprocess.run(['bash', str(BIN / 'fleet-report-parent.sh'), '-L', self.label,
                            '--win', child, '--state', 'blocked', '--summary', 'fixture child result'],
                           env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn('RETIRED', p.stdout)
        self.assertEqual((self.root / 'launch-args').read_bytes(), args)
        self.assertEqual(log.read_bytes(), before)
        self.assertTrue(self.opt('@parked'))
        self.assertEqual(self.opt('@cc_session_id'), self.sid)
        self.assertEqual(self.opt('@fleet_id'), self.fid)

    def test_idle_page_wakes_off_the_gate_dir_not_the_slow_poll(self):
        # The page no longer forks a tmux client every .25 s per parked window: it
        # stats the fid directory and asks tmux only when it moved. With the safety
        # poll pushed to a minute, a gate wake past the page's start window must
        # still be taken at once — the directory, not the slow poll, carried it.
        self.env['FLEET_PARK_WAKE_POLL_SECS'] = '60'
        self.fake()
        with patch.dict(os.environ, self.env):
            self.assertTrue(gate.park(self.fid)['ok'])
        self.wait(lambda: self.opt('@park_held'))
        time.sleep(3.5)   # past the page's fast start window
        started = time.monotonic()
        with patch.dict(os.environ, self.env):
            result = gate.wake(self.fid, why='消息')
        self.assertTrue(result.get('ok'), result)
        self.wait(lambda: self.opt('@park_relay'))
        self.assertLess(time.monotonic() - started, 10, 'the wake waited for the slow poll')
        self.assertEqual(self.opt('@cc_session_id'), self.sid)

    def test_late_wake_receipt_is_not_a_second_turn(self):
        # A wrapper has taken the seed, but its native ready report arrives
        # after the sender's wait. The queue retries the SAME delivery id.
        self.fake()
        delivery = 'fixture:late-message'
        with patch.dict(os.environ, self.env):
            seed = gate.wake_path(self.fid, 'peer-' + hashlib.sha256(delivery.encode()).hexdigest())
            Path(str(seed) + '.taken').write_text('late message')
            with patch.object(gate.time, 'sleep', side_effect=lambda _: Path(str(seed) + '.launched').touch()):
                result = gate.wake(self.fid, why='消息', delivery=delivery)
            self.assertTrue(result['ok'], result)
            self.assertFalse(result.get('already'), 'awake is not a delivery receipt')
            self.assertTrue(gate.wake(self.fid, why='消息', delivery=delivery)['ok'])
        self.assertFalse(self.opt('@park_wake'))
        self.assertNotIn('late message', (self.root / 'launch-args').read_text())

    def wait(self, predicate):
        until = time.monotonic() + 6
        while time.monotonic() < until:
            if predicate(): return
            time.sleep(.05)
        self.fail('fixture never settled: ' + self.tm('capture-pane', '-p', '-t', self.win))

    def test_process_gone_identity_retained_and_same_conversation_wakes(self):
        self.fake()
        before = self.opt('pane_pid')
        with patch.dict(os.environ, self.env):
            # Startup hooks may already be publishing this fixture's first census.
            # This leg verifies known RSS; unavailable samples are covered separately.
            from fleet_ps import snapshot
            def census_ready():
                try: return any(row['pid'] == before for row in snapshot())
                except OSError: return False
            self.wait(census_ready)
            processes = gate.relay_request(gate.window(self.fid), {'op':'status'})
            result = gate.park(self.fid)
        self.assertTrue(result.get('ok'), result)
        self.assertTrue(self.opt('@park_held'))
        self.assertFalse(self.opt('@park_state'))
        self.assertEqual(self.opt('@park_since'), self.opt('@parked'))
        self.assertEqual(self.opt('@fleet_id'), self.fid)
        self.assertEqual(self.opt('@cc_session_id'), self.sid)
        self.assertEqual(self.opt('pane_pid'), before)
        self.assertFalse(self.opt('@park_relay'), 'the relay / assistant tree survived parking')
        for pid in (processes['relay_pid'], processes['agent_pid']):
            with self.assertRaises(ProcessLookupError):
                os.kill(pid, 0)
        self.assertGreater(float(self.opt('@park_saved_mb')), 0)
        self.assertEqual(self.opt('@park_why'), 'idle')
        from fleet_park_metrics import census
        with patch.dict(os.environ, self.env):
            observed = census(self.label, 'test', self.root / 'conf/global')[self.win]
        self.assertEqual(observed['state'], 'parked')
        self.assertEqual(observed['saved_mb'], float(self.opt('@park_saved_mb')))
        self.assertEqual(observed['why'], 'idle')
        with patch.dict(os.environ, self.env):
            result = gate.wake(self.fid, why='消息')
        self.assertTrue(result.get('ok'), result)
        self.wait(lambda: self.opt('@park_relay'))
        self.assertFalse(self.opt('@parked'))
        self.assertFalse(self.opt('@park_held'))
        self.assertFalse(self.opt('@park_since'), 'wake retained a stale parked timestamp')
        self.assertEqual(self.opt('@cc_session_id'), self.sid)
        rows = [json.loads(l) for l in (self.root / 'conf/logs/park.ndjson').read_text().splitlines()]
        self.assertEqual([r['act'] for r in rows], ['park', 'wake'])
        self.assertEqual(rows[0]['fid'], self.fid)
        self.assertEqual(rows[0]['rss_mb'], observed['saved_mb'])

    def test_park_screen_and_keyboard_sentence(self):
        # macOS Python 3.9 starts monotonic() near zero in each process. Rebase
        # only the real parked editor's clock so Linux covers the same startup.
        import shlex
        clock = self.root / 'clock-origin.py'
        clock.write_text('import runpy,sys,time\nfrom pathlib import Path\n'
                         'native=time.monotonic; origin=native()\n'
                         'time.monotonic=lambda: native()-origin\n'
                         'sys.argv=sys.argv[1:]\n'
                         'sys.path.insert(0,str(Path(sys.argv[0]).resolve().parent))\n'
                         'runpy.run_path(sys.argv[0],run_name="__main__")\n')
        shim = self.root / 'tools'
        shim.mkdir()
        python = shim / 'python3'
        executable = shlex.quote(sys.executable)
        python.write_text('#!/bin/sh\ncase "$1" in\n'
                          ' */fleet-park-page.py) exec ' + executable + ' ' + shlex.quote(str(clock)) + ' "$@" ;;\n'
                          ' *) exec ' + executable + ' "$@" ;;\nesac\n')
        python.chmod(0o755)
        self.env['PATH'] = str(shim) + os.pathsep + self.env.get('PATH', '')
        self.fake()
        self.wait(lambda: 'last answer: preserved' in self.tm('capture-pane', '-p', '-t', self.win))
        before = self.tm('capture-pane', '-p', '-t', self.win).split('\n')
        with patch.dict(os.environ, self.env):
            self.assertTrue(gate.park(self.fid)['ok'])
        after = self.tm('capture-pane', '-p', '-t', self.win).split('\n')
        # every row as it stood — no 「已停放」 row of its own (task EQBE: the
        # 看台's top line says it, off @parked)
        self.assertEqual(after, (before + [''] * len(after))[:len(after)])
        self.assertTrue(self.opt('@parked'))
        # A real terminal client (not control mode): merely selecting must not wake.
        import pty
        master, slave = pty.openpty()
        client = subprocess.Popen(['tmux', '-L', self.label, 'attach-session', '-t', 'test'],
                                  stdin=slave, stdout=slave, stderr=slave,
                                  env=dict(self.env, TERM='xterm-256color'))
        self.addCleanup(lambda: client.wait(timeout=5))
        self.addCleanup(client.terminate)
        self.addCleanup(lambda: os.close(master))
        self.addCleanup(lambda: os.close(slave))
        self.tm('select-window', '-t', self.win)
        time.sleep(1.2)
        self.assertTrue(self.opt('@park_held'), 'viewing resumed the parked agent')
        self.assertEqual(self.opt('@park_presence'), '0', 'viewing counted as keyboard input')
        self.tm('send-keys', '-t', self.win, '-l', '接着解释 café')
        time.sleep(.4)
        self.assertTrue(self.opt('@park_held'), 'typing resumed before Enter')
        self.assertGreater(int(self.opt('@park_presence')), 0)
        with patch.dict(os.environ, self.env):
            self.assertEqual(gate.wake(self.fid, why='消息', request_only=True).get('why'), 'draft')
        self.tm('send-keys', '-t', self.win, 'Enter')
        self.wait(lambda: self.opt('@park_relay') and not self.opt('@park_held'))
        args = json.loads((self.root / 'argv').read_text().splitlines()[-1])
        self.assertEqual(args[-1], '接着解释 café')
        self.assertIn(self.sid, args)

    def test_page_start_leaves_copy_mode(self):
        # BREAK-IT park-page-copy-mode: a page that starts while its pane sits in
        # copy-mode (the wheel scrolled the agent's screen) lets the pane out, or
        # no key — Enter included — ever reaches it.
        self.fake()
        with patch.dict(os.environ, self.env):
            self.assertTrue(gate.park(self.fid)['ok'])
            draft = gate.fid_dir(self.fid) / 'park-input.txt'
        self.wait(lambda: self.opt('@park_held'))
        # the page running, the pane put in copy-mode, then the page starts again
        # (the wrapper's loop: an external seed it could not claim, exit 12)
        self.tm('copy-mode', '-t', self.win)
        self.assertEqual(self.opt('pane_in_mode'), '1')
        held = self.opt('@park_held')
        time.sleep(1.1)   # @park_held is in whole seconds: the restart stamps a new one
        seed = self.root / 'lost-race-seed'
        seed.write_text('x')
        self.set('@park_wake', str(seed) + '.gone')
        self.wait(lambda: self.opt('@park_held') != held)
        self.wait(lambda: self.opt('pane_in_mode') == '0')
        self.tm('send-keys', '-t', self.win, '-l', 'reachable')
        self.wait(lambda: draft.exists() and draft.read_text() == 'reachable')

    def test_backspace_at_empty_and_line_start_preserves_wake(self):
        self.fake('codex')
        with patch.dict(os.environ, self.env):
            self.assertTrue(gate.park(self.fid)['ok'])
            draft = gate.fid_dir(self.fid) / 'park-input.txt'
        # DEL is >= ASCII space; it must not fall through to text insertion
        # when there is no preceding character to delete.
        self.tm('send-keys', '-t', self.win, 'BSpace')
        self.wait(draft.exists)
        self.assertEqual(draft.read_bytes(), b'')
        self.tm('send-keys', '-t', self.win, 'C-h')
        self.tm('send-keys', '-t', self.win, '-l', '中文 café')
        self.wait(lambda: draft.read_text() == '中文 café')
        self.tm('send-keys', '-t', self.win, 'Home', 'BSpace')
        time.sleep(.2)
        self.assertEqual(draft.read_text(), '中文 café')
        with patch.dict(os.environ, self.env):
            self.assertEqual(gate.wake(self.fid, why='网页', request_only=True).get('why'), 'draft')
        self.tm('send-keys', '-t', self.win, 'End', 'BSpace')
        self.wait(lambda: draft.read_text() == '中文 caf')
        self.tm('send-keys', '-t', self.win, 'C-u')
        self.wait(lambda: draft.read_bytes() == b'')
        seed = self.root / 'web-owner-seed'
        seed.write_text('one submitted web message')
        with patch.dict(os.environ, self.env):
            result = gate.wake(self.fid, seed_file=str(seed), why='网页')
        self.assertTrue(result.get('ok'), result)
        self.wait(lambda: self.opt('@park_relay') and not self.opt('@park_held'))
        self.assertEqual(self.opt('@codex_session_id'), self.sid)
        launches = [json.loads(line) for line in (self.root / 'argv').read_text().splitlines()]
        self.assertEqual(sum('one submitted web message' in args for args in launches), 1)

    def test_saved_del_only_draft_does_not_block_new_editor(self):
        self.fake('codex')
        with patch.dict(os.environ, self.env):
            draft = gate.fid_dir(self.fid) / 'park-input.txt'
            draft.write_bytes(b'\x7f\x7f')
            self.assertTrue(gate.park(self.fid)['ok'])
        self.wait(lambda: self.opt('@park_held'))
        self.assertEqual(draft.read_bytes(), b'')
        seed = self.root / 'pending-web-message'
        seed.write_text('original queued message')
        with patch.dict(os.environ, self.env):
            result = gate.wake(self.fid, seed_file=str(seed), why='网页')
        self.assertTrue(result.get('ok'), result)
        self.wait(lambda: self.opt('@park_relay') and not self.opt('@park_held'))
        self.assertEqual(self.opt('@codex_session_id'), self.sid)
        launches = [json.loads(line) for line in (self.root / 'argv').read_text().splitlines()]
        self.assertEqual(sum('original queued message' in args for args in launches), 1)

    def protected_saved_draft(self, words):
        self.fake('codex')
        with patch.dict(os.environ, self.env):
            draft = gate.fid_dir(self.fid) / 'park-input.txt'
            draft.write_text(words)
            self.assertTrue(gate.park(self.fid)['ok'])
        self.wait(lambda: self.opt('@park_held'))
        self.assertEqual(draft.read_text(), words)
        with patch.dict(os.environ, self.env):
            self.assertEqual(gate.wake(self.fid, why='网页', request_only=True).get('why'), 'draft')
        self.assertFalse(self.opt('@park_relay'))
        self.assertEqual(draft.read_text(), words)

    def test_saved_text_with_del_remains_protected(self):
        self.protected_saved_draft('\x7f 中文 café \t\n')

    def test_saved_whitespace_remains_protected(self):
        self.protected_saved_draft(' \t\n')

    def test_wake_failure_keeps_sentence_for_new_chat(self):
        self.fake()
        with patch.dict(os.environ, self.env):
            self.assertTrue(gate.park(self.fid)['ok'])
        (self.root / 'fail').touch()
        self.tm('send-keys', '-t', self.win, '-l', 'keep this sentence')
        self.tm('send-keys', '-t', self.win, 'Enter')
        self.wait(lambda: '接回失败' in self.tm('capture-pane', '-p', '-t', self.win))
        self.assertIn('keep this sentence', self.tm('capture-pane', '-p', '-t', self.win))
        (self.root / 'fail').unlink()
        self.tm('send-keys', '-t', self.win, 'n')
        self.wait(lambda: self.opt('@park_relay') and not self.opt('@park_held'))
        args = json.loads((self.root / 'argv').read_text().splitlines()[-1])
        self.assertEqual(args[-1], 'keep this sentence')
        self.assertNotIn('--resume', args)
        self.assertEqual(self.opt('@fleet_id'), self.fid)

    def narrow_hint(self, language, hint):
        self.env['FLEET_UI_LANG'] = language
        self.env['FLEET_PARK_HINT'] = '1'   # the old footer, on request (task EQBE)
        self.fake()
        self.tm('set-option', '-w', '-t', self.win, 'window-size', 'manual')
        self.tm('resize-window', '-t', self.win, '-x', '39', '-y', '24')
        with patch.dict(os.environ, self.env):
            self.assertTrue(gate.park(self.fid)['ok'])
        rows = self.tm('capture-pane', '-p', '-N', '-t', self.win).splitlines()
        # -N keeps the space before a wrapped wide character, plus tmux's
        # physical-cell padding; compare the visible words with that padding folded.
        self.assertEqual(' '.join(''.join(rows[-2:]).split()), hint)

    def test_narrow_english_hint_wraps(self):
        self.narrow_hint('en', '· parked · just type — Enter resumes it (~2 s)')

    def test_narrow_chinese_hint_wraps(self):
        self.narrow_hint('zh', '· 已停放 · 直接打字，回车即接回（约 2 秒）')

    def test_keyboard_retry_preserves_paste_and_literal_keys(self):
        self.fake()
        with patch.dict(os.environ, self.env):
            self.assertTrue(gate.park(self.fid)['ok'])
        (self.root / 'fail').touch()
        sentence = 'new question: r n q 中文\nsecond line\n'
        self.tm('send-keys', '-t', self.win, '-l', '\x1b[200~' + sentence + '\x1b[201~')
        self.tm('send-keys', '-t', self.win, 'Enter')
        self.wait(lambda: '接回失败' in self.tm('capture-pane', '-p', '-t', self.win))
        (self.root / 'fail').unlink()
        self.tm('send-keys', '-t', self.win, 'Enter')
        self.wait(lambda: self.opt('@park_relay') and not self.opt('@park_held'))
        args = json.loads((self.root / 'argv').read_text().splitlines()[-1])
        self.assertEqual(args[-1], sentence)
        self.assertIn(self.sid, args)

    def test_unknown_rss_clears_previous_sample_and_census_stays_unknown(self):
        import fleet_park_metrics as metrics
        census, summarize = metrics.census, metrics.summarize
        self.fake()
        self.set('@park_saved_mb', '999')
        with patch.dict(os.environ, self.env), patch.object(gate, 'park_saved_mb', return_value=None):
            result = gate.park(self.fid)
        self.assertTrue(result.get('ok'), result)
        self.assertFalse(self.opt('@park_saved_mb'), 'old RSS was presented as this park sample')
        rows = [json.loads(l) for l in (self.root / 'conf/logs/park.ndjson').read_text().splitlines()]
        self.assertIsNone(rows[-1]['rss_mb'])
        self.assertFalse(self.opt('@park_state'))
        # Replay the <=3.4 command boundary as well as this host's native one.
        command = metrics.command
        def escaped_rows(args):
            raw = command(args)
            return raw.replace('\x1f', r'\037') if 'list-windows' in args else raw
        for reader in (command, escaped_rows):
            with patch.dict(os.environ, self.env), patch.object(metrics, 'command', reader):
                readings = census(self.label, 'test', self.root / 'conf/global')
            self.assertIn(self.win, readings, readings)
            observed = readings[self.win]
            self.assertEqual(observed['state'], 'parked')
            self.assertIsNone(observed['saved_mb'])
            self.assertIsNone(summarize([{'state':'done', 'park':observed}])['parked_saved_mb'])

    def test_draft_and_background_and_legacy_hold(self):
        self.fake()
        with patch.dict(os.environ, self.env):
            proof = Path(self.env['FLEET_GATE_PARK_PROBE_CMD'])
            proof.write_text('#!/bin/sh\necho \'{"ok":false,"why":"draft"}\'\n')
            self.assertEqual(gate.park(self.fid).get('why'), 'draft')
            proof.write_text('#!/bin/sh\necho \'{"ok":true}\'\n')
            with patch.dict(os.environ, FLEET_GATE_BG_CMD='true'):
                self.assertEqual(gate.park(self.fid).get('why'), 'bg')
            self.tm('set-option', '-wu', '-t', self.win, '@park_wrap_ver')
            self.assertEqual(gate.park(self.fid).get('why'), 'old_wrapper')
        self.assertFalse(self.opt('@parked'))
        self.assertTrue(self.opt('@park_relay'))

    def test_driver_parks_when_no_repo_is_hosted(self):
        self.fake()
        # Source is written before the timestamp in set-claude-state.sh. Wait
        # for the final stamp before aging it, or Linux can overwrite our clock.
        self.wait(lambda: self.opt('@claude_state_src') == '7501'
                  and self.opt('@claude_state_ts').isdigit())
        self.set('@claude_state_ts', str(int(time.time()) - 600))
        self.set('@norepo', '1')
        driver = self.root / 'driver'
        driver.mkdir()
        for file in BIN.iterdir():
            if file.is_file() and file.name != 'fleet-lib.sh':
                (driver / file.name).symlink_to(file)
        (driver / 'fleet-lib.sh').write_text(
            'fleet_load_conf() { :; }\n'
            'fleet_socket() { printf %s "' + self.label + '"; }\n'
            'fleet_repos() { :; }\n'
            'fleet_window_repo() { return 1; }\n')
        p = subprocess.run(['bash', str(driver / 'fleet-cleanup-idle.sh'), 'test'],
                           env=self.env, capture_output=True, text=True, timeout=15)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertTrue(self.opt('@park_held'), 'zero-repo fleet omitted parking: ' + p.stdout + p.stderr + ' state=' + self.opt('@claude_state') + ' ts=' + self.opt('@claude_state_ts') + ' why=' + self.opt('@reap_why'))

    def test_keyboard_bytes_after_proof_cancel_exit(self):
        self.fake()
        with patch.dict(os.environ, self.env):
            w = gate.window(self.fid)
            before = gate.relay_request(w, {'op':'status'})
            self.tm('send-keys', '-t', self.win, '-l', 'unsubmitted draft')
            self.wait(lambda: gate.relay_request(w, {'op':'status'}).get('generation') != before.get('generation'))
            result = gate.relay_request(w, {'op':'exit', 'generation':before['generation']})
        self.assertFalse(result['ok'], result)
        self.assertTrue(self.opt('@park_relay'), 'stale prompt proof stopped the assistant')
        self.assertFalse(self.opt('@parked'))

    def test_relay_recovers_from_an_exit_the_agent_ignored(self):
        # 5430 (2026-10-27): /exit was typed, a cron loop kept the agent alive, and
        # the relay answered status not-ok for good — unparkable forever.
        import socket as _socket
        relay_mod = module('park_relay_mod', 'fleet-status-7501.py')
        with patch.dict(os.environ, {'TMUX_PANE': ''}):
            control = relay_mod.ParkRelay(os.getpid())
        try:
            def ask(request):
                with _socket.socket(_socket.AF_UNIX) as c:
                    c.connect(control.path)
                    c.sendall((json.dumps(request) + '\n').encode())
                    control.serve(bytearray(), False)
                    return json.loads(c.recv(4096))
            first = ask({'op': 'status'})
            self.assertTrue(first['ok'])
            self.assertTrue(ask({'op': 'exit', 'generation': first['generation']})['ok'])
            self.assertFalse(ask({'op': 'status'})['ok'])          # still exiting
            control.exit_at -= relay_mod.EXIT_STALE_SECS + 1
            again = ask({'op': 'status'})
            self.assertTrue(again['ok'], again)
            self.assertNotEqual(again['generation'], first['generation'])
        finally:
            control.close()

    def test_probe_past_its_policy_still_parks_while_unreported(self):
        # 5432 (2026-10-27): done:1m passed, the reaper holds an unreported probe,
        # so the parker must not hand it there — else neither closes nor parks it.
        from types import SimpleNamespace
        args = SimpleNamespace(socket_name=self.label, session='test', window_repo=False, repo='', dry_run=False)
        r = reap.Cleaner(args)
        r.now = 1000
        snap = {'@park_wrap_ver':'1', '@parked':'', '@wrap_gone':'', 'pane_dead':'',
                '@claude_state':'done', '@agent_status':'', '@claude_state_ts':'600',
                '@fleet_id':'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee', '@loop':'', '@park_presence':'1',
                '@reap_policy':'done:1m', '@reap_origin':'probe', '@session_origin':''}
        with patch.dict(os.environ, self.env | {'FLEET_SESSION_PARK_IDLE_UNATTENDED':'1m'}), \
                patch.object(r, 'busy', return_value=False), \
                patch.object(r, 'tm', return_value=''), \
                patch.object(r, 'is_waiting', return_value=False), \
                patch.object(reap, 'run', return_value='{"ok":true}'):
            with patch.object(r, 'work_over', return_value=False):
                self.assertTrue(r.web_park('@1', snap))
            with patch.object(r, 'work_over', return_value=True):
                self.assertIsNone(r.web_park('@1', snap))          # the reaper closes it

    def test_all_origins_and_memory_oldest_eligible(self):
        # The reaper's real decision, independent of its close / GitHub roads.
        from types import SimpleNamespace
        args = SimpleNamespace(socket_name=self.label, session='test', window_repo=False, repo='', dry_run=False)
        r = reap.Cleaner(args)
        r.now = 1000
        snap = {'@park_wrap_ver':'1', '@parked':'', '@wrap_gone':'', 'pane_dead':'',
                '@claude_state':'done', '@agent_status':'', '@claude_state_ts':'900',
                '@fleet_id':'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee', '@loop':'', '@park_presence':'1',
                '@reap_policy':'keep'}  # every source may park even when explicitly kept
        with patch.dict(os.environ, self.env | {'FLEET_SESSION_PARK_IDLE_UNATTENDED':'1m'}), \
                patch.object(r, 'busy', return_value=False), \
                patch.object(r, 'tm', return_value=''), \
                patch.object(r, 'is_waiting', return_value=False), \
                patch.object(reap, 'run', return_value='{"ok":true}'):
            for origin in ('person','dispatched','member','driver','orchestrator','decide','probe','web'):
                self.assertTrue(r.web_park('@1', snap | {'@reap_origin':origin, '@session_origin':'web' if origin == 'web' else ''}), origin)


@unittest.skipUnless(shutil.which('tmux'), 'tmux absent')
class Lean(unittest.TestCase):
    """What a parked window costs while it waits, on Park's own fixture. A class of
    its own: these legs sit out real seconds (the page's 3 s hot window, the old
    5 s poll), and BREAK-IT `park-all-origins` holds class Park under a 60 s bound
    — `park-holds-procs` and `park-wake-unseen` hold these."""
    setUp, cleanup, tm, set, opt, fake, wait = (Park.setUp, Park.cleanup, Park.tm, Park.set, Park.opt,
                                                Park.fake, Park.wait)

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


class NativeReady(unittest.TestCase):
    def test_codex_wake_without_new_session_clock(self):
        from types import SimpleNamespace
        runtime = module('park_runtime', 'fleet-codex-runtime.py')
        with patch.object(runtime.subprocess, 'run', return_value=SimpleNamespace(stdout='\t\tmeta\n')):
            self.assertFalse(runtime.input_ready('%1'))
        with patch.object(runtime.subprocess, 'run', return_value=SimpleNamespace(stdout='\tthread-id\tmeta\n')), \
                patch.object(gate, 'wake_ready') as ready:
            self.assertTrue(runtime.input_ready('%1'))
            ready.assert_called_once_with('%1')


if __name__ == '__main__':
    unittest.main()
