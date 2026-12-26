#!/usr/bin/env bash
# fleet-ls-truth-selftest.sh — `fleet ls` lists every real session window once and
# nothing else, each row with its own ID / task / code / window (task T1669).
#
#   A  another machine's row joins the hub's list by its KEY: the hub cache names
#      it by its worker_id's key alias (`<fleet UUID>/<slug>:scratch-N`), the hub's
#      list by its identity — the pair `wid_ids` (fleet-hub-sessions.sh) is the
#      join, so a row whose cache title is not the list's title (a task line, a
#      rename, a clip) still gets its ID, T<n> and code. The title prefix is the
#      last resort, and it never guesses: two rows under one entry, or two
#      entries over one row, or a row already joined by its ID ⇒ no join.
#      (bin/fleet-session-cli.py own_ids / pending_rows / alias_match)
#   B  a window is a session by its @fleet_role, never its name: a panel
#      (`@mac-b`, another machine's 看台 window) and a renamed home are no row of
#      `tmux-dashboard-rows.sh --rows` nor of `fleet ls`; a stamped worker is, an
#      unstamped window keeps the name rule. `ls --json`'s `window` is the row's
#      own window (C6: another machine's, its hub record's). Isolated tmux socket.
#   C  the record's window follows the session: a ledger opened in @5 whose
#      session now lives in @9 gets ONE `window` event on the next push (none
#      when it already says @9), the hub is sent it, and `fold` reads @9. A hub
#      that does not say `window` in its capabilities is never re-sent one; a
#      hub that does, whose cached record still names the old window, is.
#      (bin/fleet_id.py note_window / push)
#   D  this machine's own COLD PARKS (bin/fleet_park_cold.py: parked, no window)
#      are rows of its own `fleet ls`, the rows every other machine lists: the
#      hub cache's local=1 row with no window whose cold record is on disk, once,
#      under the key `wid:<fleet UUID>/<ID>` and in the same group — found by
#      `fleet show <code | ID | key>`. Never twice (a live window of that ID is
#      the row), never an archived one on the open list, never one whose cold
#      record is gone (reaped, closed, woken); the panel's own read of the
#      producer (no FLEET_ROWS_COLD) is what it was. Isolated tmux socket.
#
# Drives: bin/fleet-session-cli.py, bin/tmux-dashboard-rows.sh, bin/fleet_id.py,
# bin/fleet_view.py, bin/fleet-quickopen.py. tmux only on an isolated socket.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_need python3
st_tally count miss
REAL_TMUX=$(command -v tmux || true)
WORK="$(mktemp -d "${TMPDIR:-/tmp}/lstruth-selftest.XXXXXX")" || exit 2
S="lstruth$$"; D="lscold$$"
cleanup() { [ -n "$REAL_TMUX" ] && { "$REAL_TMUX" -L "$S" kill-server; "$REAL_TMUX" -L "$D" kill-server; } 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT INT TERM
unset CCQUOTA_FLEET CCQUOTA_HUB_URL CCQUOTA_VIEWER_TOKEN FLEET_HUB_SESSIONS_CMD FLEET_NODE_ALIASES \
      FLEET_HUB_SESSIONS_USER FLEET_HUB_SESSIONS_STALE FLEET_DASH_ORDER TMUX TMUX_PANE FLEET_HUB_URL \
      FLEET_SIDEBAR_SOURCE XDG_CONFIG_HOME FLEET_ID_HUB_POST FLEET_ID_WINDOWS FLEET_GATE_DIR FLEET_ROWS_COLD
export TMPDIR="$WORK" FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/conf" FLEET_UI_LANG=zh FLEET_ID_PUSH=0

# ============================================================================
# A. another machine's rows join the hub's list by their key
# ============================================================================
mkdir -p "$WORK/g"
out=$(BIN="$BIN" G="$WORK/g" python3 - <<'PY'
import importlib.util, os, sys
from unittest.mock import patch
BIN = os.environ["BIN"]; G = os.environ["G"]
sys.path.insert(0, BIN)
os.environ["FLEET_SESSION_CLI_CACHE"] = os.path.join(G, "remote_fleet")
import fleet_view as v
spec = importlib.util.spec_from_file_location("cli", os.path.join(BIN, "fleet-session-cli.py"))
cli = importlib.util.module_from_spec(spec); spec.loader.exec_module(cli)
U = "42f8e358-7cc0-5856-a353-8983a4b4c9a1"
F1, F2, F3, F4 = ("174e10b2-2cd6-4d15-b221-9ea211f3eed%d" % i for i in (1, 2, 3, 4))
open(os.path.join(G, "wid_ids"), "w").write("%s/acme-app:scratch-89\t%s\n" % (U, F1))
open(os.environ["FLEET_SESSION_CLI_CACHE"], "w").write("")
def row(n, title):
    k = "wid:%s/acme-app:scratch-%d" % (U, n)
    return dict(key=k, name=title, title=title, node="mac-b", state="parked")
rs = [row(89, "任务：整机归属防线 + 把 hub 迁移…"),   # the cache's title is the task line
      row(55, "修 5788…"), row(56, "修 5788…"),     # two rows, one prefix
      row(70, "部署 A…")]                          # one row, two entries over it
cli.own_ids(rs)
print("A1 fid", rs[0]["fleet_id"])
def entry(fid, title, task, code):
    return dict(fid=fid, worker_id=U + "/" + fid, text=title, name=title, task=task, code=code, board=fid)
board_rows = [entry(F1, "整机归属防线", "T1666", "C02T"),
              entry(F2, "修 5788 孤儿客户端", "T1600", "AAAA"),
              entry(F3, "部署 A 线", "T1701", "BBBB"), entry(F4, "部署 A 面", "T1702", "CCCC")]
with patch.object(v, "board_read", return_value={"rows": []}), \
     patch.object(v, "board_apply", return_value=({g: [] for g in v.GROUPS}, board_rows)):
    got = cli.pending_rows(rs)
by = {r["key"].rsplit("-", 1)[1]: r for r in got}
print("A1 join", by["89"].get("task"), by["89"].get("code"), by["89"]["fleet_id"])
print("A2 same-prefix rows", by["55"].get("task") or "-", by["56"].get("task") or "-")
print("A3 two entries one row", by["70"].get("task") or "-")
# a row its ID already joined is never claimed again by a title
rs2 = [dict(row(89, "整机归属防线"), fleet_id=F1, worker_id=U + "/acme-app:scratch-89")]
with patch.object(v, "board_read", return_value={"rows": []}), \
     patch.object(v, "board_apply", return_value=({g: [] for g in v.GROUPS},
                                                  [entry(F1, "整机归属防线", "T1666", "C02T"),
                                                   entry(F2, "整机归属防线（续）", "T1999", "ZZZZ")])):
    got2 = cli.pending_rows(rs2)
print("A4 claimed once", got2[0].get("task"), got2[0].get("code"))
PY
)
st_eq "A1: the wid_ids pair is the row's identity, not its key alias" \
  "A1 fid 174e10b2-2cd6-4d15-b221-9ea211f3eed1" "$(printf '%s\n' "$out" | grep '^A1 fid')"
st_eq "A1: …so the hub's entry joins it although the titles differ (ID · task · code)" \
  "A1 join T1666 C02T 174e10b2-2cd6-4d15-b221-9ea211f3eed1" "$(printf '%s\n' "$out" | grep '^A1 join')"
st_eq "A2: two rows under one title prefix — neither is picked" \
  "A2 same-prefix rows - -" "$(printf '%s\n' "$out" | grep '^A2')"
st_eq "A3: two entries over one row — neither claims it" \
  "A3 two entries one row -" "$(printf '%s\n' "$out" | grep '^A3')"
st_eq "A4: a row joined by its ID is not re-claimed by a title" \
  "A4 claimed once T1666 C02T" "$(printf '%s\n' "$out" | grep '^A4')"

# ============================================================================
# B. a panel window is no session — by @fleet_role, never by name
# ============================================================================
if [ -n "$REAL_TMUX" ]; then
  G="$WORK/.claude-dash/global"
  mkdir -p "$G" "$WORK/conf/fleets/$S"
  printf 'FLEET_REPO=acme/app\n' > "$WORK/conf/fleets/$S/conf"
  printf '%s\tacme-app\tacme/app\n' "$S" > "$G/sessmap"
  T() { "$REAL_TMUX" -L "$S" "$@"; }
  T -f /dev/null new-session -d -s "$S" -n home 'sleep 600' || st_fail "B: could not start the isolated server"
  T set-option -w -t "=$S:home" @fleet_role home
  PW=$(T new-window -d -P -F '#{window_id}' -t "=$S:" -n '@mac-b' 'sleep 600')   # `@mac-b` is no target: by id
  T set-option -w -t "$PW" @fleet_role panel
  T set-option -w -t "$PW" @peer mac-b@alice
  T new-window -d -t "=$S:" -n 'my-desk' 'sleep 600'        # a home the person renamed
  T set-option -w -t "=$S:my-desk" @fleet_role home
  T new-window -d -t "=$S:" -n 'fix-it' 'sleep 600'
  T set-option -w -t "=$S:fix-it" @fleet_role worker
  T set-option -w -t "=$S:fix-it" @fleet_id 0f0f0f0f-1111-4222-8333-444444444444
  T new-window -d -t "=$S:" -n 'old-one' 'sleep 600'       # unstamped: the name rule, as before
  SOCK=$(T display-message -p '#{socket_path}')
  strip() { LC_ALL=C sed -e $'s/\x1b\\[[0-9;]*m//g'; }
  names=$(TMUX="$SOCK,0,0" FLEET_SESSION=$S bash "$BIN/tmux-dashboard-rows.sh" --rows 2>"$WORK/err" | strip \
          | LC_ALL=C awk -F$'\x1f' 'NF > 4 && $1 !~ /^hdr/ {print $4}' | sed 's/ *$//' | sort | tr '\n' ' ')
  st_eq "B1: --rows lists the sessions only — no panel, no renamed home" "fix-it old-one " "$names"
  keys=$(FLEET_SESSION=$S FLEET_SESSION_CLI_CACHE="" PATH="$(dirname "$REAL_TMUX"):$PATH" \
         python3 "$BIN/fleet-session-cli.py" ls --json 2>>"$WORK/err" \
         | python3 -c 'import json,sys; print(" ".join(sorted(r["name"] for r in json.load(sys.stdin))))')
  st_eq "B2: fleet ls --json: one row per session window" "fix-it old-one" "$keys"
  wins=$(FLEET_SESSION=$S FLEET_SESSION_CLI_CACHE="" PATH="$(dirname "$REAL_TMUX"):$PATH" \
         python3 "$BIN/fleet-session-cli.py" ls --json 2>>"$WORK/err" \
         | python3 -c 'import json,sys; print(" ".join(sorted("%s=%s" % (r["name"], r["window"] == r["key"]) for r in json.load(sys.stdin))))')
  st_eq "B3: each local row's window is its own window id" "fix-it=True old-one=True" "$wins"
else
  echo 'fleet-ls-truth selftest: tmux absent — leg B skipped'
fi

# ============================================================================
# C. the record's window follows the session
# ============================================================================
out=$(BIN="$BIN" python3 - <<'PY'
import importlib.util, json, os, sys
BIN = os.environ["BIN"]; sys.path.insert(0, BIN)
spec = importlib.util.spec_from_file_location("fi", os.path.join(BIN, "fleet_id.py"))
fi = importlib.util.module_from_spec(spec); spec.loader.exec_module(fi)
F = "0a0b0c0d-1111-4222-8333-444444444444"
fi.open_id(F, {"agent": "claude", "window": "@5", "title": "moved"})
sent = []
def hub(window_cap):
    def call(method, path, body=None):
        if path.endswith("/capabilities"):
            return 200, {"named": True, "window": window_cap}
        if method == "POST" and path == "/v1/node/ids":
            sent.extend(body["events"])
            return 200, {"seq": body["events"][-1]["seq"], "short": ""}
        return 200, {"ids": []}
    return call
os.environ["FLEET_ID_WINDOWS"] = "%s\tfleet\t@9\n" % F
fi.push([F], call=hub(True))
wins = [e.get("window") for e in sent if e.get("ev") == "window"]
print("C1", ",".join(wins) or "-", fi.fold(fi.read(F))["opened"].get("window"))
n = len(fi.read(F))
fi.push([F], call=hub(True))
print("C2", len(fi.read(F)) - n)
# the hub's cached record still names @5 (an older hub took the event and ignored it)
os.makedirs(fi.cache_dir(), exist_ok=True)
json.dump({"id": F, "window": "@5"}, open(fi.cache_path(F), "w"))
n = len(fi.read(F))
fi.push([F], call=hub(False))
print("C3", len(fi.read(F)) - n)
fi.push([F], call=hub(True))
print("C4", len(fi.read(F)) - n, fi.read(F)[-1].get("ev"), fi.read(F)[-1].get("window"))
# a window that is not a tmux window id, or no ledger: nothing written
print("C5", fi.note_window(F, "bogus"), fi.note_window("0a0b0c0d-1111-4222-8333-999999999999", "@3"))
PY
)
out6=$(BIN="$BIN" python3 - <<'PY'
import importlib.util, json, os, sys
BIN = os.environ["BIN"]; sys.path.insert(0, BIN)
spec = importlib.util.spec_from_file_location("cli", os.path.join(BIN, "fleet-session-cli.py"))
cli = importlib.util.module_from_spec(spec); spec.loader.exec_module(cli)
spec = importlib.util.spec_from_file_location("fi", os.path.join(BIN, "fleet_id.py"))
fi = importlib.util.module_from_spec(spec); spec.loader.exec_module(fi)
F = "0a0b0c0d-1111-4222-8333-555555555555"
os.makedirs(fi.cache_dir(), exist_ok=True)
json.dump({"id": F, "window": "@95"}, open(fi.cache_path(F), "w"))
F2 = "0a0b0c0d-1111-4222-8333-666666666666"
g = os.path.join(os.environ["TMPDIR"], "c6"); os.makedirs(g, exist_ok=True)
os.environ["FLEET_SESSION_CLI_CACHE"] = os.path.join(g, "remote_fleet")
json.dump({"id": F2, "window": "@1630"}, open(fi.cache_path(F2), "w"))
json.dump({"sessions": [{"worker": {"identity": F2, "window_id": "@4"}}]}, open(os.path.join(g, "hubsess.body"), "w"))
print("C6", cli.row_window({"key": "@7"}), cli.row_window({"key": "wid:u/k", "fleet_id": F}),
      cli.row_window({"key": "wid:u/k2", "fleet_id": "acme:scratch-1"}) or "-",
      cli.row_window({"key": "wid:u/k3", "fleet_id": F2}))
PY
)
st_eq "C6: ls --json's window — the key here; another machine's: its inventory's this beat, else its record's" "C6 @7 @95 - @4" "$out6"
st_eq "C1: the push writes and sends ONE window event; the ledger reads @9" "C1 @9 @9" "$(printf '%s\n' "$out" | grep '^C1')"
st_eq "C2: the window already right — nothing written" "C2 0" "$(printf '%s\n' "$out" | grep '^C2')"
st_eq "C3: a hub without the capability is not re-sent one" "C3 0" "$(printf '%s\n' "$out" | grep '^C3')"
st_eq "C4: a hub that has it, whose record is stale, is" "C4 1 window @9" "$(printf '%s\n' "$out" | grep '^C4')"
st_eq "C5: no window id / no ledger — nothing" "C5 None None" "$(printf '%s\n' "$out" | grep '^C5')"

# ============================================================================
# D. this machine's own cold parks are rows of its own list
# ============================================================================
if [ -n "$REAL_TMUX" ]; then
  G="$WORK/.claude-dash/global"
  U="42f8e358-7cc0-5856-a353-8983a4b4c9a1"; U2="77f8e358-7cc0-5856-a353-8983a4b4c9a2"
  FL="d0000000-1111-4222-8333-000000000001"   # a session with a window
  FC="d0000000-1111-4222-8333-000000000002"   # cold park, no repo — the row that was missing
  FA="d0000000-1111-4222-8333-000000000003"   # cold park, archived
  FR="d0000000-1111-4222-8333-000000000004"   # no window and no cold record: reaped
  FW="d0000000-1111-4222-8333-000000000005"   # being woken: a window AND a cold record
  FB="d0000000-1111-4222-8333-000000000006"   # another machine's cold park
  mkdir -p "$G" "$WORK/conf/fleets/$D" "$WORK/main" "$WORK/main2"
  printf 'CCQUOTA_FLEET=1\n' > "$WORK/conf/fleets/$D/conf"
  printf '%s\n' "$U" > "$WORK/conf/fleets/$D/identity"
  fx_repo "$WORK/conf" "$D" acme/app FLEET_MAIN="$WORK/main"     # two hosted repos: the list has headings,
  fx_repo "$WORK/conf" "$D" acme/web FLEET_MAIN="$WORK/main2"    # and a no-repo session its own group
  for f in "$FC" "$FA" "$FW"; do
    mkdir -p "$WORK/conf/session-gate/$f"
    printf '{"v": 1, "fid": "%s", "session": "%s"}\n' "$f" "$D" > "$WORK/conf/session-gate/$f/cold.json"
  done
  mkdir -p "$WORK/conf/session-gate/$FR"      # its gate directory outlives it; no cold.json
  T() { "$REAL_TMUX" -L "$D" "$@"; }
  T -f /dev/null new-session -d -s "$D" -n home 'sleep 600' || st_fail "D: could not start the isolated server"
  T set-option -w -t "=$D:home" @fleet_role home
  for nf in "live-one $FL" "waking $FW"; do
    T new-window -d -t "=$D:" -n "${nf% *}" 'sleep 600'
    T set-option -w -t "=$D:${nf% *}" @fleet_role worker
    T set-option -w -t "=$D:${nf% *}" @fleet_id "${nf#* }"
    T set-option -w -t "=$D:${nf% *}" @norepo 1
  done
  SOCK=$(T display-message -p '#{socket_path}')
  NOWS=$(date +%s)
  # the hub's session cache as fleet-hub-sessions.sh writes it: this machine's
  # rows local=1 (field 11) with the window that holds each (field 12; a keyless
  # window's and a cold park's are both empty)
  crow() { printf 'wid:%s\037%s\037online\037\037\037%s\037claude\037%s\037\037\037%s\037%s\037hub\037\037%s\037\n' "$1" "$2" "$3" "$4" "$5" "$6" "$NOWS"; }
  { printf '#ts\037%s\n#me\037mac-a\n#node\037mac-b\037online\0371\037%s\037hub\n' "$NOWS" "$NOWS"
    crow "$U/$FL" mac-a idle live-one 1 ''
    crow "$U/$FC" mac-a parked cold-one 1 ''
    crow "$U/$FA" mac-a parked cold-archived 1 ''
    crow "$U/$FR" mac-a parked reaped-one 1 ''
    crow "$U/$FW" mac-a parked waking 1 ''
    crow "$U2/$FB" mac-b parked far-one 0 ''
  } > "$G/remote_$D"
  printf '%s\n' "$NOWS" > "$G/hub_ok"
  U="$U" U2="$U2" FC="$FC" FA="$FA" FR="$FR" FB="$FB" python3 - > "$G/hubsess.body" <<'PY'
import json, os
e = os.environ
def row(fid, title, code, uuid, machine, **kw):
    return dict(dict(id=fid, group="queue", tag="session_parked", state="parked", title=title, code=code,
                     worker_id=uuid + "/" + fid, machine=machine, login="me"), **kw)
print(json.dumps({"sessions": [], "board": {"rows": [
    row(e["FC"], "cold-one", "CD7K", e["U"], "mac-a"),
    row(e["FA"], "cold-archived", "AR7K", e["U"], "mac-a", archived=True),
    row(e["FR"], "reaped-one", "RP7K", e["U"], "mac-a", group="gone", tag="ended", state="gone"),
    row(e["FB"], "far-one", "FB7K", e["U2"], "mac-b")]}}))
PY
  strip() { LC_ALL=C sed -e $'s/\x1b\\[[0-9;]*m//g'; }
  # the panel's read (no FLEET_ROWS_COLD): a local row is its tmux line and
  # nothing else, as before — a cold park's entry there is the hub list's
  keys=$(TMUX="$SOCK,0,0" FLEET_SESSION=$D bash "$BIN/tmux-dashboard-rows.sh" --rows 2>>"$WORK/err" | strip \
         | LC_ALL=C awk -F$'\x1f' 'NF > 4 && $1 !~ /^hdr/ {print $4}' | sed 's/ *$//' | sort | tr '\n' ' ')
  st_eq "D1: the panel's --rows is what it was: the windows and the other machines' rows" "far-one live-one waking " "$keys"
  CLI() { FLEET_SESSION=$D FLEET_SESSION_CLI_REFRESH=true PATH="$(dirname "$REAL_TMUX"):$PATH" \
            python3 "$BIN/fleet-session-cli.py" "$@" 2>>"$WORK/err"; }
  CLI ls --all --json > "$WORK/d-all.json"
  CLI ls --archived --json > "$WORK/d-arch.json"
  got=$(FC="$FC" U="$U" python3 - "$WORK/d-all.json" "$WORK/d-arch.json" <<'PY'
import json, os, sys
rs, arch = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
print("D2 names", " ".join(sorted(r["name"] for r in rs)))
c = [r for r in rs if r["fleet_id"] == os.environ["FC"]]
far = next((r for r in rs if r["name"] == "far-one"), {})
print("D3 cold", len(c), c and (c[0]["key"] == "wid:%s/%s" % (os.environ["U"], os.environ["FC"])), c and c[0]["node"],
      c and c[0]["state"], c and c[0]["code"], c and c[0]["worker_id"] == c[0]["key"][4:],
      bool(c and c[0]["group"]) and c[0]["group"] == far.get("group"))
w = [r for r in rs if r["name"] == "waking"]
print("D4 waking", len(w), w and w[0]["key"].startswith("@"))
print("D5 archived", sorted(r["name"] for r in arch), sum(1 for r in arch if r["name"] == "cold-archived"))
PY
)
  st_eq "D2: ls --all — the cold park of this machine is listed; not the archived one, not the reaped one" \
    "D2 names cold-one far-one live-one waking" "$(printf '%s\n' "$got" | grep '^D2')"
  st_eq "D3: …once, as every other machine lists it: key wid:<fleet>/<ID>, machine, parked, code, the same group" \
    "D3 cold 1 True mac-a parked CD7K True True" "$(printf '%s\n' "$got" | grep '^D3')"
  st_eq "D4: a session with a live window is its window's row only (a cold record still on disk)" \
    "D4 waking 1 True" "$(printf '%s\n' "$got" | grep '^D4')"
  st_eq "D5: the archived cold park is on --archived, once" \
    "D5 archived ['cold-archived'] 1" "$(printf '%s\n' "$got" | grep '^D5')"
  show() { local rc; CLI show "$1" > "$WORK/d-show"; rc=$?; printf '%s %s' "$rc" "$(grep -c "wid:$U/$FC" "$WORK/d-show")"; }
  st_eq "D6: fleet show <code> finds it here" "0 1" "$(show CD7K)"
  st_eq "D6: fleet show <ID> finds it here" "0 1" "$(show "$FC")"
  st_eq "D6: fleet show <key> finds it here" "0 1" "$(show "wid:$U/$FC")"
  st_eq "D7: the reaped one is no session (exit 3)" "3 0" "$(show "$FR")"
  # the cold record gone (woken, closed): the row goes with it — the cache alone never lists one
  rm -f "$WORK/conf/session-gate/$FC/cold.json"
  st_eq "D8: no cold record ⇒ no row, whatever the cache still says" "3 0" "$(show CD7K)"
else
  echo 'fleet-ls-truth selftest: tmux absent — leg D skipped'
fi

[ "$FAIL" = 0 ] || { echo "selftest FAIL: fleet-ls-truth ($FAIL of $CHECKS)"; exit 1; }
printf 'selftest PASS: fleet-ls-truth — every row one real session, its ID / task / code / window (%s checks)\n' "$CHECKS"
exit 0
