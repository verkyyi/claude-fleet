#!/usr/bin/env python3
"""Transfer auth uses the target tenant's proxy, without exporting credentials."""
import base64
import importlib.util
import json
import os
from pathlib import Path
import socket
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

BIN = Path(__file__).absolute().parent


def module(name, file):
    spec = importlib.util.spec_from_file_location(name, BIN / file)
    obj = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(obj)
    return obj


accounts = module('transfer_accounts', '.fleet-account.py')
proxy = module('transfer_proxy', 'fleet-cred-proxy.py')


class TransferAuthFixture(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='transfer-auth-', dir='/tmp')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.conf = self.root / 'conf'
        self.conf.mkdir()
        self.home = self.root / '.codex'
        self.home.mkdir()
        self.state = self.conf / 'cred-proxy'
        self.state.mkdir()
        (self.conf / 'credsep.json').write_text(json.dumps({'run': str(self.state)}))
        # With an empty PATH, bash may select an incompatible system Python
        # for the proxy helper. Run both sides with this test's interpreter.
        tools = self.root / 'bin'
        tools.mkdir()
        (tools / 'python3').symlink_to(sys.executable)
        self.env = patch.dict(os.environ, {'HOME': str(self.root), 'FLEET_CONF_DIR': str(self.conf),
                             'PATH': str(tools) + os.pathsep + os.defpath,
                             'FLEET_CRED_CTL_DIR': str(self.state), 'FLEET_CRED_PROXY': '1'}, clear=True)
        self.env.start()
        self.addCleanup(self.env.stop)
        self.auth = self.root / 'store' / 'default' / 'auth.json'
        self.auth.parent.mkdir(parents=True)
        self.token(time.time() + 3600)
        cfg = SimpleNamespace(store=str(self.auth.parent.parent), pool='', state=str(self.state),
                              codex_auth=str(self.auth), codex_homes=str(self.auth.parent.parent),
                              ctl_uid=os.getuid(), relay_url='')
        self.tenant = SimpleNamespace(cfg=cfg, log=lambda **kw: None,
                                     router=SimpleNamespace(candidates=lambda *a: (['direct'], 'trusted')))
        self.tenant_patch = patch.object(proxy.Proxy, 'T', self.tenant, create=True)
        self.tenant_patch.start()
        self.addCleanup(self.tenant_patch.stop)
        self.tenants_patch = patch.object(proxy.Proxy, 'tenants', {})
        self.tenants_patch.start()
        self.addCleanup(self.tenants_patch.stop)
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.bind(str(self.state / 'ctl.sock'))
        self.sock.listen()
        self.sock.settimeout(.1)
        self.done = threading.Event()
        def serve():
            while not self.done.is_set():
                try:
                    conn, _ = self.sock.accept()
                except socket.timeout:
                    continue
                proxy.ctl_conn(conn, cfg)
        self.thread = threading.Thread(target=serve)
        self.thread.start()
        self.addCleanup(self.stop)
        self.registry = patch.object(accounts, 'profiles', return_value=[dict(
            agent='codex', profile='default', account='', home=str(self.home), login='no_credentials')])
        self.registry.start()
        self.addCleanup(self.registry.stop)

    def stop(self):
        self.done.set()
        self.thread.join(timeout=2)
        self.sock.close()

    def token(self, expiry):
        body = base64.urlsafe_b64encode(json.dumps({'exp': expiry}).encode()).decode().rstrip('=')
        self.auth.write_text(json.dumps({'tokens': {'access_token': 'header.' + body + '.private',
                                                   'refresh_token': 'private-refresh', 'account_id': 'fixture'}}))


class TransferAuth(TransferAuthFixture):
    def test_shared_proxy_without_local_login(self):
        result = accounts.target_auth('codex')
        self.assertEqual(result['verdict'], 'ok', result)
        self.assertEqual(result['source'], 'proxy')
        self.assertNotIn('private-refresh', json.dumps(result))
        self.assertNotIn('.private', json.dumps(result))
        self.assertFalse((self.home / 'auth.json').exists())

    def test_bad_or_missing_lease_refused(self):
        for bad in ('expired', 'missing', 'malformed', 'rejected'):
            with self.subTest(bad=bad):
                self.token(time.time() - 60 if bad == 'expired' else time.time() + 3600)
                if bad == 'missing':
                    self.auth.unlink()
                if bad == 'malformed':
                    self.auth.write_text('{')
                if bad == 'rejected':
                    _, _, fp = proxy.codex_tokens(str(self.auth))
                    (self.auth.parent / '.ccquota-upstream.json').write_text(json.dumps(
                        {'credential_version': fp, 'state': 'rejected'}))
                self.assertEqual(accounts.target_auth('codex')['verdict'], 'refuse')

    def test_proxy_down_refuses_even_without_registry(self):
        self.stop()
        with patch.object(accounts, 'profiles', side_effect=OSError('absent')):
            self.assertEqual(accounts.target_auth('codex')['verdict'], 'refuse')

    def test_explicit_profile_still_needs_local_login(self):
        self.assertEqual(accounts.target_auth('codex', profile_name='default')['verdict'], 'refuse')
        with patch.dict(os.environ, FLEET_CODEX_PROFILE='default'):
            self.assertEqual(accounts.target_auth('codex')['verdict'], 'refuse')

    def test_named_home_checks_that_account(self):
        custom = self.root / '.codex-accounts' / 'missing'
        custom.mkdir(parents=True)
        self.assertEqual(accounts.target_auth('codex', home=str(custom))['verdict'], 'refuse')

    def test_disabled_proxy_does_not_admit(self):
        # a separated login is never off (issue #4675): FLEET_CRED_PROXY=0 still
        # means the proxy; only a login that is not separated turns it off
        with patch.dict(os.environ, FLEET_CRED_PROXY='0'):
            self.assertEqual(accounts.target_auth('codex')['verdict'], 'ok')
            (self.conf / 'credsep.json').unlink()
            self.assertEqual(accounts.target_auth('codex')['verdict'], 'refuse')

    def test_central_route_cannot_be_attested_by_local_lease(self):
        self.tenant.router.candidates = lambda *a: (['central'], 'untrusted')
        self.assertEqual(accounts.target_auth('codex')['verdict'], 'refuse')


    def test_other_tenants_lease_cannot_satisfy_target(self):
        self.auth.unlink()
        other = self.root / 'other-login' / 'auth.json'
        other.parent.mkdir()
        other.write_text('{}')
        with patch.object(proxy.Proxy, 'tenants', {'other': SimpleNamespace(cfg=SimpleNamespace(uid=os.getuid()+1))}):
            self.assertEqual(accounts.target_auth('codex')['verdict'], 'refuse')

    def test_old_proxy_without_verdict_refuses(self):
        with patch.object(proxy, 'ctl_handle', return_value={'ok': False, 'err': 'unknown op'}):
            self.assertEqual(accounts.target_auth('codex')['verdict'], 'refuse')

    def test_renewed_lease_does_not_inherit_rejection(self):
        _, _, fp = proxy.codex_tokens(str(self.auth))
        (self.auth.parent / '.ccquota-upstream.json').write_text(json.dumps(
            {'credential_version': fp, 'state': 'rejected'}))
        self.token(time.time() + 7200)
        self.assertEqual(accounts.target_auth('codex')['verdict'], 'ok')

    def test_shared_pool_uses_only_this_tenants_index(self):
        pool = self.root / 'pool'
        self.tenant.cfg.pool = str(pool)
        path = pool / 'codex' / 'fixture' / 'auth.json'
        path.parent.mkdir(parents=True)
        self.auth.rename(path)
        # A valid file elsewhere in the shared pool is not this tenant's lease.
        self.assertEqual(accounts.target_auth('codex')['verdict'], 'refuse')
        (self.state / 'pool.json').write_text(json.dumps({'codex:default': 'fixture'}))
        self.assertEqual(accounts.target_auth('codex')['verdict'], 'ok')


class CentralTargetAuth(TransferAuthFixture):
    """A central-route Codex target is the hub's to vouch for (claude-fleet#5715
    follow-up): GET /v1/fleet/session-cred/target, fail closed on any doubt.
    The pod case has no credsep.json: FLEET_CRED_PROXY=1 and the central route."""

    def hub(self, code=200, body=None, pair=True, boom=False):
        calls = []
        def call(method, path, body_=None):
            calls.append((method, path))
            if boom:
                raise OSError('hub down')
            return code, json.dumps(body) if body is not None else ''
        nh = SimpleNamespace(pair=lambda: ('https://hub', 'tok') if pair else None, call=call)
        return calls, patch.dict('sys.modules', {'fleet_node_http': nh})

    def central(self):
        return patch.object(accounts, 'codex_route', return_value='central')

    def test_hub_ok_admits_without_any_local_login(self):
        calls, mod = self.hub(body={'verdict': 'ok', 'reason': '', 'accounts': 2})
        with self.central(), mod:
            r = accounts.target_auth('codex')
        self.assertEqual(r['verdict'], 'ok', r)
        self.assertEqual(r['key'], 'codex/central')
        self.assertEqual(calls, [('GET', '/v1/fleet/session-cred/target?provider=codex')])

    def test_pod_without_credsep_asks_the_hub(self):
        (self.conf / 'credsep.json').unlink()   # a person's pod: FLEET_CRED_PROXY=1, central
        calls, mod = self.hub(body={'verdict': 'ok', 'reason': '', 'accounts': 1})
        with self.central(), mod:
            r = accounts.target_auth('codex')
        self.assertEqual(r['verdict'], 'ok', r)
        self.assertTrue(calls)

    def test_hub_refusal_and_doubt_refuse(self):
        cases = {'refused': dict(body={'verdict': 'refuse', 'reason': 'no codex subscription this person may use'}),
                 'http 503': dict(code=503, body={'error': 'x'}),
                 'no verdict': dict(body={}),
                 'unreachable': dict(boom=True),
                 'no node token': dict(pair=False)}
        for name, kw in cases.items():
            with self.subTest(case=name):
                _, mod = self.hub(**kw)
                with self.central(), mod:
                    r = accounts.target_auth('codex')
                self.assertEqual(r['verdict'], 'refuse', r)
        _, mod = self.hub(body={'verdict': 'refuse', 'reason': 'no codex subscription this person may use'})
        with self.central(), mod:
            self.assertIn('no codex subscription', accounts.target_auth('codex')['reason'])

    def test_not_central_keeps_the_local_road(self):
        calls, mod = self.hub(body={'verdict': 'ok'})
        with patch.object(accounts, 'codex_route', return_value='direct'), mod:
            r = accounts.target_auth('codex')
        self.assertEqual(r['key'], 'codex/proxy', r)   # the local proxy's own road, as before
        self.assertEqual(calls, [])

class ProxyHomeAuth(TransferAuthFixture):
    """The active proxy mirror is a reference, never an auth verdict (#4435)."""
    def setUp(self):
        super().setUp()
        self.mirror = self.state / 'codex-homes' / 'session-fixture'
        self.mirror.mkdir(parents=True)
        self.marker = self.mirror / '.fleet-real-home'
        self.marker.write_text(str(self.home) + '\n')
        (self.home / 'sessions').mkdir()
        (self.mirror / 'sessions').symlink_to(self.home / 'sessions')
        self.record = self.state / 'sessions' / self.mirror.name
        self.record.parent.mkdir()
        self.record.write_text('provider=codex\naccount=default\nroute=direct\n')
        os.environ['CODEX_HOME'] = str(self.mirror)

    def verdict(self):
        return accounts.target_auth('codex', home=str(self.mirror))

    def test_active_mirror_uses_real_home(self):
        result = self.verdict()
        self.assertEqual(result['verdict'], 'ok', result)
        self.assertEqual(result['home'], str(self.home))
        self.assertEqual(result['source'], 'proxy')

    def test_named_account_and_explicit_profile_remain_pinned(self):
        named = self.root / '.codex-accounts' / 'work'
        named.parent.mkdir()
        self.home.rename(named)
        self.home = named
        self.marker.write_text(str(named))
        (self.mirror / 'sessions').unlink()
        (self.mirror / 'sessions').symlink_to(named / 'sessions')
        self.record.write_text('provider=codex\naccount=work\nroute=direct\n')
        (self.auth.parent.parent / 'work').mkdir()
        self.auth.rename(self.auth.parent.parent / 'work' / 'auth.json')
        result = self.verdict()
        self.assertEqual(result['verdict'], 'ok', result)
        self.assertEqual(result['profile'], 'work')
        self.assertEqual(accounts.target_auth('codex', home=str(self.mirror),
                                             profile_name='default')['verdict'], 'refuse')

    def test_local_registry_still_judges_normalized_home(self):
        (self.conf / 'credsep.json').unlink()
        for login, expected in [('valid', 'ok'), ('reauth_required', 'refuse')]:
            with self.subTest(login=login), patch.object(accounts, 'profiles', return_value=[dict(
                    agent='codex', profile='default', account='fixture', home=str(self.home), login=login)]):
                result = self.verdict()
                self.assertEqual(result['verdict'], expected, result)
                self.assertEqual(result['home'], str(self.home))
        with patch.object(accounts, 'profiles', return_value=[]):
            self.assertEqual(self.verdict()['verdict'], 'refuse')

    def test_missing_marker_never_falls_back_to_default(self):
        self.marker.unlink()
        self.assertEqual(self.verdict()['verdict'], 'refuse')
        (self.conf / 'credsep.json').unlink()
        with patch.object(accounts, 'profiles', side_effect=OSError('absent')):
            self.assertEqual(self.verdict()['verdict'], 'refuse')

    def test_unreadable_or_unsafe_marker(self):
        for mode in (0o000, 0o666):
            with self.subTest(mode=mode):
                self.marker.chmod(mode)
                self.assertEqual(self.verdict()['verdict'], 'refuse')
        self.marker.chmod(0o600)
        self.marker.unlink()
        self.marker.symlink_to(self.home / 'marker')
        (self.home / 'marker').write_text(str(self.home))
        self.assertEqual(self.verdict()['verdict'], 'refuse')

    def test_marker_outside_owned_proxy_tree(self):
        outside = self.root / 'fake-mirror'
        outside.mkdir()
        (outside / '.fleet-real-home').write_text(str(self.home))
        result = accounts.target_auth('codex', home=str(outside))
        self.assertEqual(result['verdict'], 'refuse', result)

    def test_symlinked_proxy_directory_cannot_escape(self):
        self.marker.unlink()
        (self.mirror / 'sessions').unlink()
        self.mirror.rmdir()
        self.mirror.symlink_to(self.home)
        (self.conf / 'credsep.json').unlink()
        with patch.object(accounts, 'profiles', side_effect=OSError('absent')):
            self.assertEqual(self.verdict()['verdict'], 'refuse')

    def test_cross_account_and_cross_login_marker(self):
        other = self.root / '.codex-accounts' / 'other'
        other.mkdir(parents=True)
        other_login = self.root / 'another-login' / '.codex'
        other_login.mkdir(parents=True)
        for target in (other, other_login, Path('.codex'), self.mirror):
            with self.subTest(target=target.name):
                self.marker.write_text(str(target))
                self.assertEqual(self.verdict()['verdict'], 'refuse')

    def test_record_and_mirror_must_agree(self):
        for record in ('provider=claude\naccount=default\n',
                       'provider=codex\naccount=other\n', ''):
            with self.subTest(record=record):
                self.record.write_text(record)
                self.assertEqual(self.verdict()['verdict'], 'refuse')
        self.record.unlink()
        self.assertEqual(self.verdict()['verdict'], 'refuse')

    def test_other_uid_or_writable_directory_refuses(self):
        with patch.object(accounts.os, 'getuid', return_value=os.getuid() + 1):
            self.assertEqual(self.verdict()['verdict'], 'refuse')
        self.mirror.parent.chmod(0o777)
        self.assertEqual(self.verdict()['verdict'], 'refuse')

    def test_forged_marker_cannot_redirect_session_store(self):
        other = self.root / '.codex-accounts' / 'other'
        (other / 'sessions').mkdir(parents=True)
        self.marker.write_text(str(other))
        self.record.write_text('provider=codex\naccount=other\nroute=direct\n')
        self.assertEqual(self.verdict()['verdict'], 'refuse')

    def test_revoked_mirror_or_missing_lease_refuses(self):
        (self.mirror / '.revoked').touch()
        self.assertEqual(self.verdict()['verdict'], 'refuse')
        (self.mirror / '.revoked').unlink()
        self.auth.unlink()
        self.assertEqual(self.verdict()['verdict'], 'refuse')


if __name__ == '__main__':
    unittest.main()
