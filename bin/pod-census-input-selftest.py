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
(FLEET_USER_POD=1).

A person at a plain ssh shell is somebody there too (BREAK-IT
pod-sleep-under-ssh-shell): bin/fleet-entry.sh's keeper leaves a record a
session in $FLEET_CONF_DIR/shells, and `pod_shells` counts it into viewers —

  · a fresh record whose session was active within the window → +1 (a shell
    and a command alike); FLEET_POD_SHELL_ACTIVE_SECS moves the window, 0 = none
  · a stale record (its keeper gone) → not counted, and collected
  · fresh, but quiet past the window → not counted, kept
  · no directory → 0; a directory that cannot be read → None (unknown)
  · two fleets of one login → counted on ONE of them (the node agent sums)
  · tmux down, or its clients unreadable → no viewers at all, as before
    (unknown stays unknown, a shell or not)
  · not a pod → no viewers, and the records are not touched

Skips when tmux is not installed. Exit 0 = pass."""
import importlib.util
import json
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
        self.assertIn('result["park_metrics"]["viewers"] = people[0] + shells', block)
        self.assertIn('result["park_metrics"]["last_input"] = people[1]', block)
        with open(os.path.join(BIN, "fleet_session_gate.py")) as f:
            gate = f.read()
        self.assertIn('"@park_input_at", str(int(now()))', gate, "a person's message stamps @park_input_at")


def shell_rec(conf, name, **over):
    """One keeper record as bin/fleet-entry.sh writes it — written and active now,
    unless <over> says otherwise."""
    now = int(time.time())
    rec = {"v": 1, "kind": "shell", "pid": 4242, "start": now - 900, "at": now, "active": now, "every": 60, "tty": 1}
    rec.update(over)
    os.makedirs(os.path.join(conf, "shells"), exist_ok=True)
    path = os.path.join(conf, "shells", name)
    with open(path, "w") as f:
        f.write(json.dumps(rec) + "\n")
    return path


@unittest.skipUnless(TMUX, "tmux not installed — SKIP")
class PodShells(unittest.TestCase):
    """The ssh shells' records, read by pod_shells and counted by Control.workers."""
    SOCK2 = SOCK + "2"

    @classmethod
    def setUpClass(cls):
        cls.work = tempfile.mkdtemp(prefix="pcs.", dir="/tmp")
        os.environ["TMUX_TMPDIR"] = cls.work
        os.environ["HOME"] = cls.work
        os.environ.pop("TMUX", None)
        os.environ.pop("TMUX_PANE", None)
        import fleet_control
        cls.fc = fleet_control
        for sock in (SOCK, cls.SOCK2):   # one login, two fleets: a server each
            subprocess.run([TMUX, "-L", sock, "-f", "/dev/null", "new-session", "-d", "-s", sock, "cat"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)

    @classmethod
    def tearDownClass(cls):
        for sock in (SOCK, cls.SOCK2):
            subprocess.run([TMUX, "-L", sock, "kill-server"], stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=10)
        shutil.rmtree(cls.work, ignore_errors=True)

    def setUp(self):
        self.conf = tempfile.mkdtemp(prefix="conf.", dir=self.work)
        self.env = dict(os.environ)
        os.environ["FLEET_CONF_DIR"] = self.conf
        os.environ["FLEET_USER_POD"] = "1"
        os.environ.pop("FLEET_POD_SHELL_ACTIVE_SECS", None)

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.env)

    def shells(self):
        return self.fc.pod_shells(self.conf)

    def control(self, code=0):
        fleets = [dict(fleet_id="f-1", name=SOCK, agent="claude", repos=[]),
                  dict(fleet_id="f-2", name=self.SOCK2, agent="claude", repos=[])]

        class Stub(self.fc.Control):
            def adapter(self, mode, *args, **kw):
                return code, b"", b""   # a running fleet with no session window, or (3) a server that is down

            def inventory(self, cache=False):
                return fleets
        return Stub(self.conf, BIN), fleets

    def viewers(self, control, fleet):
        return control.workers(fleet)["park_metrics"].get("viewers", "absent")

    def test_1_fresh_active_counts(self):
        self.assertEqual(self.shells(), 0, "no directory: nobody came that way")
        shell_rec(self.conf, "1-1")
        self.assertEqual(self.shells(), 1, "a fresh shell that is active")
        now = int(time.time())
        shell_rec(self.conf, "1-2", kind="command", tty=0, at=now - 100, active=now - 100)
        self.assertEqual(self.shells(), 2, "a command with no terminal counts the same (written 100 s ago: still fresh)")
        shell_rec(self.conf, "1-3", kind="view")
        self.assertEqual(self.shells(), 2, "a kind nobody writes is not counted")

    def test_2_stale_is_collected(self):
        now = int(time.time())
        live = shell_rec(self.conf, "2-1")
        dead = shell_rec(self.conf, "2-2", at=now - 181, active=now - 181)       # 3 periods of 60 s
        quick = shell_rec(self.conf, "2-3", every=5, at=now - 16, active=now - 16)  # its own period decides
        junk = os.path.join(self.conf, "shells", "2-4")
        tmp = os.path.join(self.conf, "shells", ".2-5.tmp")
        for path in (junk, tmp):
            with open(path, "w") as f:
                f.write("{half a rec")
            os.utime(path, (now - 400, now - 400))
        new_junk = os.path.join(self.conf, "shells", "2-6")
        with open(new_junk, "w") as f:
            f.write("not json")
        self.assertEqual(self.shells(), 1, "only the live record counts")
        self.assertTrue(os.path.exists(live))
        for path in (dead, quick, junk, tmp):
            self.assertFalse(os.path.exists(path), "a stale record is collected: %s" % os.path.basename(path))
        self.assertTrue(os.path.exists(new_junk), "an unreadable record just written is left to its keeper")

    def test_3_quiet_past_the_window(self):
        now = int(time.time())
        quiet = shell_rec(self.conf, "3-1", active=now - 301)   # an abandoned prompt, its keeper alive
        self.assertEqual(self.shells(), 0, "fresh, but nobody at it for more than 5 minutes")
        self.assertTrue(os.path.exists(quiet), "its keeper is alive: the record stays")
        shell_rec(self.conf, "3-2", active=now - 290)
        self.assertEqual(self.shells(), 1, "active 290 s ago is within the window")
        os.environ["FLEET_POD_SHELL_ACTIVE_SECS"] = "600"
        self.assertEqual(self.shells(), 2, "FLEET_POD_SHELL_ACTIVE_SECS widens the window")
        os.environ["FLEET_POD_SHELL_ACTIVE_SECS"] = "60"
        self.assertEqual(self.shells(), 0, "… and narrows it")
        os.environ["FLEET_POD_SHELL_ACTIVE_SECS"] = "0"
        shell_rec(self.conf, "3-3")
        self.assertEqual(self.shells(), 0, "0: a shell never counts")

    def test_4_unreadable_is_unknown(self):
        with open(os.path.join(self.conf, "shells"), "w") as f:
            f.write("not a directory\n")
        self.assertIsNone(self.shells(), "cannot be read: unknown, never a known 0")
        control, fleets = self.control()
        self.assertEqual(self.viewers(control, fleets[0]), "absent", "unknown shells: no viewers said at all")
        self.assertEqual(self.viewers(control, fleets[1]), 0, "the fleet that does not carry them says its own")

    def test_5_counted_into_viewers_once(self):
        control, fleets = self.control()
        self.assertEqual([self.viewers(control, f) for f in fleets], [0, 0], "nobody: a known 0 on both fleets")
        shell_rec(self.conf, "5-1")
        got = [control.workers(f)["park_metrics"] for f in fleets]
        self.assertEqual([m["viewers"] for m in got], [1, 0],
                         "one shell, two fleets of the login: counted once (the node agent sums them)")
        self.assertEqual([m["last_input"] for m in got], [0, 0], "a shell is no input: last_input does not move")
        self.assertEqual(control.workers(fleets[0])["workers"], [], "and no row in the session inventory")
        p = Person()
        try:
            for _ in range(100):
                if self.viewers(control, fleets[0]) == 2:
                    break
                time.sleep(0.05)
            self.assertEqual([self.viewers(control, f) for f in fleets], [2, 0], "a 看台 and a shell: two people's worth")
        finally:
            p.close()
        now = int(time.time())
        shell_rec(self.conf, "5-1", active=now - 400)
        self.assertEqual([self.viewers(control, f) for f in fleets], [0, 0], "the shell quiet past the window: nobody again")

    def test_6_unknown_stays_unknown(self):
        shell_rec(self.conf, "6-1")
        down, fleets = self.control(code=3)
        snap = down.workers(fleets[0])
        self.assertEqual(snap["state"], "down")
        self.assertNotIn("viewers", snap["park_metrics"], "tmux down: viewers stay unsaid (the hub reads unknown, awake)")
        control, _ = self.control()
        gone = dict(fleet_id="f-1", name=SOCK + "-none", agent="claude", repos=[])
        self.assertNotIn("viewers", control.workers(gone)["park_metrics"],
                         "clients unreadable: a shell does not turn unknown into a number")

    def test_7_not_a_pod(self):
        os.environ.pop("FLEET_USER_POD")
        now = int(time.time())
        live = shell_rec(self.conf, "7-1")
        dead = shell_rec(self.conf, "7-2", at=now - 9999, active=now - 9999)
        control, fleets = self.control()
        for f in fleets:
            self.assertNotIn("viewers", control.workers(f)["park_metrics"], "not a pod: no viewers, as before")
        self.assertTrue(os.path.exists(live) and os.path.exists(dead), "and the records are not read or collected")


if __name__ == "__main__":
    if not TMUX:
        print("selftest: tmux not installed — SKIP", file=sys.stderr)
        sys.exit(0)
    unittest.main(verbosity=2)
