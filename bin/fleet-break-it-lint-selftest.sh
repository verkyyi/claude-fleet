#!/bin/bash
# fleet-break-it-lint-selftest.sh — docs/dev/BREAK-IT.md and the drills, held in
# lockstep, on EVERY PR (run-selftests.sh's SELFTEST_ALWAYS).
#
# The lint is bin/fleet-break-it-selftest.sh's own (BREAK_PART=lint runs it and
# nothing else): every row is 4 cells ending in `<id>` or 登记：<ticket>, every
# drilled row has its drill_<id> in one of the break-it files, every drill has its
# row, CLAUDE.md names the table. It used to ride inside each of the main file's
# parts, so a PR that selected none of them (the gate picks parts by drill since
# `--by-drill`) would have skipped it: a row with no drill could merge. A few
# seconds, no tmux.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
BREAK_PART=lint exec bash "$BIN/fleet-break-it-selftest.sh"
