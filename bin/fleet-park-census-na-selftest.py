#!/usr/bin/env python3
# selftest-entry
"""A window whose park column is empty (the home shell, a guide) is no agent
session: the census sums the sessions and leaves it out, instead of reading
the whole census as unknown (prod 2026-12-03: pods with nothing to do sent no
census and never slept). Drives bin/fleet_park_metrics.py summarize and
bin/fleet_hub_common.py inventory_row."""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fleet_park_metrics import summarize  # noqa: E402

IDLE = {"state": "awake", "rss_mb": 120.0, "saved_mb": None, "why": "idle", "eligible": True}
WORK = {"state": "awake", "rss_mb": 300.0, "saved_mb": None, "why": "working", "eligible": False}


class CensusNA(unittest.TestCase):
    def test_home_only_is_a_census_of_nothing(self):
        got = summarize([{"park_na": True}])
        self.assertIsNotNone(got)
        self.assertEqual((got["sessions_working"], got["sessions_idle"]), (0, 0))

    def test_home_beside_sessions_is_left_out(self):
        got = summarize([{"park_na": True}, {"park": IDLE}, {"park": WORK}])
        self.assertEqual((got["sessions_working"], got["sessions_idle"]), (1, 1))

    def test_an_older_adapter_still_says_unknown(self):
        self.assertIsNone(summarize([{"park": IDLE}, {}]))


if __name__ == "__main__":
    unittest.main()
