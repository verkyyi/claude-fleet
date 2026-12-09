#!/usr/bin/env python3
# fleet-mcp-pin-bump-selftest.py — the weekly MCP pin bump's edit and choices
# (bin/fleet-mcp-pin-bump.py, .github/workflows/mcp-pin.yml). No network: the
# module's registry lookup is a fake.
# selftest-entry  (run-selftests.sh runs this file by its shebang; T525)
"""Cases:

  A  the repo's own Dockerfile: exactly the two ARG lines, every pin readable
  B  rewrite moves only the named pins, every other byte stays; title names old → new
  C  bump: newer ⇒ moved; same ⇒ nothing (changed=0, no title); older ⇒ held, never
     a downgrade
  D  refusals: a version that is not dotted digits/letters, an unknown package, a
     Dockerfile with a pin line missing or doubled (exit 2, file untouched)
  E  a registry that cannot be read ⇒ exit 3, file untouched
  F  the pod image key leaves the pins out: conf/pod-image-inputs.list carries the
     `-extras/managed-node/Dockerfile` line whose ERE matches both ARG lines and
     nothing else in the Dockerfile
"""
import importlib.util
import io
import os
import re
import shutil
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
DOCKERFILE = os.path.join(REPO, "extras", "managed-node", "Dockerfile")
spec = importlib.util.spec_from_file_location("mcp_pin", os.path.join(HERE, "fleet-mcp-pin-bump.py"))
pin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pin)

FIXTURE = """FROM base
# a pin moves by editing these ARGs
ARG MCP_NPM="@upstash/context7-mcp@4.3.0 @playwright/mcp@0.0.83 @modelcontextprotocol/server-github@2025.4.8"
ARG MCP_FETCH_VERSION=2026.10.10
RUN npm install -g $MCP_NPM && uv tool install "mcp-server-fetch==$MCP_FETCH_VERSION"
"""


class T(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.f = os.path.join(self.d, "Dockerfile")
        self.write(FIXTURE)
        self._latest = pin.latest

    def tearDown(self):
        pin.latest = self._latest
        shutil.rmtree(self.d)

    def write(self, text):
        with open(self.f, "w") as fh:
            fh.write(text)

    def read(self):
        with open(self.f) as fh:
            return fh.read()

    def run_(self, *argv):
        out = io.StringIO()
        rc = pin.main(list(argv) + ["--dockerfile", self.f], out=out)
        return rc, out.getvalue()

    def fake(self, table):
        pin.latest = lambda kind, pkg: table[pkg]

    def test_A_repo_dockerfile(self):
        with open(DOCKERFILE) as fh:
            got = pin.pins(fh.read())
        self.assertEqual([p for p, _, _ in got], ["@upstash/context7-mcp", "@playwright/mcp",
                                                   "@modelcontextprotocol/server-github", "mcp-server-fetch"])
        self.assertEqual([k for _, _, k in got], ["npm", "npm", "npm", "pypi"])

    def test_B_rewrite(self):
        rc, out = self.run_("rewrite", "--set", "@playwright/mcp=0.0.90", "--set", "mcp-server-fetch=2026.12.5")
        self.assertEqual(rc, 0)
        want = FIXTURE.replace("@playwright/mcp@0.0.83", "@playwright/mcp@0.0.90").replace(
            "MCP_FETCH_VERSION=2026.10.10", "MCP_FETCH_VERSION=2026.12.5")
        self.assertEqual(self.read(), want)
        self.assertIn("change=@playwright/mcp 0.0.83 0.0.90", out)
        self.assertIn("change=mcp-server-fetch 2026.10.10 2026.12.5", out)
        self.assertIn("changed=2", out)
        self.assertIn("title=node image: bump MCP pins — @playwright/mcp 0.0.83 → 0.0.90, "
                      "mcp-server-fetch 2026.10.10 → 2026.12.5", out)
        # the same move again: nothing
        rc, out = self.run_("rewrite", "--set", "@playwright/mcp=0.0.90")
        self.assertEqual((rc, out), (0, "changed=0\n"))

    def test_C_bump(self):
        self.fake({"@upstash/context7-mcp": "4.9.8", "@playwright/mcp": "0.0.83",
                   "@modelcontextprotocol/server-github": "2025.1.1", "mcp-server-fetch": "2026.10.11"})
        rc, out = self.run_("bump")
        self.assertEqual(rc, 0)
        self.assertIn("held=@modelcontextprotocol/server-github 2025.4.8 2025.1.1", out)
        self.assertIn("changed=2", out)
        t = self.read()
        self.assertIn('"@upstash/context7-mcp@4.9.8 @playwright/mcp@0.0.83 @modelcontextprotocol/server-github@2025.4.8"', t)
        self.assertIn("ARG MCP_FETCH_VERSION=2026.10.11\n", t)
        # everything current: no change, no title, file untouched
        self.write(FIXTURE)
        self.fake({p: v for p, v, _ in pin.pins(FIXTURE)})
        rc, out = self.run_("bump")
        self.assertEqual((rc, out), (0, "changed=0\n"))
        self.assertEqual(self.read(), FIXTURE)
        # 0.0.100 is newer than 0.0.83 (numbers, not text)
        self.assertTrue(pin.newer("0.0.100", "0.0.83"))
        self.assertFalse(pin.newer("2025.4.8", "2025.4.8"))

    def test_D_refusals(self):
        for bad in ("1.0.0-rc.1", "latest", "1.0;rm", ""):
            rc, _ = self.run_("rewrite", "--set", "@playwright/mcp=" + bad)
            self.assertEqual(rc, 2, bad)
        self.assertEqual(self.run_("rewrite", "--set", "left-pad=1.0.0")[0], 2)
        self.fake({"@upstash/context7-mcp": "5.0.0-beta", "@playwright/mcp": "0.0.83",
                   "@modelcontextprotocol/server-github": "2025.4.8", "mcp-server-fetch": "2026.10.10"})
        self.assertEqual(self.run_("bump")[0], 2)
        self.assertEqual(self.read(), FIXTURE)
        for text in (FIXTURE.replace("ARG MCP_FETCH_VERSION=2026.10.10\n", ""),
                     FIXTURE + 'ARG MCP_NPM="x@1.0.0"\n'):
            self.write(text)
            self.assertEqual(self.run_("current")[0], 2)
            self.assertEqual(self.run_("rewrite", "--set", "@playwright/mcp=0.0.90")[0], 2)
            self.assertEqual(self.read(), text)

    def test_E_registry_down(self):
        def down(kind, pkg):
            raise OSError("no route")
        pin.latest = down
        self.assertEqual(self.run_("bump")[0], 3)
        self.assertEqual(self.read(), FIXTURE)

    def test_F_pod_key_leaves_pins_out(self):
        with open(os.path.join(REPO, "conf", "pod-image-inputs.list")) as fh:
            soft = [l.strip()[1:].partition(" ") for l in fh if l.strip().startswith("-")]
        rx = [re.compile(r.strip()) for p, _, r in soft if p == "extras/managed-node/Dockerfile"]
        self.assertEqual(len(rx), 1)
        with open(DOCKERFILE) as fh:
            hit = [l for l in fh if rx[0].search(l)]
        self.assertEqual(len(hit), 2)
        self.assertTrue(hit[0].startswith("ARG MCP_NPM=") and hit[1].startswith("ARG MCP_FETCH_VERSION="))


if __name__ == "__main__":
    unittest.main(verbosity=1)
