#!/usr/bin/env python3
# selftest-entry
"""A 看台 session left on `root` is put onto fleet-view once the table exists.

fleet-remote-view.sh's attach --thin sets `key-table fleet-view` only when the
table is already there; a view attached while a freshly restored server was
still loading conf/tmux-view.conf stayed on root and ⌘P (User927) did nothing.
bin/fleet_view.py heal_view_tables runs after every build of the tables — the
conf's own `view-keys` and every attach's `view-keys --if-stale` — and puts each
`@view_thin` session not on fleet-view onto it.

  A. conf load    a view session attached before the table existed (root) is on
                  fleet-view once conf/tmux-view.conf is sourced; a plain session
                  (no @view_thin) keeps root; the 看台's ⌘P key is bound there
  B. attach       the table there, a view session back on root: the attach's
                  `view-keys --if-stale` (nothing stale to rebuild) still heals it
  C. no table     no fleet-view table: a view session is never pointed at a
                  missing table (that would take every key)

Isolated tmux server (-L <label> under a private TMUX_TMPDIR), sandbox HOME / FLEET_CONF_DIR.
"""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

BIN = Path(__file__).resolve().parent
ROOT = BIN.parent


def real_tmux():
    for d in os.environ.get('PATH', '').split(os.pathsep):
        p = Path(d) / 'tmux'
        if p.parent.name != 'tmux-shim' and p.is_file() and os.access(p, os.X_OK):
            return str(p)
    return None


TMUX = real_tmux()


@unittest.skipUnless(TMUX, 'tmux unavailable')
class Heal(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='fvkt.')
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.sock = 'fvkt%d' % os.getpid()
        home = os.path.join(self.tmp, 'home')
        os.makedirs(os.path.join(home, '.config', 'claude-fleet'))
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(('FLEET_', 'TMUX'))}
        shim = os.path.join(self.tmp, 'bin')
        os.makedirs(shim)
        os.symlink(TMUX, os.path.join(shim, 'tmux'))
        self.env.update(HOME=home, FLEET_CONF_DIR=os.path.join(home, '.config', 'claude-fleet'),
                        FLEET_SKIP_GLOBAL_CONF='1', TMUX_TMPDIR=self.tmp, PATH=shim + os.pathsep + self.env.get('PATH', ''))
        self.T('-f', '/dev/null', 'new-session', '-d', '-s', 'fleet', '-x', '120', '-y', '30', 'sleep 300')
        self.addCleanup(lambda: subprocess.run([TMUX, '-L', self.sock, 'kill-server'], capture_output=True, env=self.env))
        # a 看台 grouped onto the fleet, marked the way attach --thin marks it, on root
        self.T('new-session', '-d', '-t', 'fleet', '-s', 'fleet@view-test')
        self.T('set-option', '-t', 'fleet@view-test', '@view_thin', 'test')
        self.T('new-session', '-d', '-s', 'plain', 'sleep 300')

    def T(self, *args, check=True):
        r = subprocess.run([TMUX, '-L', self.sock, *args], capture_output=True, text=True, env=self.env)
        if check and r.returncode:
            self.fail('tmux %s: %s' % (' '.join(args), r.stderr))
        return r.stdout.strip()

    def table(self, session):
        return self.T('display-message', '-p', '-t', session + ':', '#{key-table}')

    def source_view_conf(self):
        # the conf's own run-shell view-keys runs inside the server ($TMUX set)
        self.T('source-file', str(ROOT / 'conf' / 'tmux-view.conf'))

    def test_a_conf_load_heals(self):
        self.assertEqual(self.table('fleet@view-test'), 'root')
        self.source_view_conf()
        self.assertIn('User927', self.T('list-keys', '-T', 'fleet-view'))
        self.assertEqual(self.table('fleet@view-test'), 'fleet-view')
        self.assertEqual(self.table('plain'), 'root')
        self.assertEqual(self.table('fleet'), 'root')

    def test_b_attach_heals(self):
        self.source_view_conf()
        self.T('set-option', '-t', 'fleet@view-test', 'key-table', 'root')
        r = subprocess.run([sys.executable, str(BIN / 'fleet-quickopen.py'), 'view-keys', '--if-stale',
                            '--socket', self.sock], capture_output=True, text=True, env=self.env,
                           stdin=subprocess.DEVNULL, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.table('fleet@view-test'), 'fleet-view')
        self.assertEqual(self.table('plain'), 'root')

    def test_c_no_table_never_pointed_at_nothing(self):
        r = subprocess.run([sys.executable, str(BIN / 'fleet-quickopen.py'), 'view-keys', '--if-stale',
                            '--socket', self.sock], capture_output=True, text=True, env=self.env,
                           stdin=subprocess.DEVNULL, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.T('list-keys', '-T', 'fleet-view', check=False), '')
        self.assertEqual(self.table('fleet@view-test'), 'root')


if __name__ == '__main__':
    unittest.main()
