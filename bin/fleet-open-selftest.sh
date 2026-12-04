#!/bin/bash
# fleet-open-selftest.sh — bin/fleet-open.sh + bin/fleet-open-addr.py (issue #1379).
#
# The same fake `tmux` as fleet-show-selftest plays the server (list-clients from a
# file, lock-command kept in a file, `lock-client` RUNS it), a fake `tailscale`
# answers `status --json` / `serve status --json`, FLEET_SHOW_OUT points the sender
# at a file, and FLEET_OPEN_URL_BIN swaps open-url.sh for a recorder — so nothing
# here can reach the operator's real terminal, tunnel or browser.
#   • REWRITE   :port/path · localhost / 127.0.0.1 / [::1] URL · this machine's
#               tailnet name (via `tailscale serve`'s proxy, longest mount + its
#               path; nothing serving it → url)
#               · an external URL → {"kind":"url"} · a bad port / junk → exit 1
#   • BYTES     the escape on the client is EXACTLY
#               ESC ] 1337 ; Custom=id=<secret>:<base64 JSON> BEL, the JSON equals
#               --print's minus ts and id, and with no answer stdout is the one line
#               `unconfirmed` (FLEET_OPEN_ACK_WAIT, 1 s here)
#   • ITERM     (issue #3540) the laptop half for real: extras/iterm2/fleet_open.py's
#               handle() takes the escape's payload, opens (a stub `open`) and answers
#               over an `ssh` shim that runs the mini's `fleet-open.sh --ack` here —
#               opened → `opened`, `open` failing → `failed:<why>` exit 4, no answer
#               → `unconfirmed` saying so; the ssh goes to the payload's host
#   • SECRET    made on first run at ~/.config/claude-fleet/open.secret, mode 0600,
#               64 hex; a loose existing one is chmod'ed to 0600 and kept; the
#               secret never appears on stdout/stderr or in the lock-command
#   • CHANNEL   the newest client is picked · lock-command restored (unset stays
#               unset) · no job/lock dir left
#   • FALLBACK  active client not iTerm2 / FLEET_OPEN=0 / no tmux → open-url.sh gets
#               the fallback URL, nothing written to the client, stdout is
#               `unconfirmed` · a loopback page names the `ssh -L` it needs
#   • OPEN-URL  OPEN_URL_REPORT=1: a live tunnel port → `sent:tunnel`, the listener
#               got the URL
#   • FILE      a file → fleet-show (MultipartFile on the client), `unconfirmed`
#   • RECEIPT   (issue #3538) a thin 看台 here: 7502 open with the id; its loop's
#               `--ack <id> ok` → `opened`, `fail <why>` → `failed:<why>` exit 4,
#               none within FLEET_OPEN_ACK_WAIT → `unconfirmed` naming the link ·
#               the hub's client done:opened → opened, failed → failed:<why>
#   • VIA       the newest client is another home's 看台 (`-via-<home>`): the open is
#               relayed to that home as `--from-peer <node>:<login> -- <loopback URL>`
#               and its result is ours; a home that cannot be asked → the old roads
#   • PEER      `--from-peer`: the home forwards the peer's port (FLEET_OPEN_FWD_CMD)
#               and its 看台's loop gets the HOME's port, the receipt comes back;
#               and under the env `fleet-peerlink.py exec` really gives it (env -i,
#               PATH=/usr/bin:/bin, no locale — tmux only in FLEET_TOOL_DIRS)
#   • RECORD    open.last holds the last result + kind, never the URL
#   • DOCTOR    fleet-doctor's `open` line: no secret → INFO; secret 0600 + last
#               result → PASS naming it; a loose secret → WARN
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need python3
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fopen-selftest.XXXXXX")" || exit 2
WORK="$(cd "$WORK" && pwd -P)"
LPID=""
trap '[ -n "$LPID" ] && kill "$LPID" 2>/dev/null; rm -rf "$WORK"' EXIT
export TMPDIR="$WORK" HOME="$WORK/home"
mkdir -p "$WORK/bin" "$HOME"
STATE="$WORK/state"; mkdir -p "$STATE"
cat > "$WORK/bin/tmux" <<EOF
#!/bin/bash
S="$STATE"
case "\$1" in
  display-message) echo fleet-x ;;
  list-clients) cat "\$S/clients" ;;
  show-options)
    [ -f "\$S/lockcmd" ] || exit 0
    case "\$2" in -qv) cat "\$S/lockcmd" ;; *) printf 'lock-command %s\n' "\$(cat "\$S/lockcmd")" ;; esac ;;
  set-option)
    if [ "\$2" = -u ]; then rm -f "\$S/lockcmd"; else printf '%s' "\$5" > "\$S/lockcmd"; printf '%s\n' "\$5" >> "\$S/lockcmds"; fi ;;
  lock-client)
    echo "\$3" > "\$S/locked"; sh -c "\$(cat "\$S/lockcmd")" </dev/null ;;
esac
EOF
cat > "$WORK/bin/tailscale" <<EOF
#!/bin/sh
case "\$1" in
  status) echo '{"Self":{"DNSName":"box.example.ts.net.","TailscaleIPs":["100.64.0.7"]}}' ;;
  serve)  cat "$STATE/serve.json" 2>/dev/null || echo '{}' ;;
esac
EOF
cat > "$WORK/bin/open-url" <<EOF
#!/bin/sh
printf '%s\n' "\$1" > "$STATE/openurl.argv"
echo "\${FAKE_OPENURL_SAYS:-fallback:copied}"
EOF
chmod +x "$WORK/bin/tmux" "$WORK/bin/tailscale" "$WORK/bin/open-url"
export PATH="$WORK/bin:$PATH" TMUX="/x/sock,1,0" TMUX_PANE="%1"
export FLEET_OPEN_URL_BIN="$WORK/bin/open-url"
# a road with a receipt waits this long for it; a leg that answers sets its own
# (fleet-show.sh's receipt wait the same — its default is 12)
export FLEET_OPEN_ACK_WAIT=1 FLEET_SHOW_ACK_WAIT=1
OUT="$WORK/out"; export FLEET_SHOW_OUT="$OUT"
OPEN="$BIN/fleet-open.sh"
SECRET="$HOME/.config/claude-fleet/open.secret"

st_tally
TAB=$(printf '\t')
clients() { printf '%s\n' "$@" | tr '|' "$TAB" > "$STATE/clients"; }
nots() { python3 -c 'import json,sys; d=json.loads(sys.argv[1]); d.pop("ts",None); print(json.dumps(d,sort_keys=True,separators=(",",":")))' "$1"; }
pr() { nots "$("$OPEN" --print "$1" 2>/dev/null)"; }
want() { nots "$1"; }

# ---- REWRITE ----------------------------------------------------------------------
chk() {  # <label> <address> <expected JSON without ts>
  local got; got=$(pr "$2")
  [ "$got" = "$(want "$3")" ] && st_ok "REWRITE $1" || st_miss "REWRITE $1: $2 → $got"
}
chk ':port/path'      ':8765/d/x/'                 '{"v":1,"kind":"forward","rport":8765,"path":"/d/x/","scheme":"http","host":""}'
chk ':port bare'      ':3000'                      '{"v":1,"kind":"forward","rport":3000,"path":"/","scheme":"http","host":""}'
chk 'localhost URL'   'http://localhost:5173/a?b=1#c' '{"v":1,"kind":"forward","rport":5173,"path":"/a?b=1#c","scheme":"http","host":""}'
chk '127.0.0.1 https' 'https://127.0.0.1/x'        '{"v":1,"kind":"forward","rport":443,"path":"/x","scheme":"https","host":""}'
chk '[::1] no scheme' '[::1]:8080/'                '{"v":1,"kind":"forward","rport":8080,"path":"/","scheme":"http","host":""}'
chk 'host:port no scheme' 'localhost:9000/p'      '{"v":1,"kind":"forward","rport":9000,"path":"/p","scheme":"http","host":""}'
cat > "$STATE/serve.json" <<'J'
{"Web":{"box.example.ts.net:8446":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8765"}}},
        "box.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:9000"},"/api":{"Proxy":"http://localhost:7000/v1"}}},
        "box.example.ts.net:10000":{"Handlers":{"/":{"Proxy":"https://example.com"}}}}}
J
chk 'tailnet via serve' 'https://box.example.ts.net:8446/d/abc/' '{"v":1,"kind":"forward","rport":8765,"path":"/d/abc/","scheme":"http","host":""}'
chk 'tailnet longest mount' 'https://box.example.ts.net/api/users?x=1' '{"v":1,"kind":"forward","rport":7000,"path":"/v1/users?x=1","scheme":"http","host":""}'
chk 'tailnet short name' 'https://box/z'          '{"v":1,"kind":"forward","rport":9000,"path":"/z","scheme":"http","host":""}'
chk 'tailnet IP'      'https://100.64.0.7:8446/'  '{"v":1,"kind":"forward","rport":8765,"path":"/","scheme":"http","host":""}'
chk 'tailnet, proxy not loopback → url' 'https://box.example.ts.net:10000/' '{"v":1,"kind":"url","url":"https://box.example.ts.net:10000/","host":""}'
echo '{}' > "$STATE/serve.json"
chk 'tailnet, nothing serves it → url' 'https://box.example.ts.net:9999/' '{"v":1,"kind":"url","url":"https://box.example.ts.net:9999/","host":""}'
chk 'external URL'    'https://github.com/o/r/pull/1' '{"v":1,"kind":"url","url":"https://github.com/o/r/pull/1","host":""}'
chk 'external, no scheme' 'github.com/o/r'       '{"v":1,"kind":"url","url":"https://github.com/o/r","host":""}'
chk 'mailto'          'mailto:a@b.c'              '{"v":1,"kind":"url","url":"mailto:a@b.c","host":""}'
got=$(FLEET_OPEN_SSH_HOST=mac-c pr ':1/')
[ "$got" = "$(want '{"v":1,"kind":"forward","rport":1,"path":"/","scheme":"http","host":"mac-c"}')" ] \
  && st_ok "REWRITE host = FLEET_OPEN_SSH_HOST" || st_miss "REWRITE host hint: $got"
"$OPEN" --print ':99999' >/dev/null 2>&1; [ $? = 1 ] && st_ok "REWRITE port out of range → exit 1" || st_miss "REWRITE bad port rc"
"$OPEN" --print 'two words' >/dev/null 2>&1; [ $? = 1 ] && st_ok "REWRITE junk → exit 1" || st_miss "REWRITE junk rc"
ts=$("$OPEN" --print ':1' | python3 -c 'import json,sys; print(json.load(sys.stdin)["ts"])')
[ $(( $(date +%s) - ts )) -lt 60 ] 2>/dev/null && st_ok "REWRITE ts is now" || st_miss "REWRITE ts=$ts"
[ ! -e "$SECRET" ] && st_ok "--print sends nothing, makes no secret" || st_miss "--print made a secret"

# ---- BYTES + SECRET + CHANNEL -----------------------------------------------------
clients '100|/dev/ttyOLD|iTerm2 3.6.10' '300|/dev/ttyNEW|iTerm2 3.6.10' '200|/dev/ttyMID|xterm-256color'
rm -f "$OUT" "$STATE/lockcmd" "$STATE/lockcmds"
res=$("$OPEN" ':8765/d/x/' 2>"$WORK/err"); rc=$?
[ "$rc" = 0 ] && [ "$res" = unconfirmed ] && st_ok "stdout is one line unconfirmed (no receipt on the escape road)" || st_miss "result ($rc): $res / $(cat "$WORK/err")"
grep -q '没有回执.*链接：http://127.0.0.1:8765/d/x/' "$WORK/err" && st_ok "unconfirmed gives the link on stderr" || st_miss "unconfirmed link: $(cat "$WORK/err")"
[ "$(cat "$STATE/locked")" = /dev/ttyNEW ] && st_ok "CHANNEL newest iTerm2 client" || st_miss "CHANNEL locked $(cat "$STATE/locked")"
[ -f "$SECRET" ] && st_ok "SECRET created at ~/.config/claude-fleet/open.secret" || st_miss "SECRET missing"
perm=$(stat -c '%a' "$SECRET" 2>/dev/null || stat -f '%Lp' "$SECRET" 2>/dev/null)
[ "$perm" = 600 ] && st_ok "SECRET mode 0600" || st_miss "SECRET mode $perm"
sec=$(cat "$SECRET")
printf '%s' "$sec" | grep -Eq '^[0-9a-f]{64}$' && st_ok "SECRET 64 hex" || st_miss "SECRET shape"
verdict=$(python3 - "$OUT" "$sec" "$(pr ':8765/d/x/')" <<'PY'
import base64, json, re, sys
s = open(sys.argv[1], 'rb').read()
m = re.fullmatch(rb'\x1b\]1337;Custom=id=([0-9a-f]+):([A-Za-z0-9+/=]+)\x07', s)
if not m: print('shape', repr(s[:80])); sys.exit()
if m.group(1).decode() != sys.argv[2]: print('id'); sys.exit()
d = json.loads(base64.b64decode(m.group(2)))
d.pop('ts'); d.pop('id')
print('ok' if json.dumps(d, sort_keys=True, separators=(',', ':')) == sys.argv[3] else 'json ' + json.dumps(d))
PY
)
[ "$verdict" = ok ] && st_ok "BYTES ESC]1337;Custom=id=<secret>:<b64 JSON>BEL, nothing else" || st_miss "BYTES: $verdict"
grep -qF "$sec" "$WORK/err" && st_miss "SECRET leaked to stderr" || st_ok "SECRET not on stderr"
grep -qF "$sec" "$STATE/lockcmds" && st_miss "SECRET in the lock-command" || st_ok "SECRET not in the lock-command"
[ ! -f "$STATE/lockcmd" ] && st_ok "CHANNEL lock-command restored (unset)" || st_miss "CHANNEL left $(cat "$STATE/lockcmd")"
ls -d "$WORK"/fleet-show.* >/dev/null 2>&1 && st_miss "job/lock dir leaked" || st_ok "no job/lock dir left"
[ "$(cut -f2,3 "$HOME/.config/claude-fleet/open.last")" = "unconfirmed${TAB}forward" ] \
  && st_ok "RECORD open.last = unconfirmed forward" || st_miss "RECORD: $(cat "$HOME/.config/claude-fleet/open.last")"
grep -q 8765 "$HOME/.config/claude-fleet/open.last" && st_miss "RECORD holds the address" || st_ok "RECORD holds no address"

chmod 644 "$SECRET"; rm -f "$OUT"
"$OPEN" 'https://github.com/x' >/dev/null 2>&1
perm=$(stat -c '%a' "$SECRET" 2>/dev/null || stat -f '%Lp' "$SECRET" 2>/dev/null)
[ "$perm" = 600 ] && [ "$(cat "$SECRET")" = "$sec" ] && st_ok "SECRET loose → 0600, same secret" || st_miss "SECRET re-perm: $perm"
grep -q 'Custom=id=' "$OUT" && st_ok "url kind sent too" || st_miss "url kind not sent"

# ---- ITERM: the laptop script answers the escape (issue #3540) -------------------------
ROOT="$(cd "$BIN/.." && pwd)"
# the mini as the laptop's ssh reaches it: the remote command runs from this HOME,
# where .claude/fleet/bin is this checkout's bin/ (fleet_open.py's ACK_BIN)
mkdir -p "$HOME/.claude/fleet"; ln -sfn "$BIN" "$HOME/.claude/fleet/bin"
cat > "$WORK/bin/ssh" <<SSH
#!/bin/sh
printf '%s\n' "\$*" > "$STATE/ssh.argv"
for last; do :; done
cd "\$HOME" && sh -c "\$last"
SSH
chmod +x "$WORK/bin/ssh"
laptop() {  # <opened|open-failed|none> — fleet_open.py's handle() on the escape in $OUT
  ( for _ in $(seq 1 60); do [ -s "$OUT" ] && break; sleep 0.1; done
    [ "$1" = none ] && exit 0
    PYTHONDONTWRITEBYTECODE=1 FLEET_OPEN_CONF_DIR="$WORK/laptop" python3 - "$ROOT/extras/iterm2" "$OUT" "$1" <<'PY2'
import re, sys
sys.path.insert(0, sys.argv[1])
import fleet_open as fo
m = re.search(rb"Custom=id=[0-9a-f]+:([A-Za-z0-9+/=]+)\x07", open(sys.argv[2], "rb").read())
fo._open = lambda url: sys.argv[3] == "opened"
fo.handle(m.group(1).decode())
PY2
  ) &
}
iterm() {  # <opened|open-failed|none> → RES RC
  rm -f "$OUT" "$STATE/ssh.argv"; laptop "$1"
  RES=$(FLEET_OPEN_SSH_HOST=mini-a FLEET_OPEN_ACK_WAIT="${2:-5}" "$OPEN" 'https://github.com/x' 2>"$WORK/err"); RC=$?; wait
}
clients '300|/dev/ttyNEW|iTerm2 3.6.10'
iterm opened
[ "$RC" = 0 ] && [ "$RES" = opened ] && grep -q '那边已打开' "$WORK/err" && st_ok "ITERM the laptop opened it → opened" || st_miss "ITERM ok ($RC): $RES / $(cat "$WORK/err")"
case "$(cat "$STATE/ssh.argv" 2>/dev/null)" in
  "-o BatchMode=yes -o ConnectTimeout=10 mini-a bash .claude/fleet/bin/fleet-open.sh --ack "*" ok ''")
    st_ok "ITERM the receipt rides ssh to the payload's host: fleet-open.sh --ack <id> ok" ;;
  *) st_miss "ITERM ssh argv: $(cat "$STATE/ssh.argv" 2>/dev/null)" ;;
esac
grep -q 'ack-sent' "$WORK/laptop/log" && st_ok "ITERM the laptop logged ack-sent" || st_miss "ITERM laptop log: $(cat "$WORK/laptop/log" 2>/dev/null)"
iterm open-failed
[ "$RC" = 4 ] && case "$RES" in 'failed:the browser did not open it'*) true ;; *) false ;; esac   && grep -q '那边没打开' "$WORK/err" && st_ok "ITERM \`open\` failed on the laptop → failed:<why>, exit 4" || st_miss "ITERM fail ($RC): $RES / $(cat "$WORK/err")"
iterm none 1
[ "$RC" = 0 ] && [ "$RES" = unconfirmed ] && grep -q '没等到那边的回执' "$WORK/err" && grep -q '链接：https://github.com/x' "$WORK/err" \
  && st_ok "ITERM no answer (not installed / v1) → unconfirmed + the link" || st_miss "ITERM none ($RC): $RES / $(cat "$WORK/err")"
[ -n "$(find "$HOME/.config/claude-fleet/open-acks" -type f 2>/dev/null)" ] && st_miss "ITERM an ack file was left" || st_ok "ITERM ack files consumed"
ls -d "$WORK"/fleet-show.* >/dev/null 2>&1 && st_miss "ITERM job/lock dir left while waiting" || st_ok "ITERM no job/lock dir left"
rm -f "$WORK/bin/ssh"

# ---- FALLBACK ---------------------------------------------------------------------
fb() {  # <label> <expect stdout> <expect open-url arg> <cmd…>
  local label=$1 want=$2 arg=$3; shift 3
  rm -f "$OUT" "$STATE/openurl.argv"
  local res; res=$("$@" 2>"$WORK/err"); local rc=$?
  if [ "$rc" = 0 ] && [ "$res" = "$want" ] && [ ! -s "$OUT" ] && [ "$(cat "$STATE/openurl.argv" 2>/dev/null)" = "$arg" ]; then
    st_ok "FALLBACK $label → $res"
  else st_miss "FALLBACK $label → rc $rc res=$res arg=$(cat "$STATE/openurl.argv" 2>/dev/null) out=$(wc -c < "$OUT" 2>/dev/null)"; fi
}
clients '100|/dev/ttyOLD|iTerm2 3.6.10' '300|/dev/ttyPHONE|xterm-256color'
fb 'active client not iTerm2' unconfirmed 'http://127.0.0.1:8765/d/x/' "$OPEN" ':8765/d/x/'
grep -q 'ssh -L 8765:127.0.0.1:8765' "$WORK/err" && st_ok "FALLBACK names the ssh -L a loopback page needs" || st_miss "FALLBACK hint: $(cat "$WORK/err")"
grep -q 'ttyPHONE 是 xterm-256color' "$WORK/err" && st_ok "FALLBACK says why (fleet-show's words)" || st_miss "FALLBACK why"
fb 'tunnel took it' unconfirmed 'https://github.com/x' env FAKE_OPENURL_SAYS=sent:tunnel "$OPEN" 'https://github.com/x'
echo '{"Web":{"box.example.ts.net:8446":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8765"}}}}}' > "$STATE/serve.json"
fb 'tailnet page keeps its tailnet URL' unconfirmed 'https://box.example.ts.net:8446/d/a/' "$OPEN" 'https://box.example.ts.net:8446/d/a/'
clients '300|/dev/ttyNEW|iTerm2 3.6.10'
fb 'FLEET_OPEN=0' unconfirmed 'https://github.com/x' env FLEET_OPEN=0 "$OPEN" 'https://github.com/x'
fb 'no tmux' unconfirmed 'https://github.com/x' env -u TMUX "$OPEN" 'https://github.com/x'
[ "$(cut -f2 "$HOME/.config/claude-fleet/open.last")" = unconfirmed ] && st_ok "RECORD unconfirmed" || st_miss "RECORD fallback"

# ---- OPEN-URL's report (the real script, a tunnel listener we own) ------------------
LPORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
python3 -c 'import socket,sys
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1",int(sys.argv[1]))); s.listen(1); s.settimeout(20)
open(sys.argv[3],"w").close()
c,_=s.accept(); open(sys.argv[2],"wb").write(c.recv(4096))' "$LPORT" "$STATE/tunnel.got" "$STATE/tunnel.up" &
LPID=$!
for _ in $(seq 1 50); do [ -f "$STATE/tunnel.up" ] && break; sleep 0.1; done
res=$(OPEN_URL_REPORT=1 URL_OPENER_PORT="$LPORT" sh "$BIN/open-url.sh" 'https://example.com/z' 2>/dev/null)
wait "$LPID" 2>/dev/null; LPID=""
[ "$res" = sent:tunnel ] && grep -q 'https://example.com/z' "$STATE/tunnel.got" 2>/dev/null \
  && st_ok "OPEN-URL OPEN_URL_REPORT=1 → sent:tunnel, listener got the URL" || st_miss "OPEN-URL: $res / $(cat "$STATE/tunnel.got" 2>/dev/null)"
res=$(URL_OPENER_PORT="$LPORT" sh "$BIN/open-url.sh" '' 2>/dev/null)
[ -z "$res" ] && st_ok "OPEN-URL no URL → silent (unchanged)" || st_miss "OPEN-URL empty: $res"

# ---- FILE → fleet-show -------------------------------------------------------------
clients '300|/dev/ttyNEW|iTerm2 3.6.10'
printf 'hello' > "$WORK/note.txt"; rm -f "$OUT"
res=$("$OPEN" "$WORK/note.txt" 2>/dev/null); rc=$?
[ "$rc" = 0 ] && [ "$res" = unconfirmed ] && grep -q 'MultipartFile=' "$OUT" && st_ok "FILE → fleet-show download, unconfirmed" || st_miss "FILE ($rc): $res"
clients '300|/dev/ttyNEW|xterm-256color'
res=$("$OPEN" "$WORK/note.txt" 2>/dev/null); rc=$?
[ "$rc" = 2 ] && printf '%s' "$res" | grep -q "^PATH $WORK/note.txt" && case "$(printf '%s\n' "$res" | tail -n 1)" in failed:*) true ;; *) false ;; esac \
  && st_ok "FILE not iTerm2 → PATH + failed:…, exit 2" || st_miss "FILE fallback ($rc): $res"

# ---- RECEIPT: a thin 看台 here, its loop's --ack (issue #3538) ---------------------------
export FLEET_CONF_DIR="$HOME/.config/claude-fleet"
RV="$FLEET_CONF_DIR/remote-views"; mkdir -p "$RV"
ACKD="$FLEET_CONF_DIR/open-acks"
printf '/dev/ttyTHIN\tfleet-x\tthin\t1\t1\tcur=-\troute=\tdevice=\ttoken=TOK1\tfuid=u\tnode=box\n' > "$RV/Mac-1"
clients '100|/dev/ttyOLD|iTerm2 3.6.10' '300|/dev/ttyTHIN|tmux'
mkwhere() {  # <file> <via>
  printf '#!/bin/sh\necho '"'"'{"state":"active","source":"hub","via":"%s"}'"'"'\n' "$2" > "$1"; chmod +x "$1"
}
mkwhere "$WORK/bin/where-thin" thin
mkwhere "$WORK/bin/where-hub" local
# the loop: reads the 7502 written to FLEET_THIN_OPEN_OUT, answers --ack as fleet-thin.py does
loop() {  # <ok|fail|none> [why]
  ( for _ in $(seq 1 60); do [ -s "$WORK/thin.out" ] && break; sleep 0.1; done
    id=$(python3 -c 'import base64,json,re,sys
m = re.search(rb"\x1b\]7502;open;token=TOK1;j=([A-Za-z0-9+/=]+)\x07", open(sys.argv[1],"rb").read())
print(json.loads(base64.b64decode(m.group(1)))["id"])' "$WORK/thin.out" 2>/dev/null)
    [ "$1" = none ] || [ -z "$id" ] || bash "$OPEN" --ack "$id" "$1" "${2:-}" ) &
}
thin() {  # <ok|fail|none> [why] → RES RC
  rm -f "$WORK/thin.out" "$OUT"; loop "$@"
  RES=$(FLEET_OPEN_WHERE_CMD="$WORK/bin/where-thin" FLEET_THIN_OPEN_OUT="$WORK/thin.out" FLEET_OPEN_ACK_WAIT=3 \
        "$OPEN" ':8765/d/x/' 2>"$WORK/err"); RC=$?; wait
}
payload() {  # <python condition on d> — the 7502 payload in thin.out
  python3 -c 'import base64,json,re,sys
m = re.search(rb"j=([A-Za-z0-9+/=]+)\x07", open(sys.argv[1],"rb").read()); d = json.loads(base64.b64decode(m.group(1)))
sys.exit(0 if eval(sys.argv[2]) else 1)' "$WORK/thin.out" "$1" 2>/dev/null
}
thin ok
[ "$RC" = 0 ] && [ "$RES" = opened ] && [ ! -s "$OUT" ] && st_ok "RECEIPT thin loop ack ok → opened (no escape written)" || st_miss "RECEIPT ok ($RC): $RES / $(cat "$WORK/err")"
payload 'd["rport"] == 8765 and d["path"] == "/d/x/" and re.fullmatch("[0-9a-f]+", d["id"])' \
  && st_ok "RECEIPT 7502 payload carries rport/path + a hex id" || st_miss "RECEIPT payload"
thin fail 'the browser opener failed'
[ "$RC" = 4 ] && [ "$RES" = 'failed:the browser opener failed' ] && st_ok "RECEIPT ack fail → failed:<why>, exit 4" || st_miss "RECEIPT fail ($RC): $RES"
thin none
[ "$RC" = 0 ] && [ "$RES" = unconfirmed ] && grep -q '没等到它的回执' "$WORK/err" && grep -q '链接：' "$WORK/err" \
  && st_ok "RECEIPT no ack within the wait → unconfirmed + the link" || st_miss "RECEIPT none ($RC): $RES / $(cat "$WORK/err")"
[ -n "$(find "$ACKD" -type f 2>/dev/null)" ] && st_miss "RECEIPT an ack file was left" || st_ok "RECEIPT ack files consumed"
bash "$OPEN" --ack 'not-hex' ok >/dev/null 2>&1; [ $? = 1 ] && st_ok "RECEIPT --ack refuses a bad id" || st_miss "RECEIPT --ack bad id"

# the hub's client: its done/failed answer is the receipt
hubact() {  # <state> <result>
  printf 'print(%s)\n' "'{\"state\":\"$1\",\"result\":\"$2\",\"client\":{\"device\":\"Mac\"}}'" > "$WORK/bin/actions"
  chmod +x "$WORK/bin/actions"
  RES=$(FLEET_OPEN_WHERE_CMD="$WORK/bin/where-hub" FLEET_OPEN_ACTIONS_BIN="$WORK/bin/actions" "$OPEN" 'https://github.com/x' 2>"$WORK/err"); RC=$?
}
hubact 'done' opened; [ "$RC" = 0 ] && [ "$RES" = opened ] && st_ok "RECEIPT hub client done:opened → opened" || st_miss "RECEIPT hub done ($RC): $RES"
hubact failed 'no browser'; [ "$RC" = 4 ] && [ "$RES" = 'failed:no browser' ] && st_ok "RECEIPT hub client failed → failed:<why>" || st_miss "RECEIPT hub failed ($RC): $RES"
hubact 'done' 'link:tailnet'; [ "$RES" = unconfirmed ] && st_ok "RECEIPT hub client gave a link → unconfirmed" || st_miss "RECEIPT hub link: $RES"

# ---- VIA: the person watches us through another machine's 看台 ---------------------------
rm -f "$RV/Mac-1"
printf '/dev/ttyVIA\tfleet-x\tthin\t1\t1\tcur=-\troute=\tdevice=\ttoken=\tfuid=u\tnode=box\n' > "$RV/Mac-1-via-home2"
clients '100|/dev/ttyOLD|iTerm2 3.6.10' '300|/dev/ttyVIA|tmux'
cat > "$WORK/bin/relay" <<RELAY
#!/bin/sh
printf '%s\n' "\$*" > "$STATE/relay.argv"
echo 'fleet-open: (the home) chatter' >&2
echo "\${FAKE_RELAY_SAYS:-opened}"
RELAY
chmod +x "$WORK/bin/relay"
echo '{"Web":{"box.example.ts.net:8446":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8765"}}}}}' > "$STATE/serve.json"
rm -f "$OUT"
RES=$(FLEET_OPEN_WHERE_CMD="$WORK/bin/where-thin" FLEET_OPEN_RELAY_CMD="$WORK/bin/relay" \
      "$OPEN" 'https://box.example.ts.net:8446/d/a/' 2>"$WORK/err"); RC=$?
[ "$RC" = 0 ] && [ "$RES" = opened ] && [ ! -s "$OUT" ] && st_ok "VIA relayed to the home, its result is ours" || st_miss "VIA ($RC): $RES / $(cat "$WORK/err")"
case "$(cat "$STATE/relay.argv")" in
  "home2 bash .claude/fleet/bin/fleet-open.sh --from-peer box:$(id -un) -- http://127.0.0.1:8765/d/a/")
    st_ok "VIA asks the home with --from-peer <node>:<login> and the LOOPBACK URL" ;;
  *) st_miss "VIA argv: $(cat "$STATE/relay.argv")" ;;
esac
RES=$(FAKE_RELAY_SAYS='failed:no thin client of the person on the home' FLEET_OPEN_WHERE_CMD="$WORK/bin/where-thin" \
      FLEET_OPEN_RELAY_CMD="$WORK/bin/relay" "$OPEN" ':8765/' 2>/dev/null); RC=$?
[ "$RC" = 4 ] && [ "$RES" = 'failed:no thin client of the person on the home' ] && st_ok "VIA the home's failure is ours" || st_miss "VIA fail ($RC): $RES"
RES=$(FAKE_RELAY_SAYS='usage' FLEET_OPEN_WHERE_CMD="$WORK/bin/where-thin" \
      FLEET_OPEN_RELAY_CMD="$WORK/bin/relay" "$OPEN" ':8765/' 2>"$WORK/err"); RC=$?
[ "$RES" = unconfirmed ] && grep -q '改走老路' "$WORK/err" && st_ok "VIA an older home → the old roads" || st_miss "VIA old home: $RES / $(cat "$WORK/err")"
rm -f "$RV/Mac-1-via-home2"

# ---- PEER: this machine is the home, asked by the session's machine ----------------------
printf '/dev/ttyTHIN\tfleet-x\tthin\t1\t1\tcur=-\troute=\tdevice=\ttoken=TOK1\tfuid=u\tnode=home2\n' > "$RV/Mac-1"
clients '300|/dev/ttyTHIN|tmux'
printf '#!/bin/sh\nprintf "%%s\\n" "$*" > "%s/fwd.argv"\necho 41234\n' "$STATE" > "$WORK/bin/fwd"; chmod +x "$WORK/bin/fwd"
rm -f "$WORK/thin.out"; loop ok
RES=$(FLEET_OPEN_WHERE_CMD="$WORK/bin/where-thin" FLEET_OPEN_FWD_CMD="$WORK/bin/fwd" FLEET_THIN_OPEN_OUT="$WORK/thin.out" \
      FLEET_OPEN_ACK_WAIT=3 "$OPEN" --from-peer mac-c:carol -- 'http://127.0.0.1:8765/d/a/' 2>"$WORK/err"); RC=$?; wait
[ "$RC" = 0 ] && [ "$RES" = opened ] && st_ok "PEER the home's 看台 loop opened it" || st_miss "PEER ($RC): $RES / $(cat "$WORK/err")"
[ "$(cat "$STATE/fwd.argv" 2>/dev/null)" = "mac-c carol 8765" ] && st_ok "PEER forwards the peer's port over the link" || st_miss "PEER fwd argv: $(cat "$STATE/fwd.argv" 2>/dev/null)"
payload 'd["rport"] == 41234 and d["path"] == "/d/a/" and d["node"] == "mac-c"' \
  && st_ok "PEER the loop is handed the HOME's port" || st_miss "PEER payload"
# The home as `fleet-peerlink.py exec` really runs it (2026-12-04): a NON-LOGIN ssh —
# PATH=/usr/bin:/bin (no tmux on it), no $TMUX, no locale. Its tmux lives in a
# FLEET_TOOL_DIRS dir only, and (as a real tmux does) prints a -F TAB as `_` unless
# the locale is UTF-8. Nothing faked past the tmux: fleet_sockets, fc_clients and
# thin_open run for real.
mkdir -p "$WORK/hometools" "$FLEET_CONF_DIR/fleets/fleet-x"
# a bare non-login PATH (/usr/bin:/bin) — but one with no tmux on it: a runner
# whose /usr/bin carries a real tmux gets the same dirs as links, tmux left out
BAREPATH=/usr/bin:/bin
if [ -x /usr/bin/tmux ] || [ -x /bin/tmux ]; then
  mkdir -p "$WORK/barebin"
  for _b in /usr/bin/* /bin/*; do
    case "${_b##*/}" in tmux) continue ;; esac
    [ -e "$WORK/barebin/${_b##*/}" ] || ln -s "$_b" "$WORK/barebin/${_b##*/}"
  done
  BAREPATH="$WORK/barebin"
fi
echo 'FLEET_SESSION=fleet-x' > "$FLEET_CONF_DIR/fleets/fleet-x/conf"
cat > "$WORK/hometools/tmux" <<HT
#!/bin/sh
[ "\$1" = -L ] && { [ "\$2" = fleet-x ] || exit 1; shift 2; }
case "\$1" in
  has-session) exit 0 ;;
  list-clients)
    case "\${LC_ALL:-\${LC_CTYPE:-\${LANG:-}}}" in *UTF-8*|*utf8*|*UTF8*|*utf-8*) cat "$STATE/clients" ;;
      *) tr '\t' '_' < "$STATE/clients" ;; esac ;;
  *) exit 1 ;;
esac
HT
chmod +x "$WORK/hometools/tmux"
rm -f "$WORK/thin.out"; loop ok
RES=$(env -i PATH="$BAREPATH" HOME="$HOME" FLEET_CONF_DIR="$FLEET_CONF_DIR" FLEET_TOOL_DIRS="$WORK/hometools" \
        TMPDIR="$WORK" FLEET_OPEN_WHERE_CMD="$WORK/bin/where-thin" FLEET_THIN_OPEN_OUT="$WORK/thin.out" FLEET_OPEN_ACK_WAIT=3 \
        bash "$OPEN" --from-peer mac-c:carol -- 'https://github.com/x' 2>"$WORK/err"); RC=$?; wait
[ "$RC" = 0 ] && [ "$RES" = opened ] && st_ok "PEER under a bare non-login ssh env: tmux found off FLEET_TOOL_DIRS, the UTF-8 rows parse, its 看台 opened it" \
  || st_miss "PEER bare env ($RC): $RES / $(cat "$WORK/err")"
payload 'd.get("url") == "https://github.com/x"' && st_ok "PEER bare env: the 7502 reached the home's 看台" || st_miss "PEER bare env payload"
# (last: the doctor leg below reads this failure as open.last)
RES=$(FLEET_OPEN_WHERE_CMD="$WORK/bin/where-thin" FLEET_OPEN_FWD_CMD=false "$OPEN" --from-peer mac-c:carol -- ':8765/' 2>/dev/null); RC=$?
[ "$RC" = 4 ] && case "$RES" in failed:*) true ;; *) false ;; esac && st_ok "PEER no link to the peer → failed" || st_miss "PEER no link ($RC): $RES"
rm -f "$RV/Mac-1"

clients '300|/dev/ttyNEW|iTerm2 3.6.10'

# ---- DOCTOR's open line ---------------------------------------------------------------
doctor_open() {
  FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/conf" sh "$BIN/fleet-doctor.sh" 2>/dev/null \
    | grep -aE '^[[:space:]]+(PASS|WARN|FAIL|INFO)[[:space:]]+open ' | head -1
}
mkdir -p "$WORK/conf"
# three whole doctor runs at once, each on its own copy of HOME: as is, the
# secret loosened, the secret and the last result gone
for i in 1 2 3; do rm -rf "$WORK/dh$i"; cp -Rp "$HOME" "$WORK/dh$i"; done
chmod 644 "$WORK/dh2/.config/claude-fleet/open.secret"
rm -f "$WORK/dh3/.config/claude-fleet/open.secret" "$WORK/dh3/.config/claude-fleet/open.last"
dpids=''
for i in 1 2 3; do ( HOME="$WORK/dh$i" doctor_open > "$WORK/dh$i.row" ) & dpids="$dpids $!"; done
for p in $dpids; do wait "$p"; done
l=$(cat "$WORK/dh1.row")
case "$l" in *PASS*failed*) st_ok "DOCTOR PASS names the last result" ;; *) st_miss "DOCTOR pass: $l" ;; esac
case "$(cat "$WORK/dh2.row")" in *WARN*0600*) st_ok "DOCTOR loose secret → WARN" ;; *) st_miss "DOCTOR loose: $(cat "$WORK/dh2.row")" ;; esac
case "$(cat "$WORK/dh3.row")" in *INFO*first*) st_ok "DOCTOR no secret → INFO" ;; *) st_miss "DOCTOR none: $(cat "$WORK/dh3.row")" ;; esac

st_done
