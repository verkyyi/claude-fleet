#!/bin/bash
# hub-sessions-round-selftest.sh — what one watched round of the hub-sessions loop
# costs, how often it may run, and that it writes what it wrote.
#
# `bin/fleet-hub-sessions.sh --loop` long-polls the hub while someone is looking.
# On the busy machine (2026-11-29, 56 windows, 12 live agents) the hub's validator
# moved with every heartbeat, so every ask came back a 200 at once: 40 rounds a
# minute, each 44 external commands (11 `date`, 5 `mktemp`, ssh-keygen + python
# for a certificate the node token never needed, a python + two tmux to ask «is
# anyone looking», the lease beat, hostname, id, awk, 3 mv, 5 rm) — ~30 process
# creations a second for one login. Legs:
#
#   A. same bytes — a one-shot --refresh over a fixture of every kind of row
#                   (another machine's, this machine's with its window, a lost
#                   machine, an ask, the measurement bus, tokens, a pin, notices,
#                   an orphan report, a stale batch): remote_<fleet>, the locator,
#                   wid_ids, fleet_logins, notices_ / orphanrep_ / epicstale_ are
#                   BYTE FOR BYTE what the implementation before the change wrote
#                   (pinned below; HUBROUND_GOLDEN_WRITE=<file> rewrites the pin's
#                   source), the body is the hub's answer, hub_ok this round's
#                   second with the shell's file mode, and a second run (the
#                   mapper's memo) writes the same.
#   B. budget     — a watched loop against a 127.0.0.1 hub that answers every ask
#                   with a 200 and a new validator at once (node token, a valid
#                   certificate on disk, a thin lease): a steady round stays
#                   ≤ 14 external commands (it was 44), with no ssh-keygen, date,
#                   mktemp, hostname or id among them.
#   C. pace       — the same loop: two long-polled asks are never closer than
#                   FLEET_HUB_SESSIONS_MIN_GAP (1.5 s, the old round's own pace) —
#                   without it a cheaper round only meant more rounds — and
#                   FLEET_HUB_SESSIONS_MIN_GAP=0 is the way back (closer asks).
#   D. latency    — the bound that pace costs: a state the hub starts answering
#                   with is in remote_<fleet> within MIN_GAP + 2 s (the wait is at
#                   most MIN_GAP minus the round's own time; the rest is the fetch
#                   and the mapper), and the loop's cache is byte for byte a
#                   one-shot's for the same answer.
#   E. clock      — the loop's clock and its log stamp, without `date`: now_s is
#                   the second `date +%s` says; hlog_stamp is `date`'s own
#                   `%Y-%m-%dT%H:%M:%S` for a spread of seconds and zone offsets.
#
# Drives bin/fleet-hub-sessions.sh (and through it bin/fleet-control-read.sh,
# bin/fleet-render-watch.py, bin/fleet_thin_lease.py). Real tmux on an isolated
# socket, a PATH shim that counts every command resolved through PATH (it does not
# see a `$(…)` subshell or a command called by its path). Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_need python3 curl
st_real_tmux
HUBS="$BIN/fleet-hub-sessions.sh"

st_sandbox "${TMPDIR:-/tmp}/hubround-selftest.XXXXXX" physical
S=hubr
HUBPID=''; CLIENT=''
cleanup() {
  [ -z "$HUBPID" ] || kill "$HUBPID" 2>/dev/null
  [ -z "$CLIENT" ] || kill "$CLIENT" 2>/dev/null
  "$REAL_TMUX" -S "$WORK/s" kill-server 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT INT TERM
unset TMUX TMUX_PANE FLEET_SESSION CCQUOTA_HUB_URL CCQUOTA_VIEWER_TOKEN FLEET_HUB_SESSIONS_CMD \
      FLEET_NODE_ALIASES FLEET_HUB_URL FLEET_CERT XDG_CONFIG_HOME FLEET_HUB_SESSIONS_USER \
      FLEET_HUB_SESSIONS_MIN_GAP FLEET_HUB_SESSIONS_WATCH_KEEP FLEET_HUB_SESSIONS_LEASE_EVERY \
      FLEET_HUB_SESSIONS_INV_TTL FLEET_HUB_SESSIONS_LONGPOLL FLEET_HUB_SESSIONS_WAIT
export TMPDIR="$WORK" FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/conf" HOME="$WORK/home" \
       CCQUOTA_FLEET=1 FLEET_PS_CACHE_DIR="$WORK/ps" TZ=UTC
G="$WORK/.claude-dash/global"
mkdir -p "$G" "$WORK/conf/fleets/$S" "$WORK/conf/global" "$WORK/home/.ssh" "$WORK/main" "$WORK/bin"
: > "$WORK/conf/fleets/$S/conf"
fx_repo "$WORK/conf" "$S" acme/app FLEET_MAIN="$WORK/main"
st_tmux_socket "$WORK/bin" "$WORK/s" strip
# this machine and this login, said the same on every box
printf '#!/bin/sh\necho mac-a.local\n' > "$WORK/bin/hostname"
cat > "$WORK/bin/id" <<'SHIM'
#!/bin/sh
[ "${1:-}" = -un ] && { echo ann; exit 0; }
exec /usr/bin/id "$@"
SHIM
chmod +x "$WORK/bin/hostname" "$WORK/bin/id"
export PATH="$WORK/bin:$PATH"
tm() { tmux "$@"; }

tm -f /dev/null new-session -d -s "$S" -n home -x 120 -y 30 -c "$WORK" 'sleep 3000'
tm new-window -d -t "$S:" -n issue-7 -c "$WORK" 'sleep 3000'
tm new-window -d -t "$S:" -n scratch-3 -c "$WORK" 'sleep 3000'
tm set-option -w -t @0 @fleet_role home
tm set-option -w -t @1 @issue 7 \; set-option -w -t @1 @repo acme/app \; set-option -w -t @1 @claude_state working \; \
   set-option -w -t @1 @worktree "$WORK/main-issue-7" \; set-option -w -t @1 @fleet_id aaaaaaaa-0000-4000-8000-000000000001
tm set-option -w -t @2 @raw 1 \; set-option -w -t @2 @repo acme/app \; set-option -w -t @2 @claude_state 'done' \; \
   set-option -w -t @2 @worktree "$WORK/main-scratch-3" \; set-option -w -t @2 @fleet_id aaaaaaaa-0000-4000-8000-000000000002

# --- the hub's answer: a row of every kind the mapper reads -------------------------
F=11111111-1111-4111-8111-111111111111
answer() {   # answer <state of mac-b's issue-9> → the fleet_sessions document
  cat <<EOF
{"machines": [], "nodes": [
  {"machine_name": "mac-a.local", "availability": "online", "sessions": 2, "observed_at": "2026-11-29T16:00:00Z"},
  {"machine_name": "mac-b", "availability": "online", "sessions": 3, "observed_at": "2026-11-29T16:00:05Z"},
  {"machine_name": "mac-c", "availability": "lost", "sessions": 1, "observed_at": "2026-11-29T10:00:00Z"}],
 "sessions": [
  {"worker_id": "$F/acme-app:issue-7", "machine_name": "mac-a.local", "os_user": "ann", "fleet_name": "$S",
   "availability": "online", "observed_at": "2026-11-29T16:00:00Z", "tokens_today": 4200,
   "worker": {"issue": 7, "repo": "acme/app", "state": "working", "agent": "claude", "name": "issue-7", "needs": "",
              "identity": "aaaaaaaa-0000-4000-8000-000000000001", "born": 1795000001, "cfg": "ok", "title": "Fix the thing",
              "reap": "idle:2h", "ctx_left": 62, "ctx_band": "ok", "ctx_ts": 1795000500, "model": "Opus 5 (1M)", "effort": "high",
              "activity_at": 1795000400,
              "notices": {"mark": 1795000000, "rows": [{"id": "0123456789ab", "ts": 1795000300, "level": "warn",
                          "kind": "breakage", "sub": "ci", "wid": "$F/acme-app:issue-7", "text": "a red run"}]},
              "orphan_reports": [{"id": "ba9876543210", "ts": 1795000200, "repo": "acme/app", "child": "scratch-9",
                                  "state": "done", "pr": "#12", "summary": "landed"}],
              "epic_stale": [{"epic": "acme/app#30", "age": 4000, "title": "The batch"}]}},
  {"worker_id": "$F/acme-app:scratch-3", "machine_name": "mac-a.local", "os_user": "ann", "fleet_name": "$S",
   "availability": "online", "observed_at": "2026-11-29T16:00:00Z",
   "worker": {"state": "done", "repo": "acme/app", "agent": "codex", "name": "scratch-3", "needs": "", "pin": true,
              "born": 1795000002, "cfg": "stale", "title": "the first sentence", "busy": "bg",
              "origin_wid": "$F/acme-app:issue-7"}},
  {"worker_id": "22222222-2222-4222-8222-222222222222/acme-app:issue-9", "machine_name": "mac-b", "os_user": "ann",
   "fleet_id": "22222222-2222-4222-8222-222222222222", "fleet_name": "other",
   "availability": "online", "observed_at": "2026-11-29T16:00:05Z", "tokens_today": 17,
   "worker": {"issue": 9, "repo": "acme/app", "state": "$1", "agent": "claude", "name": "issue-9", "needs": "ask",
              "detail": "which one?", "status_kind": "question", "status_msg": "ship it\tor not?", "born": 1795000003,
              "cfg": "renew", "title": "A tab\there", "reap": "merged", "epic": "acme/app#30:2/5", "backfill": "failed",
              "ctx_left": 9, "ctx_band": "handoff", "ctx_ts": 1795000600, "model": "Sonnet 5", "effort": "low"}},
  {"worker_id": "22222222-2222-4222-8222-222222222222/scratch-4", "machine_name": "mac-b", "os_user": "ann",
   "availability": "online", "observed_at": "2026-11-29T16:00:05Z",
   "worker": {"state": "looping", "agent": "claude", "name": "my name", "needs": "", "test": true, "born": 1795000004}},
  {"worker_id": "33333333-3333-4333-8333-333333333333/acme-app:issue-5", "machine_name": "mac-c", "os_user": "ann",
   "availability": "lost", "observed_at": "2026-11-29T10:00:00Z",
   "worker": {"issue": 5, "repo": "acme/app", "state": "working", "agent": "claude", "name": "issue-5", "needs": "",
              "born": 1795000005}},
  {"worker_id": "33333333-3333-4333-8333-333333333333/acme-app:issue-6", "machine_name": "mac-c", "os_user": "bob",
   "availability": "lost", "observed_at": "2026-11-29T10:00:00Z",
   "worker": {"issue": 6, "repo": "acme/app", "state": "working", "agent": "claude", "name": "not ann's", "needs": ""}},
  {"machine_name": "mac-b", "os_user": "ann", "worker": {"state": "working", "name": "no worker id"}}]}
EOF
}
answer working > "$WORK/sessions.json"

# leftovers → the round's temp files still in $G (a writer's `<stem>.<pid>`)
leftovers() {
  local f
  for f in "$G"/hubsess.json.* "$G"/hubsess.local.* "$G"/hubsess.map.* "$G"/hubsess.hdr.* "$G"/hubsess.wake.* \
           "$G"/hubnodes.json.* "$G"/hublimits.json.* "$G"/hubsummary.json.*; do
    [ -e "$f" ] || continue
    case "${f##*/}" in hubsess.map.json) continue ;; esac     # the mapper's memo, not a temp
    printf '%s ' "${f##*/}"
  done
}
# every cache a round writes, with what moves by itself masked (the #ts second)
# and its separators spelled out (<US> = \037, <TAB>) so the pin below is text
caches() {
  local f
  for f in "$G/remote_$S" "$WORK/conf/control/hub-workers.tsv" "$G/wid_ids" "$G/fleet_logins" \
           "$G/notices_$S" "$G/orphanrep_$S" "$G/epicstale_$S"; do
    printf '== %s\n' "${f##*/}"
    if [ -f "$f" ]; then sed -e $'1s/^#ts\037[0-9]*$/#ts\037NOW/' "$f"; else printf '(absent)\n'; fi
  done | sed -e "s|$WORK|WORK|g" -e $'s/\037/<US>/g' -e $'s/\t/<TAB>/g'
}

# --- A: the same bytes ------------------------------------------------------------
t0=$(date +%s)
FLEET_HUB_SESSIONS_CMD="cat '$WORK/sessions.json'" FLEET_HUB_SESSIONS_USER=ann bash "$HUBS" --refresh 2>"$WORK/err.a" \
  || st_fail "A: --refresh exited $?" "$(cat "$WORK/err.a")"
t1=$(date +%s)
caches > "$WORK/actual"
[ -z "${HUBROUND_GOLDEN_WRITE:-}" ] || cp "$WORK/actual" "$HUBROUND_GOLDEN_WRITE"
cat > "$WORK/golden" <<'GOLDEN'
== remote_hubr
#ts<US>NOW
#me<US>mac-a
#node<US>mac-b<US>online<US>2<US>1795968005<US>hub
#node<US>mac-c<US>lost<US>1<US>1795946400<US>hub
wid:11111111-1111-4111-8111-111111111111/acme-app:issue-7<US>mac-a<US>online<US>7<US>acme/app<US>working<US>claude<US>issue-7<US><US><US>1<US>@1<US>hub<US><US>1795000001<US>ok<US>Fix the thing<US>idle:2h<US><US><US>62<US>ok<US>1795000500<US>Opus 5 (1M)<US>high<US><US><US><US>4200<US><US>1795000400
wid:11111111-1111-4111-8111-111111111111/acme-app:scratch-3<US>mac-a<US>online<US><US>acme/app<US>done<US>codex<US>scratch-3<US>11111111-1111-4111-8111-111111111111/acme-app:issue-7<US><US>1<US>@2<US>hub<US>bg<US>1795000002<US>stale<US>the first sentence<US><US><US><US><US><US><US><US><US><US><US><US><US>1
wid:22222222-2222-4222-8222-222222222222/acme-app:issue-9<US>mac-b<US>online<US>9<US>acme/app<US>working<US>claude<US>issue-9<US><US>ask<US>0<US><US>hub<US><US>1795000003<US>renew<US>A tab here<US>merged<US>acme/app#30:2/5<US>failed<US>9<US>handoff<US>1795000600<US>Sonnet 5<US>low<US><US><US><US>17
wid:22222222-2222-4222-8222-222222222222/scratch-4<US>mac-b<US>online<US><US><US>looping<US>claude<US>my name<US><US><US>0<US><US>hub<US><US>1795000004<US><US><US><US><US><US><US><US><US><US><US>1
wid:33333333-3333-4333-8333-333333333333/acme-app:issue-5<US>mac-c<US>lost<US>5<US>acme/app<US>working<US>claude<US>issue-5<US><US><US>0<US><US>hub<US><US>1795000005<US>
== hub-workers.tsv
11111111-1111-4111-8111-111111111111/acme-app:issue-7<TAB>mac-a
11111111-1111-4111-8111-111111111111/aaaaaaaa-0000-4000-8000-000000000001<TAB>mac-a
11111111-1111-4111-8111-111111111111/acme-app:scratch-3<TAB>mac-a
22222222-2222-4222-8222-222222222222/acme-app:issue-9<TAB>mac-b
22222222-2222-4222-8222-222222222222/scratch-4<TAB>mac-b
33333333-3333-4333-8333-333333333333/acme-app:issue-5<TAB>mac-c
33333333-3333-4333-8333-333333333333/acme-app:issue-6<TAB>mac-c
== wid_ids
11111111-1111-4111-8111-111111111111/acme-app:issue-7<TAB>aaaaaaaa-0000-4000-8000-000000000001
== fleet_logins
22222222-2222-4222-8222-222222222222<TAB>ann
== notices_hubr
0123456789ab<US>mac-a<US>1795000000<US>1795000300<US>warn<US>breakage<US>ci<US>11111111-1111-4111-8111-111111111111/acme-app:issue-7<US>a red run<US>1
== orphanrep_hubr
ba9876543210<US>mac-a<US>online<US>1795000200<US>acme/app<US>scratch-9<US>done<US>#12<US>landed<US>1
== epicstale_hubr
acme/app#30<US>mac-a<US>online<US>4000<US>The batch<US>1
GOLDEN
if ! cmp -s "$WORK/golden" "$WORK/actual"; then
  st_fail "A: the caches are not byte for byte the pinned ones" "$(diff "$WORK/golden" "$WORK/actual" | cat -v | head -20)"
fi
cmp -s "$WORK/sessions.json" "$G/hubsess.body" || st_fail "A: hubsess.body is not the hub's answer"
read -r ok < "$G/hub_ok"
case "$ok" in ''|*[!0-9]*) st_fail "A: hub_ok is not a second" "$ok" ;; esac
[ "$ok" -ge "$t0" ] && [ "$ok" -le "$t1" ] || st_fail "A: hub_ok is not this round's second" "$ok not in $t0..$t1"
( umask 022; : > "$WORK/mode.ref" )
st_eq "A: hub_ok has the mode the shell's > gives" "$(ls -l "$WORK/mode.ref" | cut -c1-10)" "$(ls -l "$G/hub_ok" | cut -c1-10)"
st_eq "A: a one-shot leaves no temp file" '' "$(leftovers)"
FLEET_HUB_SESSIONS_CMD="cat '$WORK/sessions.json'" FLEET_HUB_SESSIONS_USER=ann bash "$HUBS" --refresh 2>/dev/null \
  || st_fail "A: the second --refresh exited $?"
caches > "$WORK/actual.2"
cmp -s "$WORK/actual" "$WORK/actual.2" || st_fail "A: a second round (the memo) differs from the first" \
  "$(diff "$WORK/actual" "$WORK/actual.2" | cat -v | head -10)"
cp "$WORK/actual" "$WORK/oneshot"
st_ok "A: every cache of a round is byte for byte the pre-change one (and a memo round's too)"

# --- E: the clock -----------------------------------------------------------------
# now_s + hlog_stamp, lifted as written; EPOCHSECONDS unset is bash 3.2's road
CLOCK_FNS=$(sed -n '/^now_s() {$/,/^}$/p; /^hlog_stamp() {$/,/^}$/p' "$HUBS")
case "$CLOCK_FNS" in *'now_s() {'*'hlog_stamp() {'*) ;; *) st_fail "E: now_s / hlog_stamp not found in fleet-hub-sessions.sh" ;; esac
out=$(bash -c 'unset EPOCHSECONDS; NOW=0; CLK_BASE=""; HSTAMP=""; HTZ=""
'"$CLOCK_FNS"'
now_s; a=$NOW; d=$(date +%s); now_s; b=$NOW
[ "$a" -le "$d" ] && [ "$d" -le "$b" ] && [ $(( b - a )) -le 1 ] || { echo "now_s $a..$b beside date $d"; exit 1; }
CLK_BASE=$(( CLK_BASE + 0 )); sleep 1; now_s; [ "$NOW" -gt "$a" ] || { echo "now_s stood still"; exit 1; }
now_s() { NOW=$T; }
for T in 0 86399 86400 951782400 951868799 1709164800 1709251199 1735689599 1735689600 1795971875 4102444799; do
  for HTZ in 0 -28800 19800 45900 -12600; do
    hlog_stamp
    want=$(python3 -c "import sys, time; print(time.strftime(\"%Y-%m-%dT%H:%M:%S\", time.gmtime(int(sys.argv[1]) + int(sys.argv[2]))))" "$T" "$HTZ")
    [ "$HSTAMP" = "$want" ] || { echo "hlog_stamp $T $HTZ: $HSTAMP, want $want"; exit 1; }
  done
done
HTZ=""; T=$(date +%s); hlog_stamp; d1=$(date "+%Y-%m-%dT%H:%M")
case "$HSTAMP" in "$d1"*) ;; *) T=$(date +%s); HTZ=""; hlog_stamp; d1=$(date "+%Y-%m-%dT%H:%M"); case "$HSTAMP" in "$d1"*) ;; *) echo "hlog_stamp now: $HSTAMP beside date $d1"; exit 1 ;; esac ;; esac
echo ok' 2>&1) || st_fail "E: the fork-free clock" "$out"
st_eq "E: the fork-free clock" ok "$out"
st_ok "E: now_s is date's second; hlog_stamp is date's stamp for 55 second × zone pairs"

# --- B, C, D: a watched loop against a hub that always has something new ------------
cat > "$WORK/hub.py" <<'PY'
import http.server, os, sys, time
work = sys.argv[1]; n = [0]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def answer(self):
        n[0] += 1
        if "summary" in self.path:
            body = b'{"machines": [], "per_account": [], "repos": []}'
        else:
            with open(os.path.join(work, "hub.hits"), "a") as f:
                f.write("%.3f %s\n" % (time.time(), self.headers.get("Authorization", "")))
            with open(os.path.join(work, "sessions.json"), "rb") as f:
                body = f.read()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("ETag", '"e%d"' % n[0])     # a validator that always moves
        self.send_header("Content-Length", str(len(body)))
        self.end_headers(); self.wfile.write(body)
    do_GET = answer; do_POST = answer
s = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(os.path.join(work, "hub.port.new"), "w") as f:
    f.write(str(s.server_address[1]))
os.rename(os.path.join(work, "hub.port.new"), os.path.join(work, "hub.port"))
s.serve_forever()
PY
python3 "$WORK/hub.py" "$WORK" & HUBPID=$!
i=0; while [ ! -s "$WORK/hub.port" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
[ -s "$WORK/hub.port" ] || st_fail "B: the test hub did not start"
URL="http://127.0.0.1:$(cat "$WORK/hub.port")"
printf 'CCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=node-tok-round\n' "$URL" > "$WORK/conf/node.env"; chmod 600 "$WORK/conf/node.env"
export CCQUOTA_HUB_URL="$URL" FLEET_HUB_SESSIONS_USER=ann
# what the busy machine had beside the node token: a valid certificate, a thin lease
if command -v ssh-keygen >/dev/null 2>&1; then
  ( cd "$WORK/home/.ssh" && ssh-keygen -q -t ed25519 -N '' -f ca && ssh-keygen -q -t ed25519 -N '' -f fleet-cert \
      && ssh-keygen -q -s ca -I ann -n ann -V '-5m:+1h' fleet-cert.pub ) >/dev/null 2>&1
fi
printf '{}\n' > "$WORK/conf/thin-lease.json"
# someone is looking: an attached client and a list read a moment ago; the nudge is old
python3 - "$REAL_TMUX" "$WORK/s" "$S" >/dev/null 2>&1 <<'PY' & CLIENT=$!
import signal, subprocess, sys
# a control client whose stdin stays open; it goes with this process or its server
p = subprocess.Popen([sys.argv[1], "-S", sys.argv[2], "-C", "attach", "-t", sys.argv[3]],
                     stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
signal.signal(signal.SIGTERM, lambda *_: (p.kill(), sys.exit(0)))
p.wait()
PY
i=0; while [ -z "$(tm list-clients 2>/dev/null)" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
[ -n "$(tm list-clients 2>/dev/null)" ] || st_fail "B: no client attached to the test server"
: > "$WORK/conf/global/hub-nudge"
python3 -c 'import os, sys, time; t = time.time() - 60; os.utime(sys.argv[1], (t, t))' "$WORK/conf/global/hub-nudge"
: > "$G/hubsess.view"
rm -f "$G/hubsess.etag" "$G/hub_ok"

CNT="$WORK/cnt"; st_exec_counter "$CNT"
hits() { [ -f "$WORK/hub.hits" ] && grep -c . "$WORK/hub.hits" || echo 0; }
# run_loop <secs> <env…> — the loop under the counter; MARK = the command count
# when the 3rd ask reached the hub (the start, the first inventory and the first
# summaries are behind it), ASKS / CMDS the totals
run_loop() {
  local secs=$1 pid; shift
  : > "$WORK/cnt.log"; rm -f "$WORK/hub.hits" "$WORK/mark"
  env "$@" CNT_LOG="$WORK/cnt.log" CNT_DIR="$CNT" PATH="$CNT:$PATH" FLEET_HUB_SESSIONS_LOOP_SECS="$secs" \
    bash "$HUBS" --loop >/dev/null 2>"$WORK/err.loop" & pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ ! -f "$WORK/mark" ] && [ "$(hits)" -ge 3 ]; then grep -c . "$WORK/cnt.log" > "$WORK/mark"; fi
    sleep 0.05
  done
  wait "$pid"
  ASKS=$(hits); CMDS=$(grep -c . "$WORK/cnt.log"); MARK=$(cat "$WORK/mark" 2>/dev/null || echo "$CMDS")
}
# gaps <from ask> → the smallest and the mean gap between consecutive asks, ms
gaps() {
  awk -v from="$1" 'NR >= from { if (p != "") { g = ($1 - p) * 1000; s += g; n++; if (m == "" || g < m) m = g } p = $1 }
       END { if (n) printf "%d %d\n", m, s / n; else print "0 0" }' "$WORK/hub.hits"
}

# the state the hub starts answering with 4 s into the run, and when it landed
( sleep 4; answer needs > "$WORK/sessions.new" && mv "$WORK/sessions.new" "$WORK/sessions.json"
  python3 - "$G/remote_$S" "$WORK/landed" <<'PY'
import sys, time
t0 = time.time()
while time.time() - t0 < 8:
    try:
        rows = open(sys.argv[1], encoding="utf-8").read()
    except OSError:
        rows = ""
    if any(l.startswith("wid:22222222-2222-4222-8222-222222222222/acme-app:issue-9\x1f") and "\x1fneeds\x1f" in l
           for l in rows.splitlines()):
        open(sys.argv[2], "w").write("%.3f\n" % (time.time() - t0))
        break
    time.sleep(0.02)
PY
) & FLIP=$!
run_loop 12
wait "$FLIP" 2>/dev/null

# --- B: the budget ----------------------------------------------------------------
[ "$ASKS" -ge 5 ] || st_fail "B: the loop asked the hub $ASKS times in 12 s, want ≥ 5 (a watched, long-polled loop)" \
  "$(cat "$WORK/err.loop" | head -5; tail -5 "$WORK/conf/logs/hubsess.log" 2>/dev/null)"
grep -q 'round rc=200 .* watched=yes' "$WORK/conf/logs/hubsess.log" || st_fail "B: no watched 200 round in the loop's log" \
  "$(tail -5 "$WORK/conf/logs/hubsess.log")"
grep -q 'Bearer node-tok-round' "$WORK/hub.hits" || st_fail "B: the asks did not go out over the node token"
steady=$(( (CMDS - MARK) / (ASKS - 3) ))
[ "$steady" -le 14 ] || st_fail "B: fork budget — a steady watched round ran $steady external commands ($((CMDS - MARK)) over $((ASKS - 3)) rounds), want ≤ 14 (it was 44)" \
  "$(sort "$WORK/cnt.log" | uniq -c | sort -rn | head -12)"
for c in ssh-keygen mktemp; do
  ! grep -qx "$c" "$WORK/cnt.log" || st_fail "B: the loop ran $c ($(grep -cx "$c" "$WORK/cnt.log")×): a watched round over the node token needs none"
done
for c in date hostname id; do
  n=$(grep -cx "$c" "$WORK/cnt.log")
  [ "$n" -le 4 ] || st_fail "B: the loop ran $c $n times over $ASKS rounds — it is per round again (want ≤ 4 a loop)"
done
st_ok "B: fork budget — $steady external commands a steady watched round ($CMDS over $ASKS asks), ≤ 14; no ssh-keygen / mktemp, date · hostname · id not per round"

# --- C: the pace ------------------------------------------------------------------
read -r gmin gavg <<EOF
$(gaps 2)
EOF
[ "$gmin" -ge 1450 ] || st_fail "C: two long-polled asks ${gmin} ms apart — FLEET_HUB_SESSIONS_MIN_GAP (1.5 s) did not hold" \
  "$(awk '{ print $1 }' "$WORK/hub.hits" | head -12 | tr '\n' ' ')"
[ "$ASKS" -le 10 ] || st_fail "C: $ASKS asks in 12 s at a 1.5 s pace, want ≤ 10"

# --- D: what the pace costs, and the loop's cache ---------------------------------
[ -s "$WORK/landed" ] || st_fail "D: the state the hub answered with never reached remote_$S" "$(tail -3 "$WORK/conf/logs/hubsess.log")"
landed=$(cat "$WORK/landed")
python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) <= 3.5 else 1)' "$landed" \
  || st_fail "D: a state the hub answered with took ${landed}s to reach remote_$S, want ≤ MIN_GAP + 2 s = 3.5 s"
caches > "$WORK/looped"
FLEET_HUB_SESSIONS_CMD="cat '$WORK/sessions.json'" bash "$HUBS" --refresh 2>/dev/null || st_fail "D: the one-shot after the loop exited $?"
caches > "$WORK/oneshot.2"
cmp -s "$WORK/looped" "$WORK/oneshot.2" || st_fail "D: the loop's caches are not a one-shot's for the same answer" \
  "$(diff "$WORK/oneshot.2" "$WORK/looped" | cat -v | head -10)"
st_eq "D: a loop that ended leaves no temp file" '' "$(leftovers)"
cmp -s "$WORK/sessions.json" "$G/hubsess.body" || st_fail "D: hubsess.body is not the hub's last answer"

# the way back: no pace ⇒ closer asks (and the same caches)
run_loop 5 FLEET_HUB_SESSIONS_MIN_GAP=0
read -r _ gavg0 <<EOF
$(gaps 2)
EOF
[ "$ASKS" -ge 4 ] || st_fail "C: MIN_GAP=0 — the loop asked $ASKS times in 5 s"
# (a box so slow that a round alone outlasts the pace has nothing to show here)
[ "$gavg0" -lt "$gavg" ] || [ "$gavg0" -ge 1450 ] \
  || st_fail "C: FLEET_HUB_SESSIONS_MIN_GAP=0 did not bring the asks closer (mean ${gavg0} ms, paced ${gavg} ms)"
st_ok "C: pace — long-polled asks ≥ 1.5 s apart (closest ${gmin} ms, mean ${gavg} ms); MIN_GAP=0 is the way back (mean ${gavg0} ms)"
st_ok "D: latency — a new state in remote_$S ${landed}s after the hub had it (≤ 3.5 s); the loop's caches are a one-shot's"

printf 'hub-sessions-round-selftest: all green\n'
