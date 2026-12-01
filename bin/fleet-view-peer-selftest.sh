#!/bin/bash
# fleet-view-peer-selftest.sh — another machine's session as near as this one's
# (issue #2751, EPIC #2999 C4, 共同约定 8): the 看台's peer windows
# (bin/fleet_view.py go_far / view-peers), their pane (bin/fleet-peerlink.py pane)
# and the far end's bare 看台 + `select` fast path (bin/fleet-remote-view.sh).
#
# Three machines on isolated sockets (bin/fleet-view-peer-rig.sh): home (the thin
# client's home, with the real C5 keeper), far1 and far2; a fake ssh whose masters
# serve a socket and whose channels run on the far machine's own tmux server.
#   A. warm     — the 看台 attaches: a window per other machine is already there
#                 (panel, @peer, @peer_view) and drawn — its pane attached to the far
#                 看台 `v1-via-home`, which is bare (status off, no key table) and
#                 opens no peer windows or links of its own
#   B. go       — go to a far session: the far 看台 switches over ONE channel
#                 (peer-select, peer_ms), then the window is selected; the person's
#                 screen shows it; @peer_cur + the far row's cur= follow; the same
#                 session again is select-window alone (peer-window); a third
#                 machine likewise
#   C. near     — 10 switches here vs 10 across (the far 看台 moving each time):
#                 the view-switch.ndjson medians, the difference within
#                 FLEET_VIEW_PEER_SLACK_MS (default 150 — the target is 50, an idle
#                 box's reading; a shared CI runner gets the slack); a switch
#                 across clears no whole screen on the client
#   D. login    — whose login a far window dials (BREAK-IT peer-window-other-login,
#                 peer-login-not-from-accounts): the rig's same login byte for byte
#                 (`@far1`, far1@you); a sandbox home whose login is not yours on
#                 mac-a — the hub's ACCOUNT TABLE (peers.json `accounts`, 2alice) even
#                 when the session row / fleet_logins / the go's meta say fleetu9 and
#                 no live node of mac-a is listed; two logins there or nothing known ⇒
#                 no window and a line saying why, never the home's own login; the
#                 hub down ⇒ its last answer on disk, whatever its age; a new account
#                 read on the next call, no restart; a hub older than `accounts` ⇒ its
#                 peer list's one login there (compat-1v)
# The line dying under a window and a 看台 reaped with its windows still open are
# docs/dev/BREAK-IT.md rows, drilled on the same rig by
# bin/fleet-break-it-peerlink-selftest.sh (peer-window-ssh-killed / -left-behind).
# tmux / python3 absent → SKIP (exit 0). Exit 0 = pass.
# shellcheck disable=SC2154  # PR_U_* / PR_W_* come from the sourced rig
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
REAL_TMUX=$(command -v tmux) || { echo "fleet-view-peer selftest: tmux absent — SKIP"; exit 0; }
st_need python3
# a short root: a control socket's path must fit AF_UNIX's 104 bytes (macOS $TMPDIR does not)
PR_WORK="$(mktemp -d /tmp/fvp.XXXXXX)" || exit 2
unset TMUX TMUX_PANE FLEET_C FLEET_STATUS_G
# shellcheck source=fleet-view-peer-rig.sh
. "$BIN/fleet-view-peer-rig.sh"
st_tally
cleanup() { pr_down; [ -n "${FLEET_VIEW_PEER_KEEP:-}" ] && { echo "kept: $PR_WORK" >&2; return; }; rm -rf "$PR_WORK"; }
trap cleanup EXIT INT TERM
LOG="$PR_WORK/m/home/conf/logs/view-switch.ndjson"
last() { tail -1 "$LOG" 2>/dev/null; }
shows() { pr_screen | grep -q "$1"; }

pr_up || { echo "fleet-view-peer selftest: the rig did not come up — SKIP" >&2; exit 0; }
pr_attach

# --- A. warm --------------------------------------------------------------------------
pr_wait 10 eval '[ -n "$(pr_peer far1)" ] && [ -n "$(pr_peer far2)" ]' && st_count || st_miss "A: no peer windows after the attach: $(pr_t home list-windows -a -F '#{session_name} #{window_name} #{@peer}')"
P1=$(pr_peer far1); P2=$(pr_peer far2)
[ "$(pr_t home display-message -p -t "$P1" '#{@fleet_role}')" = panel ] && st_count || st_miss "A: a peer window is not a panel"
# nowhere named: the far 看台 shows that session's own current window (no session
# is anyone's home, issue #4341)
pr_wait 15 sh -c "'$REAL_TMUX' -L '$PR_HS' capture-pane -p -t '$P1' | grep -q SCREEN-far1-home" && st_count \
  || st_miss "A: far1's window never drew far1: $(pr_t home capture-pane -p -t "$P1" | tr -s '\n' | head -3)"
pr_wait 10 sh -c "'$REAL_TMUX' -L '$PR_HS' capture-pane -p -t '$P2' | grep -q SCREEN-far2-home" && st_count \
  || st_miss "A: far2's window never drew far2: $(pr_t home capture-pane -p -t "$P2" | tr -s '\n' | head -3)"
FV="$PR_FS1@view-v1-via-home"
pr_t far1 has-session -t "=$FV" 2>/dev/null && st_count || st_miss "A: no far 看台 $FV on far1: $(pr_t far1 list-sessions)"
[ "$(pr_t far1 show-options -v -t "=$FV:" status 2>/dev/null)" = off ] && st_count || st_miss "A: the far 看台 draws a status line"
[ "$(pr_t far1 show-options -v -t "=$FV:" key-table 2>/dev/null)" != fleet-view ] && st_count || st_miss "A: the far 看台 holds the key table"
pr_t far1 list-windows -a -F '#{@peer}' | grep -q . && st_miss "A: the far machine made peer windows of its own" || st_count
n=$(pr_in far1 python3 -c 'import importlib.util, sys
s = importlib.util.spec_from_file_location("p", sys.argv[1]); m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
print(len(m.live_thin_views()))' "$BIN/fleet-peerlink.py")
[ "$n" = 0 ] && st_count || st_miss "A: far1's keeper would count the far 看台 as a client of its own ($n)"
[ "$(pr_cur)" != "$P1" ] && st_count || st_miss "A: the attach landed on a peer window"

# --- B. go ------------------------------------------------------------------------------
pr_wait 10 pr_up_link far1 || st_miss "B: far1's link never came up"
pr_go "$PR_U_far1/fid-a"; rc=$?
[ "$rc" = 0 ] && st_count || st_miss "B: go to far1/a answered $rc: $(last)"
[ "$(pr_cur)" = "$P1" ] && st_count || st_miss "B: the 看台 is not on far1's window ($(pr_cur))"
last | grep -q '"method":"peer-select"' && last | grep -q '"peer_ms"' && st_count || st_miss "B: not logged peer-select: $(last)"
pr_wait 5 shows SCREEN-far1-a && st_count || st_miss "B: the screen does not show far1/a: $(pr_screen | tr -s '\n' | head -3)"
printf 'B: the person'"'"'s screen after the switch to far1/a:\n%s\n' "$(pr_screen | sed '/^ *$/d' | head -3 | sed 's/^/   | /')"
[ "$(pr_t home display-message -p -t "$P1" '#{@peer_cur}')" = "wid:$PR_U_far1/fid-a" ] && st_count || st_miss "B: @peer_cur did not follow"
pr_wait 5 grep -q "cur=$PR_U_far1/fid-a" "$PR_WORK/m/far1/conf/remote-views/v1-via-home" && st_count \
  || st_miss "B: the far row's cur=: $(cat "$PR_WORK/m/far1/conf/remote-views/v1-via-home")"
pr_go "$PR_W_home_l1"; pr_go "$PR_U_far1/fid-a"; rc=$?
[ "$rc" = 0 ] && last | grep -q '"method":"peer-select"' && st_count || st_miss "B: back to the session far1 already shows was not revalidated by its owner: $(last)"
pr_go "$PR_U_far1/fid-b" && pr_wait 5 shows SCREEN-far1-b && st_count || st_miss "B: far1/b: $(last) / $(pr_screen | tr -s '\n' | head -2)"
# a far row the hub names by its KEY (`<fleet UUID>/<key>`, the readable alias
# fleet_worker_id_key — what remote_<sess> carries), not its @fleet_id: the far
# end resolves it as rv_select does (issue #3007: the fast path answered 3, gone)
pr_go "$PR_U_far1/scratch-7" && pr_wait 5 shows SCREEN-far1-orch && st_count \
  || st_miss "B: far1 by key (scratch-7): $(last) / $(pr_screen | tr -s '\n' | head -2)"
pr_wait 10 pr_up_link far2
pr_go "$PR_U_far2/fid-c" && [ "$(pr_cur)" = "$P2" ] && pr_wait 5 shows SCREEN-far2-c && st_count || st_miss "B: far2/c: $(last)"
pr_go "$PR_W_home_l2" && pr_wait 5 shows SCREEN-home-l2 && st_count || st_miss "B: back home: $(last)"

# --- C. as near as here ---------------------------------------------------------------------
: > "$LOG"
for i in 1 2 3 4 5 6 7 8 9 10; do
  if [ $((i % 2)) = 1 ]; then pr_go "$PR_W_home_l1"; else pr_go "$PR_W_home_l2"; fi
done
for i in 1 2 3 4 5 6 7 8 9 10; do
  if [ $((i % 2)) = 1 ]; then pr_go "$PR_U_far1/fid-a"; else pr_go "$PR_U_far1/fid-b"; fi
done
read -r MED_HERE MED_FAR MED_PEER < <(python3 - "$LOG" <<'PY'
import json, statistics, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
here = [r["ms"] for r in recs if r["method"] == "select-window"]
far = [r["ms"] for r in recs if r["method"] == "peer-select"]
peer = [r["peer_ms"] for r in recs if r["method"] == "peer-select"]
print(statistics.median(here) if len(here) == 10 else -1, statistics.median(far) if len(far) == 10 else -1,
      statistics.median(peer) if peer else -1)
PY
)
printf 'C: median switch here %s ms · across %s ms (the channel %s ms) · difference %s ms\n' \
  "$MED_HERE" "$MED_FAR" "$MED_PEER" "$(python3 -c 'import sys; print(round(float(sys.argv[2]) - float(sys.argv[1]), 1))' "$MED_HERE" "$MED_FAR")"
[ "$MED_HERE" != -1 ] && [ "$MED_FAR" != -1 ] && st_count || st_miss "C: not 10 + 10 switches: $(cat "$LOG")"
python3 -c 'import sys; sys.exit(0 if float(sys.argv[2]) - float(sys.argv[1]) <= float(sys.argv[3]) else 1)' \
  "$MED_HERE" "$MED_FAR" "${FLEET_VIEW_PEER_SLACK_MS:-150}" && st_count \
  || st_miss "C: across is ${MED_FAR} ms against ${MED_HERE} ms here — more than ${FLEET_VIEW_PEER_SLACK_MS:-150} ms apart"
"$REAL_TMUX" -L "$PR_TL" pipe-pane -t "=$PR_TL:view" "cat > '$PR_WORK/client.bytes'"
sleep 0.3; pr_go "$PR_U_far1/fid-a"; pr_wait 5 shows SCREEN-far1-a; sleep 0.5
"$REAL_TMUX" -L "$PR_TL" pipe-pane -t "=$PR_TL:view"
python3 - "$PR_WORK/client.bytes" <<'PY' && st_count || st_miss "C: a switch across cleared the client's whole screen"
import sys
b = open(sys.argv[1], "rb").read()
sys.exit(1 if (b"\x1b[2J" in b or b"\x1b[H\x1b[J" in b or b"\x1bc" in b) else 0)
PY

# --- D. whose login there (BREAK-IT peer-window-other-login) -------------------------------
# D0 the rig, same login everywhere: byte for byte what it was — far_where names
#    your own login, the window is the bare `@far1`, the wanted set is the two machines
D0=$(pr_in home python3 - "$BIN" "$PR_U_far1/fid-a" "$PR_HS" <<'PY'
import importlib.util, sys
def load(n, f):
    s = importlib.util.spec_from_file_location(n, sys.argv[1] + "/" + f); m = importlib.util.module_from_spec(s)
    s.loader.exec_module(m); return m
sys.path.insert(0, sys.argv[1])
v, p = load("fleet_view", "fleet_view.py"), load("fleet_peerlink", "fleet-peerlink.py")
print("%s@%s" % v.far_where(sys.argv[2], {}, sys.argv[3]), " ".join("%s@%s" % t for t in sorted(p.wanted_targets())))
PY
)
[ "$D0" = "far1@$PR_ME far1@$PR_ME far2@$PR_ME" ] && st_count || st_miss "D0: same login: [$D0]"
[ "$(pr_t home display-message -p -t "$P1" '#{window_name}')" = "@far1" ] && st_count \
  || st_miss "D0: same login: the window is not the bare @far1: $(pr_t home display-message -p -t "$P1" '#{window_name}')"
# D1..D6 a sandbox home whose login is not yours on mac-a (no tmux: the go's far half
# with tmux and the toast recorded)
DW="$PR_WORK/d"; mkdir -p "$DW/t/.claude-dash/global" "$DW/conf/peerlink"
DU=5e5e5e5e-0000-4000-8000-000000000005
printf '#me%shome\nwid:%s/issue-3%smac-a%sonline%s3%sacme/app%sworking%sclaude%solder\n' \
  "$PR_US" "$DU" "$PR_US" "$PR_US" "$PR_US" "$PR_US" "$PR_US" "$PR_US" "$PR_US" > "$DW/t/.claude-dash/global/remote_fleet"
d_ask() {   # → "<far_where> | <wanted> | <go_far method rc> | <new-window calls> | <toast>"
  env -u FLEET_C -u FLEET_STATUS_G TMPDIR="$DW/t" FLEET_CONF_DIR="$DW/conf" FLEET_PEERLINK_HOME=home FLEET_UI_LANG=en \
    python3 - "$BIN" "$DU/issue-3" <<'PY'
import importlib.util, sys
def load(n, f):
    s = importlib.util.spec_from_file_location(n, sys.argv[1] + "/" + f); m = importlib.util.module_from_spec(s)
    s.loader.exec_module(m); return m
sys.path.insert(0, sys.argv[1])
v, p = load("fleet_view", "fleet_view.py"), load("fleet_peerlink", "fleet-peerlink.py")
calls, said = [], []
v.tm = lambda *a, **k: (calls.append(a), (1, ""))[1]
v.toast = lambda client, text, *a, **k: said.append(text)
meta = {"login": "fleetu9"}   # the list row's word (a session row's os_user): never the answer
fw = "%s@%s" % v.far_where(sys.argv[2], meta, "fleet")
want = " ".join("%s@%s" % t for t in sorted(p.wanted_targets()))
method, rc = v.go_far("v1", "fleet", "fleet@view-v1", sys.argv[2], meta, "")[:2]
panes = ",".join(a[-1].split(" pane ", 1)[-1] for a in calls if a[:1] == ("new-window",))
print("%s | %s | %s %s | %s | %s" % (fw, want, method, rc, panes or "-", " / ".join(said)))
PY
}
G_D="$DW/t/.claude-dash/global"
# D1 the session row says fleetu9 (fleet_logins, the go's meta), the account table
#    says 2alice and no live node of mac-a is on the peer list: 2alice everywhere
printf '%s\tfleetu9\n' "$DU" > "$G_D/fleet_logins"
printf '{"ts":%s,"peers":[],"accounts":[{"hostname":"home","login":"%s"},{"hostname":"mac-a.local","login":"2alice"}]}\n' \
  "$(date +%s)" "$PR_ME" > "$DW/conf/peerlink/peers.json"
out=$(d_ask)
case "$out" in "mac-a@2alice | mac-a@2alice | far-none 3 | mac-a 2alice v1 | "*) st_count ;; *) st_miss "D1: account ≠ session row: [$out]" ;; esac
case "$out" in *fleetu9*) st_miss "D1: the session row's login was used: [$out]" ;; *) st_count ;; esac
# D2 the hub down: its last answer on disk, a day old, still answers — never a guess
printf '{"ts":%s,"peers":[],"accounts":[{"hostname":"mac-a","login":"2alice"}]}\n' \
  "$(( $(date +%s) - 86400 ))" > "$DW/conf/peerlink/peers.json"
out=$(d_ask)
case "$out" in "mac-a@2alice | mac-a@2alice | "*) st_count ;; *) st_miss "D2: the last good copy: [$out]" ;; esac
# D3 two logins of yours there in the table: never a guess — no window, no link, a line
printf '{"peers":[],"accounts":[{"hostname":"mac-a","login":"2alice"},{"hostname":"mac-a.local","login":"fleetu9"}]}\n' > "$DW/conf/peerlink/peers.json"
out=$(d_ask)
case "$out" in "mac-a@ |  | far-none 3 | - | Your login on mac-a is not known yet"*) st_count ;; *) st_miss "D3: two logins there: [$out]" ;; esac
# D4 nothing known at all (the hub never answered here): the same refusal, never `id -un`
rm -f "$DW/conf/peerlink/peers.json"
out=$(d_ask)
case "$out" in "mac-a@ |  | far-none 3 | - | "*) st_count ;; *) st_miss "D4: nothing known: [$out]" ;; esac
case "$out" in *"@$PR_ME"*|*fleetu9*) st_miss "D4: guessed a login: [$out]" ;; *) st_count ;; esac
# D5 freshness: the keeper rewrites peers.json on its next ask (every
#    FLEET_PEERLINK_PEERS_SECS, 60 s) — an account assigned since is read on the
#    very next call of the SAME process, nothing restarted
D5=$(env -u FLEET_C -u FLEET_STATUS_G TMPDIR="$DW/t" FLEET_CONF_DIR="$DW/conf" FLEET_PEERLINK_HOME=home \
  python3 - "$BIN" "$DU/issue-3" "$DW/conf/peerlink/peers.json" <<'PY'
import importlib.util, json, sys
s = importlib.util.spec_from_file_location("fleet_view", sys.argv[1] + "/fleet_view.py"); v = importlib.util.module_from_spec(s)
sys.path.insert(0, sys.argv[1]); s.loader.exec_module(v)
before = "%s@%s" % v.far_where(sys.argv[2], {}, "fleet")
json.dump({"ts": 1, "peers": [], "accounts": [{"hostname": "mac-a", "login": "2alice"}]}, open(sys.argv[3], "w"))
print(before, "%s@%s" % v.far_where(sys.argv[2], {}, "fleet"))
PY
)
[ "$D5" = "mac-a@ mac-a@2alice" ] && st_count || st_miss "D5: a new account is not read on the next call: [$D5]"
# D6 compat-1v: a hub older than `accounts` — its peer list's ONE login there
printf '{"peers":[{"hostname":"mac-a","login":"2alice","routes":[]}]}\n' > "$DW/conf/peerlink/peers.json"
out=$(d_ask)
case "$out" in "mac-a@2alice | mac-a@2alice | "*) st_count ;; *) st_miss "D6: an older hub's peer list: [$out]" ;; esac

st_done
