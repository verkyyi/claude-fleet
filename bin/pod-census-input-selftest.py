#!/usr/bin/env python3
# selftest-entry
"""A person's pod census says when a PERSON last gave input, not only who is
attached (BREAK-IT pod-held-by-idle-viewer): the hub's pod channel held a pod
off every release for hours because a view was left attached and idle.

Drives bin/fleet_control.py `pod_people` on a REAL tmux server (a private
socket in a private TMUX_TMPDIR) and pins what its signal is made of:

  · nobody attached           → viewers 0, last_input 0 (known, none)
  · a person's terminal client → viewers 1, last_input = its attach
  · the pane's OUTPUT, send-keys, a command (select-window) → last_input
    does not move (tmux's window_activity does; client_activity does not)
  · a KEY from that client     → last_input moves to it
  · the person detached        → (0, 0): nobody left to interrupt
  · a person's message (fleet_session_gate say stamps @park_input_at) → the
    newest of the windows' stamps counts
  · the fleet's resident control client (bin/fleet-render-watch.py Control)
    is nobody: it neither counts as a viewer nor moves last_input
  · no server                  → None (unknown: the hub reads it as work)

And that Control.workers puts both into park_metrics on a person's pod only
(FLEET_USER_POD=1). Skips when tmux is not installed. Exit 0 = pass."""
import importlib.util
import os
import pty
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

BIN = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, BIN)
TMUX = shutil.which("tmux")
SOCK = "pcinput"


def tm(*args):
    return subprocess.run([TMUX, "-L", SOCK] + list(args), stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, universal_newlines=True, timeout=10)


class Person:
    """A terminal client on the server, its pty kept drained."""

    def __init__(self):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.environ["TERM"] = "xterm-256color"
            os.execvp(TMUX, [TMUX, "-L", SOCK, "attach-session", "-t", "=" + SOCK])
        self.drain(1.5)

    def drain(self, secs):
        end = time.time() + secs
        while time.time() < end:
            if select.select([self.fd], [], [], 0.05)[0]:
                try:
                    os.read(self.fd, 65536)
                except OSError:
                    return

    def key(self, data=b"x"):
        os.write(self.fd, data)
        self.drain(0.5)

    def close(self):
        try:
            os.kill(self.pid, signal.SIGTERM)
            os.waitpid(self.pid, 0)
        except OSError:
            pass
        try:
            os.close(self.fd)
        except OSError:
            pass


def wait_clients(n):
    for _ in range(100):
        if len([l for l in tm("list-clients", "-F", "x").stdout.splitlines() if l]) == n:
            return
        time.sleep(0.05)
    raise AssertionError("fixture: never %d client(s)" % n)


@unittest.skipUnless(TMUX, "tmux not installed — SKIP")
class PodPeople(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.work = tempfile.mkdtemp(prefix="pci.", dir="/tmp")  # short: socket paths
        os.environ["TMUX_TMPDIR"] = cls.work
        os.environ["HOME"] = cls.work
        os.environ.pop("TMUX", None)
        os.environ.pop("TMUX_PANE", None)
        import fleet_control
        cls.fc = fleet_control
        # window 0 prints all the time (output); window 1 a quiet cat
        tm("-f", "/dev/null", "new-session", "-d", "-s", SOCK, "-x", "100", "-y", "30",
           "sh -c 'while :; do date; sleep 0.3; done'")
        tm("new-window", "-d", "-t", "=" + SOCK, "cat")

    @classmethod
    def tearDownClass(cls):
        tm("kill-server")
        shutil.rmtree(cls.work, ignore_errors=True)

    def people(self):
        return self.fc.pod_people(SOCK, tmux=TMUX)

    def test_1_nobody(self):
        self.assertEqual(self.people(), (0, 0))

    def test_2_person_attach_then_key_only(self):
        t0 = int(time.time())
        p = Person()
        try:
            wait_clients(1)
            n, at = self.people()
            self.assertEqual(n, 1)
            self.assertTrue(t0 - 1 <= at <= int(time.time()), "attach is the client's first activity: %r" % at)
            time.sleep(2.2)  # client_activity has 1 s resolution
            tm("send-keys", "-t", "=%s:0" % SOCK, "echo hi", "Enter")
            tm("select-window", "-t", "=%s:1" % SOCK)
            p.drain(1.0)  # the pane prints all along
            wa = int(tm("display-message", "-p", "-t", "=%s:0" % SOCK, "#{window_activity}").stdout.strip())
            self.assertGreater(wa, at, "the fixture's pane printed (window_activity moved)")
            self.assertEqual(self.people(), (1, at), "output, send-keys and a command are not input")
            before = int(time.time())
            p.key(b"a")
            n, at2 = self.people()
            self.assertEqual(n, 1)
            self.assertGreaterEqual(at2, before, "a key from the person's client is input")
        finally:
            p.close()
            wait_clients(0)
        # the person gone: nobody there to interrupt — their client's input
        # goes with it (a message's stamp, below, stays)
        self.assertEqual(self.people(), (0, 0))

    def test_3_message_stamp(self):
        future = int(time.time()) + 3600  # newer than any client's activity
        tm("set-option", "-w", "-t", "=%s:1" % SOCK, "@park_input_at", str(future))
        try:
            self.assertEqual(self.people()[1], future)
        finally:
            tm("set-option", "-w", "-u", "-t", "=%s:1" % SOCK, "@park_input_at")
        self.assertLess(self.people()[1], future)

    def test_4_resident_client_is_nobody(self):
        spec = importlib.util.spec_from_file_location("render_watch_pci", os.path.join(BIN, "fleet-render-watch.py"))
        watch = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(watch)
        before = self.people()
        control = watch.Control(SOCK)
        try:
            wait_clients(1)
            for _ in range(20):
                control.pump(0.05)
            self.assertEqual(self.people(), before, "the resident control client is no viewer and no input")
        finally:
            control.close()
            wait_clients(0)

    def test_5_no_server(self):
        self.assertIsNone(self.fc.pod_people(SOCK + "-none", tmux=TMUX))

    def test_6_workers_census_on_a_pod_only(self):
        with open(os.path.join(BIN, "fleet_control.py")) as f:
            src = f.read()
        # the beat's census: both fields, from pod_people, only under FLEET_USER_POD=1
        block = src[src.index('os.environ.get("FLEET_USER_POD") == "1"'):]
        block = block[:block.index("return Borrowed(result)")]
        self.assertIn('pod_people(fleet["name"])', block)
        self.assertIn('result["park_metrics"]["viewers"] = people[0]', block)
        self.assertIn('result["park_metrics"]["last_input"] = people[1]', block)
        with open(os.path.join(BIN, "fleet_session_gate.py")) as f:
            gate = f.read()
        self.assertIn('"@park_input_at", str(int(now()))', gate, "a person's message stamps @park_input_at")


if __name__ == "__main__":
    if not TMUX:
        print("selftest: tmux not installed — SKIP", file=sys.stderr)
        sys.exit(0)
    unittest.main(verbosity=2)
