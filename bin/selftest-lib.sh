# shellcheck shell=sh
# Shared selftest primitives, sourced after each test defines BIN.
# Sourcing changes no options, environment, traps or counters (a hand run against
# the live conf dir is refused, below). Failures exit 1;
# ST_LEG optionally names the current leg (otherwise the test's filename).
_st_say() {
  printf 'FAIL: %s: %s' "${ST_LEG:-${0##*/}}" "${1:-assertion failed}" | tr '\n\r' '  ' >&2
  [ -z "${2:-}" ] || { printf ' — %s' "$2" | tr '\n\r' '  ' >&2; }
  printf '\n' >&2
}
st_fail() { _st_say "$@"; exit 1; }
# A test run BY HAND (not through run-selftests.sh, which points FLEET_CONF_DIR at
# its shadow's empty conf-dir) writes whatever it writes into the ambient conf dir —
# in a fleet pane that is the login's LIVE ~/.config/claude-fleet. 2026-12-04 a hand
# run of fleet-break-it-ls-selftest.sh left fleets/brkls99358 (FLEET_REPO=acme/app,
# no checkout) there and the login read not-ready for a day and a half. So a test
# sourced outside the runner, against a conf dir that is this login's own and holds
# a live fleet (fleet.conf or fleets/), refuses (exit 2) before it touches anything.
# FLEET_SELFTEST_RUN is the runner's (its inner half exports it); a person who
# means it says FLEET_SELFTEST_DIRECT=1.
_st_live_conf() {
  [ -z "${FLEET_SELFTEST_RUN:-}" ] && [ "${FLEET_SELFTEST_DIRECT:-}" != 1 ] || return 1
  _st_c=${FLEET_CONF_DIR:-${HOME:-/nonexistent}/.config/claude-fleet}
  { [ -f "$_st_c/fleet.conf" ] || [ -d "$_st_c/fleets" ]; } || return 1
  _st_c=$(cd -P "$_st_c" 2>/dev/null && pwd) || return 1
  _st_h=$(cd -P "${HOME:-/nonexistent}/.config/claude-fleet" 2>/dev/null && pwd) || return 1
  [ "$_st_c" = "$_st_h" ]
}
if _st_live_conf; then
  _st_t=${0##*/}; _st_t=${_st_t%.sh}; _st_t=${_st_t%.py}; _st_t=${_st_t%-selftest}
  printf 'selftest: %s run by hand against the live conf dir %s — run it as `bin/run-selftests.sh %s` (or FLEET_SELFTEST_DIRECT=1)\n' \
    "${0##*/}" "$_st_c" "$_st_t" >&2
  exit 2
fi
# st_miss: the same line without exiting, counted in FAIL (its owner sets FAIL=0
# and exits on it at the end) — the tests that report every miss in one run.
st_miss() { FAIL=$((FAIL + 1)); _st_say "$@"; }
st_ok() { printf 'ok   %s\n' "$1"; }
# st_eq/st_has/st_hasnt: <leg> <want|haystack> <got|needle> [detail]. A test
# that counts its checks sets ST_COUNT=1 (each assertion adds one to CHECKS);
# one that reports every miss before exiting sets ST_MISS=1 (st_miss, not st_fail).
_st_bad() { if [ -n "${ST_MISS:-}" ]; then st_miss "$@"; else st_fail "$@"; fi; }
_st_tick() { [ -z "${ST_COUNT:-}" ] || CHECKS=$((CHECKS + 1)); }
st_eq() { _st_tick; [ "$2" = "$3" ] || _st_bad "$1" "expected [$2], got [$3]${4:+ — $4}"; }
st_has() { _st_tick; case "$2" in *"$3"*) ;; *) _st_bad "$1" "missing [$3] in [$2]" ;; esac; }
st_hasnt() { _st_tick; case "$2" in *"$3"*) _st_bad "$1" "unexpected [$3] in [$2]" ;; esac; }
# st_tally [count] [miss]: start a run that tallies — FAIL=0 and CHECKS=0;
# count sets ST_COUNT, miss sets ST_MISS (above).
st_tally() {
  FAIL=0; CHECKS=0
  for _st_w in "$@"; do
    case "$_st_w" in count) ST_COUNT=1 ;; miss) ST_MISS=1 ;; esac
  done
}
# st_done: the last line of a test that counts its misses in FAIL — one line,
# exit 1 on any miss, else 0 (CHECKS, when it counted any, is named too).
st_done() {
  _st_n=''; [ "${CHECKS:-0}" -gt 0 ] 2>/dev/null && _st_n=$CHECKS
  [ "${FAIL:-0}" = 0 ] || st_fail "${FAIL} failed${_st_n:+ of ${_st_n} checks}"
  printf 'PASS %s: none failed%s\n' "${0##*/}" "${_st_n:+ (${_st_n} checks)}"
  exit 0
}
# Exact counter/output variants already used by tests. Their owners initialize
# CHECKS/pass; keep them separate from assertions that never count or print.
st_count() { CHECKS=$((CHECKS + 1)); }
st_pass() { pass=$((pass+1)); printf 'ok   %s\n' "$1"; }
st_ok_all() { printf 'ok   %s\n' "$*"; }

# st_sandbox <mktemp-template> [physical]: owns WORK and its EXIT trap only.
# Tests with custom cleanup, signals, KEEP, or another temp variable keep theirs.
st_sandbox() {
  WORK=$(mktemp -d "$1") || exit 2
  if [ "${2:-}" = physical ]; then WORK="$(cd "$WORK" && pwd -P)"; fi
  trap 'rm -rf "$WORK"' EXIT
}

# Resolve BEFORE installing a shim on PATH. Callers choose a private socket and
# keep their own socket cleanup; this never runs a command on the live server.
st_real_tmux() {
  REAL_TMUX="$(command -v tmux 2>/dev/null)"
  [ -n "$REAL_TMUX" ] || { printf 'selftest: tmux not installed — SKIP\n' >&2; exit 0; }
}
# st_need <tool>...: a test that cannot run without a tool says so and passes.
st_need() {
  for _st_t in "$@"; do
    command -v "$_st_t" >/dev/null 2>&1 || { printf 'selftest: %s absent — SKIP\n' "$_st_t" >&2; exit 0; }
  done
}
# Quote generated script literals, including paths containing apostrophes.
_st_quote() { printf "'"; printf '%s' "$1" | sed "s/'/'\\\\''/g"; printf "'"; }
# st_tmux_socket <bin-dir> <socket> [strip]: verbatim forwarding, including -L/-S
# args; strip first drops one leading -L/-S pair (a caller that names its own
# socket still lands on the test's). Tests that remap more keep their own shims.
st_tmux_socket() {
  mkdir -p "$1" || return 1
  { printf '#!/bin/sh\n'
    [ "${3:-}" != strip ] || printf 'case "${1:-}" in -L|-S) shift 2 ;; esac\n'
    printf 'exec '; _st_quote "$REAL_TMUX"
    printf ' -S '; _st_quote "$2"; printf ' "$@"\n'
  } > "$1/tmux" || return 1
  chmod +x "$1/tmux"
}
# A no-op tmux and an offline gh; neither can fall through to a real command.
# st_fake_tmux <bin-dir> [log]: optional log gets one "$*" line per invocation.
st_fake_tmux() {
  mkdir -p "$1" || return 1
  { printf '#!/bin/sh\n'
    if [ -n "${2:-}" ]; then
      printf 'printf '\''%%s\\n'\'' "$*" >> '; _st_quote "$2"; printf '\n'
    fi
    printf 'exit 0\n'
  } > "$1/tmux" || return 1
  chmod +x "$1/tmux"
}
# st_fake_tmux_wlist <bin-dir>: the row producers' tmux — a list-windows asked
# with a \037-separated format prints $WLIST_FILE (the rows the test wrote);
# every other call exits 0.
st_fake_tmux_wlist() {
  mkdir -p "$1" || return 1
  cat > "$1/tmux" <<'ST_WLIST' || return 1
#!/bin/sh
US=$(printf '\037'); lw=0; fmt=0
for a in "$@"; do [ "$a" = list-windows ] && lw=1; case "$a" in *"$US"*) fmt=1 ;; esac; done
[ "$lw" = 1 ] && [ "$fmt" = 1 ] && cat "$WLIST_FILE"
exit 0
ST_WLIST
  chmod +x "$1/tmux"
}
# st_fake_tmux_opts <bin-dir> [list-panes] [set-option] [session-S] [no-send]:
# a tmux whose window options live in the file $FAKE_OPTS (key<TAB>value lines):
# display-message prints its format filled from them (#{name}, #{?c,a,b});
# set-window-option [-u] sets / unsets one. send-keys appends to $FAKE_SENDLOG
# when set, list-clients prints $FAKE_CLIENTS; anything else exits 1. The words:
# list-panes answers like display-message, set-option like set-window-option
# (-w dropped), session-S reads #S as #{session_name}, no-send refuses send-keys
# and list-clients too.
st_fake_tmux_opts() {
  _st_dir=$1; shift
  mkdir -p "$_st_dir" || return 1
  _st_flags=''; [ $# -eq 0 ] || _st_flags=$(printf '"%s",' "$@")
  { printf '#!/usr/bin/env python3\nFLAGS = set([%s])\n' "$_st_flags"
    cat <<'ST_OPTS'
import os, re, sys
a = sys.argv[1:]
if a[:1] in (["-L"], ["-S"]): a = a[2:]
path = os.environ["FAKE_OPTS"]
def load():
    d = {}
    try:
        for line in open(path):
            k, _, v = line.rstrip("\n").partition("\t"); d[k] = v
    except FileNotFoundError: pass
    return d
def save(d):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        for k, v in d.items(): f.write("%s\t%s\n" % (k, v))
    os.replace(tmp, path)
def _fx(d, f):   # innermost #{name} first; #{?cond,a,b} picks a or b
    r = re.compile(r"#\{([^#{}]*)\}")
    while True:
        m = r.search(f)
        if not m:
            return f
        k = m.group(1)
        if k.startswith("?"):
            p = k[1:].split(",", 2) + ["", ""]
            v = p[1] if p[0] else p[2]
        else:
            v = d.get(k, "")
        f = f[:m.start()] + v + f[m.end():]
verb = a[0] if a else ""
if verb == "display-message" or (verb == "list-panes" and "list-panes" in FLAGS):
    d = load(); fmt = a[-1]
    if verb == "display-message" and "session-S" in FLAGS:
        fmt = fmt.replace("#S", "#{session_name}")   # view-ok: a selftest fixture
    print(_fx(d, fmt))
elif verb == "set-window-option" or (verb == "set-option" and "set-option" in FLAGS):
    d = load(); unset = "-u" in a
    rest = [x for x in a[1:] if x not in (("-u", "-w") if "set-option" in FLAGS else ("-u",))]
    i = rest.index("-t"); rest = rest[:i] + rest[i+2:]
    if unset: d.pop(rest[0], None)
    else: d[rest[0]] = rest[1] if len(rest) > 1 else ""
    save(d)
elif verb == "send-keys" and "no-send" not in FLAGS:
    if os.environ.get("FAKE_SENDLOG"):
        with open(os.environ["FAKE_SENDLOG"], "a") as f: f.write(" ".join(a) + "\n")
elif verb == "list-clients" and "no-send" not in FLAGS:
    sys.stdout.write(os.environ.get("FAKE_CLIENTS", "").replace("\\n", "\n"))
else:
    sys.exit(1)
ST_OPTS
  } > "$_st_dir/tmux" || return 1
  chmod +x "$_st_dir/tmux"
}
# st_exec_counter <dir>: the fork-budget counter — <dir> gets one name per command
# on PATH, each a link to a shim that appends its own name to $CNT_LOG and execs
# the real one. Run the measured command as
#   CNT_LOG=<file> CNT_DIR=<dir> PATH="<dir>:$PATH" <cmd>
# and count the lines of <file>. It counts an EXEC resolved through PATH: a `$(…)`
# or pipeline subshell that runs only builtins and functions forks unseen, and so
# does a command called by an absolute path.
st_exec_counter() {
  mkdir -p "$1" || return 1
  cat > "$1/.count" <<'ST_COUNT' || return 1
#!/bin/sh
n=${0##*/}; echo "$n" >> "$CNT_LOG"
IFS=:
for d in $PATH; do
  [ "$d" = "$CNT_DIR" ] && continue
  [ -x "$d/$n" ] && [ ! -d "$d/$n" ] && exec "$d/$n" "$@"
done
exit 127
ST_COUNT
  chmod +x "$1/.count" || return 1
  python3 - "$1" <<'ST_COUNT_PY'
import os, sys
cnt = sys.argv[1]; seen = set()
for d in os.environ["PATH"].split(":"):
    if not os.path.isdir(d) or os.path.realpath(d) == os.path.realpath(cnt): continue
    for f in os.listdir(d):
        p = os.path.join(d, f)
        if f in seen or f.startswith(".") or os.path.isdir(p) or not os.access(p, os.X_OK): continue
        seen.add(f); os.symlink(os.path.join(cnt, ".count"), os.path.join(cnt, f))
ST_COUNT_PY
}
# --- how many processes a command really creates --------------------------------------
# The kernel's pid counter read before and after the command, `$(…)` / pipeline /
# `( )` subshells st_exec_counter cannot see included and the command's own process
# too. No shim and no trace: two no-op forks a probe, nothing intercepted, so
# nothing here can recurse. The command's output is discarded.
#
# ONE reading is `after − before − ST_PROC_PROBE`, and nothing else is subtracted:
# whatever else forks on the host between the two probes only ever ADDS to it. So
# a reading is an UPPER BOUND on the command's own count on any host, however busy:
#   · a reading AT OR UNDER a budget proves the budget — pass, quiet host or not;
#   · a reading OVER it proves nothing by itself (it may be a neighbour's burst):
#     it is a failure only when it repeats on runs with a quiet window before AND
#     after each (st_proc_over) — otherwise print it and assert nothing.
# (The first version, #5691 · #5695, subtracted a second interval to cancel the probe. A neighbour's
# fork landing in THAT interval was taken off the command's count, so a reading
# could be anything down to 0 and every `-le budget` could pass whatever the code
# did. Never subtract a measured interval; a difference of two readings is not a
# bound either — compare against a number, or against st_proc_sure's reading.)
#
#   st_proc_count <tries> <cmd>...        ST_PROCS = the least of <tries> readings
#   st_proc_quiet                         one window with (almost) nobody forking?
#   st_proc_over <max> <cmd>...           rc 0 = over <max> for sure · 2 = a run came in within it · 1 = cannot tell
#   st_proc_budget <max> <tries> <cmd>... rc 0 = within <max> (proof) · 1 = over for sure · 2 = cannot tell
#   st_proc_sure <cmd>...                 rc 0 = three undisturbed readings, ST_PROCS..ST_PROCS_HI
#   st_proc_exact <cmd>...                rc 0 = …and all three the same number
#
# A probe is the `$(…)` subshell and its /bin/sh: 2 pids, in every shell — the
# `return` keeps a shell from exec'ing the /bin/sh in the subshell's place.
# A pid counter that wrapped (or a kernel that hands pids out at random) gives a
# delta under the probe's own two: that run is no reading. No reading at all is
# rc 1 from st_proc_count / st_proc_sure and «cannot tell» from the others.
ST_PROC_PROBE=2
_st_pid() { /bin/sh -c 'echo $$'; return 0; }
# _st_proc_once <cmd>...: one reading in _st_d (rc 1: none — the counter wrapped)
_st_proc_once() {
  _st_a=$(_st_pid); "$@" >/dev/null 2>&1; _st_b=$(_st_pid)
  _st_d=$((_st_b - _st_a - ST_PROC_PROBE))
  [ "$_st_d" -ge 0 ]
}
# st_proc_count <tries> <cmd>...: ST_PROCS = the least of <tries> readings — an upper
# bound on what ONE run of the command creates. Empty + rc 1 when no run gave one.
st_proc_count() {
  _st_tries=$1; shift; ST_PROCS=''
  while [ "$_st_tries" -gt 0 ]; do
    _st_tries=$((_st_tries - 1))
    _st_proc_once "$@" || continue
    if [ -z "$ST_PROCS" ] || [ "$_st_d" -lt "$ST_PROCS" ]; then ST_PROCS=$_st_d; fi
  done
  [ -n "$ST_PROCS" ]
}
# st_proc_quiet: ONE window of ST_PROC_QUIET_SECS (1 s) in which everybody else on
# the host together created at most ST_PROC_QUIET_MAX (2) processes; the count is
# left in ST_PROC_QUIET_N (empty: the counter wrapped). One window, not the best of
# several: forks come in bursts, and the gap between two bursts is not a quiet host.
# It leaves ST_PROCS alone.
st_proc_quiet() {
  ST_PROC_QUIET_N=''
  _st_qa=$(_st_pid); sleep "${ST_PROC_QUIET_SECS:-1}"; _st_qb=$(_st_pid)
  _st_qd=$((_st_qb - _st_qa - ST_PROC_PROBE - 1))
  [ "$_st_qd" -ge 0 ] || return 1
  # shellcheck disable=SC2034  # read by the caller, for its report
  ST_PROC_QUIET_N=$_st_qd
  [ "$_st_qd" -le "${ST_PROC_QUIET_MAX:-2}" ]
}
# _st_proc_bracket <max|''> <cmd>...: up to 8 runs, each wanted with a quiet window
# before it and after it (the window after one run is the window before the next).
# rc 0 = three such runs: ST_PROCS their least reading, ST_PROCS_HI their greatest.
# rc 2 = <max> was given and a run read at or under it, bracketed or not (ST_PROCS
#        that reading): the budget is proved, stop there.
# rc 1 = no three in eight, or a third window that was not quiet (the host is busy:
#        give up, do not wait for it), or the counter wrapped; ST_PROCS is the least
#        reading seen, bracketed or not (empty: none).
_st_proc_bracket() {
  _st_max=$1; shift
  ST_PROCS=''; ST_PROCS_HI=''; _st_lo=''; _st_any=''; _st_n=0; _st_i=0; _st_q=''; _st_loud=0
  while [ "$_st_i" -lt 8 ] && [ "$_st_n" -lt 3 ] && [ "$_st_loud" -lt 3 ]; do
    _st_i=$((_st_i + 1))
    [ -n "$_st_q" ] || st_proc_quiet || { _st_loud=$((_st_loud + 1)); continue; }
    _st_q=''
    _st_proc_once "$@" || continue
    if [ -n "$_st_max" ] && [ "$_st_d" -le "$_st_max" ]; then ST_PROCS=$_st_d; return 2; fi
    if [ -z "$_st_any" ] || [ "$_st_d" -lt "$_st_any" ]; then _st_any=$_st_d; fi
    _st_r=$_st_d
    st_proc_quiet || { _st_loud=$((_st_loud + 1)); continue; }
    _st_q=1; _st_n=$((_st_n + 1))
    if [ -z "$_st_lo" ] || [ "$_st_r" -lt "$_st_lo" ]; then _st_lo=$_st_r; fi
    if [ -z "$ST_PROCS_HI" ] || [ "$_st_r" -gt "$ST_PROCS_HI" ]; then ST_PROCS_HI=$_st_r; fi
  done
  if [ "$_st_n" -ge 3 ]; then ST_PROCS=$_st_lo; return 0; fi
  ST_PROCS=$_st_any; ST_PROCS_HI=''
  return 1
}
# st_proc_over <max> <cmd>...: is the command over <max> FOR SURE — three runs that
# each read over it with a quiet window before and after (rc 0, ST_PROCS the least
# of the three)? rc 2: a run read at or under <max> — it is within the budget.
# rc 1: cannot tell; report ST_PROCS (the least seen, maybe empty), assert nothing.
st_proc_over() { _st_proc_bracket "$@"; }
# st_proc_sure <cmd>...: the command's own count, not a bound — three runs with a
# quiet window before and after each: ST_PROCS the least, ST_PROCS_HI the greatest.
# rc 1: the host gave no three such runs (ST_PROCS is then only an upper bound).
# st_proc_exact: …and the three agree, so ST_PROCS is THE count — what a relative
# budget («no more than the old one», «the empty shell + 2») may be measured from.
st_proc_sure() { _st_proc_bracket '' "$@"; }
st_proc_exact() { _st_proc_bracket '' "$@" && [ "$ST_PROCS" = "$ST_PROCS_HI" ]; }
# st_proc_budget <max> <tries> <cmd>...: the whole verdict, ST_PROCS the reading.
#   rc 0  within <max> — proved, on any host
#   rc 1  over <max> for sure (st_proc_over): fail
#   rc 2  cannot tell — over on a busy host, or no reading: print ST_PROCS, assert nothing
st_proc_budget() {
  _st_bmax=$1; _st_btries=$2; shift 2
  st_proc_count "$_st_btries" "$@" || return 2
  [ "$ST_PROCS" -le "$_st_bmax" ] && return 0
  _st_first=$ST_PROCS
  _st_proc_bracket "$_st_bmax" "$@"
  case $? in
    0) return 1 ;;
    2) return 0 ;;
  esac
  if [ -z "$ST_PROCS" ] || [ "$_st_first" -lt "$ST_PROCS" ]; then ST_PROCS=$_st_first; fi
  return 2
}
st_fake_gh() {
  mkdir -p "$1" || return 1
  printf '#!/bin/sh\nexit 1\n' > "$1/gh" || return 1
  chmod +x "$1/gh"
}
