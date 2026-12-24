#!/usr/bin/env python3
# Native startup policy and unused-TUI readiness, without MCP/model requests.
# selftest-entry  (run-selftests.sh runs this file by its shebang; T525)
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

BIN = Path(__file__).absolute().parent


class PolicyTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='codex-policy-'); self.addCleanup(temp.cleanup)
        self.root = Path(temp.name); install = self.root / 'install'; self.bin = install / 'bin'; self.bin.mkdir(parents=True)
        for name in ('fleet-claude.sh', 'fleet-codex.sh', 'fleet-launch-lib.sh', 'fleet-agent-adapter.sh', 'fleet_agent_adapter.py', 'fleet-lib.sh', 'fleet-client-core.sh', 'fleet-codex-policy.py', 'fleet-codex-runtime.py', 'fleet-hooks-emit.sh'):
            shutil.copy2(BIN / name, self.bin / name)
        shutil.copytree(BIN.parent / 'hooks', install / 'hooks')
        fake = self.root / 'fake'; fake.mkdir(); self.home = self.root / "account home's directory"; self.home.mkdir()
        codex = fake / 'codex'
        codex.write_text('''#!/usr/bin/env python3
import json,os,pathlib,sys
root=pathlib.Path(os.environ['TEST_ROOT']);args=sys.argv[1:]
if 'mcp' in args:
 (root/'enumerated.json').write_text(json.dumps(args))
 if os.environ.get('ENUM_FAIL'):sys.exit(1)
 print(json.dumps([{'name':'legacy','transport':{'type':'stdio','command':'fixture-server','env':{'TOKEN':'secret-fixture'}}},{'name':'other.server','transport':{'type':'streamable_http','url':'https://example.invalid/mcp','http_headers':{'Authorization':'secret-fixture'}}}]))
else:
 (root/'launched.json').write_text(json.dumps({'args':args,'home':os.environ.get('CODEX_HOME')}))
'''); codex.chmod(0o755)
        self.env = dict(os.environ, PATH=str(fake)+':'+os.environ['PATH'], HOME=str(self.root),
                        FLEET_CONF_DIR=str(self.root/'conf'), TEST_ROOT=str(self.root), FLEET_CODEX_HOME=str(self.home),
                        FLEET_CRED_PROXY='0', FLEET_SKIP_GLOBAL_CONF='1')
        for key in ('TMUX', 'TMUX_PANE', 'FLEET_LOOP_SPEC', 'CODEX_HOME', 'FLEET_CRED_SID'):
            self.env.pop(key, None)

    def launch(self, *args, **settings):
        return subprocess.run(['bash', str(self.bin/'fleet-codex.sh'), *args],
                              env=dict(self.env, **settings), text=True, capture_output=True)

    def test_live_hook_paths_survive_retired_release_removal(self):
        # Execute an emitted harmless hook after a real release switch/removal.
        marker = self.bin / 'fixture-hook.sh'
        marker.write_text('printf "replacement hook works\\n"\n')
        source = self.bin.parent / 'hooks/settings-hooks.json'
        table = json.loads(source.read_text())
        table['hooks']['SessionStart'].append({'hooks': [{
            'type': 'command', 'command': 'sh ~/.claude/fleet/bin/fixture-hook.sh'}]})
        source.write_text(json.dumps(table))
        live = self.root / '.claude/fleet'
        live.parent.mkdir()
        live.symlink_to(self.bin.parent, target_is_directory=True)
        p = self.launch('seed', FLEET_MCP_CONFIG='none')
        self.assertEqual(p.returncode, 0, p.stderr)
        args = json.loads((self.root/'launched.json').read_text())['args']
        hooks = [x for x in args if x.startswith('hooks.')]
        self.assertTrue(hooks)
        self.assertTrue(all(str(live) in x for x in hooks))
        self.assertFalse(any(str(self.bin.parent) in x for x in hooks))
        commands = [json.loads(x) for h in hooks
                    for x in re.findall(r'command=("(?:[^"\\]|\\.)*")', h)]
        command = next(c for c in commands if 'fixture-hook.sh' in c)
        # A new release keeps the entrypoints, then the old release disappears.
        next_release = self.root / 'next release'
        shutil.copytree(self.bin.parent, next_release)
        live.unlink(); live.symlink_to(next_release, target_is_directory=True)
        shutil.rmtree(self.bin.parent)
        ran = subprocess.run(['sh', '-c', command], env=self.env, text=True, capture_output=True)
        self.assertEqual(ran.returncode, 0, ran.stderr)
        self.assertEqual(ran.stdout, 'replacement hook works\n')

    def test_checkout_hooks_do_not_use_an_unrelated_live_install(self):
        live = self.root / '.claude/fleet'
        live.mkdir(parents=True)
        p = self.launch('seed', FLEET_MCP_CONFIG='none')
        self.assertEqual(p.returncode, 0, p.stderr)
        args = json.loads((self.root/'launched.json').read_text())['args']
        hooks = [x for x in args if x.startswith('hooks.')]
        self.assertTrue(hooks)
        self.assertTrue(all(str(self.bin.parent) in x for x in hooks))

    def test_none_is_strict_and_subagents_use_native_keys(self):
        p = self.launch('seed', FLEET_MCP_CONFIG='none', FLEET_CODEX_SUBAGENT_MODEL='native-model', FLEET_CODEX_SUBAGENT_EFFORT='high')
        self.assertEqual(p.returncode, 0, p.stderr)
        result = json.loads((self.root/'launched.json').read_text()); args = result['args']
        self.assertEqual(result['home'], str(self.home))
        for value in ('features.apps=false', 'agents.default_subagent_model="native-model"',
                      'agents.default_subagent_reasoning_effort="high"'):
            self.assertIn(value, args)
        self.assertIn('mcp_servers={"legacy"={"command"="fixture-server","enabled"=false},"other.server"={"url"="https://example.invalid/mcp","enabled"=false}}', args)
        self.assertNotIn('secret-fixture', '\n'.join(args))
        self.assertEqual(args[-1], 'seed'); self.assertNotIn('--mcp-config', args)

    def test_shipped_worker_set_inherited_by_codex(self):
        # issue #1078 + #1185: FLEET_MCP_CONFIG -> the shipped conf/mcp-worker.json,
        # with no Codex-specific key, must trim a Codex worker to the fleet server only:
        # every other enumerated server disabled, apps + skill MCP installs closed.
        path = BIN.parent / 'conf' / 'mcp-worker.json'
        self.assertTrue(path.is_file(), path)
        p = self.launch('seed', FLEET_MCP_CONFIG=str(path))
        self.assertEqual(p.returncode, 0, p.stderr)
        args = json.loads((self.root/'launched.json').read_text())['args']
        self.assertIn('features.apps=false', args)
        self.assertIn('features.skill_mcp_dependency_install=false', args)
        policy = next(x for x in args if x.startswith('mcp_servers='))
        self.assertIn('"legacy"={"command"="fixture-server","enabled"=false}', policy)
        self.assertIn('"other.server"={"url"="https://example.invalid/mcp","enabled"=false}', policy)
        self.assertIn('"fleet"={"command"="bash"', policy)                  # issue #1807
        self.assertIn('fleet-mcp.py', policy)
        self.assertEqual(args[-1], 'seed'); self.assertNotIn('--mcp-config', args)

    def test_task_list_keeps_only_the_named(self):
        # FLEET_MCP_ONLY (a scheduled task's list): over the fleet's own allowlist; a
        # named server keeps the login's own configuration, an unknown one is said
        p = self.launch('seed', FLEET_MCP_ONLY='legacy,absent', FLEET_MCP_CONFIG='none')
        self.assertEqual(p.returncode, 0, p.stderr)
        args = json.loads((self.root/'launched.json').read_text())['args']
        self.assertEqual([x for x in args if x.startswith('mcp_servers')],
                         ['mcp_servers={"other.server"={"url"="https://example.invalid/mcp","enabled"=false}}'])
        self.assertFalse(any('#have' in x for x in args)); self.assertEqual(args[-1], 'seed')
        self.assertIn('MCP list — not configured on this login, skipped: absent\n', p.stderr)
        p = self.launch('seed', FLEET_MCP_ONLY='none')
        self.assertIn('"legacy"={"command"="fixture-server","enabled"=false}', (self.root/'launched.json').read_text().replace('\\"', '"'))
        self.assertNotIn('MCP list', p.stderr)

    def test_task_list_that_cannot_be_applied_still_launches(self):
        p = self.launch('seed', FLEET_MCP_ONLY='legacy', ENUM_FAIL='1')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertFalse(any(x.startswith('mcp_servers') for x in json.loads((self.root/'launched.json').read_text())['args']))
        self.assertIn('every configured server starts', p.stderr)

    def test_shared_allowlist_and_explicit_caller_override(self):
        value = json.dumps({'mcpServers': {'docs': {'type': 'http', 'url': 'https://example.invalid/mcp', 'headers': {'X-Test': 'fixture'}}}})
        override = 'mcp_servers.legacy.enabled=true'
        p = self.launch('-c', override, 'seed', FLEET_MCP_CONFIG=value)
        self.assertEqual(p.returncode, 0, p.stderr)
        args = json.loads((self.root/'launched.json').read_text())['args']
        policy = next(x for x in args if x.startswith('mcp_servers='))
        self.assertIn('"http_headers"={"X-Test"="fixture"}', policy)
        self.assertGreater(args.index(override), args.index(policy))
        self.assertIn(override, json.loads((self.root/'enumerated.json').read_text()))

    def test_explicit_codex_policy_and_recorded_home_win(self):
        home = self.root/'saved home'; home.mkdir()
        p = self.launch('--codex-home', str(home), 'seed', FLEET_MCP_CONFIG='none', FLEET_CODEX_MCP_CONFIG='', FLEET_CODEX_SUBAGENT_MODEL='inherit')
        self.assertEqual(p.returncode, 0, p.stderr)
        data = json.loads((self.root/'launched.json').read_text())
        self.assertEqual(data['home'], str(home)); self.assertFalse((self.root/'enumerated.json').exists())
        self.assertFalse(any('default_subagent_model' in x for x in data['args']))

    def test_bad_policy_and_failed_enumeration_never_launch(self):
        for value, extra in [('none', {'ENUM_FAIL':'1'}), ('{"mcpServers":{"bad":{"type":"sse","url":"fixture"}}}', {}), ('{"unrecognised":{}}', {})]:
            p = self.launch('seed', FLEET_CODEX_MCP_CONFIG=value, **extra)
            self.assertEqual(p.returncode, 2, p.stderr)
            self.assertFalse((self.root/'launched.json').exists())

    def test_native_toml_policy_preserves_native_fields(self):
        try: import tomllib  # noqa: F401
        except ImportError: self.skipTest('native TOML policy requires Python 3.11')
        path = self.root/'policy.toml'
        path.write_text('[mcp_servers.docs]\ncommand="fixture-server"\nargs=["$(not-a-shell)"]\nenv_vars=["FIXTURE_TOKEN"]\nstartup_timeout_sec=4.5\n')
        p = self.launch('seed', FLEET_CODEX_MCP_CONFIG=str(path))
        self.assertEqual(p.returncode, 0, p.stderr)
        args = json.loads((self.root/'launched.json').read_text())['args']
        policy = next(x for x in args if x.startswith('mcp_servers='))
        self.assertIn('"env_vars"=["FIXTURE_TOKEN"]', policy)
        self.assertIn('"args"=["$(not-a-shell)"]', policy)


unittest.main(verbosity=2)
