#!/bin/bash
# dash-rows-forks-selftest.sh — one render of the session list costs a dozen
# processes, whatever the windows and the repos; it draws the same bytes and
# leaves the same marks as before.
#
# `bin/tmux-dashboard-rows.sh --rows` is what ⌘P's resident panel
# (bin/fleet-panel-server.py → fleet_view.produce) runs for every read of its
# list — every few seconds while a person is at their terminal. A whole-machine
# trace of process creation (2026-11-29) put that one chain at 56–63 forks a
# second: ~240 processes a render. The script's own header said «≈ 4 execs»,
# and the fork-budget counter (st_exec_counter) agreed, because both count
# COMMANDS: a `$(…)`, each half of a pipeline and a `( )` are processes too and
# were never counted. Most of the 240 were those — fleet_repos sourcing every
# repo's conf twice in a subshell (and three callers a render), nine more a repo
# for the short tags, two for every word looked up (fleet_ui_t). Legs:
#
#   A. golden  — a fixture window of every kind a row can be (issue · scratch ·
#                named · no-repo · pinned · a three-level tree across repos · a
#                reaped middle parent · an orphan · every needs kind · every
#                wait · a Loop · an EPIC driver · stale / renew / broken
#                configuration · memory / degenerate marks · a closed issue · an
#                unknown repo), another machine's rows off the hub cache (one
#                lost, one asking, one pinned, one nested here), a batch nobody
#                drives, results nobody took, a clock pinned: the --rows frame
#                and the full list are BYTE FOR BYTE what the script before the
#                change printed, and so are the SIDE EFFECTS of that first
#                render — the window options it writes (@title_info set or
#                unset where the row's words changed, @wid on a window that had
#                none) and the files it leaves (the child ledger's
#                .origin-map + .sig) — pinned below from the pre-change script
#                (DRF_GOLDEN_WRITE=<dir> rewrites the pins' sources; DRF_BIN=<a
#                bin/ of another commit> runs that commit's producer). A second
#                render writes NOTHING and prints the same frame. Then the same
#                frame under six more settings, each pinned by checksum.
#   B. the lib — what the frame now asks bin/fleet-lib.sh with no process
#                (fleet_repos_v, fleet_repo_shorts_v, fleet_lw_v and their
#                parts) answers exactly what the pipelines they stand in for
#                answer — kept in the tree as the fallback — over a corpus of
#                confs and names, the ones that must fall back included.
#   C. budget  — 40 more windows and 3 more repos (70 sessions, 6 repos): a render
#                stays ≤ 14 commands on PATH (12; it was 22, one more a repo) and
#                ≤ 18 command substitutions (15; it was 143, 13 more a repo —
#                counted off an xtrace, since the PATH counter cannot see them),
#                and neither grows with the windows or the repos. This fixture
#                is the dear one: a child ledger, a result nobody took and a
#                broken chain each cost their own read. The true count, by pid
#                delta, is printed (never asserted: every other process on the
#                box moves the pid too).
#
# Real tmux on an isolated socket (the -S shim). Every counted or traced run is
# held by a wall-clock bound that kills its whole process group, and the PATH
# counter refuses to exec past a hard cap — a counter that recursed must not be
# able to run away. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_need python3 perl awk
st_real_tmux
ROWS="${DRF_BIN:-$BIN}/tmux-dashboard-rows.sh"
REAL_PERL=$(command -v perl)

st_sandbox "${TMPDIR:-/tmp}/drf-selftest.XXXXXX" physical
trap '"$REAL_TMUX" -S "$WORK/s" kill-server 2>/dev/null; rm -rf "$WORK"' EXIT INT TERM
S=drf
unset TMUX TMUX_PANE FLEET_SESSION CCQUOTA_FLEET FLEET_UI_LANG FLEET_VIEW_LANG FLEET_DASH_ORDER FZF_COLUMNS \
      FLEET_SIDEBAR_SOURCE FLEET_SIDEBAR_CURRENT FLEET_SIDEBAR_CURRENT_ROW FLEET_ROWS_TEST FLEET_ROWS_UNFOLD \
      FLEET_ROWS_COLS FLEET_HUB_SESSIONS_STALE FLEET_VIEW_LANDED_SECS FLEET_UI_PERSON_FILE FLEET_STATUS_G \
      FLEET_EPIC_RUNNING_TTL FLEET_DEGENERATE_MARK_SECS FLEET_CTX_WINDOW CDPATH
export TMPDIR="$WORK" FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/conf" HOME="$WORK/home" \
       LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 FLEET_ORPHAN_REPORT_DAYS=0
G="$WORK/.claude-dash/global"
mkdir -p "$WORK/conf/fleets/$S/children" "$WORK/conf/global/epic-running.d" "$WORK/home" "$WORK/bin" "$WORK/clock" \
  "$WORK/out" "$WORK/wt/app-scratch-4" "$G" "$WORK/.claude-dash/fleets/acme-app"
printf 'CCQUOTA_FLEET=1\n' > "$WORK/conf/fleets/$S/conf"
fx_repo "$WORK/conf" "$S" acme/app FLEET_MAIN="$WORK/main"
fx_repo "$WORK/conf" "$S" acme/lib-core FLEET_MAIN="$WORK/lib"
fx_repo "$WORK/conf" "$S" zeta/two FLEET_MAIN="$WORK/two" FLEET_REPO_SHORT=z2
st_tmux_socket "$WORK/bin" "$WORK/s" strip
tm() { "$WORK/bin/tmux" "$@"; }

# THE CLOCK: the producer reads the time (and the local UTC offset) off one perl
# call. Pinned here — 2025-09-28T22:53:20Z, UTC-8 — so a frame is a function of
# the fixture alone; any other perl call (the display-width clip) is the real one.
NOW=1759100000
cat > "$WORK/clock/perl" <<EOF
#!/bin/sh
case "\$*" in *'Time::HiRes=time'*) echo "$((NOW * 4 + 1)) -28800"; exit 0 ;; esac
exec "$REAL_PERL" "\$@"
EOF
chmod +x "$WORK/clock/perl"

# capped <secs> <cmd…> — run <cmd> in a process group of its own; past <secs>
# the whole group is SIGKILLed and the test fails. Every measured run goes
# through it.
cat > "$WORK/capped.py" <<'PY'
import os, signal, subprocess, sys
p = subprocess.Popen(sys.argv[2:], start_new_session=True)
try:
    sys.exit(p.wait(timeout=float(sys.argv[1])))
except subprocess.TimeoutExpired:
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except OSError:
        pass
    sys.stderr.write("capped: killed after %ss: %s\n" % (sys.argv[1], " ".join(sys.argv[2:4])))
    sys.exit(124)
PY
capped() { python3 "$WORK/capped.py" "$@"; }

# --- the fixture ---------------------------------------------------------------------
printf 'claude cfg1\ncodex cfg1\nver v2\n' > "$WORK/conf/global/agent-cfg.expected"
# the open-issue cache: milestone \t #num \t assignee \t title (#5 and #14 are not on it)
printf 'm1\t#12\tann\tFix the thing\nm1\t#13\t\tSecond thing\n-\t#30\t\tEPIC: Hosted nodes: batch one\n-\t#31\t\tEPIC: Second batch\n' \
  > "$WORK/.claude-dash/fleets/acme-app/issues"
tm -f /dev/null new-session -d -s "$S" -n home -x 120 -y 30 -c "$WORK" 'sleep 3000'
NAMES=(issue-12 issue-13 scratch-3 'fix login' 我的会话 scratch-6 scratch-7 scratch-8 scratch-9 scratch-10
       scratch-11 scratch-12 issue-14 scratch-14 scratch-15 scratch-16 'EPIC·hosted' scratch-18 scratch-19 thing-20
       scratch-21 probe solo scratch-24 scratch-25 scratch-26 scratch-27 scratch-28 issue-5 scratch-30
       scratch-31 loose)
mk=(); i=0
for n in ${NAMES[@]+"${NAMES[@]}"}; do
  d=$WORK; [ "$n" = 'fix login' ] && d="$WORK/wt/app-scratch-4"
  mk+=(new-window -d -t "$S:" -n "$n" -c "$d" 'sleep 3000' ';'); i=$((i + 1))
  [ $((i % 8)) = 0 ] && { tm ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "fixture: windows"; mk=(); }
done
tm ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "fixture: windows"
# so <@id> <opt> <value>… — every session window also gets the launch's
# fingerprint (cfg1 / v2) and a recent state stamp unless it names its own
so() {
  local w=$1 a=(); shift
  case " $* " in *' @agent_cfg '*) ;; *) a+=(set-option -w -t "$w" @agent_cfg cfg1 ';' set-option -w -t "$w" @agent_ver v2 ';') ;; esac
  case " $* " in *' @claude_state_ts '*) ;; *) a+=(set-option -w -t "$w" @claude_state_ts $((NOW - 60)) ';') ;; esac
  while [ $# -gt 1 ]; do a+=(set-option -w -t "$w" "$1" "$2" ';'); shift 2; done
  tm ${a[@]+"${a[@]}"} display-message -p ok >/dev/null || st_fail "fixture: options of $w"
}
A='@repo acme/app'
tm set-option -w -t @0 @fleet_role home
# shellcheck disable=SC2086  # $A is two words on purpose
{
so @1  @issue 12 $A @worktree "$WORK/main-issue-12" @claude_state working @wid a1 @reap_policy idle:2h @task T900 \
       @expand 1 @ctx_left 62 @ctx_band ok @ctx_ts $((NOW - 30)) @model 'Opus 5 (1M)' @effort high @born 1759000001
so @2  @issue 13 $A @worktree "$WORK/main-issue-13" @claude_state needs @claude_needs ask \
       @claude_needs_detail 'which one?' @origin acme-app:issue-12 @wid a2 @claude_state_ts $((NOW - 30)) @born 1759000002
so @3  $A @worktree "$WORK/main-scratch-3" @claude_state 'done' @task_line 'the first sentence' @task T901 \
       @reap_policy idle:2h @turn_activity_at $((NOW - 60)) @wid a3 @born 1759000003
so @4  @repo acme/lib-core @name_manual 'fix login' @cc_agent codex @cc_launcher_pid 77 @codex_session_id s1 \
       @claude_state working @wid a4 @born 1759000004
so @5  @norepo 1 @claude_state 'done' @claude_state_ts $((NOW - 200000)) @task_line 'ask about lunch' @wid a5 @born 1759000005
so @6  @repo zeta/two @worktree "$WORK/two-scratch-6" @pin 1 @claude_state 'done' @reap_policy keep @wid a6 @born 1759000006
so @7  $A @worktree "$WORK/main-scratch-7" @claude_state looping @claude_wait children @expand 1 @wid a7 @born 1759000007
so @8  $A @worktree "$WORK/main-scratch-8" @claude_state 'done' @origin acme-app:scratch-7 @expand 1 @wid a8 @born 1759000008
so @9  @repo acme/lib-core @worktree "$WORK/lib-scratch-9" @claude_state working @origin acme-app:scratch-8 @wid a9 @born 1759000009
so @10 $A @worktree "$WORK/main-scratch-10" @claude_state 'done' @loop "next=$((NOW + 3600)) ttl=600" @wid b1 @born 1759000010
so @11 $A @worktree "$WORK/main-scratch-11" @claude_state exited @wid b2 @born 1759000011
so @12 $A @worktree "$WORK/main-scratch-12" @claude_state failed @wid b3 @born 1759000012
so @13 @issue 14 $A @worktree "$WORK/main-issue-14" @claude_state needs @claude_needs perm @wid b4 @born 1759000013
so @14 $A @worktree "$WORK/main-scratch-14" @claude_state needs @wid b5 @born 1759000014
so @15 $A @worktree "$WORK/main-scratch-15" @claude_state looping @claude_wait bg @wid b6 @born 1759000015
so @16 $A @worktree "$WORK/main-scratch-16" @claude_state looping @claude_wait human @wid b7 @born 1759000016
so @17 $A @worktree "$WORK/main-scratch-17" @claude_state working @epic 'acme/app#30' @wid b8 @born 1759000017
so @18 $A @worktree "$WORK/main-scratch-18" @claude_state working @born 1759000018
so @19 $A @worktree "$WORK/main-scratch-19" @claude_state working @wid c1 @title_info 'stale words' @born 1759000019
so @20 @repo other/thing @worktree "$WORK/other-scratch-20" @claude_state working @wid c2 @born 1759000020
so @21 $A @worktree "$WORK/main-scratch-21" @claude_state working @origin acme-app:scratch-99 @wid c3 @born 1759000021
so @22 $A @worktree "$WORK/main-scratch-22" @claude_state working @test_identity 1 @wid c4 @born 1759000022
so @23 @solo_shell 1 @born 1759000023
so @24 $A @worktree "$WORK/main-scratch-24" @claude_state 'done' @agent_cfg cfg0 @reap_policy idle:2h @wid c5 @born 1759000024
so @25 $A @worktree "$WORK/main-scratch-25" @claude_state working @agent_cfg cfg1 @agent_ver v1 @wid c6 @born 1759000025
so @26 $A @worktree "$WORK/main-scratch-26" @claude_state working @agent_cfg cfg0 @wid c7 @born 1759000026
so @27 $A @worktree "$WORK/main-scratch-27" @claude_state working @mem_killed 1 @claude_mem_warn 4.3G \
       @degenerate_ts $((NOW - 100)) @ctx_warn 1 @wid c8 @born 1759000027
so @28 $A @worktree "$WORK/main-scratch-28" @claude_state working @backfill failed @wid c9 @born 1759000028
so @29 @issue 5 $A @worktree "$WORK/main-issue-5" @claude_state 'done' @claude_state_ts $((NOW - 200000)) @wid d1 @born 1759000029
so @30 $A @worktree "$WORK/main-scratch-30" @claude_state 'done' @claude_state_ts $((NOW - 10)) @reap_due $((NOW + 300)) \
       @reap_seen $((NOW - 5)) @reap_state_ts $((NOW - 10)) @reap_policy merged @wid d2 @born 1759000030
so @31 $A @worktree "$WORK/main-scratch-31" @claude_state working @origin acme-app:scratch-555 @wid d3 @born 1759000031
so @32 @claude_state 'done' @claude_state_ts $((NOW - 100)) @reap_policy done:5m @wid d4 @born 1759000032
}
printf '%s\t@26\tsha\thook gone\n' "$S" > "$WORK/conf/global/agent-cfg.broken"
# a reaped middle parent: scratch-99 reported to scratch-7 before it closed
printf '{"child": "acme-app:scratch-99", "state": "DONE"}\n' > "$WORK/conf/fleets/$S/children/acme-app:scratch-7.ndjson"
# the batch @17 drives (fresh), and one nobody drives (its mark long stale)
printf 'epoch: %s\nttl: 2700\nepic: 30\nrepo: acme/app\nlanded: 1\nmembers: 3\n' $((NOW - 10)) > "$WORK/conf/global/epic-running.d/acme-app-30"
printf 'epoch: %s\nttl: 60\nepic: 31\nrepo: acme/app\n' $((NOW - 5000)) > "$WORK/conf/global/epic-running.d/acme-app-31"
# context caches: the window in its own directory, the Codex window by its launch
ckey=$WORK/wt/app-scratch-4; ckey=${ckey//_/_u}; ckey=${ckey//\//_s}; ckey=${ckey// /_w}
printf 'claude-opus\t90000\t\n' > "$G/ctx_$ckey"
printf 'gpt-5\t50000\t250000\n' > "$G/ctx_codex_${S}_@4_77_s1"
# a result nobody took, here
printf '{"ts": %s, "repo": "acme/app", "child_key": "issue-77", "state": "DONE", "pr": "88", "summary": "it works"}\n' $((NOW - 900)) \
  > "$WORK/conf/global/orphan-reports.ndjson"
# the hub cache: this fleet's sessions elsewhere (31 fields a row, fleet-hub-sessions.sh)
F=11111111-2222-3333-4444-555555555555
rrow() {   # wid node av issue repo state agent name origin needs local lwid via busy born cfg title reap epic bf cl cb ct cm ce test akind atext tok pin activity
  local IFS=$'\037'; printf '%s\n' "$*"
}
remote_cache() {   # $1 = mac-c's availability
  { printf '#ts\037%s\n#me\037mac-b\n' "$NOW"
    printf '#node\037mac-a\037online\0374\037%s\037hub\n#node\037mac-c\037%s\0371\037%s\037hub\n' "$NOW" "$1" "$NOW"
    rrow "wid:$F/issue-501" mac-a online 501 acme/app working claude 'far one' acme-app:issue-12 '' 0 '' hub '' 1759000101 ok 'Far title' idle:2h '' '' 55 ok $((NOW - 20)) 'Opus 5' high '' '' '' 123 '' ''
    rrow "wid:$F/issue-502" mac-a online 502 acme/app needs claude 'far two' "$F/issue-501" ask 0 '' hub '' 1759000102 stale '' '' '' '' '' '' '' '' '' '' question 'pick a or b' '' '' ''
    rrow "wid:$F/scratch-3" mac-a online '' zeta/two 'done' codex 'far three' '' '' 0 '' hub bg 1759000103 '' '' keep '' '' '' '' '' '' '' '' '' '' '' 1 $((NOW - 500))
    rrow "wid:$F/scratch-4" mac-c "$1" '' '' working claude 'far four' '' '' 0 '' hub '' 1759000104 '' '' '' '' '' '' '' '' '' '' '' '' '' '' '' ''
    rrow "wid:$F/scratch-5" mac-a online '' acme/app working claude 'far probe' '' '' 0 '' hub '' 1759000105 '' '' '' '' '' '' '' '' '' '' 1 '' '' '' '' ''
    rrow "wid:99999999-0000-0000-0000-000000000000/issue-12" mac-b online 12 acme/app working claude issue-12 '' '' 1 @1 hub '' 1759000001 ok '' '' '' '' '' '' '' '' '' '' '' '' '' '' ''
  } > "$G/remote_$S"
  printf '%s\n' "$NOW" > "$G/hub_ok"
}
remote_cache online
printf '%s/issue-501\n' "$F" > "$G/remote_fold_$S"
printf 'acme/app#40\037mac-a\037online\037900\037EPIC: Far batch\0370\n' > "$G/epicstale_$S"
printf 'r1\037mac-a\037online\037%s\037acme/app\037issue-90\037DONE\03791\037far result\0370\nr2\037mac-a\037online\037%s\037\037scratch-2\037FAILED\037\037read already\0370\n' \
  $((NOW - 700)) $((NOW - 800)) > "$G/orphanrep_$S"
printf 'mac-a/r2\n' > "$G/orphanrep_read"

# --- how a frame is taken, and what it leaves ------------------------------------------
PANEL=(FLEET_SESSION="$S" FLEET_ROWS_UNFOLD=1 FLEET_ROWS_COLS=1)      # as fleet_view.produce asks
rows() {    # rows <out> [VAR=value…] [-- args] — one --rows render under the pinned clock
  local out=$1 e=(); shift
  while [ $# -gt 0 ] && [ "$1" != -- ]; do e+=("$1"); shift; done
  if [ $# -gt 0 ]; then shift; else set -- --rows; fi      # `--` alone: the full list, no argument
  capped 60 env PATH="$WORK/clock:$WORK/bin:$PATH" ${e[@]+"${e[@]}"} bash "$ROWS" ${@+"$@"} > "$out" 2> "$out.err" \
    || st_fail "a render exited $?" "$(head -5 "$out.err")"
}
RULE=$(printf '\342\224\200')
norm_rows() { LC_ALL=C tr '\037' '|' | LC_ALL=C sed -e "s/\(${RULE}\)\{10,\}/<rule>/" -e 's/$/$/'; }
norm_full() { LC_ALL=C tr '\037' '|' | LC_ALL=C sed -e "s/$(printf '\033')/<E>/g" -e "s/\(${RULE}\)\{10,\}/<rule>/" -e 's/$/$/'; }
marks() {   # the two options a render may write, per window, as tmux formats them
  tm list-windows -t "=$S" -F '#{window_id} wid=#{@wid} title=#{@title_info}' | LC_ALL=C sort
}
opts() {    # every @option of every window, the session and the server
  local w
  for w in $(tm list-windows -t "=$S" -F '#{window_id}'); do
    tm show-options -w -t "$w" | grep '^@' | sed "s|^|$w |"
  done
  tm show-options -t "$S" | grep '^@' | sed 's|^|session |'
  tm show-options -g | grep '^@' | sed 's|^|server |'
  return 0
}
files() {   # every file of the sandbox but the socket and this test's own outputs
  (cd "$WORK" && find . -type f ! -path './out/*' ! -path './s' ! -name capped.py ! -path './cnt*' -exec cksum {} + | awk '{ print $3, $1 }' | LC_ALL=C sort)
}
delta() {   # delta <before> <after> → `+ line` added, `- line` gone
  LC_ALL=C comm -13 "$1" "$2" | sed 's/^/+ /'; LC_ALL=C comm -23 "$1" "$2" | sed 's/^/- /'
}
pin() {     # pin <name> <actual file> — compare with (or write) the pin of that name
  [ -z "${DRF_GOLDEN_WRITE:-}" ] || { mkdir -p "$DRF_GOLDEN_WRITE" && cp "$2" "$DRF_GOLDEN_WRITE/$1"; return 0; }
  cmp -s "$WORK/golden/$1" "$2" || st_fail "A: $1 is not byte for byte the pre-change one" "$(diff "$WORK/golden/$1" "$2" | cat -v | head -12)"
}

# --- the pins: generated by the script BEFORE the change, on this fixture -----------------
mkdir -p "$WORK/golden"
cat > "$WORK/golden/rows" <<'GOLDEN'
hdr||!|! 5 个在问你 · 点这里跳过去 ⌃K| $
hdr|pin||置顶 (2)| $
wid:11111111-2222-3333-4444-555555555555/scratch-3|done|✓|far three ⇢two| ||0||mac-a||—|·|||keep||||||||codex|zeta/two||||1759099500$
@6|done|✓|scratch-6 ⇢two| ||0||||—|·|ok||keep||||||||claude|zeta/two||||$
hdr|||<rule>| $
hdr|acme/app||app (25)| $
epicstale:acme/app#31|epicstale|○|#31 EPIC: Second batch| |没人在跑|0|心跳 83 分钟前停了 · 再点一下重开驱动会话||#31$
epicstale:acme/app#40@mac-a|epicstale|○|#40 EPIC: Far batch| |没人在跑|0|心跳 15 分钟前停了 · 再点一下重开驱动会话|mac-a|#40$
orphanrep:528c2c584a1f|orphanrep|✉|issue-77 DONE PR #88| |结果给你|0|it works||#77$
orphanrep:r1@mac-a|orphanrep|✉|issue-90 DONE PR #91| |结果给你|0|far result|mac-a|#90$
@3|done|✓|the first sentence| ||0||||—|·|ok|the first sentence|idle:2h|||||||T901|claude|acme/app||||1759099940$
@1|working|⠙|Fix the thing|▾|0/3|0|||#12|—|·|ok|Fix the thing|idle:2h|||||||T900|claude|acme/app||||$
@2|needs|!|Second thing|└||1|在问你||#13|—|·|ok|Second thing|||question|which one?|||||claude|acme/app|||ask|$
wid:11111111-2222-3333-4444-555555555555/issue-501|working|⠙|far one|└▾|0/1|1||mac-a|#501|—|·|ok|Far title|idle:2h||||55|ok|1759099980|Opus 5|high|123||||claude|acme/app||||$
wid:11111111-2222-3333-4444-555555555555/issue-502|needs|!|far two|  └||2|在问你|mac-a|#502|—|·|stale||||question|pick a or b|||||claude|acme/app|||ask|$
@7|looping|↻|scratch-7|▾|1/3|0|等子任务 1/3|||—|·|ok||||||||||claude|acme/app|||children|$
@8|done|✓|scratch-8|└▾|0/1|1||||—|·|ok||||||||||claude|acme/app||||$
@9|working|⠙|scratch-9 ⇢lib|  └||2||||—|·|ok||||||||||claude|acme/lib-core||||$
@21|working|⠙|scratch-21|└||1||||—|·|ok||||||||||claude|acme/app||||$
@10|done|✓|scratch-10| ||0||||—|·|ok||||||||||claude|acme/app||next=1759103600 ttl=600||$
@12|failed|!|scratch-12| ||0|运行失败|||—|·|ok||||||||||claude|acme/app||||$
@13|needs|!|issue-14| ||0|等授权||#14|—|·|ok||||||||||claude|acme/app|||perm|$
@14|needs|!|scratch-14| ||0|要你处理|||—|·|ok||||||||||claude|acme/app||||$
@15|looping|↻|scratch-15| ||0|后台命令在跑|||—|·|ok||||||||||claude|acme/app|||bg|$
@16|looping|↻|scratch-16| ||0|等人扫码 / 点击|||—|·|ok||||||||||claude|acme/app|||human|$
@17|working|⠙|Hosted nodes| |1/3|0|||#30|—|·|ok|EPIC: Hosted nodes: batch one|||||||||claude|acme/app|1|||$
@18|working|⠙|scratch-18| ||0||||—|·|ok||||||||||claude|acme/app||||$
@19|working|⠙|scratch-19| ||0||||—|·|ok||||||||||claude|acme/app||||$
@24|done|✓|scratch-24| ||0||||—|·|stale||idle:2h||||||||claude|acme/app||||$
@25|working|⠙|scratch-25| ||0||||—|·|renew||||||||||claude|acme/app||||$
@26|working|⠙|scratch-26| ||0||||—|·|broken||||||||||claude|acme/app||||$
@27|working|⠙|scratch-27 ⟲| ||0||||—|·|ok||||||||||claude|acme/app||||$
@28|working|⠙|scratch-28| ||0||||—|·|ok|||failed|||||||claude|acme/app||||$
@30|done|✓|scratch-30| ||0||||—|·|ok||merged||||||||claude|acme/app||||$
@31|working|⠙|scratch-31| ||0||||—|·|ok||||||||||claude|acme/app||||$
hdr|acme/lib-core||lib-core (1)| $
@4|working|⠙|fix login| ||0||||—|20%|ok|fix login|||||||||codex|acme/lib-core||||$
hdr|zeta/two||two (0)| $
hdr|||? · 未知仓库 (2)| $
@20|working|⠙|thing-20| ||0||||—|·|ok||||||||||claude|other/thing||||$
@32|done|✓|loose| ||0||||—|·|ok||done:5m||||||||claude|||||$
hdr|none||无仓库 (1)| $
wid:11111111-2222-3333-4444-555555555555/scratch-4|working|⠙|far four| ||0||mac-c||—|·|||||||||||claude|||||$
hdr|ended||▸ 已结束 · 还开着 (3)| $
@5|done|✓|我的会话 · ask about lunch ⇢无| ||0||||—|·|ok|ask about lunch|||||||||claude|||||$
@11|exited|⏏|scratch-11 ⇢app| ||0|已退出|||—|·|ok||||||||||claude|acme/app||||$
@29|done|✓|issue-5 ⇢app| ||0|||#5|—|·|ok||||||||||claude|acme/app||||$
GOLDEN
cat > "$WORK/golden/full" <<'GOLDEN'
hdr|hdr|<E>[4;38;2;86;95;137m  issue    window                                                                                                  act      PR      ctx <E>[0m$
hdr|hdr|<E>[38;2;247;118;142m! 5 waiting on you<E>[0m$
hdr|hdr|<E>[38;2;187;154;247mPinned (2)<E>[0m|pin$
drf:90003|wid:11111111-2222-3333-4444-555555555555/scratch-3|<E>[38;2;158;206;106m✓<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mfar three                 <E>[0m <E>[38;2;187;154;247m⇢two codex<E>[0m <E>[38;2;86;95;137m@mac-a<E>[0m                                                            <E>[38;2;86;95;137m·       <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:6|@6|<E>[38;2;158;206;106m✓<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-6                 <E>[0m <E>[38;2;187;154;247m⇢two<E>[0m                                                                         <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
hdr|hdr|<E>[38;2;86;95;137m<rule><E>[0m$
hdr|hdr|<E>[38;2;187;154;247mapp (26)<E>[0m|acme/app$
drf:3|@3|<E>[38;2;158;206;106m✓<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-3                 <E>[0m                                                                              <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:1|@1|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m#12  <E>[0m <E>[38;2;86;95;137m▾ <E>[0m <E>[38;2;169;177;214missue-12                  <E>[0m <E>[38;2;86;95;137m0/3<E>[0m                                                                          <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:2|@2|<E>[38;2;247;118;142m!<E>[0m <E>[38;2;158;206;106m#13  <E>[0m <E>[38;2;86;95;137m└ <E>[0m <E>[38;2;169;177;214missue-13                  <E>[0m                                                                              <E>[38;2;247;118;142masking  <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:90001|wid:11111111-2222-3333-4444-555555555555/issue-501|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m#501 <E>[0m <E>[38;2;86;95;137m└▾<E>[0m <E>[38;2;169;177;214mfar one                   <E>[0m <E>[38;2;86;95;137m0/1<E>[0m <E>[38;2;86;95;137m@mac-a<E>[0m                                                                   <E>[38;2;86;95;137m·       <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:90002|wid:11111111-2222-3333-4444-555555555555/issue-502|<E>[38;2;247;118;142m!<E>[0m <E>[38;2;158;206;106m#502 <E>[0m <E>[38;2;86;95;137m └<E>[0m <E>[38;2;169;177;214mfar two                   <E>[0m <E>[38;2;224;175;104mold cfg<E>[0m <E>[38;2;86;95;137m@mac-a<E>[0m                                                               <E>[38;2;247;118;142masking  <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:7|@7|<E>[38;2;187;154;247m↻<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m▾ <E>[0m <E>[38;2;169;177;214mscratch-7                 <E>[0m <E>[38;2;86;95;137m1/3<E>[0m                                                                          <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:8|@8|<E>[38;2;158;206;106m✓<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m└▾<E>[0m <E>[38;2;169;177;214mscratch-8                 <E>[0m <E>[38;2;86;95;137m0/1<E>[0m                                                                          <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:9|@9|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m └<E>[0m <E>[38;2;169;177;214mscratch-9                 <E>[0m <E>[38;2;187;154;247m⇢lib<E>[0m                                                                         <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:21|@21|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m└ <E>[0m <E>[38;2;169;177;214mscratch-21                <E>[0m                                                                              <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:10|@10|<E>[38;2;158;206;106m✓<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-10                <E>[0m                                                                              <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:12|@12|<E>[38;2;247;118;142m!<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-12                <E>[0m                                                                              <E>[38;2;247;118;142mfailed  <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:13|@13|<E>[38;2;247;118;142m!<E>[0m <E>[38;2;158;206;106m#14  <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214missue-14                  <E>[0m                                                                              <E>[38;2;247;118;142mperm    <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:14|@14|<E>[38;2;247;118;142m!<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-14                <E>[0m                                                                              <E>[38;2;247;118;142mneeds   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:15|@15|<E>[38;2;187;154;247m↻<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-15                <E>[0m                                                                              <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:16|@16|<E>[38;2;187;154;247m↻<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-16                <E>[0m                                                                              <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:17|@17|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m#30  <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mHosted nodes              <E>[0m <E>[38;2;86;95;137m1/3<E>[0m                                                                          <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:18|@18|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-18                <E>[0m                                                                              <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:19|@19|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-19                <E>[0m                                                                              <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:24|@24|<E>[38;2;158;206;106m✓<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-24                <E>[0m <E>[38;2;224;175;104mold cfg<E>[0m                                                                      <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:25|@25|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-25                <E>[0m <E>[38;2;224;175;104mrenew<E>[0m                                                                        <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:26|@26|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-26                <E>[0m <E>[38;2;247;118;142mbreaks·reopen<E>[0m                                                               <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:27|@27|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-27                <E>[0m <E>[38;2;187;154;247m⟲ ⚠ mem·137 ⚠ mem 4.3G<E>[0m                                                       <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:28|@28|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-28                <E>[0m                                                                              <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:29|@29|<E>[38;2;158;206;106m✓<E>[0m <E>[38;2;158;206;106m#5   <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214missue-5                   <E>[0m                                                                              <E>[38;2;86;95;137m2 days  <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:30|@30|<E>[38;2;158;206;106m✓<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-30                <E>[0m                                                                              <E>[38;2;224;175;104mr5m     <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:31|@31|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mscratch-31                <E>[0m                                                                              <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
hdr|hdr|<E>[38;2;187;154;247mlib-core (1)<E>[0m|acme/lib-core$
drf:4|@4|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mfix login                 <E>[0m <E>[38;2;187;154;247mcodex<E>[0m                                                                        <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m20% <E>[0m$
hdr|hdr|<E>[38;2;187;154;247mtwo (0)<E>[0m|zeta/two$
hdr|hdr|<E>[38;2;187;154;247m? · unknown repo (2)<E>[0m$
drf:20|@20|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mthing-20                  <E>[0m                                                                              <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
drf:32|@32|<E>[38;2;158;206;106m✓<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mloose                     <E>[0m                                                                              <E>[38;2;86;95;137m1 min   <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
hdr|hdr|<E>[38;2;187;154;247mno repo (1)<E>[0m|none$
drf:90004|wid:11111111-2222-3333-4444-555555555555/scratch-4|<E>[38;2;125;207;255m⠙<E>[0m <E>[38;2;158;206;106m     <E>[0m <E>[38;2;86;95;137m  <E>[0m <E>[38;2;169;177;214mfar four                  <E>[0m <E>[38;2;86;95;137m@mac-c<E>[0m                                                                       <E>[38;2;86;95;137m·       <E>[0m <E>[38;2;86;95;137m—      <E>[0m <E>[38;2;86;95;137m·   <E>[0m$
hdr|hdr|<E>[38;2;187;154;247m▸ Ended · still open (2)<E>[0m|ended$
GOLDEN
cat > "$WORK/golden/effects" <<'GOLDEN'
# window options written by the first render (of every @option on the server: @title_info @wid )
+ @1 wid=a1 title=子任务 0/3
+ @10 wid=b1 title=Loop 下次 15:53
+ @11 wid=b2 title=要你处理：已退出
+ @12 wid=b3 title=要你处理：运行失败
+ @13 wid=b4 title=要你处理：等授权
+ @14 wid=b5 title=要你处理
+ @15 wid=b6 title=后台命令在跑
+ @17 wid=b8 title=子任务 1/3
+ @18 wid=b9 title=
+ @19 wid=c1 title=
+ @2 wid=a2 title=要你处理：在问你 · 父 #12
+ @21 wid=c3 title=父 scratch-99
+ @31 wid=d3 title=父 scratch-555
+ @7 wid=a7 title=子任务 1/3 · 等子任务
+ @8 wid=a8 title=子任务 0/1 · 父 scratch-7
+ @9 wid=a9 title=父 scratch-8
- @1 wid=a1 title=
- @10 wid=b1 title=
- @11 wid=b2 title=
- @12 wid=b3 title=
- @13 wid=b4 title=
- @14 wid=b5 title=
- @15 wid=b6 title=
- @17 wid=b8 title=
- @18 wid= title=
- @19 wid=c1 title=stale words
- @2 wid=a2 title=
- @21 wid=c3 title=
- @31 wid=d3 title=
- @7 wid=a7 title=
- @8 wid=a8 title=
- @9 wid=a9 title=
# files written by the first render
+ ./conf/fleets/drf/children/.origin-map
+ ./conf/fleets/drf/children/.origin-map.sig
# children/.origin-map
acme-app:scratch-99	acme-app:scratch-7
GOLDEN
cat > "$WORK/golden/variants" <<'GOLDEN'
en 2124304702/4521
status 3337927844/4487
born-folded 4015136265/3332
hub-source 2415037635/2315
list-tests 1259589365/4732
lost-person 3492722711/4526
GOLDEN

# --- A: golden -------------------------------------------------------------------------
opts | LC_ALL=C sort > "$WORK/out/opts.0"; files > "$WORK/out/files.0"; marks > "$WORK/out/marks.0"
rows "$WORK/out/rows.1" ${PANEL[@]+"${PANEL[@]}"} FLEET_UI_LANG=zh
opts | LC_ALL=C sort > "$WORK/out/opts.1"; files > "$WORK/out/files.1"; marks > "$WORK/out/marks.1"
norm_rows < "$WORK/out/rows.1" > "$WORK/out/rows.1.n"
pin rows "$WORK/out/rows.1.n"
# (a box without the en_US.UTF-8 locale has bash say so at every start: not the render's word)
st_eq "A: the first render said nothing on stderr" "" "$(grep -v 'setlocale' "$WORK/out/rows.1.err")"
# what the first render left: the options it wrote, the files it made (the
# ledger's map by content, its signature by name — `wc`'s spacing is the platform's)
{ printf '# window options written by the first render (of every @option on the server: %s)\n' \
    "$(delta "$WORK/out/opts.0" "$WORK/out/opts.1" | awk '{ print $3 }' | LC_ALL=C sort -u | tr '\n' ' ')"
  delta "$WORK/out/marks.0" "$WORK/out/marks.1"
  printf '# files written by the first render\n'
  delta "$WORK/out/files.0" "$WORK/out/files.1" | awk '{ print $1, $2 }' | LC_ALL=C sort -u
  printf '# children/.origin-map\n'
  cat "$WORK/conf/fleets/$S/children/.origin-map" 2>/dev/null
} | sed "s|$WORK|WORK|g" > "$WORK/out/effects"
pin effects "$WORK/out/effects"
# …and a second render writes nothing at all, and draws the same frame
rows "$WORK/out/rows.2" ${PANEL[@]+"${PANEL[@]}"} FLEET_UI_LANG=zh
opts | LC_ALL=C sort > "$WORK/out/opts.2"; files > "$WORK/out/files.2"
cmp -s "$WORK/out/rows.1" "$WORK/out/rows.2" || st_fail "A: the second render is not the first" \
  "$(diff "$WORK/out/rows.1" "$WORK/out/rows.2" | cat -v | head -6)"
st_eq "A: the second render wrote no window option" "" "$(delta "$WORK/out/opts.1" "$WORK/out/opts.2")"
st_eq "A: the second render wrote no file" "" "$(delta "$WORK/out/files.1" "$WORK/out/files.2")"
st_ok "A: $(grep -c . "$WORK/out/rows.1") rows of every kind — byte for byte the pre-change frame, and the same options and files written"

rows "$WORK/out/full" FLEET_SESSION="$S" FZF_COLUMNS=140 FLEET_UI_LANG=en --
norm_full < "$WORK/out/full" > "$WORK/out/full.n"
pin full "$WORK/out/full.n"
st_ok "A: the full list ($(grep -c . "$WORK/out/full") lines, colours and all) — byte for byte"

# six more settings of the same fixture, each frame pinned by its checksum
: > "$WORK/out/variants"
variant() {   # variant <name> [VAR=value…] [-- args]
  local n=$1; shift
  rows "$WORK/out/v.$n" "$@"
  printf '%s %s\n' "$n" "$(cksum < "$WORK/out/v.$n" | awk '{ print $1 "/" $2 }')" >> "$WORK/out/variants"
}
variant en          ${PANEL[@]+"${PANEL[@]}"} FLEET_UI_LANG=en
variant status      ${PANEL[@]+"${PANEL[@]}"} FLEET_UI_LANG=zh FLEET_DASH_ORDER=status
variant born-folded FLEET_SESSION="$S" FLEET_UI_LANG=zh FLEET_DASH_ORDER=born FLEET_SIDEBAR_CURRENT=@9
variant hub-source  ${PANEL[@]+"${PANEL[@]}"} FLEET_UI_LANG=zh FLEET_SIDEBAR_SOURCE=hub FLEET_SIDEBAR_CURRENT=@3
variant list-tests  ${PANEL[@]+"${PANEL[@]}"} FLEET_UI_LANG=zh FLEET_ROWS_TEST=1
remote_cache lost; printf '%s\n' $((NOW - 500)) > "$G/hub_ok"      # mac-c lost, and the hub silent for 500 s
printf '{"ui_lang": "en"}\n' > "$WORK/conf/person-bundle.json"
variant lost-person ${PANEL[@]+"${PANEL[@]}"}
rm -f "$WORK/conf/person-bundle.json"; remote_cache online
pin variants "$WORK/out/variants"
st_ok "A: six more settings (en · status order · born order folded · hub source · test rows · a lost hub + the person's language) — each frame's checksum"

[ -z "${DRF_GOLDEN_WRITE:-}" ] || { printf 'dash-rows-forks-selftest: pins written to %s\n' "$DRF_GOLDEN_WRITE"; exit 0; }

# --- B: the lib's no-process answers are the pipelines' -----------------------------------
cat > "$WORK/lib-b.sh" <<'LIBB'
# lib-b.sh <bin> <conf dir> <real tmux> <socket> — prints `bad: …` per mismatch, then `checked N`
BIN=$1; export FLEET_CONF_DIR=$2 FLEET_SKIP_GLOBAL_CONF=1; RT=$3; SOCK=$4
. "$BIN/fleet-lib.sh"
n=0
eq() { n=$((n + 1)); [ "$2" = "$3" ] || printf 'bad: %s: want [%s] got [%s]\n' "$1" "$2" "$3" | cat -v; }
# 1. a conf read with builtins holds what sourcing it holds — or says «source it»
d="$FLEET_CONF_DIR/lit"; mkdir -p "$d"; c=0; lit=0
t() { c=$((c + 1)); printf "$1" > "$d/c$c"
  if _fleet_conf_lit_v "$d/c$c" FLEET_REPO; then lit=$((lit + 1))
    eq "conf $c ($1)" "$( unset FLEET_REPO; . "$d/c$c" >/dev/null 2>&1; printf '%s' "${FLEET_REPO:-}" )" "$_fcl"
    [ "$2" = lit ] || { n=$((n + 1)); printf 'bad: conf %s (%s) was read literally\n' "$c" "$1"; }
  else [ "$2" = src ] || { n=$((n + 1)); printf 'bad: conf %s (%s) fell back to sourcing\n' "$c" "$1"; }; fi; }
t 'FLEET_REPO="acme/app"\n' lit;                 t 'FLEET_REPO=acme/app\n' lit
t "FLEET_REPO='acme/app'\n" lit;                 t '# c\n\nFLEET_REPO="acme/app"\nFLEET_MAIN="/x/y z"\n' lit
t 'export FLEET_REPO="acme/app"\n' lit;          t 'export\tFLEET_REPO=acme/app\n' lit
t '  FLEET_REPO="acme/app"   \n' lit;            t 'FLEET_REPO="acme/app" # note\n' lit
t 'FLEET_REPO=acme/app #note\n' lit;             t 'FLEET_REPO="a/b"\nFLEET_REPO="c/d"\n' lit
t 'FLEET_REPO=\n' lit;                           t 'FLEET_REPO=""\nX=1\n' lit
t 'FLEET_REPO=https://example.com/acme/app.git\n' lit
t 'FLEET_REPO=git@example.com:acme/app.git\n' lit
t 'FLEET_REPO="a/b"\t# tab comment\n' lit;       t '\t# only a comment\n' lit
t 'FLEET_REPO="it'"'"'s/x"\n' lit;                t "FLEET_REPO='a\"b/c'\n" lit
t 'FLEET_REPO="a/b!c"\n' lit;                    t 'FLEET_REPO="a* /b"\n' lit
t 'FLEET_REPO="a/b"\nFLEET_REPO_SHORT="ab"\n' lit
t 'FLEET_REPO=acme/app#note\n' src;              t 'FLEET_REPO="acme/app' src
t 'FLEET_REPO="acme/$USER"\n' src;               t 'FLEET_REPO="acme/`id -u`"\n' src
t 'FLEET_REPO="acme/a\\\\b"\n' src;              t 'FLEET_REPO=acme/app\r\n' src
t 'FLEET_REPO="acme/app"\r\n' src;               t 'FLEET_REPO=~/x\n' src
t 'FLEET_REPO=a/b X=1\n' src;                    t 'FLEET_REPO=a/b; X=1\n' src
t 'FLEET_REPO="a/b"x\n' src;                     t 'FLEET_REPO+=a/b\n' src
t 'FLEET_REPO=(a b)\n' src;                      t 'X=1\nif true; then FLEET_REPO=a/b; fi\n' src
t 'FLEET_REPO="a/b" \\\n  X=2\n' src;            t 'UID=5\nFLEET_REPO=a/b\n' src
t 'A.B=1\nFLEET_REPO=a/b\n' src;                 t '9A=1\nFLEET_REPO=a/b\n' src
t 'FLEET_REPO = a/b\n' src;                      t 'FLEET_REPO=a/b\nreturn 0\nFLEET_REPO=c/d\n' src
t 'FLEET_REPO="a/b"#x\n' src;                    t 'FLEET_REPO=a*/b\n' src
t 'FLEET_REPO={a,b}/c\n' src
[ "$lit" -ge 20 ] || printf 'bad: only %s confs were read literally\n' "$lit"
# 2. the repo list: every conf sourced in a subshell, as fleet_repos did it
ref_repos() { local d="$FLEET_CONF_DIR/fleets/$1/repos" f s r seen=' '
  one() { [ -f "$1" ] || return 0
    r=$( unset FLEET_REPO; . "$1" >/dev/null 2>&1; printf '%s' "${FLEET_REPO:-}" ); r=$(fleet_norm_repo "$r")
    case "$r" in ?*/?*) ;; *) return 0 ;; esac
    case "$seen" in *" $r "*) return 0 ;; esac
    seen="$seen$r "; printf '%s\n' "$r"; }
  if [ -f "$d/.order" ]; then while IFS= read -r s || [ -n "$s" ]; do [ -n "$s" ] && one "$d/$s.conf"; done < "$d/.order"; fi
  for f in "$d"/*.conf; do one "$f"; done; }
mk() { mkdir -p "$FLEET_CONF_DIR/fleets/$1/repos"; : > "$FLEET_CONF_DIR/fleets/$1/conf"; }
rp() { printf "$3" > "$FLEET_CONF_DIR/fleets/$1/repos/$2.conf"; }
mk one; rp one acme-app 'FLEET_REPO="acme/app"\n'; echo acme-app > "$FLEET_CONF_DIR/fleets/one/repos/.order"
mk many; for r in claude-fleet tokenledger tok-ledger two-words-here App_Kit; do rp many "acme-$r" "FLEET_REPO=\"acme/$r\"\nFLEET_MAIN=\"/x/$r\"\n"; done
printf 'acme-tokenledger\nacme-claude-fleet\nmissing\n\n' > "$FLEET_CONF_DIR/fleets/many/repos/.order"
mk dup1; rp dup1 a-claude-fleet 'FLEET_REPO="a/claude-fleet"\n'; rp dup1 b-claude-fleet 'FLEET_REPO="b/claude-fleet"\n'; rp dup1 a-c-f 'FLEET_REPO=a/c-f\n'
mk dup2; rp dup2 a-cf 'FLEET_REPO=a/cf\nFLEET_REPO_SHORT=zz\n'; rp dup2 a-dd 'FLEET_REPO=a/dd\nFLEET_REPO_SHORT=zz\n'
rp dup2 a-claude-fleet 'FLEET_REPO="a/claude-fleet"\n'; rp dup2 b-claude-fleet 'FLEET_REPO="b/claude-fleet"\n'
mk odd; rp odd x 'FLEET_REPO="git@example.com:acme/odd.git"\n'; rp odd y 'FLEET_REPO="$(echo acme/dyn)"\n'
rp odd z 'FLEET_REPO=https://example.com/acme/url/\nFLEET_REPO_SHORT="u u"\n'; rp odd acme-dyn 'FLEET_REPO=acme/dyn\nFLEET_REPO_SHORT="q\\\\tq"\n'
rp odd bad 'FLEET_REPO=nope\n'; rp odd cjk 'FLEET_REPO="acme/中文"\n'; rp odd again 'FLEET_REPO=acme/url\n'
rp odd acme-odd 'if true; then FLEET_REPO=acme/odd; FLEET_REPO_SHORT=od; fi\n'
mk short; rp short a-b 'FLEET_REPO=a/b\nFLEET_REPO_SHORT=\n'; rp short c-D.E 'FLEET_REPO=c/D.E\n'; rp short e-x.git 'FLEET_REPO=e/x.git.git\n'
mk none; mkdir -p "$FLEET_CONF_DIR/fleets/bare"; : > "$FLEET_CONF_DIR/fleets/bare/conf"
fast=0
for s in one many dup1 dup2 odd short none bare; do
  eq "fleet_repos $s" "$(ref_repos "$s")" "$(fleet_repos "$s")"
  fleet_repos_v "$s"; eq "fleet_repos_v $s" "$(ref_repos "$s")" "${_frv%$'\n'}"
  slow=$(_fleet_repo_shorts_slow "$s" 2>/dev/null)
  eq "fleet_repo_shorts $s" "$slow" "$(fleet_repo_shorts "$s" 2>/dev/null)"
  if fleet_repo_shorts_v "$s"; then fast=$((fast + 1)); eq "fleet_repo_shorts_v $s" "$slow" "${_frs%$'\n'}"; fi
  fleet_dash_repo_frame "$s"; got="$RMANY|$RNREPO|$RSHORTMAP|$RGRPMAP|$RHEADS"
  shorts=$slow; RM=0; RS=$'\n'; RG=$'\n'; RH=''; RN=0; all=''
  case "$shorts" in *$'\n'*)
    RM=1
    while IFS=$'\t' read -r r sl sh; do [ -n "$r" ] && all+=$'\t'"${r##*/}"$'\t'; done <<< "$shorts"
    while IFS=$'\t' read -r r sl sh; do [ -n "$r" ] || continue
      RS+="$sl"$'\t'"$sh"$'\n'; RG+="$sl"$'\t'"$RN"$'\n'; _fleet_repo_name_v "$all" "$r"; RH+="$RN"$'\t'"$_frn"$'\t'"$r"$'\n'; RN=$((RN + 1))
    done <<< "$shorts" ;;
  esac
  eq "fleet_dash_repo_frame $s" "$RM|$RN|$RS|$RG|$RH" "$got"
done
[ "$fast" -ge 5 ] || printf 'bad: fleet_repo_shorts_v answered for only %s fleets\n' "$fast"
fleet_repo_shorts_v dup2 && printf 'bad: two shared shorts did not fall back\n'
fleet_repo_shorts_v odd && printf 'bad: a sourced conf / a name outside the class did not fall back\n'
# 3. a short tag: the awk, and the builtins
for nm in claude-fleet tokenledger a_b.c-d X Ab-Cd-Ef-Gh 9x a..b -a- '' UP_per.Case a b- A-B-C-D x.y.z ---; do
  _fleet_repo_short_v "o/$nm" '' || { n=$((n + 1)); printf 'bad: _fleet_repo_short_v refused [%s]\n' "$nm"; continue; }
  eq "short of [$nm]" "$(fleet_repo_short "o/$nm")" "$_frsh"
done
_fleet_repo_short_v 'o/中文' '' && printf 'bad: a name outside the class did not fall back\n'
_fleet_repo_short_v o/x 'given'; eq "short override" given "$_frsh"
for u in acme/app git@example.com:acme/app.git https://example.com/acme/app/ 'http://h/a/b.git///' '' a/b.git.git; do
  _fleet_norm_repo_v "$u"; eq "norm [$u]" "$(fleet_norm_repo "$u")" "$_fnr"
done
# 4. the window list: fleet_lw's pipeline, and fleet_lw_v
T() { "$RT" -S "$SOCK" "$@"; }
for fmt in '#{session_name} #{window_id} #{window_name}' "#{window_id}$(printf '\037')#{@claude_state}" '#{window_index}'; do
  fleet_lw_v "$fmt" T; eq "fleet_lw_v (a function) '$fmt'" "$(fleet_lw "$fmt" T)" "$FLEET_LW_OUT"
  fleet_lw_v "$fmt" "$RT" -S "$SOCK"; eq "fleet_lw_v (a command) '$fmt'" "$(fleet_lw "$fmt" T)" "$FLEET_LW_OUT"
done
fleet_lw_v x "$RT" -L "drf-nosuch-$$" >/dev/null 2>&1; eq "a dead server is tmux's failure" 1 $?
canned() { printf '%s\n' '@9 done' '@1 %1 101 acctB' '' 'working' '@3:$0:f@view-x a' '@2:$1:f b c' '@2:$0:f@view-x b' '@2:$1:f again' '@4:$1: x' '@5:x:f y' 'a:b:c d' '@7:$2:g:h tail' ''; }
fleet_lw_v '#{x}' canned; eq "fleet_lw_v on canned rows (view rows, a window twice, rows not of its shape)" "$(canned | fleet_lw_filter)" "$FLEET_LW_OUT"
printf 'checked %s\n' "$n"
LIBB
capped 120 bash "$WORK/lib-b.sh" "$BIN" "$WORK/libconf" "$REAL_TMUX" "$WORK/s" > "$WORK/out/lib-b" 2> "$WORK/out/lib-b.err" \
  || st_fail "B: the lib leg exited $?" "$(head -5 "$WORK/out/lib-b.err")"
st_eq "B: no mismatch between the lib's no-process answers and the pipelines'" "" "$(grep '^bad:' "$WORK/out/lib-b" | head -5)"
case "$(tail -1 "$WORK/out/lib-b")" in 'checked '[1-9][0-9]*) ;; *) st_fail "B: the lib leg did not finish" "$(tail -3 "$WORK/out/lib-b")" ;; esac
# fleet_repos is read by sh and zsh too (fleet_sess_for_repo): the same list there
want=$(FLEET_CONF_DIR="$WORK/libconf" bash -c '. "$0/fleet-lib.sh"; fleet_repos many; fleet_repos odd; fleet_repos one' "$BIN" 2>/dev/null)
for sh in dash zsh; do
  command -v "$sh" >/dev/null 2>&1 || continue
  st_eq "B: fleet_repos under $sh is bash's list" "$want" \
    "$(FLEET_CONF_DIR="$WORK/libconf" "$sh" -c '. "$0/fleet-lib.sh"; fleet_repos many; fleet_repos odd; fleet_repos one' "$BIN" 2>/dev/null)"
done
st_ok "B: fleet_repos_v · fleet_repo_shorts_v · fleet_lw_v and their parts answer what the pipelines answer ($(tail -1 "$WORK/out/lib-b" | cut -d' ' -f2) comparisons)"

# --- C: the budget -----------------------------------------------------------------------
# every command on PATH → one counter, as st_exec_counter builds it — with a hard
# cap of its own: past CNT_MAX lines it refuses to exec anything.
CNT="$WORK/cnt"; st_exec_counter "$CNT"
cat > "$CNT/.count" <<'CAPPED'
#!/bin/sh
n=${0##*/}; c=0
while IFS= read -r _l; do c=$((c + 1)); done < "$CNT_LOG"
[ "$c" -lt "${CNT_MAX:-400}" ] || { echo "dash-rows-forks-selftest: exec cap ${CNT_MAX:-400} reached at $n" >&2; exit 126; }
echo "$n" >> "$CNT_LOG"
IFS=:
for d in $PATH; do
  [ "$d" = "$CNT_DIR" ] && continue
  [ -x "$d/$n" ] && [ ! -d "$d/$n" ] && exec "$d/$n" "$@"
done
exit 127
CAPPED
chmod +x "$CNT/.count"
execs() {   # → how many commands one render ran (bash itself included)
  : > "$WORK/cnt.log"
  capped 60 env CNT_LOG="$WORK/cnt.log" CNT_DIR="$CNT" CNT_MAX=400 PATH="$CNT:$WORK/clock:$WORK/bin:$PATH" ${PANEL[@]+"${PANEL[@]}"} FLEET_UI_LANG=zh \
    bash "$ROWS" --rows > "$WORK/out/counted" 2>/dev/null || st_fail "C: the counted render exited $?"
  grep -c . "$WORK/cnt.log"
}
# command substitutions, off an xtrace: PS4's first character repeats once per
# level, so a line deeper than the one before it opened a `$(…)` — unless that
# one was `.` / `source` / `eval`, which nest without a process. (A stretch whose
# stderr the script sends to /dev/null — fleet_load_conf — is not seen: 3 more.)
subs() {
  capped 60 env PATH="$WORK/clock:$WORK/bin:$PATH" ${PANEL[@]+"${PANEL[@]}"} FLEET_UI_LANG=zh PS4='+|' bash -x "$ROWS" --rows > "$WORK/out/traced" 2> "$WORK/out/xtrace" \
    || st_fail "C: the traced render exited $?"
  LC_ALL=C awk '
    /^\++\|/ { d = index($0, "|") - 1; c = substr($0, d + 2)
      if (d > pd) { k = d - pd; if (pc ~ /^ *(\.|source|eval) /) k--; n += k }
      pd = d; pc = c }
    END { print n + 0 }' "$WORK/out/xtrace"
}
pids() {    # the true count: a no-op fork before and after, the least of 7 (noise only adds)
  local a b d m='' k=0
  while [ "$k" -lt 7 ]; do
    a=$(/bin/sh -c 'echo $$')
    capped 60 env PATH="$WORK/bin:$PATH" ${PANEL[@]+"${PANEL[@]}"} FLEET_UI_LANG=zh bash "$ROWS" --rows >/dev/null 2>&1
    b=$(/bin/sh -c 'echo $$')
    d=$((b - a - 1)); [ "$d" -ge 0 ] || d=$((d + 99999))
    d=$((d - 1))                                # capped's own python3 (env becomes the render's bash)
    { [ -z "$m" ] || [ "$d" -lt "$m" ]; } && m=$d
    k=$((k + 1))
  done
  printf '%s' "$m"
}
# the variants above left @title_info in other words: one render puts the frame's own back
capped 60 env PATH="$WORK/clock:$WORK/bin:$PATH" ${PANEL[@]+"${PANEL[@]}"} FLEET_UI_LANG=zh bash "$ROWS" --rows >/dev/null 2>&1
e_small=$(execs); s_small=$(subs)
cmp -s "$WORK/out/counted" "$WORK/out/traced" || st_fail "C: the counted and the traced render differ"
# 40 more windows, 3 more repos (a quarter of the new windows in each)
fx_repo "$WORK/conf" "$S" acme/tool-one FLEET_MAIN="$WORK/t1"
fx_repo "$WORK/conf" "$S" acme/tool-two FLEET_MAIN="$WORK/t2"
fx_repo "$WORK/conf" "$S" beta/third FLEET_MAIN="$WORK/t3"
i=0; mk=()
while [ "$i" -lt 40 ]; do
  mk+=(new-window -d -t "$S:" -n "more-$i" -c "$WORK" 'sleep 3000' ';'); i=$((i + 1))
  [ $((i % 10)) = 0 ] && { tm ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "C: fixture"; mk=(); }
done
i=0
while [ "$i" -lt 40 ]; do
  case $((i % 4)) in 0) r=acme/app ;; 1) r=acme/tool-one ;; 2) r=acme/tool-two ;; *) r=beta/third ;; esac
  st='done'; [ $((i % 3)) = 0 ] && st=working
  so "@$((33 + i))" @repo "$r" @worktree "$WORK/more-scratch-$((100 + i))" @claude_state "$st" @wid "m$i" @born $((1759000100 + i))
  i=$((i + 1))
done
capped 60 env PATH="$WORK/clock:$WORK/bin:$PATH" ${PANEL[@]+"${PANEL[@]}"} FLEET_UI_LANG=zh bash "$ROWS" --rows >/dev/null 2>&1   # the new rows' @title_info, once
e_big=$(execs); s_big=$(subs)
st_eq "C: the big frame lists every session" 70 "$(grep -c '^@' "$WORK/out/counted")"
st_eq "C: …under six repo headings" 6 "$(LC_ALL=C grep -c "^hdr$(printf '\037')[a-z]*/" "$WORK/out/counted")"
[ "$e_big" -le 14 ] || st_fail "C: fork budget — a render at 70 sessions and 6 repos ran $e_big commands, want ≤ 14 (it was 22)" \
  "$(sort "$WORK/cnt.log" | uniq -c | sort -rn | head -8)"
[ "$e_big" -le "$e_small" ] || st_fail "C: 40 more windows and 3 more repos cost $((e_big - e_small)) more commands ($e_small → $e_big): a process per window or per repo is back" \
  "$(sort "$WORK/cnt.log" | uniq -c | sort -rn | head -8)"
[ "$s_big" -le 18 ] || st_fail "C: subshell budget — a render at 70 sessions and 6 repos opened $s_big command substitutions, want ≤ 18 (it was 143)"
[ "$s_big" -le "$s_small" ] || st_fail "C: 40 more windows and 3 more repos cost $((s_big - s_small)) more command substitutions ($s_small → $s_big)"
st_ok "C: budget at 70 sessions and 6 repos — $e_big commands ($e_small at 32 and 3), $s_big command substitutions ($s_small); pid delta ≤ $(pids) processes a render (the least of 7 runs; not asserted — every other process on the box adds to it)"

printf 'dash-rows-forks-selftest: all green\n'
