#!/usr/bin/env python3
# selftest-entry
"""A healthy link's `ssh -O check` costs the keeper no process.

Drives bin/fleet-peerlink.py (mux_alive / mux_native / master_check_rc / healthy_sock
and Keeper.step on an up link). The keeper asked `ssh -O check` of every up link on
every beat — 2 s while a view is attached: three healthy links were 90 ssh a minute
on the busy machine (2026-11-29). The question now goes to the master's control
socket from the keeper itself (OpenSSH's PROTOCOL.mux); what it may conclude without
ssh is held here:

  A. alive   — a master that answers: rc 0 and ITS pid, and no ssh was started.
  B. late    — a master that accepts and does not answer within the check's time
               (a loaded machine, a stopped process): rc 124, the strike a timed-out
               `ssh -O check` is — no ssh, and no longer than the check's time.
  C. other   — no listener, a master that hangs up, a reply this does not know, a
               foreign protocol version: NOT judged here — ssh is asked, and its
               rc / pid / words are the answer, as before.
  D. seam    — a configured ssh (FLEET_PEERLINK_SSH, FLEET_REMOTE_SSH_CMD) or
               FLEET_PEERLINK_MUX_NATIVE=0: ssh is asked every time, as before.
  E. beat    — Keeper.step on an up link, 30 beats (a minute at 2 s): no `-O check`
               process; the channel probe (`true`, every FLEET_PEERLINK_PROBE_SECS)
               is the one thing left, and a late master still counts its strikes
               and is rebuilt after FLEET_PEERLINK_CHECK_STRIKES.
  F. OpenSSH — a real master (a private sshd on 127.0.0.1, when one can be started
               here): the pid read off its socket is the pid `ssh -O check` prints;
               after `-O exit` both say it is gone. Skipped where sshd cannot run.
"""
import importlib.util
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
BIN = Path(__file__).resolve().parent


def load(env):
    """bin/fleet-peerlink.py as a module, its settings read under <env>."""
    with patch.dict(os.environ, env, clear=True):
        spec = importlib.util.spec_from_file_location('peerlink_mux', BIN / 'fleet-peerlink.py')
        m = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(m)
    return m


class Master(threading.Thread):
    """A control socket that speaks the three messages — or misbehaves on purpose."""
    def __init__(self, path, mode='alive', pid=4242):
        super().__init__(daemon=True)
        self.path, self.mode, self.pid, self.asked = path, mode, pid, 0
        self.srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.srv.bind(path)
        self.srv.listen(8)
        self.start()

    def run(self):
        while True:
            try:
                c, _ = self.srv.accept()
            except OSError:
                return
            self.asked += 1
            threading.Thread(target=self.serve, args=(c,), daemon=True).start()

    def serve(self, c):
        try:
            if self.mode == 'late':
                time.sleep(30)
                return
            if self.mode == 'hangup':
                return
            c.sendall(struct.pack('>III', 8, 1, 3 if self.mode == 'version' else 4))
            c.recv(12)                      # the client's hello
            if c.recv(12)[4:8] != struct.pack('>I', 0x10000004):
                return
            if self.mode == 'garbage':
                c.sendall(struct.pack('>IIII', 12, 0x80000003, 0, 0))   # MUX_S_FAILURE
            else:
                c.sendall(struct.pack('>IIII', 12, 0x80000005, 0, self.pid))
        except OSError:
            pass
        finally:
            c.close()

    def close(self):
        self.srv.close()


class Mux(unittest.TestCase):
    def setUp(self):
        # a short path: a unix socket's name is ≤ 104 bytes on macOS
        self.root = Path(tempfile.mkdtemp(prefix='plmux-', dir='/tmp')).resolve()
        self.addCleanup(shutil.rmtree, self.root, True)
        self.calls = self.root / 'ssh.calls'
        shim = self.root / 'shim'
        shim.mkdir()
        (shim / 'ssh').write_text(
            '#!/bin/sh\nprintf "%s\\n" "$*" >> "' + str(self.calls) + '"\n'
            'case " $* " in *" -O check "*) echo "Master running (pid=777)" >&2; exit "${FAKE_CHECK_RC:-0}" ;; esac\nexit 0\n')
        (shim / 'ssh').chmod(0o755)
        self.env = dict(os.environ, PATH=str(shim) + os.pathsep + os.environ['PATH'],
                        FLEET_CONF_DIR=str(self.root / 'conf'), FLEET_PEERLINK_CHECK_SECS='1',
                        TMPDIR=str(self.root))
        for key in ('FLEET_PEERLINK_SSH', 'FLEET_REMOTE_SSH_CMD', 'FLEET_PEERLINK_MUX_NATIVE', 'FAKE_CHECK_RC'):
            self.env.pop(key, None)
        self.sock = str(self.root / 'm.sock')
        self.masters = []

    def master(self, mode='alive', pid=4242):
        m = Master(self.sock, mode, pid)
        self.masters.append(m)
        self.addCleanup(m.close)
        return m

    def ssh_calls(self):
        return self.calls.read_text().splitlines() if self.calls.exists() else []

    def check(self, pl, env=None):
        with patch.dict(os.environ, env or self.env, clear=True):
            return pl.master_check_rc(self.sock, 'mac-a')

    def test_a_alive_is_read_off_the_socket(self):
        pl = load(self.env)
        m = self.master(pid=os.getpid())
        self.assertEqual(self.check(pl), (0, os.getpid(), 'Master running (pid=%d)' % os.getpid()))
        for _ in range(30):
            self.assertEqual(self.check(pl)[:2], (0, os.getpid()))
        self.assertEqual(self.ssh_calls(), [], 'A: 31 checks of a healthy master started no ssh')
        self.assertEqual(m.asked, 31, 'A: …each one asked the master')
        with patch.dict(os.environ, self.env, clear=True):
            self.assertEqual(pl.master_check(self.sock, 'mac-a'), (True, os.getpid()))

    def test_b_a_late_master_is_a_timeout(self):
        pl = load(self.env)
        self.master('late')
        t0 = time.time()
        self.assertEqual(self.check(pl), (124, 0, 'timed out'), 'B: the strike a timed-out ssh -O check is')
        self.assertLess(time.time() - t0, 2.5, 'B: within FLEET_PEERLINK_CHECK_SECS (1 s here)')
        self.assertEqual(self.ssh_calls(), [], 'B: no ssh for it')

    def test_c_anything_else_is_sshs_to_say(self):
        pl = load(self.env)
        self.assertEqual(self.check(pl), (-1, 0, ''), 'C: no control file — as before, nobody asked')
        self.assertEqual(self.ssh_calls(), [])
        # a file with no listener behind it (a master that died and left it)
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.bind(self.sock)
        s.close()
        with patch.dict(os.environ, self.env, clear=True):
            self.assertIsNone(pl.mux_alive(self.sock, 1), 'C: no listener is not judged here')
        env = dict(self.env, FAKE_CHECK_RC='255')
        self.assertEqual(self.check(pl, env)[0], 255, "C: …ssh's rc is the answer")
        self.assertEqual(len(self.ssh_calls()), 1)
        os.unlink(self.sock)
        for n, mode in enumerate(('hangup', 'garbage', 'version')):
            m = self.master(mode)
            with patch.dict(os.environ, self.env, clear=True):
                self.assertIsNone(pl.mux_alive(self.sock, 1), 'C: %s is not judged here' % mode)
            rc, pid, err = self.check(pl)
            self.assertEqual((rc, pid), (0, 777), 'C: %s — ssh was asked and its pid is the answer' % mode)
            self.assertEqual(len(self.ssh_calls()), 2 + n)
            m.close()
            os.unlink(self.sock)

    def test_d_a_configured_ssh_is_asked_as_before(self):
        self.master(pid=4242)
        for extra in (dict(FLEET_PEERLINK_SSH='ssh -F /dev/null'), dict(FLEET_REMOTE_SSH_CMD='ssh -v'),
                      dict(FLEET_PEERLINK_MUX_NATIVE='0')):
            env = dict(self.env, **extra)
            pl = load(env)
            before = len(self.ssh_calls())
            self.assertEqual(self.check(pl, env)[:2], (0, 777), 'D: %r — the answer is ssh\'s' % extra)
            self.assertEqual(len(self.ssh_calls()), before + 1, 'D: %r — ssh was asked' % extra)

    def keeper(self, pl, master_pid):
        with patch.dict(os.environ, self.env, clear=True):
            k = pl.Keeper()
            l = pl.Link('mac-a', 'bob')
        l.sock, l.host, l.pid, l.phase = self.sock, 'mac-a', master_pid, 'up'
        l.since = l.up_since = time.time()
        k.links[('mac-a', 'bob')] = l
        return k, l

    def test_e_a_minute_of_beats_starts_no_check_process(self):
        pl = load(self.env)
        m = self.master(pid=os.getpid())
        k, l = self.keeper(pl, os.getpid())
        now = time.time()
        with patch.dict(os.environ, self.env, clear=True):
            for beat in range(30):
                k.step(l, now + 2 * beat)
                deadline = time.time() + 5
                while l.probe and not l.probe[0] and time.time() < deadline:
                    time.sleep(0.02)      # the probe thread's `ssh … true`
        self.assertEqual(l.phase, 'up')
        calls = self.ssh_calls()
        self.assertEqual([c for c in calls if ' -O check ' in ' ' + c + ' '], [], 'E: no `-O check` process in 30 beats')
        self.assertGreaterEqual(m.asked, 30, 'E: the master was asked on every beat, as before')
        self.assertTrue(calls and all(c.endswith(' true') for c in calls), 'E: only the channel probe ran: %r' % calls)
        self.assertLessEqual(len(calls), 3, 'E: …every FLEET_PEERLINK_PROBE_SECS (30 s): %d in a minute' % len(calls))
        # a master that stops answering: strikes, then the rebuild — nothing softened
        m.mode = 'late'
        with patch.dict(os.environ, self.env, clear=True), \
                patch.object(k, 'drop') as drop, patch.object(k, 'start'), patch.object(k, 'went_down'):
            t = now + 100
            k.step(l, t)
            self.assertEqual((l.strikes, l.phase, drop.called), (1, 'up', False), 'E: one late check is a strike')
            k.step(l, t + 2)
            self.assertEqual((l.strikes, drop.called), (2, False))
            k.step(l, t + 4)
            self.assertTrue(drop.called, 'E: FLEET_PEERLINK_CHECK_STRIKES (3) late checks in a row rebuild it')
            self.assertIn('ssh -O check 不通', l.err)

    def test_f_a_real_openssh_master(self):
        sshd, ssh, keygen = shutil.which('sshd') or '/usr/sbin/sshd', '/usr/bin/ssh', shutil.which('ssh-keygen')
        if not (os.path.exists(sshd) and os.path.exists(ssh) and keygen):
            self.skipTest('no OpenSSH server here')
        d = self.root
        for name in ('host', 'user'):
            subprocess.run([keygen, '-q', '-t', 'ed25519', '-N', '', '-f', str(d / name)], check=True, timeout=20)
        (d / 'auth').write_text((d / 'user.pub').read_text())
        (d / 'auth').chmod(0o600)
        with socket.socket() as probe:
            probe.bind(('127.0.0.1', 0))
            port = probe.getsockname()[1]
        conf = d / 'sshd.conf'
        conf.write_text('Port %d\nListenAddress 127.0.0.1\nHostKey %s\nAuthorizedKeysFile %s\nPidFile %s\n'
                        'StrictModes no\nUsePAM no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n'
                        % (port, d / 'host', d / 'auth', d / 'sshd.pid'))
        errf = open(d / 'sshd.err', 'w')
        server = subprocess.Popen([sshd, '-D', '-e', '-f', str(conf)], stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL, stderr=errf)
        self.addCleanup(lambda: (server.terminate(), server.wait(timeout=5), errf.close()))
        base = [ssh, '-F', '/dev/null', '-p', str(port), '-i', str(d / 'user'), '-o', 'IdentitiesOnly=yes',
                '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null', '-o', 'LogLevel=ERROR',
                '-o', 'BatchMode=yes', '-S', self.sock]
        up = None
        for _ in range(40):
            if server.poll() is not None:
                break
            up = subprocess.run(base + ['-o', 'ControlMaster=yes', '-o', 'ControlPersist=60', '-fN', '127.0.0.1'],
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
            if up.returncode == 0:
                break
            time.sleep(0.25)
        if up is None or up.returncode != 0:
            self.skipTest('a private sshd cannot serve this user here: %s' % (
                (up.stderr.decode('utf-8', 'replace') if up else (d / 'sshd.err').read_text())[:200].strip()))
        self.addCleanup(lambda: subprocess.run(base + ['-O', 'exit', '127.0.0.1'], capture_output=True, timeout=10))
        said = subprocess.run(base + ['-O', 'check', '127.0.0.1'], capture_output=True, timeout=10)
        self.assertEqual(said.returncode, 0, said.stderr)
        theirs = int(said.stderr.decode().split('pid=', 1)[1].split(')', 1)[0])
        pl = load(self.env)
        with patch.dict(os.environ, self.env, clear=True):
            self.assertEqual(pl.mux_alive(self.sock, 3), theirs, "F: the pid off the socket is the pid `ssh -O check` prints")
            self.assertEqual(pl.master_check_rc(self.sock, '127.0.0.1')[:2], (0, theirs))
            self.assertEqual(self.ssh_calls(), [], 'F: …and no ssh was started for it')
            # the master still serves a channel after being asked this way 20 times
            for _ in range(20):
                self.assertEqual(pl.mux_alive(self.sock, 3), theirs)
        echo = subprocess.run(base + ['-o', 'ControlMaster=no', '127.0.0.1', 'echo', 'through'],
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
        self.assertEqual(echo.stdout.strip(), b'through', echo.stderr)
        subprocess.run(base + ['-O', 'exit', '127.0.0.1'], capture_output=True, timeout=10)
        deadline = time.time() + 5
        while os.path.exists(self.sock) and time.time() < deadline:
            time.sleep(0.05)
        with patch.dict(os.environ, self.env, clear=True):
            self.assertIn(pl.mux_alive(self.sock, 1), (None,), 'F: a master that exited is not «alive», and not judged here')
            self.assertEqual(pl.master_check_rc(self.sock, '127.0.0.1')[0], -1, 'F: its control file is gone')


if __name__ == '__main__':
    unittest.main(verbosity=2)
