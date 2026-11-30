#!/bin/bash
# periodic-bin-selftest.sh — a script that runs on a clock or per event finds its
# own directory with NO process, and finds the same directory it always did.
#
# `BIN="$(cd "$(dirname "$0")" && pwd)"` is three processes (the `$(…)` subshell,
# the inner one, `dirname`) before a script's first line of work; the form with
# `${0%/*}` kept one. #5695 measured it and wrote the two-line form: `$0`'s
# directory by parameter expansion when `$0` is already what `cd … && pwd` prints
# (absolute, no `//`, `/./`, `/../`, a directory that exists — how launchd, the
# node daemon, a hook table and tmux spell it), and the script's OLD line, kept
# verbatim after `||`, for every other spelling. This test holds that form in the
# scripts that start often — the launchd templates and conf/node-tasks.tsv's
# loops, what each starts on a tick, the hook table's scripts, the spinner's and
# the panel's helpers — and nowhere claims the ~500 one-shot commands.
#
#   A. form   — every script in the list carries the first line byte for byte
#               (`$0`, or `${BASH_SOURCE[0]}` where the old line read that), then
#               `[ -n "$BIN" ] || <its old line>`; none still starts with the old one.
#   B. same   — for every distinct pair found in A: the old line alone against
#               the pair, started by 16 spellings of the path (plain, a symlinked
#               bin, `.`, `..`, `//`, a leading `//`, relative, no slash, a
#               directory with a blank, with a glob, with a newline, with UTF-8, a
#               trailing blank, a directory that is gone), under bash, and under
#               sh / dash for the pairs a `#!/bin/sh` script carries; the
#               BASH_SOURCE pairs also sourced from another script. Compared:
#               what BIN is, the exit status, stderr.
#   C. budget — the TRUE process count (st_proc_count): the pair costs the shell
#               nothing for an absolute plain `$0` (the old line: 3). Asserted on
#               a quiet host, printed on a busy one.
#
# Nothing is intercepted or wrapped: each child is a plain shell under a kernel
# alarm, and C runs under a process limit (the login's count + 1024).
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need perl
st_sandbox "${TMPDIR:-/tmp}/periodic-bin-selftest.XXXXXX" physical
BASH_BIN=$(command -v bash)
TB=(perl -e 'alarm shift; exec @ARGV or exit 127')

# the scripts — name a new periodic one here when it is written
LIST="
fleet-memguard.sh fleet-diskguard.sh fleet-base-sync.sh fleet-ledger-watch.sh
fleet-cleanup-daemon.sh fleet-install-sync.sh worktree-autoclean.sh
fleet-reconcile-tick.sh fleet-peerlink.sh tmux-spinner.sh
fleet-cleanup.sh fleet-cleanup-idle.sh fleet-collect-kick.sh fleet-hub-pool.sh
fleet-wait-reeval.sh fleet-cfg-restart.sh fleet-model-switch.sh fleet-proxy-quota.sh
fleet-restore.sh fleet-macos-watch.sh fleet-transcript-archive.sh fleet-window-reap.sh
fleet-daemon-watch.sh fleet-conf.sh fleet-epic-heartbeat.sh fleet-hub-sessions.sh
fleet-history.sh fleet-id.sh fleet-peer-queue.sh fleet-peer-send.sh
fleet-hub-node.sh fleet-peer-cert.sh fleet-peer-list.sh fleet-remote-view.sh
fleet-human-menu.sh fleet-degenerate.sh fleet-session-wrap.sh fleet-heavy.sh
fleet-emit.sh fleet-stream-resume.sh fleet-where-hook.sh fleet-client-where.sh
fleet-worker-start-hook.sh precompact-hook.sh refocus-hook.sh session-end-hook.sh
"
L0='BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac'
LB='BIN=${BASH_SOURCE[0]%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac'

# ---- A: the form ------------------------------------------------------------------------------
mkdir -p "$WORK/pairs"
n_a=0; n_pairs=0
for f in $LIST; do
  [ -f "$BIN/$f" ] || st_fail "A: $f is in the list and not in bin/"
  two=$(grep -A1 -e '^BIN=\${0%/\*}; case ' -e '^BIN=\${BASH_SOURCE\[0\]%/\*}; case ' "$BIN/$f")
  first=${two%%$'\n'*}; second=${two#*$'\n'}
  case "$first" in
    "$L0"|"$LB") ;;
    '') st_fail "A: $f does not carry the two-line BIN form" ;;
    *) st_fail "A: $f: the first line is not the form's: [$first]" ;;
  esac
  case "$second" in
    '[ -n "$BIN" ] || '*) old=${second#'[ -n "$BIN" ] || '} ;;
    *) st_fail "A: $f: the second line is not \`[ -n \"\$BIN\" ] || <the old line>\`: [$second]" ;;
  esac
  case "$old" in
    'BIN='*|'{ case "$0" in */*) BIN='*' ;; *) BIN=. ;; esac; BIN='*'; }') ;;
    *) st_fail "A: $f: what follows \`||\` does not set BIN: [$old]" ;;
  esac
  # the old line's own subject is the first line's ($0 with $0, BASH_SOURCE with BASH_SOURCE)
  case "$first|$old" in
    "$L0|"*'BASH_SOURCE'*) st_fail "A: $f: the first line reads \$0, the old line BASH_SOURCE" ;;
    "$LB|"*'BASH_SOURCE'*) ;;
    "$LB|"*) st_fail "A: $f: the first line reads BASH_SOURCE, the old line \$0" ;;
  esac
  # nothing before the pair may already have set BIN the old way
  if grep -qE '^BIN="?\$\(cd "\$\(dirname "\$(0|\{BASH_SOURCE\[0\]\})"\)" && pwd\)"?[[:space:]]*$' "$BIN/$f"; then
    st_fail "A: $f still has the old line on a line of its own"
  fi
  # one file per distinct pair: line 1 = first, line 2 = the old line
  seen=''
  for p in "$WORK"/pairs/*.pair; do
    [ -f "$p" ] || continue
    [ "$(cat "$p")" = "$first"$'\n'"$old" ] && { seen=$p; break; }
  done
  if [ -z "$seen" ]; then
    n_pairs=$((n_pairs + 1)); seen="$WORK/pairs/$n_pairs.pair"
    printf '%s\n%s\n' "$first" "$old" > "$seen"; : > "${seen%.pair}.users"
  fi
  printf '%s %s\n' "$f" "$(sed -n '1s/^#! *//p' "$BIN/$f")" >> "${seen%.pair}.users"
  n_a=$((n_a + 1))
done
st_ok "A: form — $n_a scripts carry the two lines, in $n_pairs distinct pairs; none keeps the old line on its own"

# ---- B: the same directory --------------------------------------------------------------------
# One sandbox bin per pair: old.sh = the old line alone, new.sh = the pair. Each
# prints BIN, the status of the line that set it, and what it wrote to stderr.
mk() {   # <dir> <pair file>
  local d=$1 first old
  first=$(sed -n 1p "$2"); old=$(sed -n 2p "$2")
  mkdir -p "$d" || return 1
  # (a no-op first line, so an error names the same line number in both)
  printf ':\n%s\nrc=$?\nprintf "%%s|%%s" "$BIN" "$rc"\n' "$old" > "$d/old.sh"
  printf '%s\n[ -n "$BIN" ] || %s\nrc=$?\nprintf "%%s|%%s" "$BIN" "$rc"\n' "$first" "$old" > "$d/new.sh"
  printf '. "$1"\n' > "$d/src.sh"
}
run() {   # <shell> <cwd> <script path> [sourced] → stdout + stderr + rc, one string
  local out rc
  if [ "${4:-}" = sourced ]; then
    out=$(cd "$2" 2>/dev/null && "${TB[@]}" 20 "$1" "$WORK/src.sh" "$3" 2>&1); rc=$?
  else
    out=$(cd "$2" 2>/dev/null && "${TB[@]}" 20 "$1" "$3" 2>&1); rc=$?
  fi
  printf '%s|%s' "$out" "$rc"
}
printf '. "$1"\n' > "$WORK/src.sh"
n_b=0
both() {   # <shell> <cwd> <dir spelling> [sourced]
  local o n
  o=$(run "$1" "$2" "$3/old.sh" "${4:-}"); n=$(run "$1" "$2" "$3/new.sh" "${4:-}")
  # the two files differ in name only where the shell names the script in an error
  o=${o//old.sh/X.sh}; n=${n//new.sh/X.sh}
  st_eq "B: pair $pid, ${1##*/}${4:+ sourced}, [$3] from [$2]" "$o" "$n"
  n_b=$((n_b + 1))
}
NL='a
b'
for pair in "$WORK"/pairs/*.pair; do
  pid=${pair##*/}; pid=${pid%.pair}
  R="$WORK/b$pid"
  mk "$R/bin" "$pair"
  mk "$R/with blank/bin" "$pair"; mk "$R/gl[o]b*?/bin" "$pair"; mk "$R/$NL/bin" "$pair"
  mk "$R/$(printf '\344\270\255\346\226\207')/bin" "$pair"; mk "$R/trail /bin" "$pair"
  mkdir -p "$R/deep/er"; ln -s "$R/bin" "$R/link"; ln -s "$R/with blank" "$R/linkdir"
  shells="$BASH_BIN"
  # a pair a #!/bin/sh script carries is held under every sh there is
  if grep -q ' /bin/sh$' "${pair%.pair}.users"; then
    for s in sh dash; do command -v "$s" >/dev/null 2>&1 && shells="$shells $(command -v "$s")"; done
  fi
  case "$(sed -n 1p "$pair")" in *BASH_SOURCE*) modes='x sourced' ;; *) modes='x' ;; esac
  for sh in $shells; do
    for mode in $modes; do
      [ "$mode" = sourced ] || mode=''
      both "$sh" / "$R/bin" $mode
      both "$sh" / "$R/link" $mode
      both "$sh" / "$R/linkdir/bin" $mode
      both "$sh" / "$R/bin/." $mode
      both "$sh" / "$R/bin/../bin" $mode
      both "$sh" / "$R//bin" $mode
      both "$sh" / "/$R/bin" $mode
      both "$sh" "$R" bin $mode
      both "$sh" "$R/bin" . $mode
      both "$sh" "$R/deep/er" ../../bin $mode
      both "$sh" / "$R/with blank/bin" $mode
      both "$sh" "$R" "with blank/bin" $mode
      both "$sh" / "$R/gl[o]b*?/bin" $mode
      both "$sh" / "$R/$NL/bin" $mode
      both "$sh" / "$R/$(printf '\344\270\255\346\226\207')/bin" $mode
      both "$sh" / "$R/trail /bin" $mode
    done
    # no slash at all: `bash old.sh` from its own directory
    o=$(cd "$R/bin" && "${TB[@]}" 20 "$sh" old.sh 2>&1; echo "|$?"); n=$(cd "$R/bin" && "${TB[@]}" 20 "$sh" new.sh 2>&1; echo "|$?")
    st_eq "B: pair $pid, ${sh##*/}, no slash in \$0" "${o//old.sh/X.sh}" "${n//new.sh/X.sh}"; n_b=$((n_b + 1))
    # the script read on stdin: \$0 is the shell's name
    o=$("${TB[@]}" 20 "$sh" < "$R/bin/old.sh" 2>&1; echo "|$?"); n=$("${TB[@]}" 20 "$sh" < "$R/bin/new.sh" 2>&1; echo "|$?")
    st_eq "B: pair $pid, ${sh##*/}, read on stdin" "$o" "$n"; n_b=$((n_b + 1))
  done
  # the plain absolute spelling is the directory itself — the road that forks nothing
  st_eq "B: pair $pid — an absolute plain path is its own directory" "$R/bin|0|0" "$(run "$BASH_BIN" / "$R/bin/new.sh")"
  # a directory that went away under a script already open: both say what the old line said
  mk "$R/gone/bin" "$pair"
  o=$(cd / && "${TB[@]}" 20 "$BASH_BIN" -c 'rm -rf "$2"; . "$1"' "$R/gone/bin/old.sh" "$R/gone" 2>&1 < /dev/null; echo "|$?")
  mk "$R/gone/bin" "$pair"
  n=$(cd / && "${TB[@]}" 20 "$BASH_BIN" -c 'rm -rf "$2"; . "$1"' "$R/gone/bin/new.sh" "$R/gone" 2>&1 < /dev/null; echo "|$?")
  st_eq "B: pair $pid — the directory is gone" "${o//old.sh/X.sh}" "${n//new.sh/X.sh}"; n_b=$((n_b + 1))
done
st_ok "B: same — $n_b runs: every pair names the directory its old line names, with its status and its stderr"

# ---- C: the true process counts ---------------------------------------------------------------
_n=$(ps -u "$(id -u)" 2>/dev/null | wc -l | tr -d ' ')
case "$_n" in ''|*[!0-9]*) ;; *) ulimit -u $((_n + 1024)) 2>/dev/null || true ;; esac
# A reading is an upper bound (others' forks only add to it). So: a reading within
# a budget proves it on any host; one over it is red only when three runs between
# quiet windows are all over (st_proc_budget), and is reported otherwise. A budget
# of «the empty shell's count» needs that shell's OWN count, not a bound on it: it
# cannot be under 1 (the shell itself), so a reading of 1 is it; anything else has
# to be three equal readings between quiet windows (st_proc_exact) — or the
# budgets measured from it are reported, not asserted.
count() { st_proc_count 25 "${TB[@]}" 60 "$@" || st_fail "C: the pid counter gave no reading"; }
budget() {   # <label> <budget|base> <was> <cmd>... — the command against it
  local label=$1 max=$2 was=$3 v; shift 3
  if [ "$max" = base ]; then
    max=$base
    if [ -z "$base_ok" ]; then
      count "$@"
      st_ok "C: $label — at most $ST_PROCS (NOT asserted: no undisturbed count of the empty shell on this host — at most $base)"
      return 0
    fi
  fi
  st_proc_budget "$max" 25 "${TB[@]}" 60 "$@"; v=$?
  case "$v" in
    0) st_ok "C: $label — $ST_PROCS, ≤ $max (the old line: $was)" ;;
    1) st_fail "C: $label — $ST_PROCS processes on a quiet host, want ≤ $max (the old line: $was)" ;;
    *) st_ok "C: $label — at most ${ST_PROCS:-?} (NOT asserted against $max: the host is busy, others' forks are in the count)" ;;
  esac
}
count "$BASH_BIN" -c ':'; base=$ST_PROCS; base_ok=1
if [ "$base" != 1 ]; then
  if st_proc_exact "${TB[@]}" 60 "$BASH_BIN" -c ':'; then base=$ST_PROCS; else base_ok=''; fi
fi
for pair in "$WORK"/pairs/*.pair; do
  pid=${pair##*/}; pid=${pid%.pair}
  count "$BASH_BIN" "$WORK/b$pid/bin/old.sh"; was=$ST_PROCS
  budget "pair $pid ($(wc -l < "${pair%.pair}.users" | tr -d ' ') scripts), an absolute plain \$0" base "at most $was" "$BASH_BIN" "$WORK/b$pid/bin/new.sh"
done

printf 'PASS %s: %s periodic scripts find their own directory with no process, and it is the directory the old line found\n' "${0##*/}" "$n_a"
