#!/usr/bin/env python3
# What a failed connection reports to the hub (#5798): a cut-back is not a fail,
# a pick with the hub silent is pick:offline. Drives fleet-thin.py's connect_once.
# selftest-entry  (run-selftests.sh runs this file by its shebang; T525)
"""Stand-ins for pick / ssh / the hub; nothing leaves the process."""
import importlib.util
import os
from pathlib import Path
import tempfile
import unittest

BIN = Path(__file__).resolve().parent


def load():
    s = importlib.util.spec_from_file_location("thin_events", BIN / "fleet-thin.py")
    m = importlib.util.module_from_spec(s)
    s.loader.exec_module(m)
    return m


class Events(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="thin-events-test.")
        os.environ["HOME"] = self.tmp.name
        os.environ["XDG_CACHE_HOME"] = self.tmp.name + "/.cache"
        os.environ["FLEET_CLIENT_LOG"] = "0"
        self.m = load()
        self.t = self.m.Thin("", "m1", "v1")
        self.t.page_on = False
        self.t.ever_up = True
        self.evs = []
        self.t.ev = lambda kind, **f: self.evs.append(dict(f, event=kind))
        self.m.home_code = lambda since: ""

    def tearDown(self):
        self.tmp.cleanup()

    def fails(self):
        return [e for e in self.evs if e["event"] == "fail"]

    def pick_fails(self, hub):
        asked = []
        self.t.argv = lambda reconnect: (None, "1", "no route answered")
        self.m.hub_answers = lambda: asked.append(1) or hub
        rc, up, why = self.t.connect_once(True)
        self.assertEqual((rc, up), (1, False))
        self.assertEqual(len(asked), 1)
        return self.fails()[-1]["reason"]

    def test_pick_with_hub_silent_is_offline(self):
        self.assertEqual(self.pick_fails(False), "pick:offline")
        self.assertIs(self.t.hub_said[1], False)

    def test_pick_with_hub_answering_stays_pick(self):
        self.assertEqual(self.pick_fails(True), "pick")

    def test_pick_with_no_hub_stays_pick(self):
        self.assertEqual(self.pick_fails(None), "pick")

    def connect(self, cut):
        self.t.argv = lambda reconnect: ({"machine": "m1", "route": {"name": "lan"}, "argv": ["true"]}, "1", "")
        self.t.command = lambda j, extra, remote: ["true"]

        def pump(cmd, token, reconnect):
            self.t.cut_back = cut
            return 137 if cut else 255, None, None
        self.t.pump = pump
        return self.t.connect_once(True)

    def test_cut_back_is_not_a_fail(self):
        rc, up, _ = self.connect(True)
        self.assertFalse(up)
        self.assertEqual(self.fails(), [])

    def test_never_up_still_a_fail(self):
        self.connect(False)
        self.assertEqual([e["reason"] for e in self.fails()], ["never_up"])


if __name__ == "__main__":
    unittest.main()
