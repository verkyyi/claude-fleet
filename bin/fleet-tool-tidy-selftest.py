#!/usr/bin/env python3
# selftest-entry
"""fleet-tool-tidy.py against a fake CDP endpoint (127.0.0.1, ephemeral port) and a
fake process table (FLEET_TOOL_TIDY_PS / _TOP / _LSOF files). No real browser, no
real app, no signal: quit / start are scripts that rewrite the fake ps table.

  A  no config ⇒ exit 0, nothing written
  B  first run backs up, closes nothing; second run closes only pages that were
     in the last backup; a new page is left; non-page targets are never touched
  C  every page old ⇒ one is kept; backups rotate to keep_backups
  D2 an unreadable register is said (`busy_tasks unjudged`), never «not running»
  D  busy: a connection on the CDP port · busy_procs · busy_tasks running ·
     avoid_weekdays ⇒ skipped, no close, no backup
  E  safety: wrong profile on the port, port not running, an unlisted CDP port
     (another CDP browser) is never asked
  F  --dry-run closes nothing and writes nothing
  G  app: under the lines · outside window · cli busy ⇒ left; idle ⇒ quit, start
     with its old argv, verified
  H  report lists a fat playwright-mcp tree (RSS + compressed), signals nothing
  I  plist prints a valid LaunchAgent naming the script by the path it was
     invoked by — through a `current` link, never the versioned dir behind it
"""
import http.server
import json
import os
import plistlib
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

BIN = Path(__file__).resolve().parent
TOOL = BIN / "fleet-tool-tidy.py"


class FakeCDP:
    def __init__(self):
        self.targets, self.requests = [], []
        me = self

        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                me.requests.append(self.path)
                if self.path == "/json/list":
                    body = json.dumps(me.targets).encode()
                elif self.path.startswith("/json/close/"):
                    tid = self.path.rsplit("/", 1)[1]
                    me.targets = [t for t in me.targets if t["id"] != tid]
                    body = b"Target is closing"
                else:
                    self.send_response(404)
                    self.end_headers()
                    return
                self.send_response(200)
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass

        self.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.port = self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def pages(self, *ids):
        self.targets = [{"id": i, "type": "page", "title": "t-" + i, "url": "https://x/" + i} for i in ids]
        self.targets.append({"id": "sw1", "type": "service_worker", "title": "sw", "url": "https://x/sw"})

    def ids(self):
        return [t["id"] for t in self.targets if t["type"] == "page"]

    def closes(self):
        return [p for p in self.requests if p.startswith("/json/close/")]

    def stop(self):
        self.srv.shutdown()
        self.srv.server_close()


class Tidy(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.d = Path(self.tmp.name)
        self.conf = self.d / "conf"
        self.conf.mkdir()
        self.ps, self.top, self.lsof = self.d / "ps", self.d / "top", self.d / "lsof"
        self.top.write_text("Processes: 1\n\nPID    CMPRS\n")
        self.lsof.write_text("")
        (self.d / "node").mkdir()
        self.cdp = FakeCDP()
        self.wb = FakeCDP()       # a second CDP browser on the box — never configured
        self.bk = self.d / "bk"
        self.set_ps()

    def tearDown(self):
        self.cdp.stop()
        self.wb.stop()
        self.tmp.cleanup()

    def set_ps(self, extra=""):
        self.ps.write_text(
            "  500     1   501 23-01:00:00 900000 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome "
            "--remote-debugging-port=%d --user-data-dir=/Users/alice/automation-profile\n"
            "  501   500   501 23-01:00:00 400000 /Applications/Google Chrome.app/Contents/Frameworks/Helper "
            "--type=renderer\n"
            "  600     1   501 2-00:00:00 300000 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome "
            "--remote-debugging-port=%d --user-data-dir=/Users/alice/other-profile\n" % (self.cdp.port, self.wb.port)
            + extra)

    def cfg(self, **kw):
        c = {"backup_dir": str(self.bk), "keep_backups": 2,
             "browsers": [{"name": "auto-browser", "port": self.cdp.port, "profile": "automation-profile"}]}
        c.update(kw)
        (self.conf / "tool-tidy.json").write_text(json.dumps(c))

    def run_tool(self, *args, now="2026-12-06T04:30"):
        env = dict(os.environ, FLEET_CONF_DIR=str(self.conf), FLEET_TOOL_TIDY_PS=str(self.ps),
                   FLEET_TOOL_TIDY_TOP=str(self.top), FLEET_TOOL_TIDY_LSOF=str(self.lsof),
                   FLEET_NODE_STATE=str(self.d / "node"))
        a = [sys.executable, str(TOOL)] + list(args) + (["--now", now] if now else [])
        r = subprocess.run(a, env=env, capture_output=True, text=True, timeout=60)
        self.assertIn(r.returncode, (0, 1), r.stderr)
        return r

    def backups(self):
        return sorted(self.bk.glob("auto-browser-%d-*.json" % self.cdp.port)) if self.bk.exists() else []

    def log(self):
        p = self.conf / "logs" / "tool-tidy.log"
        return p.read_text() if p.exists() else ""

    # A
    def test_no_config_does_nothing(self):
        r = self.run_tool()
        self.assertIn("nothing to do", r.stdout)
        self.assertEqual(list(self.conf.iterdir()), [])
        self.assertEqual(self.cdp.requests, [])

    # B
    def test_closes_only_what_the_last_backup_saw(self):
        self.cfg()
        self.cdp.pages("a", "b", "c")
        r = self.run_tool(now="2026-11-29T04:30")
        self.assertIn("first backup", r.stdout)
        self.assertEqual(self.cdp.closes(), [])
        self.assertEqual(len(self.backups()), 1)
        saved = json.loads(self.backups()[0].read_text())
        self.assertEqual([t["id"] for t in saved["tabs"]], ["a", "b", "c"])
        self.assertEqual(saved["tabs"][0]["url"], "https://x/a")
        # a week later: "n" is new, "c" was closed by the person
        self.cdp.pages("n", "a", "b")
        r = self.run_tool(now="2026-12-06T04:30")
        self.assertEqual(sorted(self.cdp.closes()), ["/json/close/a", "/json/close/b"])
        self.assertEqual(self.cdp.ids(), ["n"])
        self.assertTrue(any(t["id"] == "sw1" for t in self.cdp.targets), "a non-page target was closed")
        self.assertIn("closed 2", self.log())
        self.assertEqual(len(self.log().splitlines()), 2, "one summary line per run")

    # C
    def test_keeps_one_and_rotates(self):
        self.cfg()
        self.cdp.pages("a", "b")
        self.run_tool(now="2026-11-22T04:30")
        self.run_tool(now="2026-11-29T04:30")
        self.assertEqual(self.cdp.ids(), ["a"], "the most recently used page stays")
        self.cdp.pages("a", "x")
        self.run_tool(now="2026-12-06T04:30")
        self.assertEqual(self.cdp.ids(), ["x"])
        self.assertEqual(len(self.backups()), 2, "keep_backups=2")

    # D
    def test_busy_skips(self):
        self.cdp.pages("a", "b")
        self.cfg()
        self.run_tool(now="2026-11-29T04:30")
        n0 = len(self.backups())
        cases = [
            ("connection on port", lambda: self.lsof.write_text(
                "p500\nf12\nn127.0.0.1:%d->127.0.0.1:53211\n" % self.cdp.port), {}),
            ("busy_procs", lambda: self.set_ps("  700   1   502 0:10 5000 /bin/bash fleet-task-run.sh --name auto-browser-1205\n"),
             {"busy_procs": ["fleet-task-run\\.sh .*auto-browser"]}),
            ("busy_tasks auto-browser running", lambda: (self.d / "node" / "state.json").write_text(json.dumps(
                {"services": [{"name": "auto-browser", "login": "u", "kind": "task", "status": "running"}]})),
             {"busy_tasks": ["auto-browser"]}),
            ("avoid_weekdays sun", lambda: None, {"avoid_weekdays": ["Sun"]}),
        ]
        for want, setup, extra in cases:
            with self.subTest(want):
                self.set_ps()
                self.lsof.write_text("")
                setup()
                b = {"name": "auto-browser", "port": self.cdp.port, "profile": "automation-profile"}
                b.update(extra)
                self.cfg(browsers=[b])
                r = self.run_tool(now="2026-12-06T04:30")
                self.assertIn("skipped: " + want, r.stdout)
                self.assertEqual(self.cdp.closes(), [])
                self.assertEqual(len(self.backups()), n0)
        # a connection on ANOTHER port of the browser is not this tool's client
        self.set_ps()
        self.lsof.write_text("p500\nn127.0.0.1:443->1.2.3.4:5\n")
        self.cfg()
        self.run_tool(now="2026-12-06T04:30")
        self.assertEqual(len(self.cdp.closes()), 1)

    # D2
    def test_unreadable_register_is_said(self):
        self.cdp.pages("a", "b")
        b = {"name": "auto-browser", "port": self.cdp.port, "profile": "automation-profile",
             "busy_tasks": ["auto-browser"]}
        self.cfg(browsers=[b])
        self.run_tool(now="2026-11-29T04:30")
        # the register exists but is a link into a directory this login cannot enter
        inner = self.d / "node" / "node"
        inner.mkdir()
        (inner / "state.json").write_text(json.dumps(
            {"services": [{"name": "auto-browser", "status": "running"}]}))
        os.symlink("node/state.json", str(self.d / "node" / "state.json"))
        os.chmod(str(inner), 0)
        try:
            if os.access(str(inner / "state.json"), os.R_OK):
                self.skipTest("running as root: a 000 directory is still readable")
            r = self.run_tool("--dry-run", now="2026-12-06T04:30")
            self.assertIn("busy_tasks unjudged (", r.stdout)
            self.assertIn("Permission denied", r.stdout)
            self.assertIn("only busy_procs / port connections / avoid_weekdays checked", r.stdout)
            last = r.stdout.strip().splitlines()[-1]
            self.assertIn("[dry-run]", last)
            self.assertIn("busy_tasks unjudged", last, "the summary line itself must say it")
            # a real run: the other rules still hold it back (a connection) …
            self.lsof.write_text("p500\nn127.0.0.1:%d->127.0.0.1:53211\n" % self.cdp.port)
            r = self.run_tool(now="2026-12-06T04:30")
            self.assertIn("skipped: connection on port", r.stdout)
            self.assertEqual(self.cdp.closes(), [])
            # … and with nothing else busy it proceeds, saying the gap in the log line
            self.lsof.write_text("")
            self.run_tool(now="2026-12-06T04:30")
            self.assertEqual(len(self.cdp.closes()), 1)
            self.assertIn("busy_tasks unjudged", self.log().splitlines()[-1])
        finally:
            os.chmod(str(inner), 0o755)
        # no register at all (not a managed machine) is said the same way
        os.unlink(str(self.d / "node" / "state.json"))
        r = self.run_tool("--dry-run", now="2026-12-06T04:30")
        self.assertIn("busy_tasks unjudged (", r.stdout)
        # readable again ⇒ judged, no note
        (self.d / "node" / "state.json").write_text(json.dumps({"services": []}))
        r = self.run_tool("--dry-run", now="2026-12-06T04:30")
        self.assertNotIn("unjudged", r.stdout)
        # an item without busy_tasks never carries the note
        self.cfg()
        os.unlink(str(self.d / "node" / "state.json"))
        r = self.run_tool("--dry-run", now="2026-12-06T04:30")
        self.assertNotIn("unjudged", r.stdout)

    # E
    def test_safety(self):
        self.cdp.pages("a")
        self.wb.pages("w1", "w2")
        self.cfg(browsers=[{"name": "auto-browser", "port": self.cdp.port, "profile": "other-profile"},
                           {"name": "gone", "port": 1}])
        r = self.run_tool()
        self.assertIn("is not profile other-profile", r.stdout)
        self.assertIn("gone:1 not running", r.stdout)
        self.assertEqual(self.cdp.requests, [])
        self.assertEqual(self.wb.requests, [], "an unlisted CDP browser was asked")

    # F
    def test_dry_run(self):
        self.cfg()
        self.cdp.pages("a", "b")
        self.run_tool(now="2026-11-29T04:30")
        before = sorted(p.name for p in self.bk.iterdir())
        logged = self.log()
        self.cdp.requests.clear()
        r = self.run_tool("--dry-run", now="2026-12-06T04:30")
        self.assertIn("would close b", r.stdout)
        self.assertIn("[dry-run]", r.stdout)
        self.assertEqual(self.cdp.closes(), [])
        self.assertEqual(sorted(p.name for p in self.bk.iterdir()), before)
        self.assertEqual(self.log(), logged)

    # G
    def test_app_restart(self):
        main = ("  800     1   501 {age} 2000000 /Applications/ExampleIDE.app/Contents/MacOS/Electron "
                "--cli --remote-port 4100\n"
                "  801   800   501 {age} 1000000 /Applications/ExampleIDE.app/Contents/Frameworks/Helper "
                "--type=gpu\n")
        self.top.write_text("Processes: 3\n\nPID    CMPRS\n800    9000M\n801    12K\n")
        startlog = self.d / "started"
        quit_sh, start_sh = self.d / "quit.sh", self.d / "start.sh"
        quit_sh.write_text("#!/bin/sh\n: > %s\n" % self.ps)
        start_sh.write_text("#!/bin/sh\necho \"$@\" > %s\nprintf '  900 1 501 0:05 50000 "
                            "/Applications/ExampleIDE.app/Contents/MacOS/Electron --cli --remote-port 4100\\n' > %s\n"
                            % (startlog, self.ps))
        os.chmod(quit_sh, 0o755)
        os.chmod(start_sh, 0o755)
        app = {"name": "example-ide", "match": r"ExampleIDE\.app/Contents/MacOS/Electron",
               "min_age_days": 7, "min_mb": 8192, "ports": [4100], "window": "03:00-06:00",
               "busy_procs": [r"ExampleIDE\.app/Contents/MacOS/cli"], "recheck_secs": 0,
               "quit_wait": 5, "start_wait": 5}

        def go(age="9-00:00:00", extra="", now="2026-12-06T04:30", **kw):
            self.ps.write_text(main.format(age=age) + extra)
            a = dict(app, **kw)
            self.cfg(browsers=[], apps=[a])
            return self.run_tool(now=now).stdout

        self.assertIn("under the lines", go(age="3-00:00:00"))
        self.assertIn("under the lines", go(min_mb=20000))
        self.assertIn("outside window", go(now="2026-12-06T14:00"))
        self.assertIn("skipped: busy_procs pid 950", go(
            extra="  950 1 501 0:03 9000 /Applications/ExampleIDE.app/Contents/MacOS/cli preview\n"))
        self.lsof.write_text("p800\nn127.0.0.1:4100->127.0.0.1:60000\n")
        self.assertIn("skipped: connection on port 4100", go())
        self.lsof.write_text("")
        # the default start is the app bundle with the argv it had
        self.ps.write_text(main.format(age="9-00:00:00"))
        self.cfg(browsers=[], apps=[app])
        out = self.run_tool("--dry-run").stdout
        self.assertIn("would start: /usr/bin/open -a /Applications/ExampleIDE.app --args --cli --remote-port 4100", out)
        self.assertIn("would quit: SIGTERM 800", out)
        self.assertFalse(startlog.exists())
        out = go(quit=[str(quit_sh)], start=[str(start_sh), "--cli", "--remote-port", "4100"])
        self.assertIn("restarted → pid 900", out)
        self.assertNotIn("ARGS DIFFER", out)
        self.assertIn("up 9.0d", out)
        self.assertEqual(startlog.read_text().split(), ["--cli", "--remote-port", "4100"])
        self.assertIn("restarted", self.log())

    # H
    def test_report_only(self):
        self.set_ps("  300     1   502 1-00:00:00 30000 /opt/homebrew/bin/claude --resume x\n"
                    "  310   300   502 23:00:00 2000000 node /x/node_modules/.bin/playwright-mcp\n"
                    "  320   310   502 23:00:00 3000000 /x/chromium --type=renderer\n"
                    "  330   300   502 1:00:00 10000 node /y/node_modules/.bin/playwright-mcp\n")
        self.top.write_text("PID    CMPRS\n310    9G\n320    1024M\n")
        self.cfg(browsers=[], report={"match": "playwright-mcp", "min_mb": 4096})
        r = self.run_tool()
        self.assertRegex(r.stdout, r"report: pid 310 \S+ 14\.8G session agent pid 300")
        self.assertNotIn("pid 330", r.stdout)
        self.assertIn("report: pid 310", self.log())

    # I
    def test_plist(self):
        r = self.run_tool("plist", "--config", "/tmp/x.json", now=None)
        p = plistlib.loads(r.stdout.encode())
        self.assertEqual(p["Label"], "local.tool-tidy")
        self.assertEqual(p["StartCalendarInterval"], {"Weekday": 0, "Hour": 4, "Minute": 30})
        self.assertEqual(p["ProgramArguments"][-3:], ["run", "--config", "/tmp/x.json"])

    # I
    def test_plist_keeps_the_invoked_path(self):
        # <root>/<sha>/bin/… with <root>/current → <sha>: a release removes <sha>/
        root = self.d / "runtime"
        sha = root / ("0123456789abcdef" * 3)[:40]
        (sha / "bin").mkdir(parents=True)
        (sha / "bin" / TOOL.name).write_text(TOOL.read_text())
        os.symlink(sha.name, str(root / "current"))
        via = str(root / "current" / "bin" / TOOL.name)
        env = dict(os.environ, FLEET_CONF_DIR=str(self.conf))
        r = subprocess.run([sys.executable, via, "plist", "--config", "cfg.json"], env=dict(env, PWD=str(root / "current")),
                           cwd=str(root / "current"), capture_output=True, text=True, timeout=30)
        self.assertEqual(r.returncode, 0, r.stderr)
        args = plistlib.loads(r.stdout.encode())["ProgramArguments"]
        self.assertEqual(args[1], via)
        self.assertNotIn(sha.name, r.stdout, "the plist names the versioned directory")
        self.assertEqual(args[-1], str(root / "current" / "cfg.json"), "a relative --config keeps $PWD's link")
        # invoked relatively from inside the link: the same path
        r = subprocess.run([sys.executable, "bin/" + TOOL.name, "plist"], env=dict(env, PWD=str(root / "current")),
                           cwd=str(root / "current"), capture_output=True, text=True, timeout=30)
        self.assertEqual(plistlib.loads(r.stdout.encode())["ProgramArguments"][1], via)
        self.assertNotIn(sha.name, r.stdout)
        # a stale $PWD (not this directory) is not trusted
        r = subprocess.run([sys.executable, "bin/" + TOOL.name, "plist"], env=dict(env, PWD=str(self.d)),
                           cwd=str(root / "current"), capture_output=True, text=True, timeout=30)
        self.assertTrue(plistlib.loads(r.stdout.encode())["ProgramArguments"][1].endswith("/bin/" + TOOL.name))


if __name__ == "__main__":
    unittest.main(verbosity=2)
