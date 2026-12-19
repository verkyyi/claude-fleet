#!/bin/bash
# fleet-view-actions-selftest.sh — Tab on a row of the 看台's list (issue #3181,
# EPIC #3178 C3): bin/fleet_view.py's ACTIONS, the old sidebar row menu's actions
# item for item, each running the shared session action script.
#
# Isolated sockets only: an INNER server is the home machine (a fleet `fl` + its
# 看台 `fl@view-v1`, as fleet-view-selftest.sh builds them), the rows come through
# the producer seam (FLEET_VIEW_ROWS_CMD), and every script an action runs is a
# STUB (FLEET_VIEW_ACT_BIN) that logs its argv — so "it ran that script, once,
# with these arguments" is read off the log.
#
#   A  the table: every letter of the sidebar menu (fleet-ui-lang.sh menu_keys) is
#      an action here (SIDEBAR_ACTIONS) or a row-less one handed to C2 / C7
#      (ROWLESS) — one missing is red; each action declares its required fields
#   B  view-menu: a done row here gets its actions (no 回答 / 继续), an
#      asking row 回答, an old window still stamped sleeping no 唤醒 (gone, T548),
#      an ended exited one 恢复, another machine's row its hub writes (no 置顶 / PR there)
#   C  view-act, item by item: each calls its script exactly once with the
#      sidebar's arguments; 改名 really renames the window (dash-rename.sh);
#      回收 without a yes does nothing (exit 3); 恢复 presses ↵ on the wrapper's
#      page and goes there; 进入 changes the 看台's window
#   D  the popup on a client: ⌘P's list, Tab opens the row's menu, Esc steps back
#      and Esc again closes with NOTHING run; Tab → 回收 → n does nothing, → y
#      runs dash-reap.sh once; 改名 asks on the bottom line, Esc cancels it
#   E  another machine's row (issue #3182, EPIC #3178 C4): each `far` action runs
#      fleet-row-remote.sh ONCE with (action, fleet, wid:<worker_id>) and makes
#      ONE hub write (FLEET_HUB_WRITE_CMD) naming that worker_id and the answer;
#      the outcome names the machine; the hub's refusal comes back verbatim with a
#      non-zero exit; a lost row (`!`) runs nothing and says 失联，做不了; every
#      write is followed by one hub cache --refresh; in the popup, Tab → 停 on a
#      far row says how it went on the bottom line; a far 改名 shows its new
#      name at once (issue #3317), held until the hub's row says it or
#      FLEET_VIEW_NAME_HOLD_SECS passes
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need tmux
W=$(mktemp -d "${TMPDIR:-/tmp}/fvact.XXXXXX") || exit 1
IN="$W/in.sock"; OUT="$W/out.sock"
cleanup() {
  [ -n "${FLEET_VIEW_KEEP:-}" ] && { echo "kept: $W" >&2; return; }
  for s in "$IN" "$OUT"; do tmux -S "$s" kill-server 2>/dev/null; done
  rm -rf "$W"
}
trap cleanup EXIT INT TERM
mkdir -p "$W/conf/remote-views/v1.d" "$W/g" "$W/home" "$W/stub"
export HOME="$W/home" FLEET_CONF_DIR="$W/conf" FLEET_STATUS_G="$W/g" FLEET_UI_LANG=zh LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
unset TMUX TMUX_PANE FLEET_HUB_WRITE_CMD FLEET_REMOTE_SAY FLEET_SIDEBAR_TEXT
ME=$(id -un)
US=$'\037'
ti() { tmux -S "$IN" "$@"; }
to() { tmux -S "$OUT" "$@"; }
LOG="$W/calls.log"; : > "$LOG"

# --- the stubs: one line per call, `name|arg|arg|…` ----------------------------------
for s in fleet-task-record.sh open-url.sh fleet-permission.sh fleet-answer.sh fleet-peer-send.sh dash-pin-toggle.sh \
         fleet-reap-policy.sh fleet-worker-stop.sh fleet-web-open.sh \
         fleet-transfer.sh dash-reap.sh dash-rename.sh fleet-row-remote.sh; do
  cat > "$W/stub/$s" <<EOF
#!/bin/bash
{ printf '%s' "$s"; for a in "\$@"; do printf '|%s' "\$a"; done; printf '\n'; } >> "$LOG"
case "$s:\$*" in
  fleet-task-record.sh:get\ T5) printf '{"task":{"id":"T5","pr":"acme/app#41"},"live":{}}\n' ;;
  fleet-task-record.sh:get\ T6) exit 1 ;;
  dash-rename.sh:*) exec bash "$BIN/dash-rename.sh" "\$@" ;;
  fleet-row-remote.sh:*) exec bash "$BIN/fleet-row-remote.sh" "\$@" ;;
  fleet-transfer.sh:*) if [ -e "$W/config-refusal" ]; then
    printf 'handoff package: test-bundle\n'
    printf 'fleet-transfer: target Codex config/read failed; source retained\n' >&2
    exit 1
  fi ;;
  dash-reap.sh:*) printf 'reaped:clean\n' ;;
esac
exit 0
EOF
done
export FLEET_VIEW_ACT_BIN="$W/stub"
calls() { grep -v -e '^fleet-task-record.sh|get|' "$LOG"; }
reset() { : > "$LOG"; }

# --- the fleet, its 看台 and the rows --------------------------------------------------
ti -f /dev/null new-session -d -s fl -x 120 -y 30 -n home "sleep 600" || st_fail "inner tmux"
W1=$(ti new-window -d -P -F '#{window_id}' -t fl -n alpha "sh -c 'exec cat > \"$W/p1.in\"'")
W2=$(ti new-window -d -P -F '#{window_id}' -t fl -n beta "sh -c 'exec cat > \"$W/p2.in\"'")
W3=$(ti new-window -d -P -F '#{window_id}' -t fl -n gamma "sh -c 'exec cat > \"$W/p3.in\"'")
W4=$(ti new-window -d -P -F '#{window_id}' -t fl -n delta "sh -c 'exec cat > \"$W/p4.in\"'")
W5=$(ti new-window -d -P -F '#{window_id}' -t fl -n eps "sh -c 'exec cat > \"$W/p5.in\"'")
ti set-option -w -t "$W1" @fleet_id f1; ti set-option -w -t "$W2" @fleet_id f2; ti set-option -w -t "$W3" @fleet_id f3
ti set-option -w -t "$W4" @fleet_id f4; ti set-option -w -t "$W5" @fleet_id f5
# the PR off each row's hub task record (issue #4902): T5 names one, T6's hub is down
ti set-option -w -t "$W1" @task T5; ti set-option -w -t "$W4" @task T6
ti set-option -w -t "$W2" @claude_needs perm; ti set-option -w -t "$W4" @claude_needs ask
ti set-option -w -t "$W3" @wrap_exit_rc 0; ti set-option -w -t "$W5" @worker_lifecycle sleeping
UU=11111111-2222-3333-4444-555555555555; MU=22222222-3333-4444-5555-666666666666
row() { local IFS="$US"; printf '%s\n' "$*"; }
cat > "$W/rows.sh" <<'EOF'
#!/bin/sh
cat "$FLEET_VIEW_ROWS_FILE"
EOF
export FLEET_VIEW_ROWS_CMD="sh '$W/rows.sh'" FLEET_VIEW_ROWS_FILE="$W/rows.txt"
# the 已回收 list's read (issue #3286, fleet-view-selftest.sh J): an empty ledger here
: > "$W/gone.txt"
export FLEET_VIEW_LANDED_CMD="cat '$W/gone.txt'"
{
  row hdr verkyyi/claude-fleet '' 'claude-fleet (5)' ' '
  row "$W1" 'done' ✓ 'alpha' ' ' '' 0 '' '' '#11' open 50% ok 'Alpha 做完了' merged '' '' '' ''
  row "$W2" needs ! 'beta' ' ' '' 0 'perm' '' '#12' — 50% ok 'Beta 要批准' merged '' '' 'Bash rm' ''
  row "$W4" needs ! 'delta' ' ' '' 0 'question' '' '#14' — 50% ok 'Delta 在问' merged '' '' '选哪个？' ''
  row "$W5" sleeping z 'eps' ' ' '' 0 '' '' '#15' — 50% ok 'Eps 睡着' merged '' '' '' ''
  row "wid:$MU/far1" working ⠹ 'far' ' ' '' 0 '' mac-a '#13' — · ok 'Far 在 mac-a' keep '' '' '' ''
  row "wid:$MU/far2" needs ! 'farask' ' ' '' 0 'perm' mac-a '#16' — · ok 'Farask 要批准' keep '' '' 'Bash ls' ''
  row "wid:$MU/far3" working ⠹ 'farlost' ' ' '' 0 '' 'mac-a!' '#17' — · ok 'Farlost 失联' keep '' '' '' ''
  row "wid:$MU/far4" exited x 'fargone' ' ' '' 0 '' mac-a '#18' — · ok 'Fargone 停了' keep '' '' '' ''
  row hdr ended '' '▸ Ended (1)' ' '
  row "$W3" exited x 'gamma' ' ' '' 0 '' '' '' — · ok 'Gamma 退出了' merged '' '' '' ''
} > "$W/rows.txt"
ti new-session -d -t fl -s 'fl@view-v1' || st_fail "no 看台 session"
ti select-window -t "=fl@view-v1:$W1"
printf '%s\tfl\tthin\t%s\t%s\tcur=%s/f1\troute=lan\tdevice=\ttoken=t\tfuid=%s\tnode=nodeA\n' \
  /dev/null "$(date +%s)" "$$" "$UU" "$UU" > "$W/conf/remote-views/v1"
export TMUX="$IN,0,0"
qo() { python3 "$BIN/fleet-quickopen.py" "$@"; }

# --- A: the table against the sidebar menu ---------------------------------------------
letters=$(FLEET_UI_LANG=zh sh "$BIN/fleet-ui-lang.sh" t menu_keys | awk -F '\t' '{ print $1 }')
[ -n "$letters" ] || st_fail "A: no menu_keys"
PYCHK=$(python3 - "$BIN" "$letters" <<'EOF'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("fleet_view", sys.argv[1] + "/fleet_view.py")
fv = importlib.util.module_from_spec(spec); spec.loader.exec_module(fv)
bad = []
for a in sys.argv[2].split():
    if a in fv.ROWLESS:
        continue
    if a not in fv.SIDEBAR_ACTIONS:
        bad.append("sidebar %s has no action" % a)
    elif fv.SIDEBAR_ACTIONS[a] not in fv.ACTION:
        bad.append("sidebar %s → %s, not in ACTIONS" % (a, fv.SIDEBAR_ACTIONS[a]))
for a in fv.ACTIONS:
    for k in ("id", "label", "when", "local", "far", "ask"):
        if k not in a:
            bad.append("%s lacks %s" % (a.get("id"), k))
print("\n".join(bad))
EOF
)
[ -z "$PYCHK" ] || st_fail "A: the sidebar menu and ACTIONS differ: $PYCHK"
st_ok_all "A  every sidebar menu item is an action here (or row-less, C2 / C7); each action id · label · when · local · far · ask"

# --- B: which actions a row gets -----------------------------------------------------
ids() { qo view-menu --view fl@view-v1 "$1" | awk -F '\t' '{ print $1 }' | tr '\n' ' '; }
m1=$(ids "$W1")
for a in enter shell pr message rename pin reappol stop agent webopen reap; do
  case " $m1 " in *" $a "*) ;; *) st_fail "B: done row lacks $a: $m1" ;; esac
done
for a in answer wake awake resume sub; do case " $m1 " in *" $a "*) st_fail "B: done row has $a: $m1" ;; esac; done
qo view-menu --view fl@view-v1 "$W1" | grep -q $'^pr\t打开 PR #41' || st_fail "B: PR label: $(qo view-menu --view fl@view-v1 "$W1")"
qo view-menu --view fl@view-v1 "$W4" | grep -q $'^pr\tPR ?（入口没响应）' || st_fail "B: a hub that does not answer reads PR ?: $(qo view-menu --view fl@view-v1 "$W4")"
case " $(ids "$W2") " in *" pr "*) st_fail "B: a row with no task record offers a PR" ;; esac
case " $(ids "$W2") " in *" answer "*) ;; *) st_fail "B: asking row lacks answer" ;; esac
case " $(ids "$W5") " in *" wake "*|*" awake "*) st_fail "B: an old sleeping window offers wake / awake (T548): $(ids "$W5")" ;; esac
case " $(ids "$W5") " in *" stop "*) ;; *) st_fail "B: an old sleeping window lacks stop: $(ids "$W5")" ;; esac
m3=$(qo view-menu --view fl@view-v1 "$W3")
grep -q $'^resume\t恢复' <<< "$m3" || st_fail "B: ended exited row lacks 恢复: $m3"
# 换 Codex on another machine's row (issue #4184): its hub writes; pr stays this
# machine's (no PR on a far row). No 换账号 / 换到可用订阅 on any row since T550:
# the pool picks.
# 在网页里打开 (PQ41; T810's 在 WebChat 里继续 before it) opens any machine's session
[ "$(ids "$MU/far1")" = "enter shell message rename pin reappol stop agent webopen reap " ] || st_fail "B: another machine's row: $(ids "$MU/far1")"
mf=$(qo view-menu --view fl@view-v1 "$MU/far1")
grep -q $'^agent\t换成 Codex\t$' <<< "$mf" || st_fail "B: a far row's agent item: $mf"
grep -q '换到可用订阅\|换账号' <<< "$mf$(qo view-menu --view fl@view-v1 "$W1")" && st_fail "B: a row still offers 换账号 / 换到可用订阅 (T550): $mf"
case " $(ids "$MU/far4") " in *" agent "*) st_fail "B: a far exited row offers agent: $(ids "$MU/far4")" ;; esac
case " $(ids "$MU/far2") " in *" answer "*) ;; *) st_fail "B: a far asking row lacks answer: $(ids "$MU/far2")" ;; esac
case " $(ids "$MU/far4") " in *" resume "*) ;; *) st_fail "B: a far exited row lacks resume: $(ids "$MU/far4")" ;; esac
st_ok_all "B  a row's menu: done · asking · an old sleeping window · ended (恢复) · another machine's (its hub writes)"

# --- C: each action, its script, once ---------------------------------------------------
one() {   # <id> <expected line> [view-act args…]
  local id=$1 want=$2; shift 2
  reset
  qo view-act --view fl@view-v1 "$@" >/dev/null 2>"$W/err" || st_fail "C: $id failed: $(cat "$W/err")"
  got=$(calls)
  [ "$got" = "$want" ] || st_fail "C: $id ran «${got}», want «${want}»"
}
one pr "open-url.sh|https://github.com/acme/app/pull/41" "$W1" pr
reset; out=$(qo view-act --view fl@view-v1 "$W4" pr 2>&1)
case "$out" in *'PR ?'*) ;; *) st_fail "C: pr on a PR ? row should say it, not open: $out" ;; esac
[ -z "$(calls)" ] || st_fail "C: pr on a PR ? row ran «$(calls)»"
one answer "fleet-permission.sh|--allow|$W2|--session|fl|--by|$ME" "$W2" answer --text y
one answer-n "fleet-permission.sh|--deny|$W2|--session|fl|--by|$ME" "$W2" answer --text n
one answer-pick "fleet-answer.sh|--answer|$W4|--session|fl|2" "$W4" answer --text 2
one message "fleet-peer-send.sh|$W1|合并了吗 hello" "$W1" message --text '合并了吗 hello'
one pin "dash-pin-toggle.sh|$W1" "$W1" pin
one reappol "fleet-reap-policy.sh|set|done:2h|--win|$W1|--session|fl" "$W1" reappol --text done:2h
one stop "fleet-worker-stop.sh|fl|fid:f1" "$W1" stop
one webopen "fleet-web-open.sh|fid:f1" "$W1" webopen
one webopen-far "fleet-web-open.sh|wid:$MU/far1" "$MU/far1" webopen
one agent "fleet-transfer.sh|--from-panel|--session|fl|--window|$W1|--to|codex" "$W1" agent
: > "$W/config-refusal"
out=$(qo view-act --view fl@view-v1 "$W1" agent 2>&1) && st_fail "C: a local refusal exited 0"
case "$out" in *'config/read failed; source retained'*) ;; *) st_fail "C: plan hid local refusal: $out" ;; esac
one rename "dash-rename.sh|--wid|$W1|新名字" "$W1" rename --text '新名字'
[ "$(ti display-message -p -t "$W1" '#{window_name}')" = '新名字' ] || st_fail "C: rename did not rename the window"
reset
qo view-act --view fl@view-v1 "$W1" reap >/dev/null 2>&1; rc=$?
[ "$rc" = 3 ] && [ -z "$(calls)" ] || st_fail "C: reap without a yes: rc=$rc ran «$(calls)»"
one reap "dash-reap.sh|$W1|--yes" "$W1" reap --yes
reset
qo view-act --view fl@view-v1 "$W5" wake >/dev/null 2>&1 && st_fail "C: the retired wake ran (T548)"
[ -z "$(calls)" ] || st_fail "C: a refused action ran «$(calls)»"
one resume "" "$W3" resume
sleep 0.3
[ "$(wc -c < "$W/p3.in" | tr -d ' ')" = 1 ] || st_fail "C: 恢复 did not press ↵ on the page ($(od -c "$W/p3.in" | head -2))"
[ "$(ti display-message -p -t '=fl@view-v1:' '#{window_id}')" = "$W3" ] || st_fail "C: 恢复 did not go there"
one enter "" "$W2" enter
[ "$(ti display-message -p -t '=fl@view-v1:' '#{window_id}')" = "$W2" ] || st_fail "C: 进入 did not go there"
one shell "" "$W1" shell
ti list-windows -t fl -F '#{@view_shell}|#{@peer_view}' | grep -q "@$ME:$W1|v1" \
  || st_fail "C: 在它的目录开 shell made no shell window: $(ti list-windows -t fl -F '#{window_id} #{@view_shell}')"
st_ok_all "C  every action runs its script exactly once with the sidebar's arguments; rename renames; reap needs y; 恢复 / 进入 / shell go"

# --- D: the popup on a client -------------------------------------------------------------
ti select-window -t "=fl@view-v1:$W1"
reset
to -f /dev/null new-session -d -s o -x 120 -y 30 \
  "env TMUX='$IN,0,0' ESCDELAY=25 python3 '$BIN/fleet-quickopen.py' --view fl@view-v1; echo POPUP-CLOSED; sleep 600" \
  || st_fail "D: outer tmux"
screen() { to capture-pane -p -t o; }
waitfor() { local _i; for _i in $(seq 1 40); do screen | grep -qF -- "$1" && return 0; sleep 0.1; done; return 1; }
waitfor 'Tab 操作' || st_fail "D: the list did not open: $(screen)"
to send-keys -t o Tab
waitfor '停下（可恢复）' || st_fail "D: Tab opened no menu: $(screen)"
screen > "$W/menu.txt"
# plan B (T493): a whole page — the row on top, a rule, numbered items
sed -n 2p "$W/menu.txt" | grep -q 'Alpha 做完了' || st_fail "D: the page's top line is not the row: $(cat "$W/menu.txt")"
grep -q '1 进入' "$W/menu.txt" || st_fail "D: the page has no numbered 进入: $(cat "$W/menu.txt")"
to send-keys -t o Escape
waitfor 'Tab 操作' || st_fail "D: Esc did not step back to the list: $(screen)"
to send-keys -t o Escape
waitfor 'POPUP-CLOSED' || st_fail "D: Esc did not close the list"
[ -z "$(calls)" ] || st_fail "D: Esc ran «$(calls)»"
to respawn-pane -k -t o "env TMUX='$IN,0,0' ESCDELAY=25 python3 '$BIN/fleet-quickopen.py' --view fl@view-v1; echo POPUP-CLOSED; sleep 600"
waitfor 'Tab 操作' || st_fail "D: the list did not reopen"
screen > "$W/before.txt"
to send-keys -t o Tab; waitfor '停下（可恢复）' || st_fail "D: no menu"
for _ in $(seq 1 20); do to send-keys -t o Down; done
to send-keys -t o Enter
for _ in $(seq 1 40); do [ -n "$(calls)" ] && break; sleep 0.1; done
[ "$(calls)" = "fleet-worker-stop.sh|fl|fid:f1" ] || st_fail "D: stop must run once without confirmation: $(calls)"
waitfor '停下（可恢复）：已在后台做' || st_fail "D: the list does not say stop is under way: $(screen)"
screen > "$W/after.txt"
reset
to send-keys -t o Tab; waitfor '改名…' || st_fail "D: no menu (3)"
n=$(screen | grep -o '[0-9] 改名…' | cut -c1)
[ -n "$n" ] || st_fail "D: 改名 has no number: $(screen)"
to send-keys -t o "$n"
waitfor '新名字›' || st_fail "D: 改名 did not ask on its page: $(screen)"
to send-keys -t o Escape
waitfor '1 进入' || st_fail "D: Esc did not step back to the actions page: $(screen)"
to send-keys -t o Escape
waitfor 'Tab 操作' || st_fail "D: Esc did not cancel the rename"
[ -z "$(calls)" ] || st_fail "D: a cancelled rename ran «$(calls)»"
# ⌘P's 置顶 (issue #3517): the session in view has its own line, and ⌃T on the lit
# row runs the row's own 置顶 — dash-pin-toggle.sh once, the list stays open
screen | grep -q '置顶当前会话' || st_fail "D: no 「置顶当前会话」 line: $(screen)"
reset
to send-keys -t o C-t
for _ in $(seq 1 40); do [ -n "$(calls)" ] && break; sleep 0.1; done
[ "$(calls)" = "dash-pin-toggle.sh|$W1" ] || st_fail "D: ⌃T ran «$(calls)»"
waitfor 'Tab 操作' || st_fail "D: ⌃T closed the list: $(screen)"
if [ -n "${FLEET_VIEW_ACT_EVIDENCE:-}" ]; then
  { echo '--- 改动后：⌘P 选中「Alpha 做完了」· 回收前'; cat "$W/before.txt"; echo '--- Tab → 回收… → y 之后';
    cat "$W/after.txt"; echo '--- Tab 的菜单'; cat "$W/menu.txt"; } > "$FLEET_VIEW_ACT_EVIDENCE"
fi
st_ok_all "D  popup: Tab opens the row's actions page, Esc steps back and closes with nothing run; Stop acts once by fid without a confirmation; 改名 asks on its page; 置顶当前会话 and ⌃T (#3517)"
# --- E: another machine's row --------------------------------------------------------------
# the sidebar's own cache (fleet-row-remote.sh reads $FLEET_C/global, FLEET_C
# under $TMPDIR): the same dir the list reads (FLEET_STATUS_G)
export TMPDIR="$W/t"; G="$TMPDIR/.claude-dash/global"; mkdir -p "$G"
export FLEET_STATUS_G="$G" CCQUOTA_FLEET=1
{ printf '#ts\037%s\n' "$(date +%s)"
  for k in far1:far: far2:farask:perm far3:farlost: far4:fargone:; do
    IFS=: read -r id nm nd <<< "$k"
    printf 'wid:%s/%s\037mac-a\037\037\037\037\037\037%s\037\037%s\n' "$MU" "$id" "$nm" "$nd"
  done; } > "$G/remote_fl"
date +%s > "$G/hub_ok"
WRITES="$W/writes"; : > "$WRITES"
cat > "$W/hubw.sh" <<'EOF'
printf '%s\t%s\n' "$1" "$2" >> "$WRITES"
if [ -s "$FLEET_CONF_DIR/hub.answer" ]; then cat "$FLEET_CONF_DIR/hub.answer"; exit 0; fi
case "$1" in
  worker_reap) printf '{"operation_id":"op1","status":"succeeded","result":{"token":"reaped:full","exit":0}}\n' ;;
  *) printf '{"operation_id":"op1","status":"succeeded","result":{}}\n' ;;
esac
EOF
export WRITES FLEET_HUB_WRITE_CMD="bash '$W/hubw.sh' \"\$@\""
HS="$W/hubsess.log"; : > "$HS"
printf 'printf "%%s\\n" "$*" >> %q\n' "$HS" > "$W/hubsess.sh"
export FLEET_VIEW_HUBSESS="$W/hubsess.sh"
far() {   # <id> <action> <tool> <json fragment> [view-act args…]
  local id=$1 act=$2 tool=$3 frag=$4; shift 4
  reset; : > "$WRITES"; : > "$HS"
  out=$(qo view-act --view fl@view-v1 "$MU/$id" "$act" "$@" 2>"$W/err") || st_fail "E: $act failed: $out $(cat "$W/err")"
  [ "$(calls)" = "fleet-row-remote.sh|$act|fl|wid:$MU/$id" ] || st_fail "E: $act ran «$(calls)»"
  [ "$(grep -c . "$WRITES")" = 1 ] && [ "$(cut -f1 "$WRITES")" = "$tool" ] || st_fail "E: $act wrote «$(cat "$WRITES")»"
  body=$(cut -f2 "$WRITES")
  case "$body" in *"\"worker_id\":\"$MU/$id\""*) ;; *) st_fail "E: $act's write names no worker_id: $body" ;; esac
  case "$body" in *"$frag"*) ;; *) st_fail "E: $act's write lacks $frag: $body" ;; esac
  case "$out" in *mac-a*) ;; *) st_fail "E: $act's outcome does not name the machine: $out" ;; esac
  grep -qx -- --refresh "$HS" || st_fail "E: $act was not followed by a hub --refresh: $(cat "$HS")"
}
far far1 message worker_message '"text":"你好 hi"' --text '你好 hi'
far far1 rename worker_rename '"name":"新名"' --text '新名'
# the new name shows at once (issue #3317), before far1's machine has sent its
# next inventory round the hub — and the hold goes once the hub's row says it
vtext() { qo view-rows --view fl@view-v1 | awk -F '\t' -v t="$1" '$1 == "sess" && $2 == t { print $4 }'; }
[ "$(vtext "$MU/far1")" = '新名' ] || st_fail "E: a far rename does not show at once: $(vtext "$MU/far1")"
[ -s "$G/view-names.fl" ] || st_fail "E: no hold written for the far rename"
FLEET_VIEW_NAME_HOLD_SECS=0 qo view-rows --view fl@view-v1 >/dev/null
[ ! -s "$G/view-names.fl" ] || st_fail "E: a hold past FLEET_VIEW_NAME_HOLD_SECS was kept: $(cat "$G/view-names.fl")"
[ "$(vtext "$MU/far1")" = 'Far 在 mac-a' ] || st_fail "E: an expired hold still names the row: $(vtext "$MU/far1")"
qo view-act --view fl@view-v1 "$MU/far1" rename --text '新名' >/dev/null 2>&1 || st_fail "E: the second far rename failed"
cp "$W/rows.txt" "$W/rows.bak"
sed "s/Far 在 mac-a/新名/" "$W/rows.bak" > "$W/rows.txt"
[ "$(vtext "$MU/far1")" = '新名' ] || st_fail "E: the hub's own new name is not shown"
[ ! -s "$G/view-names.fl" ] || st_fail "E: the hold outlived the hub saying the name: $(cat "$G/view-names.fl")"
mv "$W/rows.bak" "$W/rows.txt"
far far1 reappol worker_reap_policy '"policy":"done:2h"' --text done:2h
# 置顶 (issue #3517): a set on the wire — the opposite of what the cache's field 30 says
far far1 pin worker_pin '"pin":"on"'
awk -F '\037' -v OFS='\037' -v w="wid:$MU/far1" '$1 == w { $30 = 1 } { print }' "$G/remote_fl" > "$G/remote_fl.new" \
  && mv "$G/remote_fl.new" "$G/remote_fl"
far far1 pin worker_pin '"pin":"off"'
# 换 Codex / 换 Claude (issue #4184): the other of what the cache's field 7 says
far far1 agent worker_transfer '"to":"codex"'
case "$out" in *"换成 codex"*"切换请求已提交"*) ;; *) st_fail "E: the far agent outcome does not name the agent: $out" ;; esac
awk -F '\037' -v OFS='\037' -v w="wid:$MU/far1" '$1 == w { $7 = "codex" } { print }' "$G/remote_fl" > "$G/remote_fl.new" \
  && mv "$G/remote_fl.new" "$G/remote_fl"
qo view-menu --view fl@view-v1 "$MU/far1" | grep -q $'^agent\t换成 Claude' || st_fail "E: a far codex row does not offer Claude"
far far1 agent worker_transfer '"to":"claude"'
awk -F '\037' -v OFS='\037' -v w="wid:$MU/far1" '$1 == w { $7 = "" } { print }' "$G/remote_fl" > "$G/remote_fl.new" \
  && mv "$G/remote_fl.new" "$G/remote_fl"
# the node refuses (a mid-turn session): its words, verbatim, and a non-zero exit
printf '{"operation_id":"op2","status":"failed","result":{"error":{"code":"INVALID_STATE","message":"Transfer refused on the fleet: transfer: the session is mid-turn; switch it once its turn is over"}}}\n' > "$FLEET_CONF_DIR/hub.answer"
reset
out=$(qo view-act --view fl@view-v1 "$MU/far1" agent 2>&1) && st_fail "E: a refused transfer exited 0: $out"
case "$out" in *"INVALID_STATE"*"mid-turn"*) ;; *) st_fail "E: the transfer refusal is not shown verbatim: $out" ;; esac
printf '{"operation_id":"op3","status":"failed","result":{"error":{"code":"INVALID_STATE","message":"Transfer refused on the fleet: transfer: target Codex config/read failed: Failed to synchronize managed preferences; source retained"}}}\n' > "$FLEET_CONF_DIR/hub.answer"
out=$(qo view-act --view fl@view-v1 "$MU/far1" agent 2>&1) && st_fail "E: config refusal exited 0: $out"
case "$out" in *"macOS 托管偏好设置"*"已保留原会话"*"mac-a"*) ;; *) st_fail "E: the remote config refusal was clipped: $out" ;; esac
printf '{"operation_id":"op4","status":"failed","result":{"error":{"code":"INVALID_STATE","message":"Transfer refused on the fleet: transfer: Claude background tools are not confirmed idle; wait for them to finish before switching"}}}\n' > "$FLEET_CONF_DIR/hub.answer"
out=$(qo view-act --view fl@view-v1 "$MU/far1" agent 2>&1) && st_fail "E: a busy source exited 0: $out"
case "$out" in *"Claude 后台任务已结束"*"请稍后再切换"*"mac-a"*) ;; *) st_fail "E: the remote background tool refusal was clipped: $out" ;; esac
rm -f "$FLEET_CONF_DIR/hub.answer"
far far1 stop worker_stop ''
far far4 resume worker_resume ''
far far2 answer worker_answer '"answer":"yes"' --text y
far far1 reap worker_reap '' --yes
# the hub says no: its words, verbatim, and a non-zero exit
printf '{"error":{"code":"FORBIDDEN","message":"no grant for this login"}}\n' > "$FLEET_CONF_DIR/hub.answer"
reset
out=$(qo view-act --view fl@view-v1 "$MU/far1" stop 2>&1) && st_fail "E: a refused stop exited 0: $out"
case "$out" in *"FORBIDDEN"*"no grant for this login"*) ;; *) st_fail "E: the refusal is not shown verbatim: $out" ;; esac
rm -f "$FLEET_CONF_DIR/hub.answer"
# a lost row: nothing goes out, and it says so
reset; : > "$WRITES"
out=$(qo view-act --view fl@view-v1 "$MU/far3" reap --yes 2>&1) && st_fail "E: a lost row's reap exited 0"
[ -z "$(calls)" ] && [ ! -s "$WRITES" ] || st_fail "E: a lost row sent «$(calls) $(cat "$WRITES")»"
case "$out" in *"mac-a 失联，做不了"*) ;; *) st_fail "E: a lost row does not say why: $out" ;; esac
# another machine's CLOSED session (the hub's 已收起 row, `id:<fid>`): 恢复 is ONE
# hub write there — worker_resume on <its fleet UUID>/<fid> (the hub's
# history.resume_id), through fleet-row-remote.sh; nothing listed live in time ⇒
# sent, «正在 mac-b 上恢复». A lost machine's sends nothing.
FFID=77777777-7777-4777-8777-777777777777
farboard() {  # <lost true|false>
  printf '{"board":{"rows":[{"id":"%s","group":"gone","tag":"ended","title":"Farclosed","machine":"mac-b","login":"bob","lost":%s,"history":{"id":"%s","status":"offline_unknown","resume_id":"%s/%s"}}]}}\n' \
    "$FFID" "$1" "$FFID" "$MU" "$FFID" > "$G/hubsess.body"
}
farboard false; date +%s > "$G/hub_ok"
reset; : > "$WRITES"; : > "$HS"
out=$(FLEET_VIEW_FAR_REOPEN_SECS=0 qo view-act --view fl@view-v1 "id:$FFID" resume 2>"$W/err") \
  || st_fail "E: a far closed row's 恢复 failed: $out $(cat "$W/err")"
[ "$(calls)" = "fleet-row-remote.sh|resume|fl|wid:$MU/$FFID" ] || st_fail "E: far 恢复 ran «$(calls)»"
[ "$(grep -c . "$WRITES")" = 1 ] && [ "$(cut -f1 "$WRITES")" = worker_resume ] || st_fail "E: far 恢复 wrote «$(cat "$WRITES")»"
case "$(cut -f2 "$WRITES")" in *"\"worker_id\":\"$MU/$FFID\""*) ;; *) st_fail "E: far 恢复 names no identity worker_id: $(cat "$WRITES")" ;; esac
case "$out" in *"正在 mac-b 上恢复"*) ;; *) st_fail "E: far 恢复 does not say where it is restoring: $out" ;; esac
farboard true; reset; : > "$WRITES"
out=$(qo view-act --view fl@view-v1 "id:$FFID" resume 2>&1) && st_fail "E: a lost machine's 恢复 exited 0: $out"
[ -z "$(calls)" ] && [ ! -s "$WRITES" ] || st_fail "E: a lost machine's 恢复 sent «$(calls) $(cat "$WRITES")»"
rm -f "$G/hubsess.body"
# the popup: Tab → 停 on the far row, off the screen's thread, the outcome on the bottom line
reset; : > "$WRITES"
# the pane is the outer server's: hand it E's environment (the hub seams, the cache)
penv=$(printf ' %q' "TMPDIR=$TMPDIR" "FLEET_STATUS_G=$G" "CCQUOTA_FLEET=1" "WRITES=$WRITES" \
       "FLEET_HUB_WRITE_CMD=$FLEET_HUB_WRITE_CMD" "FLEET_VIEW_HUBSESS=$FLEET_VIEW_HUBSESS")
to respawn-pane -k -t o "env TMUX='$IN,0,0' ESCDELAY=25$penv python3 '$BIN/fleet-quickopen.py' --view fl@view-v1; echo POPUP-CLOSED; sleep 600"
waitfor 'Tab 操作' || st_fail "E: the list did not reopen: $(screen)"
to send-keys -t o -l 'Far 在'
waitfor '› Far 在' || st_fail "E: typing did not filter: $(screen)"
to send-keys -t o Tab; waitfor '换成' || st_fail "E: Tab on the far row: $(screen)"
sed -n 2p <<<"$(screen)" | grep -q 'Far 在' || st_fail "E: the page's top line is not the far row: $(screen)"
n=$(screen | grep -o '[0-9] 换成' | cut -c1)
[ -n "$n" ] || st_fail "E: 换成 has no number on the far row's page: $(screen)"
to send-keys -t o "$n"
waitfor '（在 mac-a）：切换请求已提交' || st_fail "E: the popup does not report dispatch: $(screen)"
[ "$(calls)" = "fleet-row-remote.sh|agent|fl|wid:$MU/far1" ] || st_fail "E: the popup's switch ran «$(calls)»"
st_ok_all "E  another machine's row: each far action one row-remote call + one hub write (worker_id, answer, pin on/off, transfer to the other agent / its refusal), the machine named, a refusal verbatim, a lost row nothing, a --refresh after; another machine's closed row 恢复 by its identity worker_id (worker_resume); the popup's 换成 lands off-thread"
echo "PASS fleet-view-actions-selftest"
