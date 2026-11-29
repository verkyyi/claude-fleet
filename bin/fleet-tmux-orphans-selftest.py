#!/usr/bin/env python3
# selftest-entry
"""Drive fleet-tmux-orphans.py against two real tmux servers on one isolated -L
label (its own TMUX_TMPDIR): the first loses its socket file, a second takes the
path — BREAK-IT `tmux-server-orphaned`.

  A  one reachable server                     list: none
  A2 no tmux to ask / a tmux that cannot answer   exit 3, nothing classified, no USR1 advice
  B  its socket file gone, no successor       list: lost (kill -USR1), release refuses, nothing dies
  C  a second server on the same label        list: orphan — parked / busy panes, their IDs, where they live now
     both servers unreachable                 ambiguous: no USR1 advice, release refuses
  D  release                                  the parked pane's whole tree goes (its HUP-deaf guard too),
                                              the busy pane and both servers stay, one log line
  E  release --busy                           the rest goes, the old server exits by itself,
                                              the new server still answers on the socket
"""
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

BIN = Path(__file__).resolve().parent
TOOL = BIN / "fleet-tmux-orphans.py"
FID1 = "aaaaaaaa-1111-4ccc-8ddd-eeeeeeeeeeee"
FID2 = "aaaaaaaa-2222-4ccc-8ddd-eeeeeeeeeeee"


def alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except ProcessLookupError:
        return False


@unittest.skipUnless(shutil.which("tmux"), "tmux absent")
class Orphans(unittest.TestCase):
    def setUp(self):
        # a short root: the socket path must stay under a unix socket's limit
        self.root = Path(tempfile.mkdtemp(prefix="orph-", dir="/tmp"))
        self.label = "orphans-selftest-%d" % os.getpid()
        self.env = dict(os.environ, TMUX_TMPDIR=str(self.root), FLEET_CONF_DIR=str(self.root / "conf"))
        for k in ("TMUX", "TMUX_PANE", "FLEET_GATE_DIR"):
            self.env.pop(k, None)
        self.servers = []
        self.addCleanup(self.cleanup)
        # stand-ins named as the real ones: the tool reads command lines
        (self.root / "fleet-park-page.py").write_text("import time\ntime.sleep(600)\n")
        (self.root / "agent.py").write_text("import time\ntime.sleep(600)\n")
        (self.root / "fleet-session-wrap.sh").write_text(
            "#!/bin/bash\n( trap '' HUP INT QUIT; while :; do sleep 60 & wait $!; done ) </dev/null >/dev/null 2>&1 &\n"
            "python3 \"$(dirname \"$0\")/$1\"\nexit 0\n")

    def cleanup(self):
        for pid in self.servers:
            try:
                os.kill(pid, signal.SIGTERM)
            except OSError:
                pass
        shutil.rmtree(self.root, ignore_errors=True)

    def tm(self, *args, check=True):
        return subprocess.run(["tmux", "-L", self.label, "-f", "/dev/null", *args], env=self.env,
                              capture_output=True, text=True, timeout=20, check=check).stdout.strip()

    def tool(self, *args):
        p = subprocess.run([sys.executable, str(TOOL), *args, "--socket", self.label], env=self.env,
                           capture_output=True, text=True, timeout=60)
        return p.returncode, p.stdout + p.stderr

    def pane(self, fid, script):
        """A window as the fleet opens one: a shell that names its ID, then the wrapper."""
        cmd = ": @fleet_id '%s'; bash %s %s; exit 0" % (fid, self.root / "fleet-session-wrap.sh", script)
        return cmd

    def wait(self, predicate, what, secs=10):
        until = time.monotonic() + secs
        while time.monotonic() < until:
            if predicate():
                return
            time.sleep(0.1)
        self.fail(what)

    def procs_under(self, pid):
        rows = subprocess.run(["ps", "-A", "-o", "pid=,ppid="], capture_output=True, text=True).stdout.split()
        kids = {}
        for child, parent in zip(rows[0::2], rows[1::2]):
            kids.setdefault(parent, []).append(child)
        out, todo = [], [str(pid)]
        while todo:
            p = todo.pop()
            out.append(int(p))
            todo.extend(kids.get(p, []))
        return out

    def test_orphaned_server_is_listed_and_released(self):
        self.tm("new-session", "-d", "-s", "old", "-n", "parked", self.pane(FID1, "fleet-park-page.py"))
        self.tm("new-window", "-d", "-t", "old:", "-n", "busy", self.pane(FID2, "agent.py"))
        old = int(self.tm("display-message", "-p", "#{pid}"))
        self.servers.append(old)
        panes = [int(p) for p in self.tm("list-panes", "-a", "-F", "#{pane_pid}").split()]
        parked, busy = panes
        # both trees up: shell, wrapper, its guard, the guard's sleep, the page / agent
        self.wait(lambda: len(self.procs_under(parked)) >= 5 and len(self.procs_under(busy)) >= 5,
                  "the fixture's panes never came up")
        parked_tree, busy_tree = self.procs_under(parked), self.procs_under(busy)

        # A: reachable — nothing to say
        rc, out = self.tool("list")
        self.assertEqual(rc, 0, out)
        self.assertIn("none", out)

        # A2: no tmux to ask (a non-login shell) — no verdict, never «lost»
        nowhere = dict(self.env, PATH="/usr/bin:/bin", FLEET_TOOL_DIRS=str(self.root / "nowhere"),
                       FLEET_TMUX_BIN=str(self.root / "nowhere/tmux"), XDG_DATA_HOME=str(self.root / "nodata"))
        if not any(os.access(t, os.X_OK) for t in ("/usr/bin/tmux", "/bin/tmux", str(BIN.parent / "tools/bin/tmux"),
                                                   "/Library/Application Support/claude-fleet/current/tools/bin/tmux")):
            for args in (("list",), ("release", "--busy")):
                p = subprocess.run([sys.executable, str(TOOL), *args, "--socket", self.label], env=nowhere,
                                   capture_output=True, text=True, timeout=60)
                self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
                self.assertIn("tmux not found", p.stderr)
                self.assertNotIn("lost", p.stdout + p.stderr)
                self.assertNotIn("USR1", p.stdout + p.stderr)
        # …and a tmux that cannot answer is no verdict either
        broken = self.root / "broken-tmux"
        broken.write_text("#!/bin/sh\necho 'lost server' >&2\nexit 1\n")
        broken.chmod(0o755)
        p = subprocess.run([sys.executable, str(TOOL), "list", "--socket", self.label],
                           env=dict(self.env, FLEET_TMUX_BIN=str(broken)), capture_output=True, text=True, timeout=60)
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertNotIn("USR1", p.stdout + p.stderr)
        # found off PATH the way fleet_find_tool does
        p = subprocess.run([sys.executable, str(TOOL), "list", "--socket", self.label],
                           env=dict(nowhere, FLEET_TMUX_BIN=shutil.which("tmux")), capture_output=True, text=True, timeout=60)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("none", p.stdout)

        # B: the socket file goes; nobody took its place
        sock = self.root / ("tmux-%d" % os.getuid()) / self.label
        self.assertTrue(sock.is_socket(), sock)
        sock.unlink()
        rc, out = self.tool("list")
        self.assertIn("server %d %s lost" % (old, self.label), out)
        self.assertIn("kill -USR1 %d" % old, out)
        rc, out = self.tool("release", "--busy")
        self.assertEqual(rc, 2, out)
        self.assertIn("refused", out)
        self.assertTrue(all(alive(p) for p in parked_tree + busy_tree), "a lost server's panes were ended")

        # C: a second server takes the path — the first is orphaned
        self.tm("new-session", "-d", "-s", "new", "sleep 600")
        new = int(self.tm("display-message", "-p", "#{pid}"))
        self.servers.append(new)
        self.assertNotEqual(new, old)
        self.tm("set-option", "-w", "-t", "new:", "@fleet_id", FID2)
        new_pane = int(self.tm("list-panes", "-a", "-F", "#{pane_pid}"))
        rc, out = self.tool("list")
        self.assertEqual(rc, 0, out)
        self.assertIn("server %d %s orphan" % (old, self.label), out)
        self.assertIn("leads to server %d" % new, out)
        self.assertRegex(out, r"pane %d parked %s none \S+ hold page" % (parked, FID1))
        self.assertRegex(out, r"pane %d busy %s window \S+ agent.py" % (busy, FID2))
        self.assertNotIn("pane %d" % new_pane, out)
        cold = self.root / "conf/session-gate" / FID1
        cold.mkdir(parents=True)
        (cold / "cold.json").write_text("{}")
        self.assertRegex(self.tool("list")[1], r"pane %d parked %s cold" % (parked, FID1))
        (cold / "cold.json").unlink()

        # a dry run ends nothing
        rc, out = self.tool("release", "--dry-run")
        self.assertIn("would-release pane %d parked" % parked, out)
        self.assertTrue(all(alive(p) for p in parked_tree))

        # D: the parked pane goes whole; the busy one and both servers stay
        rc, out = self.tool("release")
        self.assertEqual(rc, 0, out)
        self.assertIn("released pane %d server %d" % (parked, old), out)
        self.assertIn("fleet-id.sh reopen %s --exec" % FID1, out)
        self.assertIn("kept pane %d busy" % busy, out)
        self.assertIn("still holds 1 pane", out)
        self.assertEqual([p for p in parked_tree if alive(p)], [], "the parked pane left processes behind")
        self.assertTrue(all(alive(p) for p in busy_tree), "a busy pane was ended without --busy")
        self.assertTrue(alive(old) and alive(new) and alive(new_pane))
        log = (self.root / "conf/logs/tmux-orphans.log").read_text()
        self.assertIn("released pane %d" % parked, log)

        # two servers and neither answers: no USR1 advice for either
        moved = sock.with_name(sock.name + ".away")
        sock.rename(moved)
        rc, out = self.tool("list")
        self.assertIn("server %d %s ambiguous" % (old, self.label), out)
        self.assertIn("server %d %s ambiguous" % (new, self.label), out)
        self.assertNotIn("makes tmux create", out)
        rc, out = self.tool("release", "--busy")
        self.assertEqual(rc, 2, out)
        self.assertTrue(all(alive(p) for p in busy_tree))
        moved.rename(sock)

        # E: --busy takes the rest; the old server leaves by itself, the new one answers
        rc, out = self.tool("release", "--busy", "--server", str(old))
        self.assertEqual(rc, 0, out)
        self.assertEqual([p for p in busy_tree if alive(p)], [])
        self.wait(lambda: not alive(old), "the emptied old server never exited")
        self.assertEqual(int(self.tm("display-message", "-p", "#{pid}")), new,
                         "the old server's exit took the new server's socket")
        self.assertTrue(alive(new_pane), "the reachable server's pane was touched")
        self.assertEqual(self.tm("display-message", "-p", "-t", "new:", "#{@fleet_id}"), FID2)
        rc, out = self.tool("list")
        self.assertIn("none", out)


if __name__ == "__main__":
    unittest.main()
