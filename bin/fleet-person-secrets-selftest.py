#!/usr/bin/env python3
# selftest-entry
"""bin/fleet-person-secrets.py — a person's own secrets applied on a login (fleet secrets).

Over the script's fake hub (FLEET_PERSON_SECRETS_FAKE_HUB) and fake gh / git
(FLEET_PERSON_SECRETS_GH / _GIT, which record their calls): apply logs gh in with
the token on stdin (never argv), sets git identity, writes the managed secrets.env
block 0600 keeping the login's own lines; a second apply is a 304 that changes
nothing; a secret removed at the hub leaves the block; an untrusted machine is a
skip that records the hub's word; set reads the value from stdin and refuses argv;
the doctor's status reads the state without a hub.
"""
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

BIN = Path(__file__).resolve().parent
SCRIPT = BIN / "fleet-person-secrets.py"

FAKE_GH = r"""#!/bin/sh
# records argv and stdin; `auth token` prints the stored token
d="$(dirname "$0")"
printf '%s\n' "$*" >> "$d/gh.calls"
case "$1 $2" in
  "auth token") [ -f "$d/gh.token" ] && cat "$d/gh.token" && exit 0; exit 1 ;;
  "auth login") cat > "$d/gh.token"; exit 0 ;;
esac
exit 0
"""

FAKE_GIT = r"""#!/bin/sh
d="$(dirname "$0")"
printf '%s\n' "$*" >> "$d/git.calls"
key="$3"
if [ "$2" = --global ] && [ "$3" = --get ]; then
  [ -f "$d/git.$4" ] && cat "$d/git.$4" && exit 0; exit 1
fi
printf '%s\n' "$4" > "$d/git.$key"
"""


class PersonSecrets(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.hub = self.tmp / "hub"
        self.hub.mkdir()
        self.tools = self.tmp / "tools"
        self.tools.mkdir()
        self.conf = self.tmp / "conf"
        for name, body in (("gh", FAKE_GH), ("git", FAKE_GIT)):
            p = self.tools / name
            p.write_text(body)
            p.chmod(0o755)
        self.env = dict(os.environ, FLEET_PERSON_SECRETS_FAKE_HUB=str(self.hub), FLEET_CONF_DIR=str(self.conf),
                        FLEET_PERSON_SECRETS_GH=str(self.tools / "gh"), FLEET_PERSON_SECRETS_GIT=str(self.tools / "git"))

    def run_cli(self, *args, stdin=""):
        return subprocess.run([sys.executable, "-I", str(SCRIPT), *args], input=stdin, capture_output=True, text=True,
                              env=self.env, timeout=60)

    def hub_put(self, version, items):
        (self.hub / "secrets.json").write_text(json.dumps({"version": version, "items": items}))

    def test_apply_cycle(self):
        self.conf.mkdir()
        (self.conf / "secrets.env").write_text("MY_OWN=keep\n")
        self.hub_put(1, {"github_token": "ghp_one", "git_name": "Ann", "git_email": "ann@example.com",
                         "env:CTX_KEY": "it's secret"})
        r = self.run_cli("apply")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("applied version 1", r.stdout)
        self.assertNotIn("ghp_one", r.stdout + r.stderr)
        self.assertEqual((self.tools / "gh.token").read_text().strip(), "ghp_one")
        calls = (self.tools / "gh.calls").read_text()
        self.assertNotIn("ghp_one", calls)  # the token went on stdin, never argv
        self.assertIn("auth setup-git", calls)
        self.assertEqual((self.tools / "git.user.name").read_text().strip(), "Ann")
        env = self.conf / "secrets.env"
        text = env.read_text()
        self.assertIn("MY_OWN=keep", text)
        self.assertIn("CTX_KEY='it'\"'\"'s secret'", text)
        self.assertEqual(stat.S_IMODE(env.stat().st_mode), 0o600)
        # the block sources back to the value
        out = subprocess.run(["bash", "-c", '. "$1"; printf %s "$CTX_KEY"', "_", str(env)], capture_output=True, text=True)
        self.assertEqual(out.stdout, "it's secret")

        # unchanged: a 304, nothing touched
        before = (self.tools / "gh.calls").read_text()
        r = self.run_cli("apply")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((self.tools / "gh.calls").read_text(), before)

        # removed at the hub: the block goes, the login's own line and gh stay
        self.hub_put(2, {"github_token": "ghp_one"})
        r = self.run_cli("apply")
        text = env.read_text()
        self.assertNotIn("CTX_KEY", text)
        self.assertIn("MY_OWN=keep", text)
        self.assertNotIn("auth logout", (self.tools / "gh.calls").read_text())

        st = json.loads(self.run_cli("status").stdout)
        self.assertEqual((st["version"], st["names"], st["word"]), (2, ["github_token"], "ok"))

    def test_untrusted_is_a_skip(self):
        self.hub_put(1, {"git_name": "Ann"})
        (self.hub / "untrusted").write_text("")
        r = self.run_cli("apply")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("skip: refused", r.stdout)
        self.assertFalse((self.tools / "git.user.name").exists())
        st = json.loads(self.run_cli("status").stdout)
        self.assertTrue(st["word"].startswith("refused"))

    def test_set_reads_stdin_and_refuses_argv(self):
        r = self.run_cli("set", "env:API_KEY", "inline-value")
        self.assertEqual(r.returncode, 2)
        self.assertIn("stdin", r.stdout)
        r = self.run_cli("set", "env:API_KEY", stdin="v1\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(json.loads((self.hub / "secrets.json").read_text())["items"], {"env:API_KEY": "v1"})
        r = self.run_cli("set", "aws_secret", stdin="x\n")
        self.assertEqual(r.returncode, 2)
        r = self.run_cli("list")
        self.assertIn("env:API_KEY", r.stdout)
        self.assertNotIn("v1", r.stdout)
        r = self.run_cli("rm", "env:API_KEY")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(json.loads((self.hub / "secrets.json").read_text())["items"], {})

    def test_set_from_gh(self):
        (self.tools / "gh.token").write_text("ghp_local\n")
        r = self.run_cli("set", "github_token", "--from-gh")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(json.loads((self.hub / "secrets.json").read_text())["items"]["github_token"], "ghp_local")


if __name__ == "__main__":
    unittest.main(verbosity=1)
