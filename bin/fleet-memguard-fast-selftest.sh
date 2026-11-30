#!/bin/bash
# fleet-memguard-fast-selftest.sh — `fleet-memguard.sh --once` reads its process
# table once and asks it everything in one awk; this holds that pass against the
# one it replaces (FLEET_MEM_FAST=0), on the same fixtures.
#
# --once is what a managed machine's node daemon runs every 10 s as root. What it
# DOES, and so what is compared here for every fixture, old against new:
#   · stdout, stderr and the exit status (the report the daemon logs);
#   · every signal: `kill` is a logging function exported into both runs, so
#     «SIGKILL to pid N» is a line of a file, and nothing real is ever signalled;
#   · every tmux call, with its arguments, in order (a logging fake: the pane
#     lookups, @mem_killed, @claude_mem_warn set and cleared, the park's read);
#   · every notification (FLEET_NOTIFY_CMD's argument);
#   · every file under the conf dir, by name and content: memguard-seen, -marks,
#     -warns, the incident logs — and the trial book's mem-events.tsv.
# Clock readings in them (the header's date, an incident's name, a mark's epoch,
# the badge's HH:MM) are replaced by a word before the compare: the two runs are
# seconds apart. Process ids are the fixture's own, so they are not.
#
#   A. cases  — hand-written tables, one per rule and per road through the pass
#   B. fuzz   — generated tables and settings around every threshold
#   C. budget — the TRUE process count of a pass that finds nothing
#               (st_proc_count), old and new; asserted on a quiet host
#   D. settings — the settings with no subshell: every value, old against new
#
# Nothing counts or intercepts process creation: C reads the kernel's pid counter
# around a plain run. Every child runs under a kernel alarm, and the whole test
# under a process limit (the login's count + 1024).
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need perl python3 awk
MG="$BIN/fleet-memguard.sh"
[ -f "$MG" ] || st_fail "no $MG"
st_sandbox "${TMPDIR:-/tmp}/memguard-fast-selftest.XXXXXX" physical
_n=$(ps -u "$(id -u)" 2>/dev/null | wc -l | tr -d ' ')
case "$_n" in ''|*[!0-9]*) ;; *) ulimit -u $((_n + 1024)) 2>/dev/null || true ;; esac
TB=(perl -e 'alarm shift; exec @ARGV or exit 127')
ME=$(id -u)
SOCK=demo

# ---- the fakes --------------------------------------------------------------------------------
mkdir -p "$WORK/fake" "$WORK/home" "$WORK/tmp"
# tmux: every call logged; list-panes answers the fixture's panes, display-message
# the fixture's @fleet_id; everything else succeeds silently
cat > "$WORK/fake/tmux" <<'EOF'
#!/bin/sh
{ printf 'tmux'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\n'; } >> "$FX/tmux.log"
case " $* " in
  *' list-panes '*) [ ! -f "$FX/panes" ] || cat "$FX/panes" ;;
  *' display-message '*) [ ! -f "$FX/fid" ] || cat "$FX/fid" ;;
  *' list-sessions '*|*' has-session '*) [ -f "$FX/panes" ] || exit 1 ;;
esac
exit 0
EOF
printf '#!/bin/sh\nprintf "%%s\\n--\\n" "$1" >> "$FX/notified"\n' > "$WORK/fake/notify"
# the process census the report's `fleet-diskguard.sh --orphans` asks: it answers
# nothing here (that script is not what this test holds), the same in both runs
printf '#!/bin/sh\nexit 1\n' > "$WORK/fake/ps-none"
chmod +x "$WORK/fake/tmux" "$WORK/fake/notify" "$WORK/fake/ps-none"
# the driver: /bin/bash-compatible, exports the logging `kill`, then runs memguard
# the way the node daemon does (bash <script> --once)
cat > "$WORK/drv.sh" <<'EOF'
kill() {
  printf 'kill' >> "$FX/kill.log"; for _a in "$@"; do printf ' [%s]' "$_a" >> "$FX/kill.log"; done; printf '\n' >> "$FX/kill.log"
  # a fixture says which pids are «gone already»
  case " ${FX_KILL_FAIL:-} " in *" ${*: -1} "*) return 1 ;; esac
  return 0
}
export -f kill
exec "$BASH" "$@"
EOF
BASH_BIN=/bin/bash; [ -x "$BASH_BIN" ] || BASH_BIN=$(command -v bash)

# one real process whose cwd is a fleet worktree: the orphan rule's «is it ours»
# asks lsof / /proc about a pid, and a fixture pid has no cwd
mkdir -p "$WORK/proj-scratch-7"
( cd "$WORK/proj-scratch-7" && exec "${TB[@]}" 900 sleep 900 ) >/dev/null 2>&1 &
OURS=$!; disown "$OURS" 2>/dev/null
trap 'kill -KILL "$OURS" 2>/dev/null; rm -rf "$WORK"' EXIT

# ---- one run ----------------------------------------------------------------------------------
# norm: clock readings → words
norm() {
  LC_ALL=C sed -E -e 's/[0-9]{8}T[0-9]{6}/TS/g' -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}/TS/g' \
         -e 's/incident-mem-TS-[0-9]+/incident-mem-TS-PID/g' -e 's/^[0-9]{9,11}	/EPOCH	/' \
         -e 's/\[[0-9]{2}:[0-9]{2} ((spike|hard|orphan)[a-z-]*) pid/[HH:MM \1 pid/' \
         -e 's/^host:     .*/host:     H/'
}
# setup <dir> — a fresh conf dir with the fixture's state files
setup() {
  local d=$1
  rm -rf "$d"; mkdir -p "$d/conf/fleets/$SOCK" "$d/conf/diskguard" "$d/trial" "$d/locks" "$d/ps"
  : > "$d/conf/fleets/$SOCK/conf"
  [ -z "${F_PANES:-}" ] || printf '%s\n' "$F_PANES" > "$d/panes"
  [ -z "${F_FID:-}" ] || printf '%s\n' "$F_FID" > "$d/fid"
  [ -z "${F_WARNS:-}" ] || printf '%s\n' "$F_WARNS" > "$d/conf/diskguard/memguard-warns"
  [ -z "${F_SEEN:-}" ] || printf '%s\n' "$F_SEEN" > "$d/conf/diskguard/memguard-seen"
  [ -z "${F_TRIAL:-}" ] || printf '%s\n' "$F_TRIAL" > "$d/trial/mem.tsv"
  [ -z "${F_TRIALPS:-}" ] || printf '%s\n' "$F_TRIALPS" > "$d/table.trial"
  printf '%s\n' "$F_TABLE" > "$d/table"
  : > "$d/tmux.log"; : > "$d/kill.log"; : > "$d/notified"
}
# snap <dir> → everything the run left, as one text
snap() {
  local d=$1 f
  snap_raw "$d" | LC_ALL=C sed "s|$d|D|g"
}
snap_raw() {
  local d=$1 f
  printf '== rc\n%s\n== stdout\n' "$(cat "$d/rc")"; norm < "$d/out"
  printf '== stderr\n'; norm < "$d/err"
  printf '== kill\n'; cat "$d/kill.log"
  printf '== tmux\n'; norm < "$d/tmux.log"
  printf '== notify\n'; norm < "$d/notified"
  printf '== files\n'
  ( cd "$d" && find conf trial -type f ! -path 'conf/fleets/*' ! -name 'incident-mem-*' 2>/dev/null | LC_ALL=C sort ) | while IFS= read -r f; do
    printf -- '-- %s\n' "$f"; norm < "$d/$f"
  done
  # the incident logs, in the order they were written: one file per second (an
  # incident is appended to its second's file), and the two runs cut seconds apart
  printf -- '-- incidents\n'
  ( cd "$d" && find conf -type f -name 'incident-mem-*' 2>/dev/null | LC_ALL=C sort ) | while IFS= read -r f; do norm < "$d/$f"; done
}
# go <dir> <fast 0|1> [env…] [-- args] — one `--once`
go() {
  local d=$1 fast=$2; shift 2
  local envs=() args=(--once)
  while [ $# -gt 0 ]; do case "$1" in --) shift; args=("$@"); break ;; *) envs[${#envs[@]}]=$1; shift ;; esac; done
  setup "$d"
  ( cd "$WORK" && env -i PATH="$WORK/fake:$PATH" HOME="$WORK/home" TMPDIR="$WORK/tmp" LC_ALL=C \
      FX="$d" FLEET_CONF_DIR="$d/conf" FLEET_SKIP_GLOBAL_CONF=1 FLEET_JOB_LOCK_DIR="$d/locks" \
      FLEET_TRIAL_DIR="$d/trial" FLEET_PS_CACHE_DIR="$d/ps" FLEET_PS_COMMAND="$WORK/fake/ps-none" \
      FLEET_CLAUDE_TMP_ROOT="$WORK/no-claude-root" FLEET_NOTIFY_CMD="$WORK/fake/notify" \
      FLEET_MEM_TOTAL_MB=65536 FLEET_MEM_PS_CMD="cat $d/table" FLEET_MEM_PROBE_CMD='echo 2 12 40 2048' \
      FLEET_MEM_TRIAL_PS_CMD="cat $d/table.trial" FLEET_MEM_FAST="$fast" ${envs[@]+"${envs[@]}"} \
      "${TB[@]}" 120 "$BASH_BIN" "$WORK/drv.sh" "$MG" ${args[@]+"${args[@]}"} > "$d/out" 2> "$d/err" < /dev/null
    echo $? > "$d/rc" )
}
n_cmp=0; n_acted=0
# both <label> [env…] [-- args] — old and new on the fixture in F_*, compared
both() {
  local label=$1; shift
  go "$WORK/o" 0 "$@"; go "$WORK/n" 1 "$@"
  snap "$WORK/o" > "$WORK/o.snap"; snap "$WORK/n" > "$WORK/n.snap"
  if ! cmp -s "$WORK/o.snap" "$WORK/n.snap"; then
    diff "$WORK/o.snap" "$WORK/n.snap" | head -30 >&2
    st_fail "$label: the one-read pass differs from FLEET_MEM_FAST=0 (old <, new >)"
  fi
  [ "$(cat "$WORK/o/rc")" = 0 ] || st_fail "$label: the old pass exited $(cat "$WORK/o/rc"): $(head -3 "$WORK/o/err")"
  [ ! -s "$WORK/o/kill.log" ] && [ ! -s "$WORK/o/notified" ] && ! grep -q 'set-option' "$WORK/o/tmux.log" || n_acted=$((n_acted + 1))
  n_cmp=$((n_cmp + 1))
}
row() { printf '%s %s %s %s %s %s\n' "$1" "$2" "${7:-$ME}" "$(( $3 * 1024 ))" "$4" "$5"; }   # pid ppid rssMB etime argv [uid]
clear_fx() { F_TABLE=''; F_PANES=''; F_FID=''; F_WARNS=''; F_SEEN=''; F_TRIAL=''; F_TRIALPS=''; }
SRV=4000000; AG=4000001
base_rows() { row "$SRV" 1 50 "10-01:00:00" "/usr/bin/tmux -L $SOCK new-session -d"; row "$AG" "$SRV" 600 "01:00:00" "claude --model opus"; }

# ---- A: the cases -----------------------------------------------------------------------------
clear_fx; F_TABLE=$(base_rows; row 4000002 "$AG" 200 "30:00" "node /x/build.js"; row 4000003 1 300 "02:00:00" "/usr/libexec/other --flag")
both "A1 nothing to do"
grep -q '^(no candidates)$' "$WORK/n/out" || st_fail "A1: a quiet table must report (no candidates): $(cat "$WORK/n/out")"
grep -q "^$AG	600	3600	agent	claude --model opus$" "$WORK/n/out" || st_fail "A1: the report lost its top rows: $(cat "$WORK/n/out")"
both "A1 nothing to do, --dry-run" -- --once --dry-run
both "A1 nothing to do, pressure normal" FLEET_MEM_PROBE_CMD='echo 1 60 5 0'

clear_fx; F_TABLE=$(base_rows; row 4000010 "$AG" 5120 "00:03" "git grep -l -E foo"); F_PANES="$AG	@3"
both "A2 a spike under pressure is killed"
grep -q '^kill \[-KILL\] \[4000010\]$' "$WORK/n/kill.log" || st_fail "A2: no SIGKILL to the spike: $(cat "$WORK/n/kill.log")"
grep -q 'set-option.*@mem_killed' "$WORK/n/tmux.log" || st_fail "A2: no @mem_killed on its window"
both "A2 …the kill fails (gone already)" FX_KILL_FAIL=4000010
both "A2 …pressure normal: recorded only" FLEET_MEM_PROBE_CMD='echo 1 60 5 0'
both "A2 …the probe says nothing" FLEET_MEM_PROBE_CMD='true'
both "A2 …action=report" FLEET_MEM_SPIKE_ACTION=report
both "A2 …--dry-run" -- --once --dry-run
both "A2 …exempt" FLEET_MEM_EXEMPT_RE='git grep'
both "A2 …no pane answers" FLEET_MEM_SPIKE_GROW_MB=100
F_SEEN="4000010:$(printf '%s' 'git grep -l -E foo' | cksum | tr -c '0-9\n' '_')"
both "A2 …seen before: killed again, told once"

clear_fx; F_TABLE=$(base_rows; row 4000020 "$AG" 40000 "05:00:00" "python3 train.py"); F_PANES="$AG	@3"
both "A3 half of physical memory: killed whatever the growth" FLEET_MEM_PROBE_CMD='echo 1 60 5 0'
both "A3 …hard rule off" FLEET_MEM_PROC_HARD_PCT=0
both "A3 …total unknown" FLEET_MEM_TOTAL_MB=
both "A3 …total not a number" FLEET_MEM_TOTAL_MB=lots

clear_fx; F_TABLE=$(base_rows; row 4000030 "$SRV" 40000 "3-01:00:00" "claude --resume x"); F_PANES="4000030	@5	fatwin	12"
both "A4 a session at 40 GB: recorded, badged, never killed"
grep -q 'set-option.*@claude_mem_warn' "$WORK/n/tmux.log" || st_fail "A4: no @claude_mem_warn"
[ ! -s "$WORK/n/kill.log" ] || st_fail "A4: a session was signalled: $(cat "$WORK/n/kill.log")"
F_FID='11111111-2222-3333-4444-555555555555'
both "A4 …with an identity: the park gate is asked"
both "A4 …rule C off" FLEET_CLAUDE_RSS_WARN_MB=0
both "A4 …--dry-run" -- --once --dry-run
clear_fx; F_TABLE=$(base_rows; row 4000030 "$SRV" 3800 "3-01:00:00" "claude --resume x"); F_PANES="4000030	@5	fatwin	12"
both "A5 a session under the line: nothing"
F_WARNS="$SOCK	@5	4000030"
both "A5 …already badged, at 90% of the line: the badge holds"
F_WARNS="$SOCK	@5	4000030
$SOCK	@9	4000099"
both "A5 …a second badge whose session is gone: cleared"
clear_fx; F_TABLE=$(base_rows; row 4000030 "$SRV" 3000 "3-01:00:00" "claude --resume x"); F_PANES="4000030	@5	fatwin	12"; F_WARNS="$SOCK	@5	4000030"
both "A5 …fallen under 90%: cleared"
for edge in 3686 3685 4096 4095; do
  clear_fx; F_TABLE=$(base_rows; row 4000030 "$SRV" "$edge" "3-01:00:00" "claude --resume x"); F_PANES="4000030	@5	fatwin	12"
  both "A5 …at the lines exactly ($edge MB), no badge"
  F_WARNS="$SOCK	@5	4000030"
  both "A5 …at the lines exactly ($edge MB), badged"
done
F_WARNS="$SOCK		4000030

$SOCK	@5	"
both "A5 …a badge book with empty columns"

clear_fx; F_TABLE=$(base_rows; row "$OURS" 1 5000 "08:00:00" "sleep 900"; row 4000041 1 5000 "08:00:00" "/Applications/Thing.app/thing --type=renderer"; row 4000042 1 5000 "05:59:59" "young orphan"; row 4000043 1 2048 "9-00:00:00" "at the line")
both "A6 an old fat orphan in a fleet worktree is reported; a stranger's is not"
grep -q "^orphan	report	$OURS	" "$WORK/n/out" || st_fail "A6: the fleet's orphan was not reported: $(cat "$WORK/n/out")"
both "A6 …action=kill" FLEET_MEM_ORPHAN_ACTION=kill
both "A6 …exempt" FLEET_MEM_EXEMPT_RE='sleep 9'
both "A6 …lines moved" FLEET_MEM_ORPHAN_MB=100 FLEET_MEM_ORPHAN_SECS=60
clear_fx; F_TABLE=$(base_rows; row "$OURS" 1 6000 "00:05" "sleep 900")
both "A6 …a young orphan of ours that spiked"
for edge in "2048 9-00:00:00" "2049 9-00:00:00" "5000 06:00:00" "5000 06:00:01"; do
  clear_fx; F_TABLE=$(base_rows; row "$OURS" 1 "${edge% *}" "${edge#* }" "sleep 900")
  both "A6 …ours, at the orphan lines exactly ($edge)"
done

clear_fx; F_TABLE=$(row 4000050 1 300 "02:00:00" "/usr/libexec/other"; row 4000051 4000050 90000 "00:01" "not ours at all")
both "A7 a table with no fleet process"
clear_fx; F_TABLE=''
both "A7 an empty table"
clear_fx; F_TABLE=$(row 4000060 1 300 "02:00:00" "theirs" 99999)
both "A7 only another login's rows"
clear_fx; F_TABLE=$(base_rows; row 4000070 "$AG" 5120 "00:03" "sh -c echo \$(id) \`x\` 'q' \"d\" \\\\ * ? [a] ~ ; & | <>"; row 4000071 "$AG" 5120 "00:02" "tab	in	argv   and   blanks"; row 4000072 "$AG" 5120 "00:02" "$(printf 'utf8 \344\270\255\346\226\207 \360\237\220\230 bad \377 byte')"; row 4000073 "$AG" 5120 "00:02" "$(printf 'x%.0s' $(seq 1 300))")
both "A8 argv with every awkward byte"
clear_fx; F_TABLE=$(base_rows; row 4000080 "$AG" 5120 "00:03" "$(printf 'holds \036 the cut byte')"; row 4000081 "$AG" 200 "00:03" "small")
both "A8 argv holding the byte the answers are cut at: every reader asks for itself"
clear_fx; F_TABLE=$(base_rows; for i in 1 2 3 4 5 6 7 8; do row $((4000090 + i)) "$AG" $((100 + i)) "01:00:00" "worker $i"; done)
both "A9 more than five rows to report"
clear_fx; F_TABLE=$(base_rows; row 4000100 "$AG" 4096 "00:10" "at the window's edge"; row 4000101 "$AG" 4096 "00:11" "one second past it"; row 4000102 "$AG" 4095 "00:01" "one MB short"; row 4000103 "$AG" 32768 "02:00" "exactly half"; row 4000104 "$AG" 32767 "02:00" "one short of half")
both "A9 every line met exactly"
both "A9 …a window of 0" FLEET_MEM_SPIKE_WINDOW=0
both "A9 …settings that are not numbers" FLEET_MEM_SPIKE_GROW_MB=big FLEET_MEM_SPIKE_WINDOW=-3 FLEET_MEM_PROC_HARD_PCT=5.5 FLEET_MEM_ORPHAN_MB='' FLEET_MEM_ORPHAN_SECS=' 9' FLEET_CLAUDE_RSS_WARN_MB=0x10 FLEET_MEM_KILLED_TTL=08
clear_fx; F_TABLE=$(base_rows; row 4000110 "$AG" 900 "00:30:00" "trial's own build" 61001; row 4000111 1 100 "00:30:00" "tmux" 61001)
F_TRIAL="61001	512	trial-a"
F_TRIALPS='61001 4000110 921600 /usr/bin/build
61001 4000111 102400 tmux'
both "A10 a trial login over its share: rule T's kill, then the pass"
grep -q '^kill \[-KILL\] \[4000110\]$' "$WORK/n/kill.log" || st_fail "A10: rule T did not act: $(cat "$WORK/n/kill.log") / $(cat "$WORK/n/out")"
both "A10 …--dry-run" -- --once --dry-run
clear_fx
# the job's clock: with and without the lock's own second
F_TABLE=$(base_rows; row 4000010 "$AG" 5120 "00:03" "git grep -l -E foo"); F_PANES="$AG	@3"
both "A11 FLEET_JOB_AT is not a number" FLEET_JOB_AT=soon
st_ok "A: cases — $n_cmp fixtures: the report, the signals, the tmux calls, the notifications and the files are the old pass's ($n_acted of them act; 1 is declined to the old readers)"

# ---- B: fuzz ----------------------------------------------------------------------------------
# Tables generated around every line the rules draw, with settings drawn too. A
# fixed seed: the same tables on every run, so a red one can be run again.
n_a=$n_cmp
python3 - "$WORK/fz" "$ME" "$SOCK" "$OURS" <<'PY'
import os, random, sys
out, me, sock, ours = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
os.makedirs(out, exist_ok=True)
rnd = random.Random(20261129)
argvs = ["claude --model opus", "/x/claude/versions/2.1/claude", "node /usr/lib/claude-code/cli.js", "codex exec",
         "git grep -l foo", "python3 train.py --big", "node build.js", "sleep 900", "/usr/libexec/thing --x",
         "cargo build", "tab\there", "tmux -L %s new" % sock, "sh -c 'a b'  c"]
def et(s):
    d, s = divmod(s, 86400); h, s = divmod(s, 3600); m, s = divmod(s, 60)
    return ("%d-%02d:%02d:%02d" % (d, h, m, s)) if d else ("%02d:%02d:%02d" % (h, m, s)) if h else "%02d:%02d" % (m, s)
for k in range(48):
    grow = rnd.choice([4096, 4096, 1000, 0, 60000]); win = rnd.choice([10, 10, 0, 3, 600])
    hardp = rnd.choice([50, 50, 0, 10, 100]); warn = rnd.choice([4096, 4096, 0, 500])
    omb = rnd.choice([2048, 2048, 0, 100]); osec = rnd.choice([21600, 21600, 0, 60])
    total = 65536
    edges_mb = [0, 1, 255, 256, grow - 1, grow, grow + 1, warn - 1, warn, warn + 1, warn * 9 // 10, warn * 9 // 10 - 1,
                omb, omb + 1, total * hardp // 100, total * hardp // 100 - 1, 70000, 300, 5000]
    edges_s = [0, 1, win - 1, win, win + 1, osec, osec + 1, 59, 60, 3599, 3600, 90000, 400000]
    rows = ["4000000 1 %s %d %s /usr/bin/tmux -L %s new-session -d" % (me, 50 * 1024, et(900000), sock)]
    pids = [4000000]; panes = []; warns = []
    n = rnd.choice([0, 1, 3, 8, 20, 60])
    for i in range(n):
        pid = 4100000 + i
        ppid = rnd.choice([1, 1, 4000000] + pids[-4:] + [999])
        uid = me if rnd.random() < .9 else "77777"
        mb = max(0, rnd.choice(edges_mb)); kb = mb * 1024 + rnd.choice([0, 0, 512, 1023])
        age = max(0, rnd.choice(edges_s))
        rows.append("%d %d %s %d %s %s" % (pid, ppid, uid, kb, et(age), rnd.choice(argvs)))
        pids.append(pid)
        if rnd.random() < .25: panes.append("%d\t@%d\twin%d\t%s" % (pid, i, i, rnd.choice(["", "7"])))
        if rnd.random() < .15: warns.append("%s\t@%d\t%d" % (sock, i, pid))
    if rnd.random() < .3: rows.append("%s 1 %s %d %s sleep 900" % (ours, me, rnd.choice(edges_mb) * 1024, et(rnd.choice(edges_s))))
    rnd.shuffle(rows)
    env = ["FLEET_MEM_SPIKE_GROW_MB=%d" % grow, "FLEET_MEM_SPIKE_WINDOW=%d" % win, "FLEET_MEM_PROC_HARD_PCT=%d" % hardp,
           "FLEET_CLAUDE_RSS_WARN_MB=%d" % warn, "FLEET_MEM_ORPHAN_MB=%d" % omb, "FLEET_MEM_ORPHAN_SECS=%d" % osec,
           "FLEET_MEM_PROBE_CMD=echo %s 12 40 0" % rnd.choice(["1", "2", "4", "2"]),
           "FLEET_MEM_SPIKE_ACTION=%s" % rnd.choice(["kill", "kill", "report"]),
           "FLEET_MEM_ORPHAN_ACTION=%s" % rnd.choice(["report", "kill"])]
    if rnd.random() < .2: env.append("FLEET_MEM_EXEMPT_RE=%s" % rnd.choice(["git", "sleep|node", "^$"]))
    d = os.path.join(out, "%02d" % k); os.makedirs(d)
    for name, text in (("table", "\n".join(rows)), ("panes", "\n".join(panes)), ("warns", "\n".join(warns)), ("env", "\n".join(env)),
                       ("args", rnd.choice(["--once", "--once", "--once", "--once --dry-run"]))):
        open(os.path.join(d, name), "w").write(text)
PY
for fz in "$WORK"/fz/*/; do
  clear_fx
  F_TABLE=$(cat "$fz/table"); F_PANES=$(cat "$fz/panes"); F_WARNS=$(cat "$fz/warns")
  envs=(); while IFS= read -r e; do envs[${#envs[@]}]=$e; done < "$fz/env"
  # shellcheck disable=SC2046
  both "B $(basename "$fz")" ${envs[@]+"${envs[@]}"} -- $(cat "$fz/args")
done
[ "$n_acted" -ge 12 ] || st_fail "B: only $n_acted fixtures acted — the generated tables no longer reach the rules"
st_ok "B: fuzz — $((n_cmp - n_a)) generated tables and settings: the same on every count ($n_acted fixtures of A and B kill, badge or notify)"

# ---- D: the settings --------------------------------------------------------------------------
cat > "$WORK/d.sh" <<'EOF'
num() { case "${1:-}" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac; }
eval "$(sed -n '/^setnum() {$/,/^}$/p' "$1")"
for v in '' 0 1 08 0010 12 ' 12' '12 ' 1.5 -1 +1 1e3 0x10 abc '1
2' '9
' "$(printf '\303\251')" '*' '$(id)' 99999999999999999999; do
  for d in 0 7 ''; do
    FAST=0; setnum A "$v" "$d"; FAST=1; setnum B "$v" "$d"
    [ "$A" = "$B" ] || { printf 'DIFF [%s] default [%s]: old [%s] new [%s]\n' "$v" "$d" "$A" "$B"; exit 1; }
    [ "$A" = "$(num "$v" "$d")" ] || { printf 'DIFF [%s]: setnum [%s] is not num\n' "$v" "$A"; exit 1; }
  done
done
echo same
EOF
st_eq "D: setnum is var=\$(num …) for every value" same "$("${TB[@]}" 60 "$BASH_BIN" "$WORK/d.sh" "$MG" 2>&1)"
st_ok "D: settings — 20 values × 3 defaults: the subshell-less assignment is the old one"

# ---- C: the true process counts ---------------------------------------------------------------
clear_fx; F_TABLE=$(base_rows; row 4000002 "$AG" 200 "30:00" "node /x/build.js"; for i in $(seq 1 300); do row $((4200000 + i)) 1 $((i % 90)) "02:00:00" "/usr/libexec/thing$i --flag"; done)
setup "$WORK/c"
quiet_run() {   # <fast>
  ( cd "$WORK" && env -i PATH="$WORK/fake:$PATH" HOME="$WORK/home" TMPDIR="$WORK/tmp" LC_ALL=C \
      FX="$WORK/c" FLEET_CONF_DIR="$WORK/c/conf" FLEET_SKIP_GLOBAL_CONF=1 FLEET_JOB_LOCK_DIR="$WORK/c/locks" \
      FLEET_TRIAL_DIR="$WORK/c/trial" FLEET_PS_CACHE_DIR="$WORK/c/ps" FLEET_PS_COMMAND="$WORK/fake/ps-none" \
      FLEET_CLAUDE_TMP_ROOT="$WORK/no-claude-root" FLEET_MEM_TOTAL_MB=65536 FLEET_MEM_PS_CMD="cat $WORK/c/table" \
      FLEET_MEM_PROBE_CMD='echo 1 60 5 0' FLEET_MEM_FAST="$1" "${TB[@]}" 120 "$BASH_BIN" "$MG" --once )
}
# A reading is an upper bound (others' forks only add): within the budget is proof
# on any host, over it is red only on three passes between quiet windows
# (st_proc_budget). The old pass's number is a bound too, and only reported.
st_proc_count 9 quiet_run 0 || st_fail "C: the pid counter gave no reading"; was=$ST_PROCS
BUDGET=30
st_proc_budget "$BUDGET" 9 quiet_run 1; verdict=$?; now_n=$ST_PROCS
[ -n "$now_n" ] || st_fail "C: the pid counter gave no reading"
if [ "$verdict" = 0 ]; then
  st_ok "C: budget — a pass that finds nothing is $now_n processes, ≤ $BUDGET (FLEET_MEM_FAST=0: at most $was)"
elif [ "$verdict" = 1 ]; then
  st_fail "C: a pass that finds nothing is $now_n processes on a quiet host, want ≤ $BUDGET (FLEET_MEM_FAST=0: at most $was)"
else
  st_ok "C: budget — at most $now_n (NOT asserted against $BUDGET: the host is busy, others' forks are in the count; FLEET_MEM_FAST=0: at most $was)"
fi

printf 'PASS %s: the one-read --once pass is the old pass on %s fixtures, at a third of its processes\n' "${0##*/}" "$n_cmp"
