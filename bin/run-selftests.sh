#!/bin/sh
# run-selftests.sh — the single aggregate gate for the fleet's hermetic selftests.
#
# Discovers every `bin/*-selftest.sh` (there is no registry to keep in sync — a
# new selftest is picked up the moment it lands), runs each in turn, prints a
# per-test PASS/FAIL line WITH ITS DURATION, lists the slowest few, and exits
# non-zero if ANY test failed. This is what CI runs
# (.github/workflows/selftests.yml) — since issue #1374 as `--changed <base>`, the
# related tests only (see below). Workers don't run it locally before pushing: CI
# is the verdict, and `run-selftests.sh <name>` reproduces one CI failure.
#
# Convention every selftest already follows: exit 0 = pass, non-zero = fail
# (a test that needs an absent tool — e.g. jq — SKIPs cleanly with exit 0). The
# runner is therefore marker-agnostic: it trusts the exit code, not the wording.
#
# SHARDING, and why not in-process parallelism (issue #681)
# ----------------------------------------------------------
# The suite had grown to 120 tests and ~9 minutes against a `timeout-minutes: 10`
# gate — one minute of margin, already spent once. The consequence is not "CI is
# slow" but that green stops meaning anything: a timeout red looks exactly like a
# real red, so people start re-running by reflex, which undoes what #660 just
# bought (a self-check you can trust).
#
# `--shard K/N` runs the K-th of N slices, so CI fans the suite out over N
# runners (each slice still SEQUENTIAL) and the wall clock drops by ~N.
#
# The tempting alternative — run the tests concurrently inside one runner — was
# built, measured and rejected. It works, 8-wide: 196s against 1428s of summed
# test time. But two tests went red on the first full parallel run and passed
# alone, and the cause was not shared state: several selftests carry a REAL-TIME
# budget that only holds on an idle box. needs-reconcile-selftest.sh was the
# exemplar — it drives the spinner with `FLEET_NEEDS_RECONCILE_SECS=1`, and the
# strike table it asserts on went stale after 3×that, so its arm-then-act pair had
# to complete inside 3 wall seconds. That one is FIXED (#691: the strike TTL became
# its own knob, so the test pins the rule by count and not by clock) — but it was
# one of ~9 tests with a window of that shape, and the rest still have theirs.
# Widening them all would mean loosening the exact assertions that make them worth
# having, to buy speed a second runner gives away for free. Sharding needs no test
# to change: every test still runs alone on its own box, under the conditions it
# was written for, so the gate cannot become flakier — which is the one thing this
# whole issue is about.
#
# The server-spawning tests isolate onto a private `-S` socket and reap it via an
# EXIT+signal trap, so a normal (even failing) run leaves no litter. A run KILLED
# outright (SIGKILL/OOM) can still orphan a socket or server — `fleet-selftest-reap.sh`
# is the backstop that sweeps that debris (dead sockets, aged `*selftest*` servers
# + temp dirs) without ever touching the shared `default` server (issue #152).
#
# Each test's own output streams through (so CI logs show what a failure printed);
# the runner adds the PASS/FAIL line, the slowest-tests list and a final summary.
# Runnable from anywhere — it resolves its own dir (the repo's bin/).
#
# Usage: run-selftests.sh [--shard K/N] [NAME ...]
#   no args     every bin/*-selftest.sh — the CI gate.
#   --shard K/N run only the K-th of N slices (1-based). The slices are packed by
#               each test's recorded cost (bin/selftest-durations.txt, issue #1390):
#               longest first, each into the lightest slice, so no coincidence of
#               names can stack the slow tests into one. A NEW test (no row) costs
#               the table's median and rebalances the slices by itself.
#   --durations F pack by table F instead: a bare name is a file beside this script
#               (the release train's own Macs use selftest-durations-fleet-ci.txt,
#               issue #3145); a missing one falls back to selftest-durations.txt.
#   --solo S    (with --shard; the release train in the cluster — issue #3865) a test
#               costed over S seconds gets a slice of its own: it is dealt into an
#               empty slice and nothing joins it, while a slice is left for the rest.
#   --changed B run only the tests related to what changed since B (see below).
#   --list-only (with --changed — issue #3871) run nothing: print the names of the
#               tests the selection picked, one per line (no `select:` lines; the
#               full-suite fallback prints every test, a change that maps to none
#               prints nothing), exit 0.
#   --among "F …" (with --changed --list-only — issue #4794) select among the files
#               F (paths from bin/, `../x` for one outside it) instead of the
#               selftests, by the same rules a)–c): a changed F itself, an F naming a
#               changed basename, an F naming a touched lib function. No lint group,
#               no parts; the full-suite fallback lists every F. A PR workflow that
#               runs its own entry scripts asks it whether this change is theirs
#               (bin/ci-plan.sh).
#   --by-drill  (with --changed; the PR GATE only) the main BREAK-IT selftest
#               (fleet-break-it-selftest.sh, ~1400 s in 36 parts) is taken by its
#               DRILLS, not whole: bin/fleet-break-it-select.py maps each changed file
#               to the drills whose body, doc comment, helper or header-table entry
#               names it (a docs/dev/BREAK-IT.md row, a break-it-durations.txt row: that
#               drill), and each drill to its one part `<entry>#K`; shared top-level
#               code ⇒ every part. Its answer is checked against the file's own slices
#               (BREAK_LIST=1): a disagreement exits 2 — red, never quietly narrower
#               (BREAK-IT breakit-drill-unselected); a selector that cannot answer ⇒
#               every part. The release train, the nightly and a dispatch never pass
#               it: they run every part the plain rule selects.
#   --exact     (with --changed — issue #4794) diff from B itself, not from its merge
#               base with HEAD: B may be any commit or TREE, even one off HEAD's
#               history (a PR's merge tree the train reuses — bin/fleet-train-reuse.sh).
#   --proven F  (with --changed; the RELEASE TRAIN only — issue #4794) skip a selected
#               test F names (lines `<test><TAB><why>`, bin/fleet-train-reuse.sh): it
#               passed on a PR's merge tree this change does not touch it from. Prints
#               `REUSED <test> ← <why>`; before the deal, so the shards still partition.
#   --passed F  (with --shard; the release train's cut-short rerun — issue #4914) skip
#               a test of THIS slice that F names (one per line, the first word): it
#               passed on the attempt the shard's deadline cut short
#               (bin/fleet-shard-run.sh --resume-opt). After the deal, so every
#               shard still gets the slice the first attempt had; prints
#               `PASSED-BEFORE <test>` for each one left out.
#   --quarantine LIST   (with --changed; the RELEASE TRAIN only — issue #3243) skip a
#               test LIST holds in force (bin/fleet-train-quarantine.sh, the one
#               reader) unless this change touches it; prints `QUARANTINED <test> …`.
#   --prev-fails FILE   (with --changed; the train only) the tests red on the previous
#               train (another sha): one red again here, untouched by this change, is
#               printed `QUARANTINE <test> …` and not counted as a failure — the train
#               files its issue and writes the entry (record). One red never is.
#   --drill-red TEST    count TEST as failed after it runs (the quarantine drill only;
#               a --retry-red rerun is counted red too — a red the rerun cannot hide).
#   --retry-red N   (the RELEASE TRAIN only — issue #3866) a test that FAILs runs ONCE
#               more, alone, through the same prelude; green then ⇒ `FLAKY <test> …`
#               and the shard stays green (the train ships and files it), red again ⇒
#               the old verdict (QUARANTINE / FAIL). N is 0 or 1 — never more than one
#               rerun; a TIMEOUT is never rerun. The PR gate and the nightly never pass it.
#   --drill-flaky TEST  count TEST's FIRST run red; its rerun is its own (the flaky drill).
#   --retry-infra N (the PR GATE — selftests.yml) a red test whose own output says the
#               RUNNER failed it — tmux could not start a server (`'new-session' …
#               returned non-zero exit status`, `server exited unexpectedly`,
#               `create window failed: fork failed`) or a network fetch did (`Could
#               not resolve host`, `Temporary failure in name resolution`, `fatal:
#               unable to access 'https://`, curl exit 6 / 35) — runs ONCE more, alone;
#               the first run is said `INFRA-RETRY <test> … <the line>`. Green then is
#               a PASS with that line above it; red again is the FAIL it was. A red
#               with none of those lines (an assertion) is never rerun, nor a TIMEOUT;
#               N is 0 or 1; with --retry-red (the train's own rerun) it does nothing.
#   --plan      run nothing: print ONE line `plan tests=<n> total=<s> shards=<N>
#               heaviest=<s>` — the selection's recorded cost, and the heaviest of
#               the N slices --shard K/N would deal (K is ignored). The release
#               train sizes its matrix and step bound by it (issue #3241,
#               bin/fleet-train-plan.sh). Seconds are the durations table's.
#   --ids       run nothing: print the test ids of the named tests (every test with no
#               NAME), one per line, exit 0 — what the durations and quarantine tools
#               check their rows against.
#   NAME        run only the named tests. The `-selftest.sh` suffix is optional, and a
#               shell glob works (`run-selftests.sh 'dash-*'`), so chasing one red test
#               still goes through the same hermetic prelude CI uses. A NAME that
#               matches nothing is an error, never a silent all-green. A NAME is every
#               part of that test; `foo#2` (or `foo-selftest.sh#2`) is the one part.
#
# TEST IDS (T525, EPIC T516 C3). A test is an ENTRY file — every *-selftest.sh, and a
# *-selftest.py carrying a line `# selftest-entry` (run by its own shebang, no .sh
# around it) — or one PART of an entry. An entry cut into parts says so in its own
# header, never with a file per part:
#   # selftest-parts: N [VAR]     ids <entry>#1..#N, part k runs with VAR=k/N in its
#                                 environment (VAR: SELFTEST_PART, else e.g. BREAK_PART)
#   # selftest-part: K [V=x ...] [ARG ...]
#                                 id <entry>#K runs with exactly that environment and
#                                 argv instead (a part regrouped by case names)
# The shards, --changed, --proven, --passed, the quarantine, the durations tables and
# the PASS/FAIL lines all count ids. A part file's old name (`foo-2-selftest.sh`, a
# `.sh` that only ran a `.py`) still reads as its id in a durations table or the
# quarantine list for one version (legacy_map below).
#
# Env: FLEET_SELFTEST_SLOWEST       how many slow tests to list (default 10, 0 = none)
#      FLEET_SELFTEST_TEST_TIMEOUT  per-test ceiling in seconds (default 600, 0 = none);
#                                   a test past it is killed, counted TIMEOUT (a
#                                   failure), and the run goes on to the next one
#      FLEET_HEAVY=0                skip the machine-wide heavy-job queue (see below)
set -u

unset CDPATH  # keep `cd` from echoing/jumping via a user's CDPATH
script_dir=$(cd -- "$(dirname -- "$0")" && pwd)

# Hermetic INSTALL ROOT (issue #660) — the uniform prelude, applied once here.
# ---------------------------------------------------------------------------------
# Every fleet script reads the global config as `$BIN/../fleet.conf`, relative to its
# own bin/. Run this gate from a clean checkout and there is no such file, so every
# script takes its defaults. Run it from the LIVE install — the most natural way for
# an operator to check a machine — and `$BIN/..` is `~/.claude/fleet`, so the
# operator's REAL config loads: FLEET_REPO, FLEET_MAIN, FLEET_CTX_WINDOW,
# CCQUOTA_HUB_URL … Six tests went red that way on a commit that is all-green from a
# checkout, and a gate that is red for reasons unrelated to the code is worse than no
# gate — it teaches people to ignore the colour.
#
# The fix is ONE prelude here, not a per-test unset list (which always misses one, and
# misses every test written after it): re-run the whole suite from a SHADOW install
# root — a mirror of this one, with bin/ as a real dir of symlinks so `..` stays
# honest, read-only (no logs/ — records are $FLEET_CONF_DIR/logs), and NO fleet.conf — with the FLEET_*/CCQUOTA_* environment
# stripped on the way in (the conf's second route; see below). See
# bin/selftest-shadow-root.sh for why the file half is a ROOT SWAP and not an env knob
# pointing every load site at /dev/null: such a knob would also neutralise the sandbox
# bin/ + fleet.conf that several tests build on purpose.
#
# FLEET_SELFTEST_ROOT marks "already inside the shadow" and breaks the recursion.
# FLEET_SELFTEST_NO_SHADOW=1 runs in place — the escape hatch, and the control the
# meta-test (bin/selftest-isolation-selftest.sh) uses to prove the shadow is what
# does the work.
if [ -z "${FLEET_SELFTEST_ROOT:-}" ] && [ -z "${FLEET_SELFTEST_NO_SHADOW:-}" ]; then
  shadow=$("$script_dir/selftest-shadow-root.sh") || {
    echo "run-selftests: could not build the hermetic shadow root" >&2; exit 2; }
  # The temp root holds only symlinks and the conf dir, so this rm never reaches the
  # real tree; it is read-only (#4668), so the builder's --rm takes it away.
  # INT/TERM/HUP as well as EXIT: a ^C mid-suite must not leave litter, and must
  # stop the run rather than fall through to the summary.
  trap 'sh "$script_dir/selftest-shadow-root.sh" --rm "$shadow"' EXIT
  trap 'sh "$script_dir/selftest-shadow-root.sh" --rm "$shadow"; exit 130' INT TERM HUP

  # The conf reaches the suite by a SECOND route, and the shadow root closes only the
  # first (issue #660). A fleet conf may `export` its keys — the live one exports
  # CCQUOTA_HUB_URL / CCQUOTA_VIEWER_TOKEN — and bin/fleet-claude.sh sources the conf
  # before launching the agent, so every worker pane already HAS them in its
  # environment. Run the gate from a pane (which is where an operator runs it) and
  # they arrive without the file being read at all. Drop the whole FLEET_*/CCQUOTA_*
  # family so the suite sees the same environment in a pane, a bare login shell and
  # CI — minus the FLEET_SELFTEST_* knobs that steer this runner itself. Those are
  # runner ARGUMENTS that happen to arrive as environment variables, not fleet
  # config, so scrubbing them would mean the outer half honours a knob the inner
  # half never sees. FLEET_SELFTEST_SLOWEST was exactly that bug: set to 0, it
  # still printed the table, and only on Linux — because of the caveat below.
  #
  # TWO `-e`, never one `\|` (issue #689). `\|` alternation inside a BRE is a GNU
  # sed extension: BSD sed (macOS) neither matches it nor complains, so the older
  # one-expression form left `$scrub` EMPTY on a Mac and this whole half was a
  # SILENT no-op there — the env route was wide open on the very machine an
  # operator runs the gate from, while CI (GNU sed) scrubbed normally and showed
  # nothing. Two expressions are equivalent and portable, so keep them split; the
  # divergence is invisible until the two platforms disagree about a knob.
  # Part E of selftest-isolation-selftest.sh pins the behaviour end to end: a
  # poisoned FLEET_*/CCQUOTA_* environment must not reach the suite, and the
  # FLEET_SELFTEST_* knobs must.
  scrub=''
  for v in $(env 2>/dev/null | sed -n -e 's/^\(FLEET_[A-Za-z0-9_]*\)=.*/\1/p' \
                                      -e 's/^\(CCQUOTA_[A-Za-z0-9_]*\)=.*/\1/p'); do
    case "$v" in
      FLEET_SELFTEST_ROOT|FLEET_SELFTEST_NO_SHADOW|FLEET_SELFTEST_SLOWEST) continue ;;
      FLEET_SELFTEST_TEST_TIMEOUT) continue ;;
    esac
    scrub="$scrub -u $v"
  done
  # the operator's conf dir, named for the inner half's message-record guard (T741)
  # before the scrub drops it — never read as config there
  real_conf="${FLEET_CONF_DIR:-}"
  # The whole gate queues on the MACHINE-WIDE heavy-job semaphore (issue #1150, on
  # #1295's fleet-heavy.sh): an EPIC routinely puts 3-4 workers into this gate at
  # once, and together they drove the box to load 48 — which is how one test hung
  # for 77 minutes (2026-09-24). Queuing beats refusing: a refused gate leaves a
  # worker idle with nothing to wake it, a queued one simply starts later. The hook
  # (hooks/bash-guard.py) already prefixes the wrapper onto a `run-selftests.sh`
  # typed in a pane; this covers every other route (a script, a pre-push hook, a
  # shell). Already holding a slot (FLEET_HEAVY_HELD=1, the hook's wrapper) → the
  # nested call runs straight through, so the two never deadlock. The wrapper sits
  # OUTSIDE `env $scrub`, so the FLEET_HEAVY_* it exports are scrubbed before the
  # suite sees them — all but FLEET_HEAVY_HELD=1, set back on purpose: the suite
  # runs INSIDE this slot, so a test that drives a nested gate (the isolation and
  # shard selftests do) must pass straight through rather than queue behind its own
  # parent. fleet-heavy-selftest.sh unsets it before it tests the queue. FLEET_HEAVY=0
  # or a missing wrapper runs ungated.
  # A run of NAMED tests (no glob, no option) is light (issue #1313) — the same
  # rule the hook's FLEET_HEAVY_LIGHT_RE_DEFAULT applies to a typed command — so it
  # never queues behind three full gates; no argument, a glob or --shard still does.
  light=0
  if [ "$#" -gt 0 ]; then
    light=1
    for a in "$@"; do
      case "$a" in -*|*'*'*|*'?'*|*'['*|'') light=0 ;; esac
    done
    # --list-only / --ids run nothing (issue #3871): never a slot of the queue
    for a in "$@"; do case "$a" in --list-only|--ids) light=1 ;; esac; done
  fi
  heavy=''
  if [ "$light" = 0 ] && [ "${FLEET_HEAVY:-1}" != 0 ] && [ -x "$script_dir/fleet-heavy.sh" ]; then
    heavy="$script_dir/fleet-heavy.sh --label selftests --"
    # The list above was read from OUR environment, before the wrapper exports its
    # own keys — so name them, or they reach the suite (the slot dir among them).
    scrub="$scrub -u FLEET_HEAVY -u FLEET_HEAVY_SLOTS -u FLEET_HEAVY_WAIT -u FLEET_HEAVY_DIR -u FLEET_HEAVY_RE -u FLEET_HEAVY_LIGHT_RE"
  fi
  # shellcheck disable=SC2086  # intentional: $heavy and $scrub are argument lists
  $heavy env $scrub FLEET_HEAVY_HELD=1 FLEET_SELFTEST_ROOT="$shadow" FLEET_SELFTEST_REAL_CONF="$real_conf" \
    sh "$shadow/bin/run-selftests.sh" "$@"
  exit $?
fi

start_dir=$(pwd)
cd "$script_dir" || { echo "run-selftests: cannot cd to bin dir ($script_dir)" >&2; exit 2; }

# Hermetic env (issue #399): fleet-lib.sh now sources the sibling fleet.conf on load
# and EXPORTS the global-only cap keys. In CI that's a no-op (a fresh checkout has no
# repo-root fleet.conf), but a worker reproducing this gate from the LIVE install
# (~/.claude/fleet/bin/run-selftests.sh) would otherwise let the machine's real
# fleet.conf (e.g. FLEET_GLOBAL_MAX_SESSIONS=20) leak into tests that read the cap.
# Skip the auto-source and clear any inherited global-only keys so every test starts
# from the same pristine env it gets in CI, wherever the runner is invoked from.
# (Belt-and-braces since #660: inside the shadow root there IS no sibling conf. Kept
# so FLEET_SELFTEST_NO_SHADOW=1 keeps the isolation it had before.)
export FLEET_SKIP_GLOBAL_CONF=1
unset FLEET_GLOBAL_MAX_SESSIONS 2>/dev/null || true
# The machine-admission gate (issue #1090) reads the HOST's real memory + load, so
# every spawn-path test would go red on a busy box (or a busy CI runner) for a reason
# that has nothing to do with it. Off for the suite; fleet-admit-selftest.sh turns it
# back on against stubbed probes.
export FLEET_ADMIT=0
# A login's direct sessions (bin/fleet_direct_sessions.py) are read off the HOST:
# `claude agents` of whoever runs the suite. They are off unless a login turned
# them on — but one that did exports the key to its sessions (a global-only key,
# as the cap above), and a worker running the suite there would have every test
# that reads the inventory or runs `fleet ls` list that person's own Claude Code
# sessions beside its fixtures. 0 for the suite, whatever was inherited;
# fleet-direct-sessions-selftest.sh turns it on against a stand-in `claude`.
export FLEET_DIRECT_SESSIONS=0
# Every collector tick publishes this login's session count to a MACHINE-level dir
# the other logins' caps read (issue #1301). A test tick counting its own fake fleet
# must never land there — it would overwrite the operator's real row for up to the
# stale bound. A throwaway dir, inside the shadow root's conf dir when there is one
# (the shadow itself is read-only, #4668).
FLEET_MACHINE_SESSIONS_DIR="${FLEET_SELFTEST_ROOT:+$FLEET_SELFTEST_ROOT/conf-dir}"
FLEET_MACHINE_SESSIONS_DIR="${FLEET_MACHINE_SESSIONS_DIR:-${TMPDIR:-/tmp}/fleet-selftest-$$}/machine-sessions"
export FLEET_MACHINE_SESSIONS_DIR

# The PER-FLEET confs are the same leak one directory over (issue #660): fleet_load_conf
# reads $FLEET_CONF_DIR/fleets/<sess>/conf, defaulting to the operator's real
# ~/.config/claude-fleet. 68 of the tests already point this at their own sandbox and
# keep winning — this only covers the rest, which would otherwise read (and, via the
# config modal, write) the live fleets' overlays. Only inside the shadow root: there
# is nowhere safe to put it when running in place.
if [ -n "${FLEET_SELFTEST_ROOT:-}" ] && [ -d "$FLEET_SELFTEST_ROOT/conf-dir" ]; then
  FLEET_CONF_DIR="$FLEET_SELFTEST_ROOT/conf-dir"; export FLEET_CONF_DIR
fi

# The person's message record is never a test's (T741): a test that points a
# notice at it — its own FLEET_CONF_DIR set to the real one, a drill command copied
# into a leg — is refused by bin/fleet_notice.py (FLEET_NOTICE_FORBID, the login's
# own record and the operator's conf dir's), which touches FLEET_NOTICE_FORBID_HIT;
# the runner reds that test (run_test). 2026-10-20 a hand-run drill's 「入口不通 —
# https://127.0.0.1:9」 reached the person's ⌘P 消息.
notice_home=$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null) || notice_home=$HOME
FLEET_NOTICE_FORBID="$notice_home/.config/claude-fleet/logs/notices.ndjson"
case "${FLEET_SELFTEST_REAL_CONF:-}" in
  ''|"${FLEET_CONF_DIR:-}") ;;
  *) FLEET_NOTICE_FORBID="$FLEET_NOTICE_FORBID:$FLEET_SELFTEST_REAL_CONF/logs/notices.ndjson" ;;
esac
export FLEET_NOTICE_FORBID
unset FLEET_SELFTEST_REAL_CONF notice_home

# --shard K/N — take the K-th of N slices. Parsed off the FRONT of the arg list (a
# selftest name never starts with `-`), so `run-selftests.sh --shard 1/4 'dash-*'`
# works. Forwarded verbatim through the shadow re-exec above, so it is only ever
# parsed here, in the inner run.
shard_k=1 shard_n=1 changed_base='' dur_spec='' q_list='' q_prev='' drill_red='' plan=0
retry_red=0 retry_infra=0 drill_flaky='' solo=0 list_only=0 among='' exact=0 proven='' passed_before='' ids_only=0
by_drill=0
# a relative path is the caller's, not this bin dir's
abspath() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$start_dir" "$1" ;; esac; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --quarantine) [ "$#" -ge 2 ] && [ -f "$2" ] \
                    || { echo "run-selftests: --quarantine needs a list file" >&2; exit 2; }
                  q_list=$(abspath "$2"); shift 2; continue ;;
    --prev-fails) [ "$#" -ge 2 ] && [ -f "$2" ] \
                    || { echo "run-selftests: --prev-fails needs a file of test names" >&2; exit 2; }
                  q_prev=$(abspath "$2"); shift 2; continue ;;
    --drill-red)  [ "$#" -ge 2 ] && [ -n "$2" ] \
                    || { echo "run-selftests: --drill-red needs a test name" >&2; exit 2; }
                  drill_red=$2; shift 2; continue ;;
    --drill-flaky) [ "$#" -ge 2 ] && [ -n "$2" ] \
                    || { echo "run-selftests: --drill-flaky needs a test name" >&2; exit 2; }
                  drill_flaky=$2; shift 2; continue ;;
    --retry-infra) case "${2:-}" in 0|1) retry_infra=$2 ;;
                    *) echo "run-selftests: --retry-infra takes 0 or 1 (one rerun at most)" >&2; exit 2 ;; esac
                  shift 2; continue ;;
    --retry-red)  case "${2:-}" in 0|1) retry_red=$2 ;;
                    *) echo "run-selftests: --retry-red takes 0 or 1 (one rerun at most)" >&2; exit 2 ;; esac
                  shift 2; continue ;;
    --shard) [ "$#" -ge 2 ] || { echo "run-selftests: --shard needs K/N" >&2; exit 2; }
             shard_spec=$2; shift 2 ;;
    --shard=*) shard_spec=${1#--shard=}; shift ;;
    --plan)  plan=1; shift; continue ;;
    --list-only) list_only=1; shift; continue ;;
    --ids)   ids_only=1; shift; continue ;;
    --exact) exact=1; shift; continue ;;
    --by-drill) by_drill=1; shift; continue ;;
    --proven) [ "$#" -ge 2 ] && [ -f "$2" ] \
                || { echo "run-selftests: --proven needs a file of test names" >&2; exit 2; }
              proven=$(abspath "$2"); shift 2; continue ;;
    --passed) [ "$#" -ge 2 ] && [ -f "$(abspath "$2")" ] \
                || { echo "run-selftests: --passed needs a file of test names" >&2; exit 2; }
              passed_before=$(abspath "$2"); shift 2; continue ;;
    --among) [ "$#" -ge 2 ] && [ -n "$2" ] \
               || { echo "run-selftests: --among needs a list of files" >&2; exit 2; }
             among=$2; shift 2; continue ;;
    --solo)  case "${2:-}" in ''|*[!0-9]*) echo "run-selftests: --solo needs whole seconds" >&2; exit 2 ;; esac
             solo=$2; shift 2; continue ;;
    --durations) [ "$#" -ge 2 ] && [ -n "$2" ] \
                   || { echo "run-selftests: --durations needs a table file" >&2; exit 2; }
                 dur_spec=$2; shift 2; continue ;;
    --changed) [ "$#" -ge 2 ] && [ -n "$2" ] \
                 || { echo "run-selftests: --changed needs a base revision" >&2; exit 2; }
               changed_base=$2; shift 2; continue ;;
    --changed=*) changed_base=${1#--changed=}
               [ -n "$changed_base" ] \
                 || { echo "run-selftests: --changed needs a base revision" >&2; exit 2; }
               shift; continue ;;
    --)      shift; break ;;
    -*)      echo "run-selftests: unknown option '$1'" >&2; exit 2 ;;
    *)       break ;;
  esac
  # Shape first, so the range test below can never be handed a non-number. The
  # digit classes are what reject '', '1', '1/', '/4', '1/x' and '1/4/5'.
  case "$shard_spec" in
    *[!0-9/]*|*/*/*) shard_ok=0 ;;
    [0-9]*/[0-9]*)   shard_ok=1 ;;
    *)               shard_ok=0 ;;
  esac
  [ "$shard_ok" = 1 ] \
    || { echo "run-selftests: --shard wants K/N (e.g. 2/4), got '$shard_spec'" >&2; exit 2; }
  shard_k=${shard_spec%%/*}; shard_n=${shard_spec##*/}
  [ "$shard_n" -ge 1 ] && [ "$shard_k" -ge 1 ] && [ "$shard_k" -le "$shard_n" ] \
    || { echo "run-selftests: --shard K must be 1..N, got '$shard_spec'" >&2; exit 2; }
done

# The test ids (see TEST IDS at the top). selftest_entries: the entry files, in name
# order. id_rows FILE…: `<id><TAB><spec>` per test id, the spec being what the part
# runs with (`VAR=k/N`, or a `# selftest-part:` line's words; empty for a whole file).
selftest_entries() {
  { ls -- *-selftest.sh 2>/dev/null; grep -lE '^# selftest-entry([[:space:]]|$)' -- *-selftest.py 2>/dev/null; } | LC_ALL=C sort
}
id_rows() {
  [ "$#" -gt 0 ] || return 0
  awk '
    function flush(   k, top) {
      top = (n > mx) ? n : mx
      if (!top) { print f "\t"; if (self > 1) print "!\t" f "\t" self; return }
      for (k = 1; k <= top; k++)
        if (k in ex) print f "#" k "\t" ex[k]
        else print f "#" k "\t" var "=" k "/" n
    }
    FNR == 1 { if (f != "") flush(); f = FILENAME; n = 0; mx = 0; self = 0; var = "SELFTEST_PART"; split("", ex) }
    # a test that slices itself by default (`${SELFTEST_PART:-1/N}`, `${BREAK_PART:=1/N}`)
    match($0, /\$\{(SELFTEST|BREAK)_PART:[-=]1\/[0-9]+\}/) {
      d = substr($0, RSTART, RLENGTH); sub(/^.*1\//, "", d); sub(/\}$/, "", d); if (d + 0 > self) self = d + 0
    }
    /^# selftest-parts: [0-9]+([ \t]|$)/ { n = $3 + 0; if (NF >= 4) var = $4 }
    /^# selftest-part: [0-9]+([ \t]|$)/ {
      k = $3 + 0; s = $0; sub(/^# selftest-part: [0-9]+[ \t]*/, "", s); ex[k] = s; if (k > mx) mx = k
    }
    END { if (f != "") flush() }' "$@"
}
# shellcheck disable=SC2046  # intentional: entry names carry no whitespace
all_rows=$(id_rows $(selftest_entries))
# A test that runs 1/N of itself by default but declares no parts would run as ONE
# id — its other N-1 slices never, and the gate green (BREAK-IT
# selftest-part-id-mismatch). Refused here, before anything runs or is listed.
undeclared=$(printf '%s\n' "$all_rows" | awk -F '\t' '$1 == "!" { printf "  %s slices itself 1/%s by default\n", $2, $3 }')
if [ -n "$undeclared" ]; then
  printf 'run-selftests: a test cut into parts must declare them (`# selftest-parts: N`):\n%s\n' "$undeclared" >&2
  exit 2
fi
all_rows=$(printf '%s\n' "$all_rows" | awk -F '\t' '$1 != "!"')
# ids_of FILE… — the ids of those entry files, in order; an id itself (`foo#2`, a
# --by-drill part) is that one id.
ids_of() {
  printf '%s\n' "$all_rows" | awk -F '\t' -v files=" $* " '
    NF { f = $1; sub(/#[0-9]+$/, "", f); if (index(files, " " f " ") || index(files, " " $1 " ")) print $1 }'
}
# legacy_map — `L <old name> <id>` for every name a test had before ids (T525): a
# part file `foo-<k>-selftest.sh` (k ≥ 2), the entry's own name for part 1, and a
# `foo-selftest.sh` that only ran `foo-selftest.py`. Read by the durations deal and
# the quarantine below, never by a NAME argument.  # compat-1v: 下一批删
legacy_map() {
  printf '%s\n' "$all_rows" | awk -F '\t' '
    NF {
      id = $1; f = id; k = 0
      if (match(f, /#[0-9]+$/)) { k = substr(f, RSTART + 1) + 0; f = substr(f, 1, RSTART - 1) }
      stem = f; sub(/-selftest\.(sh|py)$/, "", stem)
      if (k > 1) print "L " stem "-" k "-selftest.sh " id
      else if (f ~ /\.py$/) print "L " stem "-selftest.sh " id
      else if (k == 1) print "L " f " " id
    }'
}
# legacy_rename — rows on stdin, after legacy_map's lines: a first field that is an
# old name becomes its id.  # compat-1v: 下一批删
legacy_rename() {
  { legacy_map; cat; } | awk '
    $1 == "L" && NF == 3 { to[$2] = $3; next }
    NF && ($1 in to) { $1 = to[$1] }
    { print }'
}
if [ "$ids_only" = 1 ] && [ -z "$changed_base" ]; then
  if [ "$#" -eq 0 ]; then printf '%s\n' "$all_rows" | cut -f1; exit 0; fi
fi

# --changed <base> — run only the tests RELATED to what changed since <base>
# (issue #1374). Every PR used to run the full 270-test suite three times (branch
# push, pull_request, master push) plus once more on the worker's own box; this is
# what lets CI run only the tests a change can actually break. A test is selected
# when ANY of these hits, and the reason is printed as `select: <test> ← <reason>`:
#   a) it is itself a changed *-selftest.sh;
#   b) its source names a changed file's BASENAME (a file under one of the shipped
#      trees below — `docs/` and the READMEs select nothing of their own); an
#      extensionless one (bin/fleet) only as a path, `/<name>` (issue #1734);
#   c) for a shared LIBRARY (bin/*lib.sh), where the basename is in nearly every
#      test: its source names a FUNCTION whose body the diff touched (old or new
#      side, so a removed function still selects its callers' tests);
#   d) it is in SELFTEST_ALWAYS — the lint-type tests that scan the whole tree, so
#      no filename rule could ever pick them.
#   e) it goes WITH a selected test — a line `# selftest-part-of: <test>` (issue
#      #2955): a test of its own whose files are named only in that one.
# With --by-drill (the PR gate) the main BREAK-IT selftest is the exception: what
# reaches it (rules a–c, or a docs/dev/BREAK-IT.md / break-it-durations.txt row)
# selects the PARTS that run the drills naming it (bin/fleet-break-it-select.py).
# A selected entry runs as every one of its ids (TEST IDS above); --list-only prints
# the ids.
# A change to the harness itself (SELFTEST_HARNESS) — or a base that does not
# resolve — falls back to the FULL suite: never trust a selector to vet its own
# edit. The diff is base...HEAD (from the merge base), committed changes only.
# fleet-break-it-lint: the BREAK-IT table ⇔ drills lockstep (a few seconds) — every PR,
# now that --by-drill runs only some parts of the main break-it selftest.
SELFTEST_ALWAYS='portability dash-keymap conf-surface fleet-plugin selftest-isolation gone fleet-break-it-lint'
# The planner is harness too: the PR plan (bin/ci-plan.sh, ci.yml) and the
# --by-drill selector with the slices it reads (fleet-break-it-select.py · -part.py).
SELFTEST_HARNESS='bin/run-selftests.sh bin/selftest-shadow-root.sh .github/workflows/selftests*.yml bin/ci-plan.sh .github/workflows/ci.yml bin/fleet-break-it-select.py bin/fleet-break-it-part.py'

# lib_funcs <rev> <path> <ranges> — the functions of <path>@<rev> whose bodies cover
# any of <ranges> ("first-last ..."). A function's body runs from its definition
# line to the next definition: top-level code between two functions is charged to
# the one above it, which over-selects — the safe direction. A touched line above
# the FIRST function (a library default like `FLEET_CONF_DIR=...`) yields the
# variable it assigns instead, so a changed default still selects its readers.
lib_funcs() {
  git -C "$repo_dir" show "$1:$2" 2>/dev/null | awk -v ranges="$3" '
    BEGIN { n = split(ranges, r, " ") ; for (i = 1; i <= n; i++) { split(r[i], ab, "-"); lo[i] = ab[1]; hi[i] = ab[2] } }
    {
      if (match($0, /^[[:space:]]*(function[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(\)/)) {
        f = substr($0, RSTART, RLENGTH)
        sub(/^[[:space:]]*(function[[:space:]]+)?/, "", f); sub(/[[:space:]]*\(\)$/, "", f)
        cur = f
      }
      hit = 0
      for (i = 1; i <= n; i++) if (NR >= lo[i] && NR <= hi[i]) { hit = 1; break }
      if (!hit) next
      if (cur != "") { print cur; next }
      # Above the first function: name the VARIABLE the line assigns, if any.
      if (match($0, /^[[:space:]]*(export[[:space:]]+|readonly[[:space:]]+|:[[:space:]]+"?\$\{)?[A-Za-z_][A-Za-z0-9_]*[:]?=/)) {
        v = substr($0, RSTART, RLENGTH)
        sub(/^[[:space:]]*(export[[:space:]]+|readonly[[:space:]]+|:[[:space:]]+"?\$\{)?/, "", v); sub(/[:]?=$/, "", v)
        print v
      }
    }' | sort -u
}

# hunk_ranges <old|new> — read `git diff -U0` and print the touched line ranges of
# one side ("first-last", one per hunk; a pure insert/delete has none on its empty side).
hunk_ranges() {
  awk -v side="$1" '/^@@ / {
      spec = (side == "old") ? $2 : $3; sub(/^[-+]/, "", spec)
      c = split(spec, p, ","); start = p[1]; len = (c > 1) ? p[2] : 1
      if (len > 0) printf "%d-%d ", start, start + len - 1
    }'
}

# --quarantine / --prev-fails judge "does this change touch the test?", which only
# --changed can answer — the train's options, never a PR's or the nightly's.
if [ "$list_only" = 1 ] && [ -z "$changed_base" ]; then
  echo "run-selftests: --list-only needs --changed <base> (it lists what a change selects)" >&2; exit 2
fi
if [ -n "$proven" ] || [ "$exact" = 1 ] || [ "$by_drill" = 1 ]; then
  [ -n "$changed_base" ] || { echo "run-selftests: --exact / --proven / --by-drill need --changed <base>" >&2; exit 2; }
fi
if [ -n "$among" ] && { [ -z "$changed_base" ] || [ "$list_only" != 1 ]; }; then
  echo "run-selftests: --among needs --changed <base> --list-only (it only answers which files a change is related to)" >&2; exit 2
fi
if [ -n "$q_list$q_prev" ] && [ -z "$changed_base" ]; then
  echo "run-selftests: --quarantine / --prev-fails need --changed <base> (the release train's run)" >&2; exit 2
fi
# The tests THIS change touches (rules a, b, c, e below) — the quarantine's measure
# (issue #3243): a test the change touches, or a file it names, is never skipped and
# never quarantined. Known only when the base resolves; the lint group (d) and the
# full-suite fallback touch nothing by themselves.
touched='' touch_known=0
if [ -n "$changed_base" ]; then
  [ "$#" -eq 0 ] \
    || { echo "run-selftests: --changed picks the tests itself — drop the test names" >&2; exit 2; }
  repo_dir=$(cd .. && pwd)
  full_reason=''
  if [ "$exact" = 1 ]; then
    mb=$(git -C "$repo_dir" rev-parse --verify -q "$changed_base^{tree}" 2>/dev/null) \
      || { mb=''; full_reason="base '$changed_base' does not resolve to a tree"; }
  elif ! mb=$(git -C "$repo_dir" merge-base "$changed_base" HEAD 2>/dev/null) || [ -z "$mb" ]; then
    full_reason="base '$changed_base' does not resolve to a commit with a merge base"
  fi
  if [ -z "$full_reason" ]; then
    changed_files=$(git -C "$repo_dir" diff --no-renames --name-only "$mb" HEAD 2>/dev/null) \
      || full_reason="git diff $mb..HEAD failed"
  fi
  picks=''   # "test<TAB>reason" lines; the first reason per test wins
  # The files a change is matched against: the selftests, or --among's list.
  if [ -n "$among" ]; then pool=$among; else pool=$(selftest_entries | tr '\n' ' '); fi
  if [ -z "$full_reason" ]; then
    touch_known=1
    nl='
'
    tab=$(printf '\t')
    terms=''   # --by-drill: "<fixed|path|word><TAB><term><TAB><file>" — what each file was matched by
    for f in $changed_files; do
      b=${f##*/}
      if [ -n "$among" ]; then
        for p in $pool; do
          case "$p" in ../*) pf=${p#../} ;; *) pf=bin/$p ;; esac
          [ "$pf" = "$f" ] && picks="$picks$p${tab}changed itself$nl"
        done
      else
        case " $pool " in
          *" $b "*) [ "bin/$b" = "$f" ] && picks="$picks$b${tab}changed itself$nl" ;;
        esac
      fi
      case "$f" in
        bin/*-selftest.sh) ;;
        bin/*lib.sh)
          diff_u0=$(git -C "$repo_dir" diff -U0 "$mb" HEAD -- "$f" 2>/dev/null)
          funcs=$( { lib_funcs "$mb" "$f" "$(printf '%s\n' "$diff_u0" | hunk_ranges old)"
                     lib_funcs HEAD "$f" "$(printf '%s\n' "$diff_u0" | hunk_ranges new)"; } | sort -u)
          for fn in $funcs; do
            terms="${terms}word$tab$fn$tab$f$nl"
            # shellcheck disable=SC2086  # intentional: $pool is a file list
            for t in $(grep -lwF -- "$fn" $pool 2>/dev/null); do
              case "$fn" in
                [A-Z]*) picks="$picks$t${tab}mentions \$$fn ($f)$nl" ;;
                *)      picks="$picks$t${tab}mentions $fn() ($f)$nl" ;;
              esac
            done
          done
          continue ;;
      esac
      case "$f" in
        bin/*|hooks/*|conf/*|commands/*|skills/*|plugins/*|launchd/*|systemd/*|mod/*|shell/*|extras/*|.claude-plugin/*|fleet.conf.example) ;;
        *) continue ;;
      esac
      # An EXTENSIONLESS basename (bin/fleet) is an ordinary word — `fleet` is in
      # 330 of the tests — so it selects only where a test names it as a PATH:
      # `/fleet` not followed by a name character or another `/` (issue #1734).
      # shellcheck disable=SC2086  # intentional: $pool is a file list
      case "$b" in
        *.*) hits=$(grep -lF -- "$b" $pool 2>/dev/null); terms="${terms}fixed$tab$b$tab$f$nl" ;;
        *)   hits=$(grep -lE -- "/$b([^A-Za-z0-9_./-]|\$)" $pool 2>/dev/null); terms="${terms}path$tab$b$tab$f$nl" ;;
      esac
      for t in $hits; do
        picks="$picks$t${tab}mentions $b$nl"
      done
    done
    # A part file (`# selftest-part-of: <test>`) runs a slice of another test's
    # checks under its own name and ceiling (issue #2955): it goes wherever that
    # test goes, since the files it exercises are named only there.
    parts_of() {
      [ -z "$among" ] || return 0
      for t in $(printf '%s' "$1" | cut -f1 | sort -u); do
        for p in $(grep -lx -- "# selftest-part-of: $t" *-selftest.sh 2>/dev/null); do
          printf '%s\t%s\n' "$p" "part of $t"
        done
      done
    }
    picks="$picks$(parts_of "$picks")$nl"
    for f in $changed_files; do
      for h in $SELFTEST_HARNESS; do
        # shellcheck disable=SC2254  # intentional: $h is a glob pattern
        case "$f" in $h) full_reason="harness changed: $f"; break 2 ;; esac
      done
    done
    # --by-drill (the PR gate): the main BREAK-IT selftest by the parts that run the
    # drills this change reaches, not whole (bin/fleet-break-it-select.py). A
    # BREAK-IT.md row reaches its drill though docs/ select nothing by themselves.
    bmain=fleet-break-it-selftest.sh
    if [ "$by_drill" = 1 ] && [ -z "$among" ] && [ -z "$full_reason" ] && [ -f "$bmain" ]; then
      bneed=0
      printf '%s' "$picks" | cut -f1 | grep -qxF "$bmain" && bneed=1
      for f in $changed_files; do
        case "$f" in docs/dev/BREAK-IT.md|bin/break-it-durations.txt) bneed=1 ;; esac
      done
      if [ "$bneed" = 1 ]; then
        bterms=$(mktemp "${TMPDIR:-/tmp}/by-drill.XXXXXX") || bterms=''
        [ -z "$bterms" ] || printf '%s' "$terms" > "$bterms"
        # shellcheck disable=SC2086  # intentional: the changed files are a list
        bsel=$(python3 fleet-break-it-select.py --repo "$repo_dir" --base "$mb" ${bterms:+--terms "$bterms"} $changed_files)
        brc=$?
        [ -z "$bterms" ] || rm -f "$bterms"
        case "$brc" in
          0) picks="$(printf '%s' "$picks" | awk -F '\t' -v m="$bmain" '$1 != m')$nl$bsel$nl" ;;
          3) echo "run-selftests: --by-drill: the drill selection disagrees with the selftest's own slices (above) — not narrowing it quietly" >&2
             exit 2 ;;
          *) printf '%s' "$picks" | cut -f1 | grep -qxF "$bmain" \
               || picks="$picks$bmain${tab}by drill: the selector could not answer (rc $brc) — every part$nl" ;;
        esac
      fi
      # The other break-it files name the main one in their headers only (its lint
      # reads their drills): a change to it reaches one that runs or sources it.
      kept=''
      while IFS="$tab" read -r t why; do
        [ -n "$t" ] || continue
        case "$t:$why" in
          fleet-break-it-*-selftest.sh:"mentions $bmain")
            grep -v '^[[:space:]]*#' "$t" 2>/dev/null | grep -qF -- "$bmain" || continue ;;
        esac
        kept="$kept$t$tab$why$nl"
      done <<EOF
$picks
EOF
      picks=$kept
    fi
    # shellcheck disable=SC2046  # intentional: test names carry no whitespace
    [ -n "$among" ] || touched=$(ids_of $(printf '%s' "$picks" | awk -F '\t' 'NF { print $1 }' | sort -u))
  fi
  if [ -n "$full_reason" ]; then
    # shellcheck disable=SC2086  # intentional: $among is a file list
    [ -n "$among" ] && { printf '%s\n' $among; exit 0; }
    [ "$list_only" = 1 ] && { printf '%s\n' "$all_rows" | cut -f1; exit 0; }
    printf 'select: * ← full suite (%s)\n' "$full_reason"
    # shellcheck disable=SC2046  # intentional: test ids carry no whitespace
    set -- $(printf '%s\n' "$all_rows" | cut -f1)
  else
    always=''
    [ -n "$among" ] || for a in $SELFTEST_ALWAYS; do
      [ -f "$a-selftest.sh" ] && always="$always$a-selftest.sh${tab}always (lint group)$nl"
    done
    picks="$picks$always$(parts_of "$always")$nl"
    picks=$(printf '%s' "$picks" | awk -F '\t' 'NF && !seen[$1]++' | sort)
    if [ -z "$picks" ]; then
      [ "$list_only" = 1 ] && exit 0
      echo 'select: (none) ← no change maps to a selftest'
      exit 0
    fi
    # shellcheck disable=SC2046  # intentional: test names carry no whitespace
    [ -n "$among" ] || picked_ids=$(ids_of $(printf '%s\n' "$picks" | cut -f1))
    if [ "$list_only" = 1 ]; then
      if [ -n "$among" ]; then printf '%s\n' "$picks" | cut -f1; else printf '%s\n' "$picked_ids"; fi
      exit 0
    fi
    printf '%s\n' "$picks" | awk -F '\t' '{ printf "select: %s ← %s\n", $1, $2 }'
    # shellcheck disable=SC2086  # intentional: test ids carry no whitespace
    set -- $picked_ids
  fi
fi

# Which tests to run. No args = the full gate; args select, with the `-selftest.sh`
# suffix optional so `run-selftests.sh fleet-context` does the obvious thing. The
# candidates are deliberately left unquoted so a glob arg (`'dash-*'`) expands here.
if [ -n "$changed_base" ]; then
  :   # already settled above
elif [ "$#" -gt 0 ]; then
  selected=''
  for a in "$@"; do
    hit=0 part=''
    case "$a" in *'#'*) part=${a##*#}; a=${a%#*} ;; esac   # foo#2: that part only
    files=''
    # shellcheck disable=SC2086  # intentional: $a may be a glob the caller passed
    for t in $a $a-selftest.sh $a-selftest.py; do
      case "$t" in                                       # never run a non-test
        *-selftest.sh) [ -f "$t" ] || continue ;;
        *-selftest.py) grep -qE '^# selftest-entry([[:space:]]|$)' "$t" 2>/dev/null || continue ;;
        *) continue ;;
      esac
      files="$files $t"
    done
    # shellcheck disable=SC2086  # intentional: entry names carry no whitespace
    for id in $(ids_of $files); do
      [ -z "$part" ] || [ "${id##*#}" = "$part" ] || continue
      case " $selected " in *" $id "*) continue ;; esac   # dedup overlapping args
      selected="$selected $id"; hit=1
    done
    [ "$hit" -eq 1 ] || { echo "run-selftests: no selftest matches '$a${part:+#$part}'" >&2; exit 2; }
  done
  # shellcheck disable=SC2086  # intentional: re-split the space-separated list
  set -- $selected
else
  # shellcheck disable=SC2046  # intentional: test ids carry no whitespace
  set -- $(printf '%s\n' "$all_rows" | cut -f1)
fi
if [ "$ids_only" = 1 ]; then printf '%s\n' "$@"; exit 0; fi

# THE TRAIN'S QUARANTINE (issue #3243). A test the list holds in force is skipped —
# unless this change touches it, then it runs like any other. Before the deal, so
# every shard drops the same tests and the slices still partition what is left.
in_list() { printf '%s\n' "$2" | grep -qxF -- "$1"; }
if [ -n "$q_list" ]; then
  if [ "$touch_known" != 1 ]; then
    echo "quarantine: base '$changed_base' does not resolve — cannot tell what this change touches, nothing skipped"
  else
    q_on=$(sh "$script_dir/fleet-train-quarantine.sh" active "$q_list") \
      || { echo "run-selftests: could not read the quarantine list $q_list" >&2; exit 2; }
    q_on=$(printf '%s\n' "$q_on" | legacy_rename)   # an entry from before ids  # compat-1v: 下一批删
    keep=''
    for t in "$@"; do
      q_row=$(printf '%s\n' "$q_on" | awk -v t="$t" '$1 == t' | head -1)
      if [ -z "$q_row" ]; then keep="$keep $t"; continue; fi
      q_why=''
      read -r _ q_issue q_until q_run1 q_run2 q_why <<EOF
$q_row
EOF
      if in_list "$t" "$touched"; then
        printf 'quarantine: %s runs — this change touches it (#%s)\n' "$t" "$q_issue"
        keep="$keep $t"
      else
        if [ "$q_why" = flaky ]; then
          printf 'QUARANTINED %s skipped — #%s, until %s (flaky: green only on its rerun, again and again — last on run %s; untouched by this change)\n' "$t" "$q_issue" "$q_until" "$q_run2"
        else
          printf 'QUARANTINED %s skipped — #%s, until %s (red on runs %s and %s; untouched by this change)\n' "$t" "$q_issue" "$q_until" "$q_run1" "$q_run2"
        fi
      fi
    done
    # shellcheck disable=SC2086  # intentional: test names carry no whitespace
    set -- $keep
    [ "$#" -gt 0 ] || { echo 'run-selftests: every selected test is quarantined — nothing to run'; exit 0; }
  fi
fi
# THE TRAIN'S REUSE (issue #4794): a test that passed on a PR's merge tree, which
# this change does not touch from there (bin/fleet-train-reuse.sh decided it with
# this same selector, --exact), is not run again. Before the deal, like the above.
if [ -n "$proven" ]; then
  keep=''
  for t in "$@"; do
    p_row=$(awk -F '\t' -v t="$t" '$1 == t { print; exit }' "$proven")
    if [ -z "$p_row" ]; then keep="$keep $t"; continue; fi
    printf 'REUSED %s ← %s\n' "$t" "$(printf '%s' "$p_row" | cut -f2-)"
  done
  # shellcheck disable=SC2086  # intentional: test names carry no whitespace
  set -- $keep
  if [ "$#" -eq 0 ]; then
    [ "$plan" = 1 ] && { echo "plan tests=0 total=0 shards=$shard_n heaviest=0"; exit 0; }
    echo 'run-selftests: every selected test passed on a PR already — nothing to run'; exit 0
  fi
fi
q_prev_names=''
[ -z "$q_prev" ] || q_prev_names=$(awk 'NF { print $1 }' "$q_prev" | legacy_rename)

# Settle the work list, then PACK the shards by recorded cost (issue #1390).
#
# The split used to be a stride (every N-th of the sorted list). That balances
# NEIGHBOURS — the eight `fleet-collect-*` tests are adjacent and slow, and a stride
# deals them round-robin — but it has no defense against a coincidence: #1379's six
# slowest tests sat at positions that all differed by a multiple of 6, so all six
# landed in shard 1/6 (458s against the 8-minute step bound, three timeouts in a
# row, no test red), and #1722's full run put 509s into shard 5/6.
#
# So the shards are packed greedily now (longest-processing-time first): every test
# is costed from bin/selftest-durations.txt, taken longest first, and dealt into
# whichever shard is lightest so far (ties → the lowest K). Every shard computes the
# same deal from the same list and keeps its own slice, so the N shards still
# PARTITION the selection — a test in none of them would leave the gate green with
# something untested. A test with no row costs the table's median, so a new selftest
# needs no row to be scheduled. With NO table every test costs the same, and the deal
# is then exactly the old stride, test for test (cost ties go in name order).
# Within a shard the tests still run in name order. Refresh the table with
# bin/selftest-durations.sh when a shard's predicted load (printed below) creeps up.
dur_table="$script_dir/selftest-durations.txt"
if [ -n "$dur_spec" ]; then
  case "$dur_spec" in */*) d=$dur_spec ;; *) d="$script_dir/$dur_spec" ;; esac
  if [ -f "$d" ]; then dur_table=$d
  else echo "run-selftests: no durations table $dur_spec — packing by selftest-durations.txt" >&2; fi
fi
discovered=0 listed=''
for t in "$@"; do
  # No matches → the glob stays literal; the -f guard drops that phantom entry.
  [ -f "${t%#*}" ] || continue
  discovered=$((discovered + 1))
  listed="$listed$t
"
done
# "<shard> <cost> <test>" per test, in the original (name) order, then "= <K> <load>"
# for every shard.
# A row under a test's old name (a part file, a .sh that only ran a .py) costs its id
# when the id has no row of its own: legacy_map's `L` lines go in first.
deal=$( { legacy_map; printf '%s' "$listed"; } | awk -v n="$shard_n" -v tbl="$dur_table" -v solo="$solo" '
  BEGIN {
    while ((getline l < tbl) > 0) {
      if (l ~ /^[[:space:]]*(#|$)/) continue
      split(l, f, /[ \t]+/); cost[f[2]] = f[1] + 0; v[++nv] = f[1] + 0
    }
    for (i = 2; i <= nv; i++) { x = v[i]; for (j = i - 1; j >= 1 && v[j] > x; j--) v[j + 1] = v[j]; v[j + 1] = x }
    dflt = nv ? ((nv % 2) ? v[(nv + 1) / 2] : (v[nv / 2] + v[nv / 2 + 1]) / 2) : 1
  }
  $1 == "L" && NF == 3 { if (!($3 in cost) && ($2 in cost)) cost[$3] = cost[$2]; next }   # compat-1v: 下一批删
  { name[++m] = $0; c[m] = ($0 in cost) ? cost[$0] : dflt; ord[m] = m }
  END {
    # Longest first; equal costs keep name order (insertion sort is stable).
    for (i = 2; i <= m; i++) { x = ord[i]; for (j = i - 1; j >= 1 && c[ord[j]] < c[x]; j--) ord[j + 1] = ord[j]; ord[j + 1] = x }
    for (k = 1; k <= n; k++) { load[k] = 0; cnt[k] = 0; shut[k] = 0 }
    # --solo S (issue #3865): a test over S takes an empty slice and shuts it, as
    # long as one slice stays open for the rest; with no slice left it packs as before.
    nshut = 0
    for (i = 1; i <= m; i++) {
      t = ord[i]; best = 0
      if (solo > 0 && c[t] > solo && nshut < n - 1)
        for (k = 1; k <= n; k++) if (!cnt[k]) { best = k; shut[k] = 1; nshut++; break }
      if (!best) {
        for (k = 1; k <= n; k++) if (!shut[k] && (!best || load[k] < load[best])) best = k
        if (!best) { best = 1; for (k = 2; k <= n; k++) if (load[k] < load[best]) best = k }
      }
      sh[t] = best; load[best] += c[t]; cnt[best]++
    }
    for (i = 1; i <= m; i++) printf "%d %s %s\n", sh[i], c[i], name[i]
    for (k = 1; k <= n; k++) printf "= %d %.0f\n", k, load[k]
  }')
tests=$(printf '%s\n' "$deal" | awk -v k="$shard_k" '$1 == k { printf " %s", $3 }')
ntests=$(printf '%s\n' "$deal" | awk -v k="$shard_k" '$1 == k { n++ } END { print n + 0 }')
if [ "$plan" = 1 ]; then
  printf '%s\n' "$deal" | awk -v m="$discovered" -v n="$shard_n" '
    $1 == "=" { tot += $3; if ($3 + 0 > max) max = $3 + 0 }
    END { printf "plan tests=%d total=%.0f shards=%d heaviest=%.0f\n", m, tot, n, max }'
  exit 0
fi
if [ "$discovered" -eq 0 ]; then
  echo "run-selftests: no *-selftest.sh found in $script_dir" >&2
  exit 2
fi
# A shard that runs nothing (N wider than what was selected) is a misconfiguration,
# and the one outcome it must never produce is a green.
# Under --changed it is the normal case — three related tests across a six-wide
# matrix — so there the spare shard passes having run nothing, and says so.
if [ "$ntests" -eq 0 ] && [ -n "$changed_base" ]; then
  echo "run-selftests: shard $shard_k/$shard_n has nothing to run — only $discovered related test(s)"
  exit 0
fi
if [ "$ntests" -eq 0 ]; then
  echo "run-selftests: shard $shard_k/$shard_n is empty — only $discovered test(s) to split" >&2
  exit 2
fi
if [ "$shard_n" -ne 1 ]; then
  printf 'run-selftests: shard %s/%s — %s of %s test(s)\n' "$shard_k" "$shard_n" "$ntests" "$discovered"
  # The predicted load, so a shard creeping toward the step bound (480s in
  # selftests.yml) shows up on a green run, before it times out — WARN past 400s. Only with a table:
  # without one the "seconds" are a count of tests.
  if [ -f "$dur_table" ]; then
    printf '%s\n' "$deal" | awk -v k="$shard_k" -v n="$shard_n" -v warn=400 -v tbl="${dur_table##*/}" '
      $1 == "=" { if ($2 == k) mine = $3; if ($3 + 0 > max) { max = $3 + 0; at = $2 } }
      END {
        printf "run-selftests: shard %s/%s — predicted ~%ss (heaviest of %s: shard %s, ~%ss) by %s\n", k, n, mine, n, at, max, tbl
        if (max > warn)
          printf "run-selftests: WARN heaviest shard predicted ~%ss > %ss — widen the shard: matrix, or refresh bin/%s\n", max, warn, tbl
      }'
  fi
fi

# THE CUT-SHORT RERUN (issue #4914): the release train's shard ran out of its budget
# with no test red, and bin/fleet-shard-run.sh runs it again. The tests that already
# passed on the cut attempt are not run twice — only the one in flight and the ones
# that never started. After the deal: the same slice, minus what is done.
if [ -n "$passed_before" ]; then
  keep=''
  # shellcheck disable=SC2086  # intentional: test names carry no whitespace
  for t in $tests; do
    if awk -v t="$t" '$1 == t { f = 1 } END { exit !f }' "$passed_before"; then
      printf 'PASSED-BEFORE %s — passed on the cut-short attempt, not run again\n' "$t"
    else
      keep="$keep $t"
    fi
  done
  tests=$keep
  # nothing left (the cut fell after the last result line) runs nothing: all green
  printf 'run-selftests: shard %s/%s — rerunning:%s\n' "$shard_k" "$shard_n" "${tests:- (none left)}"
fi

# Milliseconds since the epoch. BSD `date` has no %N/%3N, so perl (already a fleet
# dependency), then python3, then whole seconds ×1000 as a coarse last resort.
# Mirrors fleet-lib.sh's fleet_now_ms, inlined on purpose: this runner must not
# source fleet-lib.sh, which would load the very conf the shadow root excludes.
now_ms() {
  perl -MTime::HiRes=time -e 'printf "%d\n", time()*1000' 2>/dev/null && return
  python3 -c 'import time;print(int(time.time()*1000))' 2>/dev/null && return
  echo $(( $(date +%s 2>/dev/null || echo 0) * 1000 ))
}

# ms → seconds with one decimal, in shell arithmetic (no bc/awk dependency).
secs() { printf '%d.%d' $(( $1 / 1000 )) $(( ($1 % 1000) / 100 )); }

# PER-TEST CEILING (issue #1150). One test that never ends used to be a gate that
# never ends: on 2026-09-24 auto-handoff-selftest.sh sat on a `cat` of an open,
# never-closed stdin for 77 minutes, nothing after it ran, and the worker waiting on
# the backgrounded gate was never woken. So every test now runs under a supervisor:
#
#   • its own PROCESS GROUP, so a timeout kills the whole tree it started — the hung
#     hook three levels down, not just the `bash` at the top;
#   • stdin is /dev/null — a test that reads stdin gets EOF, never the runner's
#     (possibly open-forever) pipe, which is exactly what hung the 9-24 run;
#   • on the deadline it PRINTS what is still running in that group (pid, age,
#     argv), then TERM → grace → KILL, and exits 124, which the loop counts as
#     TIMEOUT (a failure) before moving on to the next test;
#   • the deadline also lives IN THE TEST (fleet-loadgen.sh's principle, issue
#     #697): the child arms alarm(2) before it execs, and that survives execve —
#     so a SIGKILLed supervisor or runner still cannot leave a test running forever.
#
# perl (already this runner's clock) hosts it; with no perl, tests run unsupervised
# exactly as before. FLEET_SELFTEST_TEST_TIMEOUT=0 turns the ceiling off.
test_timeout=${FLEET_SELFTEST_TEST_TIMEOUT:-600}
case "$test_timeout" in ''|*[!0-9]*) test_timeout=600 ;; esac
supervise=0
[ "$test_timeout" -gt 0 ] && command -v perl >/dev/null 2>&1 && supervise=1
# shellcheck disable=SC2016  # a perl program: its $vars are perl's, not the shell's
SUPERVISOR='
use strict; use POSIX ();
my ($limit, $t, @cmd) = @ARGV; my $grace = 5;
my $pid = fork(); defined $pid or die "run-selftests: fork: $!\n";
if ($pid == 0) {
  setpgrp(0, 0);
  alarm($limit + 3 * $grace);          # the in-test backstop: survives execve
  exec(@cmd) or POSIX::_exit(127);
}
setpgrp($pid, $pid);                   # from both sides: no window where it is unset
sub group_alive { waitpid($pid, POSIX::WNOHANG()); kill(0, -$pid) }   # reap first: a zombie still answers kill 0
sub stop_group {
  kill("TERM", -$pid);
  for (1 .. $grace * 10) { last unless group_alive(); select(undef, undef, undef, 0.1) }
  kill("KILL", -$pid) if group_alive();
}
for my $s (qw(INT TERM HUP)) {        # the runner is going away: take the test along
  $SIG{$s} = sub { stop_group(); exit 128 + ($s eq "INT" ? 2 : $s eq "TERM" ? 15 : 1) };
}
my $r = eval {
  local $SIG{ALRM} = sub { die "timeout\n" };
  alarm($limit); my $w = waitpid($pid, 0); alarm(0); $w;
};
if (defined $r) { exit($? & 127 ? 128 + ($? & 127) : $? >> 8) }
print STDERR "run-selftests: TIMEOUT — $t still running after ${limit}s; its process group:\n";
for (`ps -A -o pid= -o ppid= -o pgid= -o etime= -o command= 2>/dev/null`) {
  my @f = split " ", $_, 5;
  printf STDERR "  pid %-6s ppid %-6s up %-11s %s", @f[0, 1, 3, 4] if @f == 5 && $f[2] == $pid;
}
stop_group(); waitpid($pid, 0);
exit 124;
'

# PER-TEST TMUX SOCKET DIR (issue #2970). A test's `tmux -L <label>` server lands
# in ${TMUX_TMPDIR:-/tmp}/tmux-<uid> — the dir the live fleets share — and a test
# that failed, timed out or forgot its kill-server left it running there (two
# machines held 6 live `hubs*` servers and ~250 dead sockets). So each test gets
# its OWN dir: whatever is still listening there when the test ends — pass, fail
# or TIMEOUT — is kill-server'd and the dir removed. Only a socket inside that
# dir is ever touched, so no fleet's socket can be. A test that sets its own
# TMUX_TMPDIR keeps it. Short (/tmp, not $TMPDIR): an AF_UNIX path caps at 104.
# `selftest` in its name lets fleet-selftest-reap.sh collect one a SIGKILL left.
tt_dir=''
tt_sweep() {
  [ -n "$tt_dir" ] && [ -d "$tt_dir" ] || return 0
  for tt_s in "$tt_dir"/tmux-*/*; do
    [ -S "$tt_s" ] && tmux -S "$tt_s" kill-server >/dev/null 2>&1
  done
  rm -rf "$tt_dir"; tt_dir=''
}
trap 'tt_sweep' EXIT
trap 'tt_sweep; exit 130' INT HUP
trap 'tt_sweep; exit 143' TERM

total=0 passed=0 failed=0 quarantined=0 flaky=0 infra=0 infras=''
# what says the RUNNER failed a test, not the test (--retry-infra): tmux could not
# start a server, or a network fetch failed. Nothing an assertion prints.
INFRA_RE="'new-session'.*returned non-zero exit status|server exited unexpectedly|create window failed: fork failed|Could not resolve host|Temporary failure in name resolution|fatal: unable to access 'https://|curl: \((6|35)\)"
# run_test_cap <id> <file> → run_test's exit code, its output also kept in <file>
run_test_cap() {
  { run_test "$1"; echo "$?" > "$2.rc"; } 2>&1 | tee "$2"
  rtc=$(cat "$2.rc" 2>/dev/null); rm -f "$2.rc"
  return "${rtc:-1}"
}
failures='' timings='' quarantines='' flakies=''

# run_test <id> → its exit code: the test under the supervisor (or bare), in its
# own tmux socket dir, swept after. A .sh runs under bash, a .py entry by its own
# shebang; a part gets its spec (TEST IDS above) — leading VAR=x words into its
# environment, the rest as its argv.
run_test() {
  rt_spec=$(printf '%s\n' "$all_rows" | awk -F '\t' -v t="$1" '$1 == t { print $2; exit }')
  rt_env='' rt_args=''
  for w in $rt_spec; do
    case "$rt_args:$w" in :[A-Za-z_]*=*) rt_env="$rt_env $w" ;; *) rt_args="$rt_args $w" ;; esac
  done
  # a .py by its absolute path, as its old `exec python3 "$BIN/…"` shell did: a test
  # that finds its siblings off __file__ / argv[0] must not get a relative `./`
  case "${1%#*}" in *.py) rt_run="$PWD/${1%#*}" ;; *) rt_run="bash ./${1%#*}" ;; esac
  # shellcheck disable=SC2086  # intentional: word lists; test names carry no whitespace
  set -- "$1" env $rt_env $rt_run $rt_args
  tt_dir=$(mktemp -d /tmp/selftest-tt.XXXXXX 2>/dev/null) || tt_dir=''
  # the record guard's marker (T741): outside tt_dir, which the sweep removes
  rt_id=$1 rt_hit=$(mktemp /tmp/selftest-notice.XXXXXX 2>/dev/null) || rt_hit=''
  if [ "$supervise" -eq 1 ]; then
    if TMUX_TMPDIR="${tt_dir:-${TMUX_TMPDIR:-}}" FLEET_NOTICE_FORBID_HIT="$rt_hit" perl -e "$SUPERVISOR" "$test_timeout" "$@" </dev/null; then rc=0; else rc=$?; fi
  else
    shift
    if TMUX_TMPDIR="${tt_dir:-${TMUX_TMPDIR:-}}" FLEET_NOTICE_FORBID_HIT="$rt_hit" "$@" </dev/null; then rc=0; else rc=$?; fi
  fi
  tt_sweep
  if [ -n "$rt_hit" ] && [ -s "$rt_hit" ]; then
    printf 'run-selftests: %s wrote to the real message record — %s\n' "$rt_id" "$(head -n 1 "$rt_hit")"
    [ "$rc" -ne 0 ] || rc=1
  fi
  [ -z "$rt_hit" ] || rm -f "$rt_hit"
  return "$rc"
}
run_start=$(now_ms)

# shellcheck disable=SC2086  # intentional: $tests is a space-separated list
for t in $tests; do
  total=$((total + 1))
  printf '\n=== %s ===\n' "$t"
  start_ms=$(now_ms)
  if [ "$retry_infra" -gt 0 ] && [ "$retry_red" = 0 ]; then
    cap=$(mktemp /tmp/selftest-cap.XXXXXX 2>/dev/null) || cap=''
  else cap=''; fi
  if [ -n "$cap" ]; then
    if run_test_cap "$t" "$cap"; then rc=0; else rc=$?; fi
  elif run_test "$t"; then rc=0; else rc=$?; fi
  ms=$(( $(now_ms) - start_ms ))
  if [ "$t" = "$drill_red" ] && [ "$rc" -eq 0 ]; then
    rc=1; echo "run-selftests: drill — $t counted red (--drill-red)"
  fi
  if [ "$t" = "$drill_flaky" ] && [ "$rc" -eq 0 ]; then
    rc=1; echo "run-selftests: drill — $t's first run counted red (--drill-flaky)"
  fi
  timings="$timings$ms $t
"
  timed_out=0
  [ "$supervise" -eq 1 ] && [ "$rc" -eq 124 ] && [ "$ms" -ge $((test_timeout * 1000)) ] && timed_out=1
  # THE PR GATE'S ONE INFRA RERUN (--retry-infra): only a red whose own output says
  # the runner failed it (INFRA_RE) — never an assertion, never a TIMEOUT.
  if [ -n "$cap" ]; then
    iline=''
    if [ "$rc" -ne 0 ] && [ "$timed_out" = 0 ]; then
      iline=$(grep -E -m 1 -- "$INFRA_RE" "$cap" 2>/dev/null | cut -c1-200)
    fi
    rm -f "$cap"
    if [ -n "$iline" ]; then
      printf 'INFRA-RETRY %s %ss (exit %s) — the runner, not the test: %s\n' "$t" "$(secs "$ms")" "$rc" "$iline"
      printf '\n=== %s (rerun: an infrastructure failure — once more, alone) ===\n' "$t"
      r_ms=$(now_ms)
      if run_test "$t"; then rc=0; else rc=$?; fi
      r_ms=$(( $(now_ms) - r_ms )); ms=$((ms + r_ms))
      [ "$supervise" -eq 1 ] && [ "$rc" -eq 124 ] && [ "$r_ms" -ge $((test_timeout * 1000)) ] && timed_out=1
      infra=$((infra + 1)); infras="${infras} ${t}"
    fi
  fi
  # THE TRAIN'S ONE RERUN (issue #3866): a red test — never a TIMEOUT, which would
  # cost its whole ceiling again — runs once more, alone. Green ⇒ FLAKY (the shard
  # stays green, the train files it); red again ⇒ the verdict below, as before.
  if [ "$rc" -ne 0 ] && [ "$timed_out" = 0 ] && [ "$retry_red" -gt 0 ]; then
    rc1=$rc
    printf '\n=== %s (rerun: red, exit %s — once more, alone) ===\n' "$t" "$rc1"
    r_ms=$(now_ms)
    if run_test "$t"; then rc=0; else rc=$?; fi
    r_ms=$(( $(now_ms) - r_ms ))
    if [ "$t" = "$drill_red" ] && [ "$rc" -eq 0 ]; then
      rc=1; echo "run-selftests: drill — $t counted red on its rerun too (--drill-red)"
    fi
    if [ "$rc" -eq 0 ]; then
      printf 'FLAKY %s %ss (exit %s, then green in %ss on its one rerun)\n' "$t" "$(secs "$ms")" "$rc1" "$(secs "$r_ms")"
      flaky=$((flaky + 1))
      flakies="${flakies} ${t}"
      continue
    fi
    ms=$((ms + r_ms))
    [ "$supervise" -eq 1 ] && [ "$rc" -eq 124 ] && [ "$r_ms" -ge $((test_timeout * 1000)) ] && timed_out=1
  fi
  if [ "$rc" -eq 0 ]; then
    printf 'PASS  %-46s %6ss\n' "$t" "$(secs "$ms")"
    passed=$((passed + 1))
  elif [ "$timed_out" = 1 ]; then
    printf 'TIMEOUT %-44s %6ss (limit %ss)\n' "$t" "$(secs "$ms")" "$test_timeout"
    failed=$((failed + 1))
    failures="${failures} ${t}"
  elif [ -n "$q_prev_names" ] && [ "$touch_known" = 1 ] && in_list "$t" "$q_prev_names" && ! in_list "$t" "$touched"; then
    # red on the previous train too (another sha), and this change touches neither
    # it nor a file it names: the second red in a row — quarantine, not a failure
    printf 'QUARANTINE %s %ss (exit %s) — red on the previous train too, untouched by this change\n' "$t" "$(secs "$ms")" "$rc"
    quarantined=$((quarantined + 1))
    quarantines="${quarantines} ${t}"
  else
    printf 'FAIL  %-46s %6ss (exit %s)\n' "$t" "$(secs "$ms")" "$rc"
    failed=$((failed + 1))
    failures="${failures} ${t}"
  fi
done

# The slowest tests (issue #681). Without this number, the next time the suite
# approaches its CI budget the only way to find out WHY is to time the whole suite
# by hand — the same reason collect grew `over=` in #653. Sharded, each shard reports
# its own slice; GitHub stacks every matrix job's summary on one page, so the slow
# ones still surface together.
slow_n=${FLEET_SELFTEST_SLOWEST:-10}
case "$slow_n" in ''|*[!0-9]*) slow_n=10 ;; esac
if [ "$slow_n" -gt 0 ]; then
  [ "$slow_n" -gt "$total" ] && slow_n=$total
  printf '\n---------------- slowest %s of %s ----------------\n' "$slow_n" "$total"
  printf '%s' "$timings" | sort -rn | head -n "$slow_n" | while read -r ms t; do
    printf '  %6ss  %s\n' "$(secs "$ms")" "$t"
  done
fi

printf '\n================ selftest summary ================\n'
printf '%s test(s): %s passed, %s failed\n' "$total" "$passed" "$failed"
[ "$quarantined" -eq 0 ] || printf 'quarantined (red twice in a row, the train files and skips them):%s\n' "$quarantines"
[ "$flaky" -eq 0 ] || printf 'flaky (red, then green on their one rerun — the train ships and files them):%s\n' "$flakies"
[ "$infra" -eq 0 ] || printf 'rerun once for an infrastructure failure (tmux / network — the verdict is the rerun'"'"'s):%s\n' "$infras"
printf 'wall %ss\n' "$(secs "$(( $(now_ms) - run_start ))")"
if [ "$failed" -ne 0 ]; then
  printf 'failed:%s\n' "$failures"
  exit 1
fi
printf 'all green\n'
# Explicit success: don't let a failed final stdout write (SIGPIPE/ENOSPC on the
# CI runner) leak a non-zero status and paint an all-green suite red.
exit 0
