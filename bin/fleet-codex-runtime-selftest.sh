#!/bin/bash
# Private Codex endpoint lifecycle, including SIGKILL of the supervising parent.
# All child processes are bounded fake agents; never a real Codex/model request.
set -euo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
# The inherited-group regression must never share the operator's process group.
python3 -c 'import os, sys; os.setsid(); exec(compile(sys.stdin.read(), "<stdin>", "exec"))' "$BIN" "$@" <<'PY'
import base64, hashlib, importlib.util, json, os, pathlib, signal, socket, struct, subprocess, sys, tempfile, threading, time, unittest
from unittest import mock

BIN = pathlib.Path(sys.argv[1])
sys.path.insert(0,str(BIN))
RUNTIME = BIN / 'fleet-codex-runtime.py'
spec = importlib.util.spec_from_file_location('runtime', RUNTIME)
runtime = importlib.util.module_from_spec(spec); spec.loader.exec_module(runtime)
spec = importlib.util.spec_from_file_location('rpc', BIN / 'fleet-codex-rpc.py')
rpc = importlib.util.module_from_spec(spec); spec.loader.exec_module(rpc)

# The one fake Codex (fleet_codex_fake_appserver.py, T585) as `codex`: it records
# server.json / client.json in RUNTIME_TEST, holds the client on --hold while its
# socket's directory stands, exits CLIENT_RC; FAIL_SCENARIO's server exits 9 unbound.
SCENARIO = dict(record='{env:RUNTIME_TEST}', server=dict(lifetime=30),
                client=dict(hold=dict(flag='--hold', secs=20), exit='{env:CLIENT_RC:0}'))

class GuardianGroupTests(unittest.TestCase):
    """Real bounded children; the private server exits before its helpers."""
    def run_guard(self, *, inherited=False, server_exits=False, signal_guard=False):
        import fleet_native_proc as proc
        with tempfile.TemporaryDirectory(prefix='codex-guard-group-', dir='/tmp') as temporary:
            root = pathlib.Path(temporary)
            directory = root / 'endpoint'; directory.mkdir()
            fixture = root / 'server.py'
            fixture.write_text('''import json, os, pathlib, signal, sys, time
sys.path.insert(0, sys.argv[1])
import fleet_native_proc as proc
root = pathlib.Path(sys.argv[2])
child = os.fork()
if child == 0:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    (root / 'child.json').write_text(json.dumps(proc.process(os.getpid())))
    time.sleep(30)
    os._exit(0)
(root / 'server.json').write_text(json.dumps(proc.process(os.getpid())))
while not (root / 'release').exists(): time.sleep(.01)
if sys.argv[3] == 'exit': sys.exit(0)
time.sleep(30)
''')
            read_fd, write_fd = os.pipe()
            guardian = sibling = None
            proofs = []
            try:
                # Inherited mode reproduces target_preflight: its caller and
                # sibling share a group that the guardian MUST NOT signal.
                sibling = subprocess.Popen([sys.executable, '-c',
                    'import pathlib,sys,time; pathlib.Path(sys.argv[1]).touch(); time.sleep(30)', str(root / 'sibling-ready')])
                deadline = time.monotonic() + 5
                while not (root / 'sibling-ready').exists():
                    self.assertIsNone(sibling.poll())
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(.01)
                sibling_proof = proc.process(sibling.pid)
                guardian = subprocess.Popen([sys.executable, str(RUNTIME), '--guard', str(read_fd),
                    str(directory), sys.executable, str(fixture), str(BIN), str(root),
                    'exit' if server_exits else 'hold'], pass_fds=(read_fd,),
                    start_new_session=not inherited, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                os.close(read_fd); read_fd = -1
                deadline = time.monotonic() + 5
                while not all((root / (name + '.json')).exists() for name in ('server', 'child')):
                    self.assertIsNone(guardian.poll(), 'guardian exited before starting fixture')
                    self.assertLess(time.monotonic(), deadline, 'fixture failed to start')
                    time.sleep(.02)
                proofs = [json.loads((root / (name + '.json')).read_text()) for name in ('server', 'child')]
                self.assertNotEqual(os.getpgid(proofs[0]['pid']), os.getpgrp())
                self.assertEqual(os.getpgid(proofs[0]['pid']), guardian.pid,
                                 'guardian must anchor the private server group')
                self.assertEqual(os.getsid(guardian.pid), guardian.pid)
                self.assertTrue(proc.same_process(sibling_proof))
                (root / 'release').touch()
                if signal_guard:
                    guardian.send_signal(signal.SIGTERM)
                elif not server_exits:
                    os.close(write_fd); write_fd = -1
                if server_exits:
                    deadline = time.monotonic() + 3
                    while proc.same_process(proofs[0]) and time.monotonic() < deadline:
                        time.sleep(.02)
                    self.assertFalse(proc.same_process(proofs[0]), 'fixture server did not exit first')
                    self.assertIsNone(guardian.poll(), 'anchor exited before its stubborn helper')
                guardian.wait(timeout=8)
                deadline = time.monotonic() + 1
                while any(proc.same_process(proof) for proof in proofs) and time.monotonic() < deadline:
                    time.sleep(.02)
                self.assertFalse(any(proc.same_process(proof) for proof in proofs),
                                 'private group helper survived its server/guardian')
                self.assertTrue(proc.same_process(sibling_proof), 'unrelated sibling was signalled')
                self.assertFalse(directory.exists())
            finally:
                if write_fd >= 0: os.close(write_fd)
                if read_fd >= 0: os.close(read_fd)
                # Exact fixture birth identities only; never a cached group ID
                # after the test guardian has been reaped, including on red.
                for proof in proofs:
                    if proc.same_process(proof):
                        try: os.kill(proof['pid'], signal.SIGKILL)
                        except ProcessLookupError: pass
                for process in (guardian, sibling):
                    if process is not None:
                        if process.poll() is None: process.kill()
                        process.wait(timeout=5)

    def test_server_exits_before_term_ignoring_helper(self):
        self.run_guard(server_exits=True)

    def test_preflight_inherited_group_never_signals_caller_or_sibling(self):
        self.run_guard(inherited=True, server_exits=True)

    def test_owner_pipe_eof_reaps_helpers_after_server_exits_on_term(self):
        self.run_guard()

    def test_guard_term_preserves_sibling_and_reaps_helpers(self):
        self.run_guard(signal_guard=True)

    def test_unowned_group_is_never_signalled(self):
        with mock.patch.object(runtime.os, 'getpgrp', return_value=-1), \
                mock.patch.object(runtime.os, 'killpg') as send:
            with self.assertRaisesRegex(RuntimeError, 'does not own'):
                runtime.stop_private_group(None, '/not-our-directory')
        send.assert_not_called()

    def test_session_isolation_failure_starts_nothing(self):
        with mock.patch.object(runtime.os, 'getsid', return_value=-1), \
                mock.patch.object(runtime.os, 'setsid', side_effect=PermissionError('fixture')), \
                mock.patch.object(runtime.os, 'killpg') as send, \
                mock.patch.object(runtime.subprocess, 'Popen') as launch:
            with self.assertRaises(PermissionError):
                runtime.guard(-1, '/not-our-directory', ['unused'])
        launch.assert_not_called()
        send.assert_not_called()

    def test_stalled_group_query_does_not_wait_unbounded(self):
        query = mock.Mock()
        query.communicate.side_effect = subprocess.TimeoutExpired('ps', .5)
        with mock.patch.object(runtime.subprocess, 'Popen', return_value=query):
            self.assertTrue(runtime.private_group_busy())
        self.assertEqual(query.communicate.call_args_list, [mock.call(timeout=.5), mock.call(timeout=.5)])
        query.kill.assert_called_once_with()
        query.stdout.close.assert_called_once_with()

class TargetPreflightTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(prefix='target-runtime-', dir='/tmp')
        self.addCleanup(self.tmp.cleanup)
        self.root=pathlib.Path(self.tmp.name)
        self.release=self.root/'release'
        self.managed=self.release/'tools/bin/codex'
        self.managed.parent.mkdir(parents=True)
        self.managed.write_text('#!'+sys.executable+'\nimport sys\n'
            'if sys.argv[1:]==["--version"]:\n print("codex-cli 0.162.1");sys.exit(0)\n'
            'import os,json\nif os.environ.get("PROBE_ENV_OUTPUT"):\n'
            ' with open(os.environ["PROBE_ENV_OUTPUT"],"w") as out:\n'
            '  json.dump({"home":os.environ["CODEX_HOME"],"auth_present":"OPENAI_API_KEY" in os.environ},out)\n'
            +(BIN/'fleet_codex_fake_appserver.py').read_text())
        self.managed.chmod(0o755)
        self.scenario=self.root/'scenario.json'

    def probe(self, version='0.162.1', scenario=None, **kwargs):
        (self.root/'record').mkdir(exist_ok=True)
        self.scenario.write_text(json.dumps(dict(version=version, record=str(self.root/'record'), **(scenario or {}))))
        with mock.patch.dict(os.environ, FLEET_FAKE_CODEX_SCRIPT=str(self.scenario),
                             PROBE_ENV_OUTPUT=str(self.root/'probe-env.json'),OPENAI_API_KEY='invalid-fixture-key'):
            return runtime.target_preflight(root=self.release, **kwargs)

    def test_initialize_uses_managed_binary_and_never_starts_a_thread(self):
        result=self.probe(scenario={'answers': {'config/read': {'config': {'model': 'fixture-private-value'}}}})
        self.assertNotIn('fixture-private-value', json.dumps(result))
        self.assertEqual(result['binary'], str(self.managed.resolve()))
        self.assertIn('/0.162.1 ', result['initialize']['userAgent'])
        server=json.loads((self.root/'record/server.json').read_text())
        with self.assertRaises(ProcessLookupError): os.kill(server['pid'],0)
        calls=[json.loads(x) for x in (self.root/'record/requests.log').read_text().splitlines()]
        self.assertEqual([x['method'] for x in calls], ['initialize', 'config/read'])
        self.assertFalse(pathlib.Path(server['path']).parent.exists())
        env=json.loads((self.root/'probe-env.json').read_text())
        self.assertFalse(env['auth_present'])
        self.assertFalse(pathlib.Path(env['home']).exists())

    def test_config_read_must_work_before_transfer(self):
        failure = 'Failed to synchronize managed preferences'
        with self.assertRaisesRegex(ValueError, failure):
            self.probe(scenario={'errors': {'config/read': failure}})
        with self.assertRaisesRegex(ValueError, 'invalid response'):
            self.probe(scenario={'answers': {'config/read': {}}})
        with self.assertRaisesRegex(ValueError, '^target Codex config/read failed; source retained$'):
            self.probe(scenario={'errors': {'config/read': 'private settings'}})

    def test_stalled_config_read_closes_the_private_server(self):
        started = time.monotonic()
        with self.assertRaisesRegex(runtime.TargetConfigError, 'config/read timed out; source retained'):
            self.probe(timeout=1.5, scenario={'delay': {'config/read': 30}})
        self.assertLess(time.monotonic() - started, 4)
        server = json.loads((self.root/'record/server.json').read_text())
        with self.assertRaises(ProcessLookupError): os.kill(server['pid'], 0)
        self.assertFalse(pathlib.Path(server['path']).parent.exists())

    def test_old_and_unknown_initialize_refuse_even_with_new_version_banner(self):
        self.assertIn('0.162.1',subprocess.check_output([str(self.managed),'--version'],text=True))
        for version in ('0.154.0', 'unknown'):
            with self.subTest(version=version), self.assertRaisesRegex(ValueError, 'capability'):
                self.probe(version)
        with mock.patch('fleet_session_gate.CODEX_MIN',(0,163)), self.assertRaisesRegex(ValueError,'capability'):
            self.probe()

    def test_stalled_runtime_is_bounded_and_reaped(self):
        self.managed.write_text('#!'+sys.executable+'\nimport time\ntime.sleep(30)\n')
        started=time.monotonic()
        with self.assertRaisesRegex(ValueError, 'initialize'):
            self.probe(timeout=.3)
        self.assertLess(time.monotonic()-started, 2)

    def test_no_release_tool_uses_path_and_missing_binary_refuses(self):
        self.managed.unlink()
        with mock.patch.dict(os.environ, PATH=str(self.root)):
            with self.assertRaisesRegex(ValueError, 'binary'):
                self.probe()
            fallback=self.root/'codex'
            fallback.write_text('#!'+sys.executable+'\n'+(BIN/'fleet_codex_fake_appserver.py').read_text())
            fallback.chmod(0o755)
            self.assertEqual(self.probe()['binary'],str(fallback.resolve()))


class RuntimeTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(prefix='codex-runtime-test-')
        self.root=pathlib.Path(self.tmp.name)
        fake=self.root/'codex'; fake.write_text('#!'+sys.executable+'\n'+(BIN/'fleet_codex_fake_appserver.py').read_text());fake.chmod(0o755)
        (self.root/'scenario.json').write_text(json.dumps(SCENARIO))
        (self.root/'fail.json').write_text(json.dumps(dict(SCENARIO,server=dict(exit=9))))
        self.env=dict(os.environ,PATH=str(self.root)+':'+os.environ['PATH'],RUNTIME_TEST=str(self.root),
                      FLEET_FAKE_CODEX_SCRIPT=str(self.root/'scenario.json'))

    def tearDown(self):
        self.tmp.cleanup()

    def run_cli(self,*args,**env):
        return subprocess.run([sys.executable,str(RUNTIME),'--',*args],env=dict(self.env,**env),capture_output=True,text=True,timeout=20)

    def metadata(self,kind):
        return json.loads((self.root/(kind+'.json')).read_text())

    def test_config_and_endpoint_same_on_both_sides(self):
        result=self.run_cli('-c','hooks.Stop=[]','--enable','hooks','-m','fixture','hello')
        self.assertEqual(result.returncode,0,result.stderr)
        server,client=self.metadata('server'),self.metadata('client')
        self.assertEqual(server['remote'],client['remote'])
        self.assertEqual(client['argv'][:2],['--remote',server['remote']])
        self.assertEqual(client['argv'][-1],'hello')
        self.assertEqual(server['argv'][:4],['-c','hooks.Stop=[]','--enable','hooks'])
        self.assertNotIn('-m',server['argv'])
        self.assertFalse(pathlib.Path(server['path']).parent.exists())

    def test_failed_client_preserves_exit(self):
        result=self.run_cli('hello',CLIENT_RC='42')
        self.assertEqual(result.returncode,42,result.stderr)
        self.assertFalse(pathlib.Path(self.metadata('server')['path']).parent.exists())

    def test_direct_startup_explains_only_known_config_error(self):
        for code, message, reported in (
                ('1', 'private detail: Failed to synchronize managed preferences', True),
                ('1', 'private detail: other config error', False),
                ('0', 'private detail: Failed to synchronize managed preferences', False)):
            with self.subTest(code=code, message=message):
                (self.root/'scenario.json').write_text(json.dumps(dict(SCENARIO, errors={'config/read': message})))
                record = self.root/'requests.log'
                record.unlink(missing_ok=True)
                result = self.run_cli('hello', CLIENT_RC=code)
                self.assertEqual(result.returncode, int(code), result.stderr)
                self.assertEqual(runtime.MANAGED_PREFS_ERROR in result.stderr, reported)
                self.assertNotIn('private detail', result.stderr + result.stdout)
                if code == '0':
                    self.assertFalse(record.exists() and 'config/read' in record.read_text())
                self.assertFalse(pathlib.Path(self.metadata('server')['path']).parent.exists())

    def test_runtime_closes_event_monitor_on_client_exit(self):
        copied=self.root/'fleet-codex-runtime.py'
        copied.write_text(RUNTIME.read_text())
        (self.root/'fleet-codex-attention.py').write_text(
            'import os,pathlib\n'
            'class Monitor:\n'
            ' def __init__(self,remote,env): pass\n'
            ' def tick(self): pass\n'
            ' def close(self):\n'
            '  pathlib.Path(os.environ["RUNTIME_TEST"],"monitor-closed").write_text("closed")\n'
            '  pathlib.Path(os.environ["RUNTIME_TEST"],"meter-linked").write_text(str(hasattr(self,"meter")))\n')
        (self.root/'fleet-codex-session.py').write_text(
            'class Meter:\n'
            ' def __init__(self,env): pass\n'
            ' def tick(self): pass\n')
        for code,pilot in (('0',''),('42','0'),('0','1'),('42','1')):
            marker=self.root/'monitor-closed'
            if marker.exists(): marker.unlink()
            result=subprocess.run([sys.executable,str(copied),'--','hello'],
                                  env=dict(self.env,CLIENT_RC=code,FLEET_CODEX_NATIVE_USAGE=pilot),capture_output=True,text=True,timeout=20)
            self.assertEqual(result.returncode,int(code),result.stderr)
            self.assertEqual(marker.read_text(),'closed')
            self.assertEqual((self.root/'meter-linked').read_text(),str(pilot=='1'))
            self.assertFalse(pathlib.Path(self.metadata('server')['path']).parent.exists())

    def test_native_worktree_refused_before_runtime_setup(self):
        prepare = mock.Mock()
        with mock.patch.object(runtime.tempfile, 'mkdtemp') as allocate, \
                mock.patch.object(runtime.subprocess, 'Popen') as spawn:
            with self.assertRaisesRegex(ValueError, 'native --worktree requires a local Codex session'):
                runtime.run(['--worktree', 'hello'], prepare=prepare)
        prepare.assert_not_called()
        allocate.assert_not_called()
        spawn.assert_not_called()

    def test_native_worktree_cli_refusal_leaves_no_children(self):
        result = self.run_cli('--worktree', 'hello')
        self.assertEqual(result.returncode, 1)
        self.assertIn('native --worktree requires a local Codex session', result.stderr)
        self.assertFalse((self.root / 'server.json').exists())
        self.assertFalse((self.root / 'client.json').exists())

    def test_literal_flags_after_separator_do_not_select_runtime(self):
        for literal in ('--worktree', '--no-daemon'):
            with self.subTest(literal=literal):
                result = self.run_cli('--', literal)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.metadata('client')['argv'][-2:], ['--', literal])
                self.assertFalse(pathlib.Path(self.metadata('server')['path']).parent.exists())

    def test_explicit_embedded_path_remains_unmodified(self):
        with mock.patch.dict(os.environ, {'FLEET_CODEX_SUBSCRIPTION': ''}), \
                mock.patch.object(runtime.subprocess, 'call', return_value=7) as launch:
            self.assertEqual(runtime.run(['--no-daemon', '--worktree']), 7)
        launch.assert_called_once_with(['codex', '--no-daemon', '--worktree'])

    def test_pinned_subscription_cannot_bypass_private_verification(self):
        with mock.patch.dict(os.environ, {'FLEET_CODEX_SUBSCRIPTION': 'fixture'}), \
                mock.patch.object(runtime.subprocess, 'call') as launch:
            with self.assertRaisesRegex(ValueError, 'pinned subscription requires the verified private runtime'):
                runtime.run(['--no-daemon', '--worktree'])
        launch.assert_not_called()

    def test_startup_failure_does_not_launch_client(self):
        result=self.run_cli('hello',FLEET_FAKE_CODEX_SCRIPT=str(self.root/'fail.json'))
        self.assertEqual(result.returncode,1)
        self.assertFalse((self.root/'client.json').exists())
        self.assertFalse(pathlib.Path(self.metadata('server')['path']).parent.exists())

    def test_killed_supervisor_cannot_leak_server(self):
        process=subprocess.Popen([sys.executable,str(RUNTIME),'--','--hold'],env=self.env,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        try:
            end=time.monotonic()+8
            while not (self.root/'client.json').exists() and time.monotonic()<end:
                self.assertIsNone(process.poll());time.sleep(.05)
            self.assertTrue((self.root/'client.json').exists())
            server=self.metadata('server')
            process.kill();process.wait(timeout=3)
            end=time.monotonic()+8
            while pathlib.Path(server['path']).parent.exists() and time.monotonic()<end:time.sleep(.05)
            self.assertFalse(pathlib.Path(server['path']).parent.exists(),'guardian must remove its owned endpoint on pipe EOF')
            with self.assertRaises(ProcessLookupError):os.kill(server['pid'],0)
        finally:
            if process.poll() is None:process.terminate();process.wait(timeout=10)

    def test_signal_exit_is_not_a_normal_close(self):
        process=subprocess.Popen([sys.executable,str(RUNTIME),'--','--hold'],env=self.env,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        try:
            end=time.monotonic()+8
            while not (self.root/'client.json').exists() and time.monotonic()<end:time.sleep(.05)
            self.assertTrue((self.root/'client.json').exists())
            process.send_signal(signal.SIGTERM)
            self.assertEqual(process.wait(timeout=10),143)
            self.assertFalse(pathlib.Path(self.metadata('server')['path']).parent.exists())
        finally:
            if process.poll() is None:process.kill();process.wait()

    def test_profile_and_cli_precedence(self):
        try:import tomllib
        except ImportError:self.skipTest('profile parser requires Python 3.11')
        (self.root/'work.config.toml').write_text('model="profile-model"\n[mcp_servers.fixture]\ncommand="fixture-command"\n')
        result=self.run_cli('-p','work','-c','model="override-model"','hello',CODEX_HOME=str(self.root))
        self.assertEqual(result.returncode,0,result.stderr)
        args=self.metadata('server')['argv']
        self.assertLess(args.index('model="profile-model"'),args.index('model="override-model"'))
        self.assertTrue(any('fixture-command' in a for a in args))

    def test_rpc_event_poll_handles_idle_ping_fragments_and_disconnect(self):
        connection,peer=socket.socketpair()
        client=rpc.Client.__new__(rpc.Client)
        client.socket=connection
        client.deadline=time.monotonic()+1
        try:
            self.assertIsNone(client.receive(nonblocking=True))
            peer.sendall(b'\x89\x00')
            self.assertIsNone(client.receive(nonblocking=True))
            self.assertEqual(peer.recv(6)[0]&15,10)
            peer.sendall(b'\x01\x00\x80\x02{}')
            self.assertEqual(client.receive(nonblocking=True),{})
            peer.close()
            with self.assertRaises(EOFError):client.receive(nonblocking=True)
        finally:
            client.close();peer.close()

    def test_rpc_partial_event_is_not_an_idle_connection(self):
        connection,peer=socket.socketpair()
        client=rpc.Client.__new__(rpc.Client)
        client.socket=connection
        client.deadline=time.monotonic()+.02
        try:
            peer.sendall(b'\x81')
            with self.assertRaises(TimeoutError):client.receive(nonblocking=True)
        finally:
            client.close();peer.close()

    def test_full_history_can_exceed_four_mib_without_widening_next_call(self):
        connection,peer=socket.socketpair()
        client=rpc.Client.__new__(rpc.Client)
        client.socket=connection;client.timeout=5;client.sequence=0;client.events=[];client.remote=''
        text='x'*(5*1024*1024)
        payload=json.dumps({'id':1,'result':{'thread':{'turns':[{'text':text}]}}}).encode()
        errors=[]
        def serve():
            try:
                peer.settimeout(5)
                def read(n):
                    data=b''
                    while len(data)<n:
                        part=peer.recv(n-len(data))
                        if not part:raise EOFError('client closed')
                        data+=part
                    return data
                def request():
                    _,second=read(2);size=second&127
                    if size==126:size=struct.unpack('!H',read(2))[0]
                    elif size==127:size=struct.unpack('!Q',read(8))[0]
                    if second&128:read(4)
                    read(size)
                request()
                peer.sendall(b'\x81\x7f'+struct.pack('!Q',len(payload))+payload)
                request()  # metadata-only read must regain the normal cap
                peer.sendall(b'\x81\x7f'+struct.pack('!Q',len(payload)))
            except Exception as exc:errors.append(exc)
        thread=threading.Thread(target=serve);thread.start()
        try:
            result=client.call('thread/read',{'threadId':'large','includeTurns':True})
            self.assertEqual(result['thread']['turns'][0]['text'],text)
            with self.assertRaisesRegex(ValueError,'exceeds 4 MiB'):
                client.call('thread/read',{'threadId':'large','includeTurns':False})
        finally:
            client.close();thread.join(timeout=6);peer.close()
        self.assertFalse(thread.is_alive());self.assertEqual(errors,[])

    def test_history_cap_rejects_oversized_and_fragmented_messages_before_body(self):
        for fragmented in (False,True):
            with self.subTest(fragmented=fragmented):
                connection,peer=socket.socketpair()
                client=rpc.Client.__new__(rpc.Client)
                client.socket=connection;client.deadline=time.monotonic()+1
                try:
                    if fragmented:peer.sendall(b'\x01\x04null')
                    size=rpc.HISTORY_BYTES+(1 if not fragmented else -3)
                    peer.sendall(bytes([0x80 if fragmented else 0x81,0x7f])+struct.pack('!Q',size))
                    with self.assertRaisesRegex(ValueError,'exceeds 64 MiB'):
                        client.receive(max_bytes=rpc.HISTORY_BYTES)
                finally:
                    client.close();peer.close()

    def test_rpc_unix_websocket_frames_and_errors(self):
        path=str(self.root/'rpc.sock')
        listener=socket.socket(socket.AF_UNIX);listener.bind(path);listener.listen(1);listener.settimeout(3)
        errors=[]
        def serve():
            try:
                conn,_=listener.accept();conn.settimeout(3)
                def read(n):
                    b=b''
                    while len(b)<n:
                        part=conn.recv(n-len(b))
                        if not part:raise EOFError()
                        b+=part
                    return b
                headers=b''
                while not headers.endswith(b'\r\n\r\n'):headers+=read(1)
                key=[line.split(b': ',1)[1] for line in headers.split(b'\r\n') if line.startswith(b'Sec-WebSocket-Key:')][0]
                accept=base64.b64encode(hashlib.sha1(key+b'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest())
                conn.sendall(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: '+accept+b'\r\n\r\n')
                def receive():
                    first,second=read(2);n=second&127
                    if n==126:n=struct.unpack('!H',read(2))[0]
                    elif n==127:n=struct.unpack('!Q',read(8))[0]
                    self.assertTrue(second&128,'client messages must be masked')
                    mask=read(4);body=read(n);body=bytes(x^mask[i%4] for i,x in enumerate(body))
                    return first&15,body
                def frame(body,op=129):
                    head=bytes([op,len(body)]) if len(body)<126 else bytes([op,126])+struct.pack('!H',len(body))
                    conn.sendall(head+body)
                _,body=receive();req=json.loads(body)
                self.assertEqual(req['method'],'initialize')
                frame(json.dumps({'id':req['id'],'result':{}}).encode())
                receive() # initialized
                _,body=receive();req=json.loads(body)
                self.assertEqual(len(req['params']['text']),70000) # 64-bit client frame
                frame(b'ping',137)
                frame(b'{"method":"notice","params":{}}')
                body=json.dumps({'id':req['id'],'result':{'text':'reply'*1000}}).encode()
                frame(body[:200],1);frame(body[200:],128) # fragmented text
                op,_=receive();self.assertEqual(op,10) # pong
                _,body=receive();req=json.loads(body)
                frame(json.dumps({'id':req['id'],'error':{'message':'fixture refusal'}}).encode())
                conn.close()
            except Exception as exc:errors.append(exc)
        thread=threading.Thread(target=serve,daemon=True);thread.start()
        client=None
        try:
            client=rpc.Client('unix://'+path,timeout=3)
            self.assertEqual(client.call('echo',{'text':'x'*70000})['text'],'reply'*1000)
            with self.assertRaisesRegex(ValueError,'fixture refusal'):client.call('error',{})
        finally:
            if client:client.close()
            listener.close();thread.join(4)
        self.assertFalse(thread.is_alive())
        self.assertEqual(errors,[])

class PretrustTests(unittest.TestCase):
    """issue #4728: a remote resume stops on «Hooks need review» — the launcher's
    own hooks (session flags, plugins) are trusted before the TUI connects; a
    person's user / project hook and a managed one are never touched."""
    def fake(self, hooks):
        calls = []
        class Client:
            def __init__(self, remote, timeout=10): calls.append(('open', remote))
            def call(self, method, params):
                calls.append((method, params))
                return {'data': [{'cwd': '/w', 'hooks': hooks, 'errors': [], 'warnings': []}]} if method == 'hooks/list' else {}
            def close(self): calls.append(('close',))
        return Client, calls
    def hook(self, key, source, status, managed=False):
        return {'key': key, 'source': source, 'trustStatus': status, 'isManaged': managed, 'currentHash': 'sha256:' + key}
    def test_trusts_only_the_launchers_hooks(self):
        Client, calls = self.fake([self.hook('a', 'sessionFlags', 'untrusted'), self.hook('b', 'plugin', 'modified'),
                                   self.hook('c', 'user', 'untrusted'), self.hook('d', 'project', 'modified'),
                                   self.hook('e', 'sessionFlags', 'managed', True), self.hook('f', 'sessionFlags', 'trusted')])
        self.assertEqual(runtime.trust_launch_hooks('unix:///x/s', '/w', rpc_client=Client), 2)
        self.assertEqual(calls[1], ('hooks/list', {'cwds': ['/w']}))
        self.assertEqual(calls[2], ('config/value/write', {'keyPath': 'hooks.state', 'mergeStrategy': 'upsert',
                                    'value': {'a': {'trusted_hash': 'sha256:a'}, 'b': {'trusted_hash': 'sha256:b'}}}))
        self.assertEqual(calls[-1], ('close',))
    def test_nothing_to_trust_writes_nothing(self):
        Client, calls = self.fake([self.hook('c', 'user', 'untrusted'), self.hook('f', 'plugin', 'trusted')])
        self.assertEqual(runtime.trust_launch_hooks('unix:///x/s', '/w', rpc_client=Client), 0)
        self.assertNotIn('config/value/write', [c[0] for c in calls])
    def test_run_pretrusts_only_with_the_bypass_flag(self):
        src = RUNTIME.read_text()
        self.assertIn("'--dangerously-bypass-hook-trust' in options", src)
        self.assertLess(src.index('trust_launch_hooks(remote'), src.index('client = subprocess.Popen(command'))

class LaunchWitnessRetiredTests(unittest.TestCase):
    """EPIC T497 C8: the runtime witnesses no launch receipt any more (T485's
    witness served the retired launch proof); nothing reads FLEET_LAUNCH_CONTEXT."""
    def test_no_launch_witness(self):
        src = RUNTIME.read_text()
        self.assertNotIn('LaunchWitness', src)
        self.assertNotIn('FLEET_LAUNCH_CONTEXT', src)

unittest.main(argv=['codex-runtime']+sys.argv[2:],verbosity=2)
PY
