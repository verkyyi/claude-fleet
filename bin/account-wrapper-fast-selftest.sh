#!/bin/bash
# account-wrapper-fast-selftest.sh — the node daemon's account wrapper
# (ACCOUNT_SH, bin/fleet-node-supervisor.py) no longer runs `mkdir -p` for two log
# directories that are there, and does everything else it did.
#
# The wrapper is what every periodic launch of every managed login goes through:
# it takes the login's TMPDIR, makes the two log directories, points stdout and
# stderr at the logs (or /dev/null when one cannot be opened) and execs the job.
# Old (ACCOUNT_SH_SLOW, what FLEET_ACCOUNT_SH_FAST=0 selects) against new, per
# fixture and per shell (sh, dash, bash): the job's exit status, its TMPDIR, its
# arguments, and the whole tree left behind — every directory made and every byte
# in either log.
#
#   A. same   — the directories there / one missing / both missing and nested /
#               a file in a directory's place / a parent that cannot be written /
#               /dev/null for either / a path with no slash / blanks in the path
#   B. switch — FLEET_ACCOUNT_SH_FAST=0 is the old text, byte for byte
#   C. budget — one process fewer per launch when both directories are there
#               (st_proc_count; asserted on a quiet host)
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need python3 perl
SUP="$BIN/fleet-node-supervisor.py"
st_sandbox "${TMPDIR:-/tmp}/acctsh-selftest.XXXXXX" physical
_n=$(ps -u "$(id -u)" 2>/dev/null | wc -l | tr -d ' ')
case "$_n" in ''|*[!0-9]*) ;; *) ulimit -u $((_n + 1024)) 2>/dev/null || true ;; esac
TB=(perl -e 'alarm shift; exec @ARGV or exit 127')
text() {   # <name> [env] → the wrapper's text
  env ${2:+"$2"} python3 -c 'import importlib.util,sys
s=importlib.util.spec_from_file_location("sup",sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m); sys.stdout.write(getattr(m, sys.argv[2]))' "$SUP" "$1"
}
NEW=$(text ACCOUNT_SH) || st_fail "cannot read ACCOUNT_SH"
OLD=$(text ACCOUNT_SH_SLOW) || st_fail "cannot read ACCOUNT_SH_SLOW"
[ "$NEW" != "$OLD" ] || st_fail "ACCOUNT_SH is the old text: nothing to hold"
st_eq "B: FLEET_ACCOUNT_SH_FAST=0 selects the wrapper as it was" "$OLD" "$(text ACCOUNT_SH FLEET_ACCOUNT_SH_FAST=0)"
st_has "B: the old text is the one line this change replaced" "$OLD" '; mkdir -p "${1%/*}" "${2%/*}" 2>/dev/null; if true'
st_ok "B: switch — FLEET_ACCOUNT_SH_FAST=0 is the old wrapper"

SHELLS="sh bash"; command -v dash >/dev/null 2>&1 && SHELLS="$SHELLS dash"
JOB='printf "to out\n"; printf "to err\n" >&2; printf "%s|%s|%s" "$TMPDIR" "$#" "$*" > "$0"; exit 7'
# one <dir> <shell> <wrapper> <out> <err> — set the fixture up in <dir>, run, describe
one() {
  local d=$1 sh=$2 w=$3 out=$4 err=$5
  ( cd "$d" && "${TB[@]}" 30 env -i PATH="$PATH" HOME="$d/home" "$sh" -c "$w" fleet-account "$out" "$err" \
      sh -c "$JOB" "$d/job" a 'b c' ) > "$d/stdout" 2> "$d/stderr" < /dev/null
  printf 'rc %s\n' "$?"
  ( cd "$d" && find . -print | LC_ALL=C sort ) | while IFS= read -r f; do
    if [ -d "$d/$f" ]; then printf 'd %s\n' "$f"
    elif [ "$f" = ./job ]; then printf 'f ./job [%s]\n' "$(sed "s|^[^|]*|TMP|" "$d/job")"; [ -n "$(cut -d'|' -f1 "$d/job")" ] || printf 'NO TMPDIR\n'
    else printf 'f %s [%s]\n' "$f" "$(cat "$d/$f" 2>/dev/null)"; fi
  done
}
n_a=0
same() {   # <label> <setup snippet> <out> <err>
  local label=$1 setup=$2 out=$3 err=$4 sh o n
  for sh in $SHELLS; do
    for k in o n; do
      rm -rf "${WORK:?}/$k"; mkdir -p "$WORK/$k/home"
      ( cd "$WORK/$k" && eval "$setup" )
    done
    o=$(one "$WORK/o" "$sh" "$OLD" "$out" "$err"); chmod -R u+rwX "$WORK/o" 2>/dev/null
    n=$(one "$WORK/n" "$sh" "$NEW" "$out" "$err"); chmod -R u+rwX "$WORK/n" 2>/dev/null
    st_eq "A: $label ($sh)" "$o" "$n"
    st_hasnt "A: $label ($sh): a TMPDIR of its own" "$n" 'NO TMPDIR'
    n_a=$((n_a + 1))
  done
}
same "both directories there" 'mkdir -p logs' logs/o.log logs/e.log
same "both there, logs already written" 'mkdir -p logs; echo was > logs/o.log; echo was > logs/e.log' logs/o.log logs/e.log
same "the out directory missing" 'mkdir -p el' ol/o.log el/e.log
same "the err directory missing" 'mkdir -p ol' ol/o.log el/e.log
same "both missing, nested" ':' a/b/c/o.log x/y/e.log
same "one directory for both, missing" ':' logs/o.log logs/e.log
same "a file where the out directory goes" 'echo f > ol; mkdir -p el' ol/o.log el/e.log
same "a file where the err directory goes" 'mkdir -p ol; echo f > el' ol/o.log el/e.log
same "/dev/null for both" ':' /dev/null /dev/null
same "/dev/null for out" 'mkdir -p el' /dev/null el/e.log
same "no slash in either path" ':' o.log e.log
same "blanks and a glob in the path" ':' 'my logs/o *.log' 'my logs/e [1].log'
same "a trailing slash" 'mkdir -p logs' logs/ logs/e.log
same "an empty path" 'mkdir -p logs' '' logs/e.log
if [ "$(id -u)" != 0 ]; then
  same "a parent that cannot be written" 'mkdir -p ro; chmod 555 ro' ro/sub/o.log ro/sub/e.log
  same "a log that cannot be written" 'mkdir -p logs; echo was > logs/o.log; chmod 444 logs/o.log' logs/o.log logs/e.log
fi
st_ok "A: same — $n_a launches: the job's status, TMPDIR and arguments, and every directory and log byte, are the old wrapper's"

mkdir -p "$WORK/c/logs" "$WORK/c/home"
launch() { ( cd "$WORK/c" && "${TB[@]}" 30 env -i PATH="$PATH" HOME="$WORK/c/home" /bin/sh -c "$1" fleet-account logs/o.log logs/e.log /bin/sh -c ':' ); }
# «fewer than the old wrapper» is a difference, and a reading is only an upper
# bound (others' forks add to it): the old wrapper's number must be its OWN count
# — three equal readings between quiet windows (st_proc_exact) — before «one less»
# is a budget. Then: a reading within it is proof, one over it is red only when it
# repeats between quiet windows (st_proc_budget). No own count ⇒ reported only.
st_proc_count 25 launch "$NEW" || st_fail "C: the pid counter gave no reading"; now_n=$ST_PROCS
if st_proc_exact launch "$OLD"; then
  was=$ST_PROCS
  st_proc_budget "$((was - 1))" 25 launch "$NEW"
  case $? in
    0) st_ok "C: budget — a launch with its log directories there is $ST_PROCS processes (it was $was)" ;;
    1) st_fail "C: a launch is $ST_PROCS processes on a quiet host, it was $was: the mkdir is back" ;;
    *) st_ok "C: budget — at most ${ST_PROCS:-$now_n} against $was (NOT asserted: the host is busy, others' forks are in the count)" ;;
  esac
else
  st_proc_count 25 launch "$OLD" || st_fail "C: the pid counter gave no reading"
  st_ok "C: budget — at most $now_n against at most $ST_PROCS (NOT asserted: the host is busy, neither is the wrapper's own count)"
fi
printf 'PASS %s: the account wrapper skips a mkdir that changes nothing\n' "${0##*/}"
