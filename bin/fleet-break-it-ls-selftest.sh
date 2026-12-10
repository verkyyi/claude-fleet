#!/bin/bash
# fleet-break-it-ls-selftest.sh — the docs/dev/BREAK-IT.md rows of a `fleet ls`
# that does not match the real session windows (task T1669): another machine's
# row joined to the hub's list by its title instead of its key (no ID / task /
# code), a 看台 panel window listed as a session, and an ID record whose window
# stayed where the session started. Each drill builds the break in a sandbox
# (a fake hub cache, an isolated tmux socket, a ledger and a fake hub) and passes
# when the one reader answers right. Runner and timing helpers are
# bin/fleet-break-it-cred-selftest.sh's (BREAK_CRED_LIB=1);
# bin/fleet-break-it-selftest.sh's lockstep lint reads the drill names here too.
#
#   ls-far-row-no-id      bin/fleet-session-cli.py (own_ids · wid_idents · alias_match)
#   ls-panel-as-session   bin/tmux-dashboard-rows.sh (WFMT's name field · rows_snap_v)
#   id-window-stale       bin/fleet_id.py (note_window · push_window), the hub's
#                         `window` event (tokenledger/hub/store/fleet_ids.go)
#   selftest-hand-run-live-conf  bin/selftest-lib.sh (_st_live_conf) · bin/run-selftests.sh
#                         (FLEET_SELFTEST_RUN) — task T1692
# shellcheck disable=SC2034  # CAP / SECS / WHY / WHAT are read by the sourced runner
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=fleet-break-it-cred-selftest.sh
BREAK_CRED_LIB=1 . "$BIN/fleet-break-it-cred-selftest.sh"

drill_ls_far_row_no_id() {
  CAP=10
  local d="$WORK/lsfar" t0 got
  mkdir -p "$d"
  t0=$(now)
  got=$(BIN="$BIN" G="$d" python3 - <<'PY' 2>&1
import importlib.util, os, sys
from unittest.mock import patch
BIN = os.environ["BIN"]; G = os.environ["G"]; sys.path.insert(0, BIN)
os.environ["FLEET_SESSION_CLI_CACHE"] = os.path.join(G, "remote_fleet")
open(os.environ["FLEET_SESSION_CLI_CACHE"], "w").write("")
import fleet_view as v
spec = importlib.util.spec_from_file_location("cli", os.path.join(BIN, "fleet-session-cli.py"))
cli = importlib.util.module_from_spec(spec); spec.loader.exec_module(cli)
U, F = "42f8e358-7cc0-5856-a353-8983a4b4c9a1", "174e10b2-2cd6-4d15-b221-9ea211f3eedd"
open(os.path.join(G, "wid_ids"), "w").write("%s/acme-app:scratch-89\t%s\n" % (U, F))
rs = [dict(key="wid:%s/acme-app:scratch-89" % U, name="任务：整机归属防线 + …", title="任务：整机归属防线 + …", node="mac-b")]
cli.own_ids(rs)
e = dict(fid=F, worker_id=U + "/" + F, text="整机归属防线", name="整机归属防线", task="T1666", code="C02T", board=F)
with patch.object(v, "board_read", return_value={"rows": []}), \
     patch.object(v, "board_apply", return_value=({g: [] for g in v.GROUPS}, [e])):
    r = cli.pending_rows(rs)[0]
print(r["fleet_id"], r.get("task"), r.get("code"))
PY
)
  SECS=$(since "$t0")
  [ "$got" = "174e10b2-2cd6-4d15-b221-9ea211f3eedd T1666 C02T" ] \
    || { WHY="another machine's row did not join its hub entry by key: [$got]"; return 1; }
  WHAT="别的机器的会话按 wid_ids 配对的 ID 对上 hub 的记录：标题不同也带上 ID · T<n> · 代号"
}

drill_ls_panel_as_session() {
  CAP=15
  local s="brkls$$" g="$WORK/.claude-dash/global" cd="$WORK/lsconf" t0 sock pw names tm
  tm=$(command -v tmux) || { SECS=0; WHAT="没有 tmux：跳过"; return 0; }
  # the drill's own conf dir — never the ambient one (a hand run once left this
  # fleet in the login's live ~/.config/claude-fleet and took the machine out)
  mkdir -p "$g" "$cd/fleets/$s"
  printf 'FLEET_REPO=acme/app\n' > "$cd/fleets/$s/conf"
  "$tm" -L "$s" -f /dev/null new-session -d -s "$s" -n home 'sleep 60' || { WHY="no isolated tmux server"; return 1; }
  pw=$("$tm" -L "$s" new-window -d -P -F '#{window_id}' -t "=$s:" -n '@mac-b' 'sleep 60')
  "$tm" -L "$s" set-option -w -t "$pw" @fleet_role panel
  "$tm" -L "$s" set-option -w -t "$pw" @peer mac-b@me
  "$tm" -L "$s" new-window -d -t "=$s:" -n 'work' 'sleep 60'
  sock=$("$tm" -L "$s" display-message -p '#{socket_path}')
  t0=$(now)
  names=$(TMPDIR="$WORK" TMUX="$sock,0,0" FLEET_CONF_DIR="$cd" FLEET_SESSION=$s bash "$BIN/tmux-dashboard-rows.sh" --rows 2>/dev/null \
          | LC_ALL=C awk -F$'\x1f' 'NF > 4 {print $4}' | sed 's/ *$//' | sort | tr '\n' ' ')
  SECS=$(since "$t0")
  "$tm" -L "$s" kill-server 2>/dev/null
  [ "$names" = "work " ] || { WHY="the rows were [$names], want only [work] — the panel was listed as a session"; return 1; }
  WHAT="看台的面板窗口（@fleet_role panel）不是会话：列表只列真的会话窗口"
}

drill_id_window_stale() {
  CAP=10
  local t0 got
  t0=$(now)
  got=$(BIN="$BIN" FLEET_CONF_DIR="$WORK/lsid" FLEET_ID_PUSH=0 python3 - <<'PY' 2>&1
import importlib.util, os, sys
BIN = os.environ["BIN"]; sys.path.insert(0, BIN)
spec = importlib.util.spec_from_file_location("fi", os.path.join(BIN, "fleet_id.py"))
fi = importlib.util.module_from_spec(spec); spec.loader.exec_module(fi)
F = "0a0b0c0d-1111-4222-8333-444444444444"
fi.open_id(F, {"agent": "claude", "window": "@5600", "title": "restored"})
sent = []
def call(method, path, body=None):
    if path.endswith("/capabilities"):
        return 200, {"named": True, "window": True}
    if method == "POST" and path == "/v1/node/ids":
        sent.extend(body["events"])
        return 200, {"seq": body["events"][-1]["seq"]}
    return 200, {"ids": []}
os.environ["FLEET_ID_WINDOWS"] = "%s\tfleet\t@3\n" % F     # the restore's new server: @5600 is @3 now
fi.push([F], call=call)
print(fi.fold(fi.read(F))["opened"].get("window"), ",".join(e["window"] for e in sent if e.get("ev") == "window"))
PY
)
  SECS=$(since "$t0")
  [ "$got" = "@3 @3" ] || { WHY="the record still names the old window (ledger · sent to the hub): [$got]"; return 1; }
  WHAT="会话换了窗口：下一次 push 记一条 window、发给 hub，记录的窗口跟着会话走"
}

drill_selftest_hand_run_live_conf() {
  CAP=5
  local d="$WORK/handrun" t0 out rc n
  mkdir -p "$d/home/.config/claude-fleet/fleets/fleet" "$d/bin"
  cp "$BIN/selftest-lib.sh" "$d/bin/"
  printf '%s\n' '#!/bin/sh' 'BIN="$(cd "$(dirname "$0")" && pwd)"' '. "$BIN/selftest-lib.sh"' \
    'mkdir -p "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/fleets/brkhand$$"' > "$d/bin/zz-hand-selftest.sh"
  t0=$(now)
  out=$(env -u FLEET_SELFTEST_RUN -u FLEET_SELFTEST_DIRECT HOME="$d/home" FLEET_CONF_DIR="$d/home/.config/claude-fleet" \
        sh "$d/bin/zz-hand-selftest.sh" 2>&1); rc=$?
  SECS=$(since "$t0")
  n=$(find "$d/home/.config/claude-fleet/fleets" -mindepth 1 -maxdepth 1 -name 'brkhand*' | wc -l | tr -d ' ')
  [ "$rc:$n" = "2:0" ] || { WHY="a test run by hand against the login's live conf dir ran (rc $rc, $n fleet dirs written): [$out]"; return 1; }
  WHAT="不经 run-selftests.sh 手跑的自测，碰上本登录的真实配置目录就拒跑（exit 2），一个目录也不写"
}

cred_run_drills "$0"
