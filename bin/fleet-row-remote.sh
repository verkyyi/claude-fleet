#!/bin/bash
# fleet-row-remote.sh <action> <session> <wid:worker_id> [client]
# The row menu's actions on a row that lives on ANOTHER machine (issue #1487,
# EPIC #1479 C8). A local row's items run this machine's scripts on its window;
# a remote row has no window here, so every one of these is a hub WRITE through
# bin/fleet-hub-write.sh — the one write client — journalled on the hub and on
# the node, and this script only owns the asking and the telling:
#
#   stop     worker_stop    — graceful /exit there; toasts the outcome
#   resume   worker_resume  — reopen a stopped one (a live row refuses, and says so);
#                             a closed one by its ID too (`wid:<fleet UUID>/<fid>`, the
#                             看台's 恢复 on another machine's 已收起 row) — no cache row:
#                             FLEET_REMOTE_ROW_NODE / _NAME name it in the outcome
#   reap     worker_reap    — the confirmed reap (the menu's confirm-before ran
#                             first, as for a local row) through fleet_hub_reap;
#                             toasts the node's dash-reap token as a local reap does
#   message  worker_message — the text from $FLEET_SIDEBAR_TEXT (the sidebar's
#                             input line asked for it, issue #1620), sent, the
#                             outcome toasted. The text never passes through a
#                             tmux command string, so it needs no quoting.
#                             Without it (a terminal): asks for the text, sends
#                             it, shows the outcome.
#   rename   worker_rename  — 改名… (issue #2358): the new name from
#                             $FLEET_SIDEBAR_TEXT (the sidebar's input line,
#                             pre-filled with the old one), sent; the node renames
#                             the window holding the worker's @fleet_id — the
#                             display name only, never the key. The outcome
#                             toasted; a refusal (machine lost, no grant, the
#                             session gone) says why. Without the text: asked.
#   reappol  worker_reap_policy — 改回收方式… (issue #2368): the policy from
#                             $FLEET_SIDEBAR_TEXT (a pick of the row menu's
#                             second menu, fleet-reap-policy.sh menu on a `wid:`
#                             row; `fleet reap`), else asked. Checked here with
#                             fleet_reap_policy.py first — a typo never goes out,
#                             and an `at:HH:MM` is resolved on THIS computer's
#                             clock, the person's — then sent; the node stamps
#                             @reap_policy through fleet-reap-policy.sh set. The
#                             outcome toasted; a refusal says why.
#   pin      worker_pin     — 置顶 / 取消置顶 (issue #3517): `on` / `off` from
#                             $FLEET_SIDEBAR_TEXT, else the opposite of the row's
#                             pin as the cache has it (field 30); the node sets
#                             @pin on the window holding the worker's @fleet_id.
#                             Toasted like a stop.
#   agent    worker_transfer — 换 Codex / 换 Claude (issue #4184): `claude` /
#                             `codex` from $FLEET_SIDEBAR_TEXT, else the other of
#                             the row's agent as the cache has it (field 7); the
#                             node checks the window still carries the worker's
#                             @fleet_id and runs fleet-transfer.sh there — its
#                             --dry-run refuses a mid-turn session, the agent it
#                             already runs, a target that cannot log in, with the
#                             reason; a plan that goes is dispatched. Toasted.
#   answer   worker_answer  — the same: $FLEET_SIDEBAR_TEXT, or asked — a
#                             permission prompt (`⊘`, needs=perm) takes y / n →
#                             yes / no; a question (`?`, needs=ask) the option
#                             number(s); then sends and waits for the node's
#                             verdict, refusal verbatim.
#
# The row's machine, name and what it needs come from the sidebar's own cache
# ($FLEET_C/global/remote_<sess>, fleet-hub-sessions.sh) — never the network.
# THE HUB SILENT (issue #1483, EPIC #1479 C4): with global/hub_ok older than
# FLEET_HUB_SESSIONS_STALE (fleet_status_hub_lost — the one rule the sidebar's
# rows and the bar read too) nothing is sent: a write now would only time out,
# so the toast — or the popup, for the two that take input — says 「入口失联
# Nm，稍后再试」 and that is all; the next round that stands lifts it. Enter on
# the row (the proxy window) is a direct ssh, not a hub write: untouched.
# Nothing here runs on a local row (an `@` id exits 0 at once), and nothing runs
# in a one-machine fleet: the menu offers these items on `wid:` rows only.
#
# FLEET_REMOTE_SAY=print (issue #3182, EPIC #3178 C4 — the 看台's Tab menu,
# bin/fleet_view.py's ACTIONS `far`): the outcome line goes to stdout instead of
# a toast, and the exit says how it went — 0 done (or accepted, the machine on
# it), 1 refused / failed / not sent / the hub silent; the hub's reason is the
# line, verbatim. Unset = the sidebar's toast and exit 0, byte for byte.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
[ -f "$BIN/../fleet.conf" ] && . "$BIN/../fleet.conf"
# shellcheck source=/dev/null
. "$BIN/fleet-lib.sh"
. "$BIN/fleet-ui-lang.sh"

action="${1:-}"; sess="${2:-}"; wid="${3:-}"; client="${4:-}"
case "$wid" in wid:*/*) ;; *) exit 0 ;; esac
[ -n "$sess" ] && [ -n "$action" ] || exit 0
fleet_load_conf "$sess" 2>/dev/null
worker_id="${wid#wid:}"

# the row, off the cache: node (col 2), name (8), needs (10)
row=$(LC_ALL=C awk -F $'\037' -v w="$wid" '$1 == w { print $2 "\037" $8 "\037" $10; exit }' \
      "$FLEET_C/global/remote_$sess" 2>/dev/null)
node="${row%%$'\037'*}"; rest="${row#*$'\037'}"
name="${rest%%$'\037'*}"; needs="${rest#*$'\037'}"
# a row the cache does not list (another machine's closed session, restored by
# its ID from the 看台 — fleet_view.py's far 恢复): the caller names it
[ -n "$node" ] || node=${FLEET_REMOTE_ROW_NODE:-?}
[ -n "$name" ] || name=${FLEET_REMOTE_ROW_NAME:-${worker_id##*/}}

PRINT=''; [ "${FLEET_REMOTE_SAY:-}" = print ] && PRINT=1
RC=0
toast() {
  if [ -n "$PRINT" ]; then printf '%s\n' "${1#fleet: }"; return 0; fi
  fleet_notice warn "${1#fleet: }" ${client:+--client "$client"} --source row-remote
}
WRITE="$BIN/fleet-hub-write.sh"

# outcome <record-json> <label> <tool> → one line for a human, in the UI language
outcome() {
  if [ "$3" = worker_transfer ]; then
    local FR_CONFIG_ERR FR_PREFS_ERR FR_TOOLS_BUSY
    FR_CONFIG_ERR=$(fleet_ui_t transfer_config_failed)
    FR_PREFS_ERR=$(fleet_ui_t transfer_prefs_failed)
    FR_TOOLS_BUSY=$(fleet_ui_t transfer_tools_busy)
    export FR_CONFIG_ERR FR_PREFS_ERR FR_TOOLS_BUSY
  fi
  printf '%s' "$1" | FR_LANG="$(fleet_ui_lang)" FR_WHAT="$2" FR_TOOL="$3" python3 -c '
import json, os, sys
zh = os.environ["FR_LANG"] == "zh"
what = os.environ["FR_WHAT"]
try:
    o = json.load(sys.stdin)
except ValueError:
    print(("%s：没发出去" if zh else "%s: not sent") % what); sys.exit(1)
if "error" in o and not o.get("operation_id"):
    e = o["error"] if isinstance(o["error"], dict) else {"message": str(o["error"])}
    print(("%s：入口拒绝 — %s%s" if zh else "%s: the hub refused — %s%s")
          % (what, (e.get("code", "") + ": ") if e.get("code") else "", e.get("message", "")))
    sys.exit(1)
st = o.get("status", "?")
res = o.get("result") if isinstance(o.get("result"), dict) else {}
err = res.get("error") if isinstance(res.get("error"), dict) else None
# worker_transfer returns when the detached job is queued. The target can
# still fail to bind and roll back to the original session.
if st == "succeeded" and os.environ["FR_TOOL"] == "worker_transfer":
    print(("%s：切换请求已提交，等待新 Agent 启动" if zh else "%s: switch requested, waiting for the new agent to start") % what)
elif st == "succeeded":
    how = res.get("how") or res.get("delivery") or ""
    print(("%s：已完成%s" if zh else "%s: done%s") % (what, (" · " + str(how)) if how else ""))
elif st == "failed":
    # The panel clips long lines. Put the actionable reason before the full
    # hub response, which includes both adapter and controller prefixes.
    reason = (err or {}).get("message") or ""
    if os.environ["FR_TOOL"] == "worker_transfer" and "target Codex config/read" in reason:
        key = "FR_PREFS_ERR" if "Failed to synchronize managed preferences" in reason else "FR_CONFIG_ERR"
        print(os.environ[key] + " · ", end="")
    elif os.environ["FR_TOOL"] == "worker_transfer" and "Claude background tools are not confirmed idle" in reason:
        print(os.environ["FR_TOOLS_BUSY"] + " · ", end="")
    print(("%s：被拒绝 — %s: %s" if zh else "%s: refused — %s: %s")
          % (what, (err or {}).get("code", "?"), (err or {}).get("message", "")))
elif st in ("accepted", "running", "pending"):
    print(("%s：入口已受理，那台机器处理中" if zh else "%s: accepted — the machine is on it") % what)
    sys.exit(0)
else:
    print(("%s：未确认（%s）— %s" if zh else "%s: unconfirmed (%s) — %s")
          % (what, st, (err or {}).get("message", "op=" + str(o.get("operation_id", "?")))))
sys.exit(0 if st == "succeeded" else 1)
'
}
# said <tool> <json> <wait> <what> — write it, tell the outcome, RC its verdict
said() {
  local rec out
  rec=$(write "$1" "$2" "$3")
  out=$(outcome "$rec" "$4" "$1") || RC=1
  tell "$out"
}

label() {  # the action's human name for the toast / popup title
  case "$1" in
    stop|resume|reap|message|answer|rename|reappol) fleet_ui_t "remote_label_${1}_fmt" "$name" "$node" ;;
  esac
}
# write <tool> <json> [wait] → the record on stdout (fleet-hub-write's), rc its rc
write() { bash "$WRITE" "$1" "$2" --wait "${3:-30}" --quiet 2>/dev/null; }
json_wid() { python3 -c 'import json,sys; d={"worker_id": sys.argv[1]}
if len(sys.argv) > 3 and sys.argv[2]: d[sys.argv[2]] = sys.argv[3]
print(json.dumps(d, ensure_ascii=False))' "$worker_id" "${1:-}" "${2:-}"; }

pause() { printf '\n%s' "$(fleet_ui_t remote_press_any)" >&2; read -r -n 1 -s _ 2>/dev/null || read -r _ 2>/dev/null || true; }
# The sidebar's input line already asked (issue #1620): no terminal here, so the
# outcome is a toast, never a «press any key».
LINE=''; [ -n "${FLEET_SIDEBAR_TEXT+x}" ] && LINE=1
tell() {   # <outcome> — shown where the asking happened
  if [ -n "$LINE" ]; then toast "fleet: $1"
  else printf '\n%s\n' "$1" >&2; pause; fi
}

# 入口失联 (#1483): refuse before asking anything, send nothing, say why.
# shellcheck disable=SC2034  # FLEET_STATUS_G is read by the lib sourced on the same line
FLEET_STATUS_G="$FLEET_C/global"; . "$BIN/fleet-status-lib.sh"
fleet_status_remote_head "$sess"; fleet_status_hub_ok "$FSR_TS"
if fleet_status_hub_lost "$(date +%s)"; then
  fleet_status_age "$FSH_AGE"
  case "$action" in
    message|answer|rename|reappol)
      if [ -n "$LINE" ]; then toast "fleet: $(fleet_ui_t remote_hub_lost_fmt "$FSA")"
      else printf '%s\n%s\n' "$(label "$action")" "$(fleet_ui_t remote_hub_lost_fmt "$FSA")" >&2; pause; fi ;;
    stop|resume|reap|pin|agent) toast "fleet: $(fleet_ui_t remote_hub_lost_fmt "$FSA")" ;;
  esac
  [ -n "$PRINT" ] && exit 1
  exit 0
fi

case "$action" in
  reap)
    # fleet_hub_reap (issue #1589): the node's own dash-reap token, reason and
    # exit — so the toast is the one a local row's reap shows, plus the machine.
    out=$(fleet_hub_reap "$worker_id" 90 2>&1)
    token=$(printf '%s\n' "$out" | grep -v '^reap: ' | tail -1)
    why=$(printf '%s\n' "$out" | sed -n 's/^reap: //p' | tail -1)
    case "$token" in
      reaped:full) msg=$(fleet_ui_t reap_done) ;;
      reaped:keep) msg=$(fleet_ui_t reap_kept) ;;
      skip:live)   msg=$(fleet_ui_t reap_live); RC=1 ;;
      skip:*)      msg=$(fleet_ui_t reap_skip_fmt "${token#skip:}"); RC=1 ;;
      refused:*|failed:*) msg=$(fleet_ui_t reap_refused_fmt "$token"); RC=1 ;;
      *)           msg=$(fleet_ui_t reap_none); RC=1 ;;
    esac
    # the panel shows the node's reason too (fleet_hub_reap's stderr is its why)
    [ -z "$PRINT" ] || [ "$RC" = 0 ] || [ -z "$why" ] || msg="$msg · $why"
    toast "$msg · $(label reap)"
    ;;
  pin)
    # a set, never a toggle on the wire: the opposite of what the cache says now
    how=${FLEET_SIDEBAR_TEXT:-}
    if [ "$how" != on ] && [ "$how" != off ]; then
      cur=$(LC_ALL=C awk -F $'\037' -v w="$wid" '$1 == w { print $30; exit }' "$FLEET_C/global/remote_$sess" 2>/dev/null)
      how=on; [ "$cur" = 1 ] && how=off
    fi
    LINE=1   # nothing to ask: toasted, as a stop is
    said worker_pin "$(json_wid pin "$how")" 30 "$(fleet_ui_t "remote_label_pin_${how}_fmt" "$name" "$node")"
    ;;
  agent)
    # the agent it continues in: named, else the other of what the cache says
    to=${FLEET_SIDEBAR_TEXT:-}
    if [ "$to" != claude ] && [ "$to" != codex ]; then
      cur=$(LC_ALL=C awk -F $'\037' -v w="$wid" '$1 == w { print $7; exit }' "$FLEET_C/global/remote_$sess" 2>/dev/null)
      to=codex; [ "$cur" = codex ] && to=claude
    fi
    LINE=1   # nothing to ask: toasted, as a stop is
    said worker_transfer "$(json_wid to "$to")" 60 "$(fleet_ui_t remote_label_agent_fmt "$name" "$to" "$node")"
    ;;
  stop|resume)
    tool=worker_$action
    said "$tool" "$(json_wid)" 30 "$(label "$action")"
    ;;
  message)
    # the text from the sidebar's line, else the keyboard — straight into the JSON
    if [ -n "$LINE" ]; then text=$FLEET_SIDEBAR_TEXT
    else
      printf '%s\n' "$(label message)" >&2
      printf '%s\n' "$(fleet_ui_t remote_message_hint)" >&2
      IFS= read -r -e text 2>/dev/null || text=''
    fi
    [ -n "${text// /}" ] || exit 0
    said worker_message "$(json_wid text "$text")" 30 "$(label message)"
    ;;
  rename)
    # the new name from the sidebar's line (pre-filled with the old one), else
    # the keyboard; unchanged or blank = nothing to do
    if [ -n "$LINE" ]; then nm=$FLEET_SIDEBAR_TEXT
    else
      printf '%s\n' "$(label rename)" >&2
      IFS= read -r -e nm 2>/dev/null || nm=''
    fi
    [ -n "${nm// /}" ] && [ "$nm" != "$name" ] || exit 0
    said worker_rename "$(json_wid name "$nm")" 30 "$(label rename)"
    ;;
  reappol)
    if [ -n "$LINE" ]; then pol=$FLEET_SIDEBAR_TEXT
    else
      printf '%s\n%s\n' "$(label reappol)" "$(fleet_ui_t remote_reappol_hint)" >&2
      IFS= read -r -e pol 2>/dev/null || pol=''
    fi
    pol=${pol// /}
    [ -n "$pol" ] || exit 0
    canon=$(python3 "$BIN/fleet_reap_policy.py" norm "$pol" 2>/dev/null) || canon=''
    if [ -z "$canon" ]; then
      tell "$(fleet_ui_t remote_reappol_bad_fmt "$(label reappol)" "$pol")"; [ -n "$PRINT" ] && exit 2; exit 0
    fi
    said worker_reap_policy "$(json_wid policy "$canon")" 30 "$(label reappol)"
    ;;
  answer)
    ans=''
    if [ -n "$LINE" ]; then
      ans=$FLEET_SIDEBAR_TEXT
      case "$ans" in y|Y|yes) ans=yes ;; n|N|no) ans=no ;; esac
      case "$needs:$ans" in perm:yes|perm:no|perm:) ;; perm:*) ans='' ;; esac
    else
    printf '%s\n' "$(label answer)" >&2
    case "$needs" in
      perm)
        printf '%s\n' "$(fleet_ui_t remote_perm_prompt)" >&2
        read -r -n 1 -s k 2>/dev/null || k=''
        case "$k" in y|Y) ans=yes ;; n|N) ans=no ;; *) exit 0 ;; esac ;;
      *)
        # a question (needs=ask), or an unknown red row: the option number(s),
        # or y / n when it turns out to be a permission prompt after all
        printf '%s\n' "$(fleet_ui_t remote_pick_prompt)" >&2
        IFS= read -r -e ans 2>/dev/null || ans=''
        case "$ans" in y|Y|yes) ans=yes ;; n|N|no) ans=no ;; esac ;;
    esac
    fi
    [ -n "$ans" ] || exit 0
    [ -n "$LINE" ] || printf '%s\n' "$(fleet_ui_t remote_sending)" >&2
    said worker_answer "$(json_wid answer "$ans")" 90 "$(label answer)"
    ;;
  *) exit 0 ;;
esac
[ -n "$PRINT" ] && exit "$RC"
exit 0
