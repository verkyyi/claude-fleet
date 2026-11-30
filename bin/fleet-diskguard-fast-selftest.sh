#!/bin/bash
# fleet-diskguard-fast-selftest.sh — the throttled watches of `fleet-diskguard.sh
# --watch` open with no process (the state dir, the clock, the stamp), and decide
# and do exactly what they did (FLEET_DISK_FAST=0), on the same fixtures.
#
# The script is SOURCED (FLEET_DISKGUARD_SOURCE=1, as fleet-diskguard-selftest.sh
# does) and its watches are called one at a time: a whole --watch tick on a
# developer's machine reaps that machine's dead tmux sockets and repairs its
# Homebrew kegs, so nothing here runs one. Every script a watch starts is a stub
# that logs its arguments; `notify`, the listener sweep and python are functions
# that log theirs.
#
#   A. read    — _dg_read against `$(cat f 2>/dev/null || echo w)` for 25 files
#                (digits, blanks, many lines, CR, UTF-8, bytes, a NUL, 100 KB, no
#                file, a directory, an unreadable file, a dangling link)
#   B. dir     — _dg_dir against `mkdir -p`: there, missing, a file in its place,
#                a link to a directory, a parent that cannot be written
#   C. clock   — _dg_now is never ahead of `date +%s` and under a second behind
#   D. watches — each throttled watch × the states of its stamp (pinned; three unpinned):
#                old against new on the exit status, stdout, stderr, what was
#                started (and with which arguments), what was notified, and every
#                file under the state dir. mem_edge × its states; the orphan
#                candidates off one fixture table.
#   E. budget  — the TRUE process count of seven watches with nothing due
#                (st_proc_count): old 35 over the shell, new 2 (the tick's one
#                `date`). Asserted on a quiet host.
#
# Nothing counts or intercepts process creation; every child runs under a kernel
# alarm and the test under a process limit (the login's count + 1024).
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need perl
DG="$BIN/fleet-diskguard.sh"
[ -f "$DG" ] || st_fail "no $DG"
st_sandbox "${TMPDIR:-/tmp}/diskguard-fast-selftest.XXXXXX" physical
_n=$(ps -u "$(id -u)" 2>/dev/null | wc -l | tr -d ' ')
case "$_n" in ''|*[!0-9]*) ;; *) ulimit -u $((_n + 1024)) 2>/dev/null || true ;; esac
TB=(perl -e 'alarm shift; exec @ARGV or exit 127')
BASH_BIN=/bin/bash; [ -x "$BASH_BIN" ] || BASH_BIN=$(command -v bash)

# ---- the stubs and the harness ----------------------------------------------------------------
mkdir -p "$WORK/stub" "$WORK/home" "$WORK/tmp"
for s in fleet-selftest-reap.sh fleet-window-reap.sh fleet-brew-perms.sh fleet-transcript-archive.sh; do
  printf '#!/bin/sh\nprintf "run %s %%s\\n" "$*" >> "$FX_LOG"\nprintf "%%s" "${FX_OUT:-}"\nexit "${FX_RC:-0}"\n' "$s" > "$WORK/stub/$s"
  chmod +x "$WORK/stub/$s"
done
: > "$WORK/stub/fleet-login.py"; : > "$WORK/stub/fleet-client-upload.py"
# h.sh <fn> [args…] — source the script, put the stubs in, call one function
cat > "$WORK/h.sh" <<'EOF'
FLEET_DISKGUARD_SOURCE=1 . "$DG_SCRIPT" || exit 97
BIN=$FX_STUB
tmo() { shift; "$@"; }
notify() { printf 'notify %s\n' "$1" >> "$FX_LOG"; }
fleet_reap_orphan_listeners() { printf 'listeners %s\n' "$*" >> "$FX_LOG"; printf '%s' "${FX_OUT:-}"; }
fleet_node_manages() { [ "${FX_MANAGED:-}" = 1 ]; }
fleet_sockets() { :; }
python3() { printf 'python3 %s\n' "$*" >> "$FX_LOG"; printf '%s' "${FX_OUT:-}"; return "${FX_RC:-0}"; }
ps_all() { cat "$FX_PS"; }
[ "${FX_PIN:-}" != 1 ] || _dg_pin
# a watch that detaches its work is waited for — unless its stamp says plainly
# that nothing is due (a number, inside the interval)
due=1
if [ "${FX_WAIT:-}" = 1 ]; then
  _v=$(cat "$GDIR/last-managed-cert" 2>/dev/null)
  case "$_v" in ''|*[!0-9]*) ;; *) [ $(( $(date +%s) - _v )) -ge 800 ] || due=0 ;; esac
fi
"$@"; rc=$?
[ "${FX_WAIT:-}" != 1 ] || [ "$due" = 0 ] || { i=0; while [ ! -s "$GDIR/managed-cert.log" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done; }
exit "$rc"
EOF
# run <dir> <fast> [env…] -- <fn> [args] → $dir/{out,err,rc,log}
run() {
  local d=$1 fast=$2; shift 2
  local envs=()
  while [ $# -gt 0 ]; do case "$1" in --) shift; break ;; *) envs[${#envs[@]}]=$1; shift ;; esac; done
  : > "$d/log"
  ( cd "$WORK" && env -i PATH="$PATH" HOME="$WORK/home" TMPDIR="$WORK/tmp" LC_ALL=C \
      FLEET_CONF_DIR="$d/conf" FLEET_SKIP_GLOBAL_CONF=1 DG_SCRIPT="$DG" FX_STUB="$WORK/stub" FX_LOG="$d/log" \
      FLEET_DISK_FAST="$fast" ${envs[@]+"${envs[@]}"} \
      "${TB[@]}" 60 "$BASH_BIN" "$WORK/h.sh" "$@" > "$d/out" 2> "$d/err" < /dev/null
    echo $? > "$d/rc" )
}
norm() { LC_ALL=C sed -E -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}/TS/g' -e 's/^1[0-9]{9}$/EPOCH/'; }
snap() {   # <dir>
  local d=$1 f
  { printf '== rc %s\n== out\n' "$(cat "$d/rc")"; norm < "$d/out"; printf '== err\n'; norm < "$d/err"; printf '== started\n'; norm < "$d/log"
    printf '== files\n'
    ( cd "$d" && find conf -print 2>/dev/null | LC_ALL=C sort ) | while IFS= read -r f; do
      if [ -L "$d/$f" ]; then printf -- '-- %s -> link\n' "$f"
      elif [ -d "$d/$f" ]; then printf -- '-- %s/\n' "$f"
      elif [ -r "$d/$f" ]; then printf -- '-- %s\n' "$f"; norm < "$d/$f"
      else printf -- '-- %s\n(unreadable)\n' "$f"; fi
    done; } | LC_ALL=C sed "s|$d|D|g"
}
NOW=$(date +%s)
# stamp <dir> <name> <state> — the watch's stamp file in one of its states
stamp() {
  local g="$1/conf/diskguard" f
  f="$g/$2"
  case "$3" in
    nodir) return 0 ;;
    dirfile) mkdir -p "$1/conf"; : > "$g"; return 0 ;;
  esac
  mkdir -p "$g"
  case "$3" in
    missing) ;;
    fresh) printf '%s\n' "$((NOW - 5))" > "$f" ;;
    ahead) printf '%s\n' "$((NOW + 500))" > "$f" ;;
    aged) printf '%s\n' "$((NOW - 1000000))" > "$f" ;;
    zero) printf '0\n' > "$f" ;;
    empty) : > "$f" ;;
    word) printf 'soon\n' > "$f" ;;
    nonl) printf '%s' "$((NOW - 5))" > "$f" ;;
    lines) printf '%s\n\n\n' "$((NOW - 5))" > "$f" ;;
    two) printf '%s\n%s\n' "$((NOW - 5))" 7 > "$f" ;;
    blank) printf ' %s\n' "$((NOW - 5))" > "$f" ;;
    nul) printf '%s\0%s\n' 17 5 > "$f" ;;
    isdir) mkdir -p "$f" ;;
    noread) printf '%s\n' "$((NOW - 5))" > "$f"; chmod 000 "$f" ;;
  esac
}
n_d=0; n_started=0
# both <label> <stamp name> <state> [env…] -- <fn> [args]
both() {
  local label=$1 name=$2 state=$3; shift 3
  rm -rf "$WORK/o" "$WORK/n"; mkdir -p "$WORK/o" "$WORK/n"
  stamp "$WORK/o" "$name" "$state"; stamp "$WORK/n" "$name" "$state"
  run "$WORK/o" 0 "$@"; run "$WORK/n" 1 "$@"
  snap "$WORK/o" > "$WORK/o.snap"; snap "$WORK/n" > "$WORK/n.snap"
  chmod -R u+rwX "$WORK/o" "$WORK/n" 2>/dev/null
  if ! cmp -s "$WORK/o.snap" "$WORK/n.snap"; then
    diff "$WORK/o.snap" "$WORK/n.snap" | head -30 >&2
    st_fail "$label [$state]: differs from FLEET_DISK_FAST=0 (old <, new >)"
  fi
  [ "$(cat "$WORK/o/rc")" != 97 ] || st_fail "$label: the script could not be sourced: $(head -3 "$WORK/o/err")"
  [ ! -s "$WORK/o/log" ] || n_started=$((n_started + 1))
  n_d=$((n_d + 1))
}

# ---- A, B, C: the three helpers ---------------------------------------------------------------
cat > "$WORK/abc.sh" <<'EOF'
FLEET_DISKGUARD_SOURCE=1 . "$DG_SCRIPT" || exit 97
W=$1; n=0
ref() { cat "$1" 2>/dev/null || echo "$2"; }
chk() {   # <file> <word>
  local want; want="$(ref "$1" "$2")"
  _dg_read "$1" "$2"
  [ "$_dg_v" = "$want" ] || { printf 'A: [%s] word [%s]: _dg_read [%s], cat [%s]\n' "$1" "$2" "$_dg_v" "$want"; exit 1; }
  n=$((n + 1))
}
mkdir -p "$W/a/d"; cd "$W/a" || exit 1
printf '1764460000\n' > digits; printf '1764460000' > nonl; printf '12\n\n\n' > lines; printf '5\n6\n' > two
printf ' 12 \n' > blanks; printf '\n\n12\n' > lead; printf '12\r\n' > cr; : > empty; printf '\n' > onlynl; printf 'soon\n' > word
printf '\344\270\255\n' > utf8; printf '1\377\3762\n' > bytes; printf '17\0005\n' > nul; printf '\000\000\000' > nuls; printf '12\n\000' > nulend
printf '%s\n' '$(id) `x` \ * ? ~ "q"' > meta; printf '%s\n' '-n' > dashn; printf 'a\\nb\\\n' > backslash
head -c 100000 /dev/zero | tr '\0' '7' > big; printf '\t12\t\n' > tabs
ln -s nowhere dangling; ln -s digits link
printf '9\n' > noread; chmod 000 noread
for f in digits nonl lines two blanks lead cr empty onlynl word utf8 bytes nul nuls nulend meta dashn backslash big tabs dangling link noread d nofile; do
  for w in 0 '' 999; do chk "$W/a/$f" "$w"; done
done
chmod 644 noread
echo "A $n"
# B
n=0
dchk() {   # <label>: GDIR set by the caller
  local want got
  ( mkdir -p "$GDIR" 2>/dev/null ); want=$?
  [ "$1" != fresh ] || rm -rf "$GDIR"
  _dg_dir; got=$?
  [ "$want" = "$got" ] || { printf 'B: %s: _dg_dir rc %s, mkdir -p rc %s\n' "$1" "$got" "$want"; exit 1; }
  n=$((n + 1))
}
mkdir -p "$W/b/there" "$W/b/ro"; : > "$W/b/file"; ln -s there "$W/b/link"; chmod 555 "$W/b/ro"
GDIR="$W/b/there" dchk there; GDIR="$W/b/new/deep" dchk fresh; [ -d "$W/b/new/deep" ] || { echo 'B: a missing dir was not made'; exit 1; }
GDIR="$W/b/file" dchk file; GDIR="$W/b/file/under" dchk under-file; GDIR="$W/b/link" dchk link
[ "$(id -u)" = 0 ] || { GDIR="$W/b/ro/x" dchk readonly-parent; }
chmod 755 "$W/b/ro"
echo "B $n"
# C
_dg_pin
[ -n "$_DG_T0" ] || { echo 'C: no pin'; exit 1; }
i=0
while [ "$i" -lt 30 ]; do
  _dg_now; d=$(date +%s)
  [ "$_dg_t" -le "$d" ] && [ $((d - _dg_t)) -le 1 ] || { printf 'C: _dg_now %s, date %s\n' "$_dg_t" "$d"; exit 1; }
  sleep 0.1; i=$((i + 1))
done
FAST=0; _DG_T0=''; _dg_pin; [ -z "$_DG_T0" ] || { echo 'C: FLEET_DISK_FAST=0 pinned a clock'; exit 1; }
_dg_now; d=$(date +%s); [ $((d - _dg_t)) -le 1 ] || { echo 'C: the unpinned clock is not date'; exit 1; }
echo "C 30"
EOF
abc=$(env -i PATH="$PATH" HOME="$WORK/home" TMPDIR="$WORK/tmp" LC_ALL=C FLEET_CONF_DIR="$WORK/abc/conf" FLEET_SKIP_GLOBAL_CONF=1 \
  DG_SCRIPT="$DG" "${TB[@]}" 120 "$BASH_BIN" "$WORK/abc.sh" "$WORK" 2>&1)
case "$abc" in "A 75"*"B "[56]*"C 30") ;; *) st_fail "the helpers: $abc" ;; esac
st_ok "A: read — 25 files × 3 default words: _dg_read is \$(cat f 2>/dev/null || echo w)"
st_ok "B: dir — _dg_dir answers as mkdir -p (there, missing, a file, under a file, a link, a read-only parent)"
st_ok "C: clock — 30 readings over 3 s: never ahead of date, under a second behind; FLEET_DISK_FAST=0 pins nothing"

# ---- D: the watches ---------------------------------------------------------------------------
STATES="missing fresh ahead aged zero empty word nonl lines two blank nul isdir nodir dirfile"
[ "$(id -u)" = 0 ] || STATES="$STATES noread"
mkdir -p "$WORK/home/.cache/claude-fleet/inbox"
for pin in 1 0; do
  # every state on the tick's pinned clock; a watch called with no pin (another
  # mode of the script) on the three that decide
  [ "$pin" = 1 ] || STATES="missing fresh aged"
  for st in $STATES; do
    both "inbox_watch pin=$pin" last-inbox-sweep "$st" FX_PIN=$pin FX_OUT='swept 2' -- inbox_watch
    both "selftest_watch pin=$pin" last-selftest-reap "$st" FX_PIN=$pin FX_OUT='reaped 3 dead socket(s)' -- selftest_watch
    both "tree_watch pin=$pin" last-tree-sweep "$st" FX_PIN=$pin FX_OUT='killed 4242' -- tree_watch
    both "listen_watch pin=$pin" last-listen-sweep "$st" FX_PIN=$pin FX_OUT='reaped listeners: 77' -- listen_watch
    both "brew_watch pin=$pin" last-brew-perms "$st" FX_PIN=$pin -- brew_watch
    both "transcript_watch pin=$pin" last-transcript-archive "$st" FX_PIN=$pin FX_OUT='archived 2' -- transcript_watch
    both "managed_cert_watch pin=$pin" last-managed-cert "$st" FX_PIN=$pin FX_MANAGED=1 FX_WAIT=1 FX_OUT='kept' -- managed_cert_watch
  done
done
N_STATES=16; [ "$(id -u)" != 0 ] || N_STATES=15
[ "$n_started" -ge 40 ] || st_fail "D: only $n_started of $n_d runs started their sweep — the fixtures no longer reach a due stamp"
n_w=$n_d
# the switches and the quiet answers of each
both "selftest_watch off" last-selftest-reap aged FLEET_SELFTEST_REAP=0 -- selftest_watch
both "selftest_watch says nothing new" last-selftest-reap aged FX_OUT='fleet-selftest-reap: reaped 0 dead socket(s), 0 live selftest server(s), 0 orphan temp dir(s), 0 orphan process tree(s)' -- selftest_watch
both "tree_watch off" last-tree-sweep aged FLEET_ORPHAN_TREE_SECS=0 -- tree_watch
both "tree_watch own interval" last-tree-sweep fresh FLEET_ORPHAN_TREE_EVERY=1 FX_PIN=1 -- tree_watch
both "listen_watch report-only" last-listen-sweep aged FLEET_ORPHAN_LISTEN_ACTION=notify FX_OUT='would reap 77' -- listen_watch
both "listen_watch off" last-listen-sweep aged FLEET_ORPHAN_LISTEN_SECS=0 -- listen_watch
both "listen_watch own interval" last-listen-sweep fresh FLEET_ORPHAN_LISTEN_EVERY=2 FX_PIN=1 -- listen_watch
both "brew_watch off" last-brew-perms aged FLEET_BREW_PERMS=0 -- brew_watch
both "transcript_watch failed: no stamp" last-transcript-archive aged FX_RC=3 FX_OUT='budget spent' FX_PIN=1 -- transcript_watch
both "managed_cert_watch not managed" last-managed-cert aged -- managed_cert_watch
both "managed_cert_watch cannot renew" last-managed-cert aged FX_MANAGED=1 FX_WAIT=1 FX_RC=3 FX_OUT='device key refused' FLEET_MANAGED_CERT_ALERT_CMD="$WORK/stub/fleet-brew-perms.sh" -- managed_cert_watch
rm -rf "$WORK/home/.cache/claude-fleet/inbox"
both "inbox_watch no inbox" last-inbox-sweep aged -- inbox_watch
# mem_edge: the last state of each kind × the reading now
for kind in memory files pty; do
  for st in missing zero empty word nul isdir nodir dirfile one two4; do
    for cur in 0 1 2 4; do
      # every reading for memory (its «fine» is level 1); the tables read 0 or 1
      [ "$kind" = memory ] || [ "$cur" -le 1 ] || continue
      case "$st" in
        one) rm -rf "$WORK/o" "$WORK/n"; mkdir -p "$WORK/o/conf/diskguard" "$WORK/n/conf/diskguard"
             printf '1\n' > "$WORK/o/conf/diskguard/res-$kind.state"; printf '1\n' > "$WORK/n/conf/diskguard/res-$kind.state"
             run "$WORK/o" 0 -- mem_edge "$kind" "$cur" "msg $kind $cur"; run "$WORK/n" 1 -- mem_edge "$kind" "$cur" "msg $kind $cur"
             snap "$WORK/o" > "$WORK/o.snap"; snap "$WORK/n" > "$WORK/n.snap"
             cmp -s "$WORK/o.snap" "$WORK/n.snap" || { diff "$WORK/o.snap" "$WORK/n.snap" | head -20 >&2; st_fail "mem_edge $kind was 1 now $cur: differs"; }
             n_d=$((n_d + 1)) ;;
        two4) rm -rf "$WORK/o" "$WORK/n"; mkdir -p "$WORK/o/conf/diskguard" "$WORK/n/conf/diskguard"
             for d in o n; do printf '2\n' > "$WORK/$d/conf/diskguard/res-$kind.state"; printf '%s\n' "$((NOW - 10))" > "$WORK/$d/conf/diskguard/res-$kind.state.notified"; done
             run "$WORK/o" 0 -- mem_edge "$kind" "$cur" "msg $kind $cur"; run "$WORK/n" 1 -- mem_edge "$kind" "$cur" "msg $kind $cur"
             snap "$WORK/o" > "$WORK/o.snap"; snap "$WORK/n" > "$WORK/n.snap"
             cmp -s "$WORK/o.snap" "$WORK/n.snap" || { diff "$WORK/o.snap" "$WORK/n.snap" | head -20 >&2; st_fail "mem_edge $kind was 2 (told 10 s ago) now $cur: differs"; }
             n_d=$((n_d + 1)) ;;
        *) both "mem_edge $kind now $cur" "res-$kind.state" "$st" -- mem_edge "$kind" "$cur" "msg $kind $cur" ;;
      esac
    done
  done
done
# the orphan candidates: one table, this login's rows and everyone's
ME=$(id -u)
{ printf '501001 1 %s 99.5 /bin/zsh -c source /x/.claude/shell-snapshots/snapshot-zsh-1.sh && burn\n' "$ME"
  printf '501002 1 %s 49.9 /bin/zsh -c source /x/.claude/shell-snapshots/snapshot-zsh-2.sh\n' "$ME"
  printf '501003 1 77777 88.0 /bin/zsh -c source /y/.claude/shell-snapshots/snapshot-zsh-3.sh\n'
  printf '501004 4242 %s 99.0 claude-fleet child, not reparented\n' "$ME"
  printf '501005 1 %s 97.0 /usr/bin/tmux -L claude-fleet new\n' "$ME"
  printf '501006 1 %s 97.0 something else entirely\n' "$ME"; } > "$WORK/ps.table"
both "orphan_candidates" x missing FX_PS="$WORK/ps.table" -- orphan_candidates 50
grep -q '^501001|99.5|' "$WORK/n/out" && ! grep -q '^501003' "$WORK/n/out" || st_fail "D: the candidates are not this login's hot orphans: $(cat "$WORK/n/out")"
both "orphan_candidates, every login" x missing FX_PS="$WORK/ps.table" FLEET_ORPHAN_ALL_USERS=1 -- orphan_candidates 50
grep -q '^501003|88|' "$WORK/n/out" || st_fail "D: FLEET_ORPHAN_ALL_USERS=1 lost another login's orphan: $(cat "$WORK/n/out")"
st_ok "D: watches — $n_d runs ($n_w of them 7 watches × $N_STATES stamp states on the pinned clock and 3 with none; $n_started start their sweep): status, output, what was started and told, and every state file are FLEET_DISK_FAST=0's"

# ---- E: the true process counts ---------------------------------------------------------------
cat > "$WORK/e.sh" <<'EOF'
FLEET_DISKGUARD_SOURCE=1 . "$DG_SCRIPT" || exit 97
BIN=$FX_STUB
fleet_reap_orphan_listeners() { :; }
fleet_node_manages() { return 0; }
[ "${1:-}" = base ] && exit 0
_dg_pin
inbox_watch; selftest_watch; tree_watch; listen_watch; brew_watch; transcript_watch; managed_cert_watch
EOF
mkdir -p "$WORK/e/conf/diskguard" "$WORK/home/.cache/claude-fleet/inbox"
for s in last-inbox-sweep last-selftest-reap last-tree-sweep last-listen-sweep last-brew-perms last-transcript-archive last-managed-cert; do
  printf '%s\n' "$(date +%s)" > "$WORK/e/conf/diskguard/$s"
done
quiet() {   # <fast> [base]
  ( cd "$WORK" && env -i PATH="$PATH" HOME="$WORK/home" TMPDIR="$WORK/tmp" LC_ALL=C FLEET_CONF_DIR="$WORK/e/conf" \
      FLEET_SKIP_GLOBAL_CONF=1 DG_SCRIPT="$DG" FX_STUB="$WORK/stub" FX_LOG="$WORK/e/log" FLEET_DISK_FAST="$1" \
      "${TB[@]}" 60 "$BASH_BIN" "$WORK/e.sh" "${2:-}" )
}
st_proc_count 25 quiet 1 base || st_fail "E: the pid counter gave no reading"; base=$ST_PROCS
st_proc_count 25 quiet 0 || st_fail "E: the pid counter gave no reading"; was=$((ST_PROCS - base))
st_proc_count 25 quiet 1 || st_fail "E: the pid counter gave no reading"; now_n=$((ST_PROCS - base))
[ ! -s "$WORK/e/log" ] || st_fail "E: a watch with a fresh stamp started its sweep: $(head -2 "$WORK/e/log")"
if [ "$now_n" -le 2 ]; then
  st_ok "E: budget — seven watches with nothing due add $now_n processes to the shell, ≤ 2 (FLEET_DISK_FAST=0: $was)"
elif st_proc_quiet; then
  st_fail "E: seven watches with nothing due add $now_n processes on a quiet host, want ≤ 2 (FLEET_DISK_FAST=0: $was)"
else
  st_ok "E: budget — $now_n (NOT asserted: the host is busy, others' forks are in the count; FLEET_DISK_FAST=0: $was)"
fi

printf 'PASS %s: the throttled watches open with no process and decide what they decided\n' "${0##*/}"
