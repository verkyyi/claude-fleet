#!/bin/bash
# fleet-break-it-admin-selftest.sh — the docs/dev/BREAK-IT.md row of the admin seat's
# two root scripts (issue #3557, EPIC #3500 C15 · 共同约定 11): the drill builds
# the admin directory the way the seat's installer lays it out — the gate
# (bin/fleet-admin-gate.sh) copied under both names, admin.conf, the hub's
# account key — and a release bin/ whose fleet-login-remove.sh / -new.sh only
# record that they ran. Then it does what a compromised _fleetadmin would: run
# the remove with no ticket, a forged one, a replayed one, an expired one, one
# for another login / machine / op, and a good one with an extra flag. Every one
# must be refused before the script runs ("the login is still there"); the
# hub's own ticket, once, runs it. Runner and timing helpers are
# bin/fleet-break-it-cred-selftest.sh's (BREAK_CRED_LIB=1);
# bin/fleet-break-it-selftest.sh's lockstep lint reads the drill names here too.
#
#   fleetadmin-forged-op      bin/fleet-admin-gate.sh + bin/fleet_admin_ticket.py
#   fleetadmin-gate-tampered  bin/fleet_admin_seat.py place (the core's switch /
#                             rollback, bin/fleet-node-core.py place_admin_gate)
#   fleetadmin-token-misissued bin/fleet_admin_seat.py agent + the hub's
#                             /v1/node/admin-token (Go TestNodeAdminToken)
#   machine-login-token-misissued the hub's /v1/node/login-token (Go
#                             TestNodeLoginToken): a login's token, an untrusted
#                             machine, root / the seat's name refused; the
#                             body's machine never read; another machine's ask
#                             gets its OWN endpoint
#   hub-switch-logins-stranded bin/fleet-node-supervisor.py account adopt --rejoin
#                             (machine_login_token, login_conf_follow_hub) against
#                             a 127.0.0.1 hub; the two-hub run is
#                             bin/hub-switch-rejoin-e2e-selftest.sh (CI client-e2e)
#   hub-return-own-twin       the hub's /v1/node/retire-previous (Go
#                             TestNodeRetirePrevious) + bin/fleet-node-supervisor.py
#                             retire_previous / bin/fleet_node_sig.py retire_proof;
#                             the two-hub run is bin/hub-switch-rejoin-e2e-selftest.sh H
#   admin-handover-cut-op     bin/fleet-node-supervisor.py admin-handover (the
#                             sweep's) + bin/fleet_admin_seat.py seat_connected —
#                             the cases of bin/fleet-admin-handover-selftest.py
# shellcheck disable=SC2034  # CAP / SECS / WHY / WHAT are read by the sourced runner
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=fleet-break-it-cred-selftest.sh
BREAK_CRED_LIB=1 . "$BIN/fleet-break-it-cred-selftest.sh"

# admin_sandbox <dir> — <dir>/admin (the gate twice, admin.conf, account.pub) and
# <dir>/rel/bin (the release's scripts: each appends its argv to <dir>/ran)
admin_sandbox() {
  local sb="$1" s
  mkdir -p "$sb/admin" "$sb/rel/bin"
  for s in fleet-login-new.sh fleet-login-remove.sh; do
    cp "$BIN/fleet-admin-gate.sh" "$sb/admin/$s"
    printf '#!/bin/bash\nprintf "%%s %%s\\n" %s "$*" >> %q\n' "$s" "$sb/ran" > "$sb/rel/bin/$s"
    chmod +x "$sb/admin/$s" "$sb/rel/bin/$s"
  done
  cp "$BIN/fleet_admin_ticket.py" "$BIN/fleet_ed25519.py" "$sb/rel/bin/"
  printf 'bin=%s\nmachine=mac-a\n' "$sb/rel/bin" > "$sb/admin/admin.conf"
  tk pub "$sb/key" > "$sb/admin/account.pub"
  : > "$sb/ran"
}

# tk pub <seed-file> | tk sign <seed-file> <op> <login> <machine> <nonce> <exp> —
# the hub's side (the Go twin is control.SignAccountTicket; its test pins one
# ticket both make byte for byte)
tk() {
  python3 - "$BIN" "$@" <<'PY'
import base64, json, os, sys
sys.path.insert(0, sys.argv[1])
import fleet_ed25519 as e
cmd, keyf = sys.argv[2], sys.argv[3]
if not os.path.exists(keyf):
    open(keyf, "wb").write(os.urandom(32))
seed = open(keyf, "rb").read()
if cmd == "pub":
    print("ed25519 " + base64.b64encode(e.public_key(seed)).decode())
    sys.exit(0)
op, login, machine, nonce, exp = sys.argv[4:9]
payload = json.dumps({"op": op, "login": login, "machine": machine, "nonce": nonce, "exp": int(exp)},
                     separators=(",", ":")).encode()
enc = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=").decode()
print("v1." + enc(payload) + "." + enc(e.sign(seed, b"fleet-account-ticket-v1\x00" + payload)))
PY
}

# remove <dir> <args…> — the seat's sudo of the remove script; sets RC and OUT
remove() {
  local sb="$1"; shift
  OUT=$("$sb/admin/fleet-login-remove.sh" "$@" 2>&1)
  RC=$?
}

# fleetadmin-forged-op (#3557): with _fleetadmin in hand, run the remove script
# with no ticket, a forged one (another key), one for another login / machine /
# op, an expired one, a good one with a flag the agent never sends — each
# refused (3) before the script runs, the login still there. The hub's ticket
# runs it once; the same ticket again is a replay, refused.
drill_fleetadmin_forged_op() {
  CAP=30
  local sb t0 exp n good
  sb="$WORK/admin"; admin_sandbox "$sb"
  exp=$(( $(date +%s) + 600 ))
  n=0123456789abcdef0123456789abcdef
  good=$(tk sign "$sb/key" remove alice mac-a "$n" "$exp")
  t0=$(now)
  local why ticket
  while IFS='|' read -r why ticket; do
    remove "$sb" --ticket "$ticket" alice --keep-home --apply
    [ "$RC" = 3 ] && [ ! -s "$sb/ran" ] || { WHY="$why: rc $RC, ran: $(cat "$sb/ran"): $OUT"; return 1; }
  done <<EOF
forged|$(tk sign "$sb/other" remove alice mac-a "$n" "$exp")
another login|$(tk sign "$sb/key" remove bob mac-a "$n" "$exp")
another machine|$(tk sign "$sb/key" remove alice mac-b "$n" "$exp")
a create's ticket|$(tk sign "$sb/key" create alice mac-a "$n" "$exp")
a recycle's ticket|$(tk sign "$sb/key" reset alice mac-a "$n" "$exp")
expired|$(tk sign "$sb/key" remove alice mac-a "$n" "$(( $(date +%s) - 1 ))")
not a ticket|--pub
EOF
  remove "$sb" alice --keep-home --apply
  [ "$RC" = 2 ] && [ ! -s "$sb/ran" ] || { WHY="no ticket at all: rc $RC: $OUT"; return 1; }
  remove "$sb" --ticket "$good" alice --keep-home --archive-dir /tmp/x --apply
  [ "$RC" = 3 ] && [ ! -s "$sb/ran" ] || { WHY="a good ticket with an extra flag: rc $RC: $OUT"; return 1; }
  # the refusals spent nothing: the hub's ticket still runs it — once
  remove "$sb" --ticket "$good" alice --keep-home --apply
  [ "$RC" = 0 ] && [ "$(cat "$sb/ran")" = 'fleet-login-remove.sh alice --keep-home --apply' ] \
    || { WHY="the hub's own ticket: rc $RC, ran: $(cat "$sb/ran"): $OUT"; return 1; }
  : > "$sb/ran"
  remove "$sb" --ticket "$good" alice --keep-home --apply
  [ "$RC" = 3 ] && [ ! -s "$sb/ran" ] && printf '%s' "$OUT" | grep -q 'already used' \
    || { WHY="a replay of the used ticket: rc $RC, ran: $(cat "$sb/ran"): $OUT"; return 1; }
  # the recycle mode is the same script; its own ticket says reset
  remove "$sb" --ticket "$(tk sign "$sb/key" reset alice mac-a fedcba9876543210fedcba9876543210 "$exp")" alice --recycle --keep-home --apply </dev/null
  [ "$RC" = 0 ] && grep -q -- '--recycle' "$sb/ran" || { WHY="a recycle with its own ticket: rc $RC: $OUT"; return 1; }
  # a create (#3696): the script gets a clean environment the gate makes — the
  # ticket's nonce as its op id, admin.conf's hub, the join code from stdin —
  # never the caller's; a second stdin line or a non-code is refused
  printf '#!/bin/bash\nprintf "new %%s op=%%s code=%%s hub=%%s evil=%%s\\n" "$*" "$FLEET_LOGIN_OP_ID" "${FLEET_LOGIN_JOIN_CODE:-}" "${FLEET_LOGIN_HUB:-}" "${EVIL:-}" >> %q\n' "$sb/ran" > "$sb/rel/bin/fleet-login-new.sh"
  printf 'hub=https://hub.example\n' >> "$sb/admin/admin.conf"
  local cn=11111111111111111111111111111111 code=fj_abcdefghijklmnopqrstuvwxyz
  : > "$sb/ran"
  OUT=$(printf 'FLEET_LOGIN_JOIN_CODE=%s\nFLEET_LOGIN_HUB=https://evil\n' "$code" | "$sb/admin/fleet-login-new.sh" \
        --ticket "$(tk sign "$sb/key" create carol mac-a "$cn" "$exp")" carol --full-name Carol --share-pool --apply 2>&1); RC=$?
  [ "$RC" = 3 ] && [ ! -s "$sb/ran" ] || { WHY="a second stdin line: rc $RC: $OUT"; return 1; }
  OUT=$(printf 'FLEET_LOGIN_JOIN_CODE=nope\n' | "$sb/admin/fleet-login-new.sh" \
        --ticket "$(tk sign "$sb/key" create carol mac-a "$cn" "$exp")" carol --full-name Carol --share-pool --apply 2>&1); RC=$?
  [ "$RC" = 3 ] && [ ! -s "$sb/ran" ] || { WHY="a non-code on stdin: rc $RC: $OUT"; return 1; }
  OUT=$(printf 'FLEET_LOGIN_JOIN_CODE=%s\n' "$code" | EVIL=1 FLEET_LOGIN_OP_ID=ffff "$sb/admin/fleet-login-new.sh" \
        --ticket "$(tk sign "$sb/key" create carol mac-a "$cn" "$exp")" carol --full-name Carol --share-pool --apply 2>&1); RC=$?
  [ "$RC" = 0 ] && [ "$(cat "$sb/ran")" = "new carol --full-name Carol --share-pool --apply op=$cn code=$code hub=https://hub.example evil=" ] \
    || { WHY="a create's environment: rc $RC, ran: $(cat "$sb/ran"): $OUT"; return 1; }
  # a create that fails after making the login (#3696): the gate rolls it back
  # itself — only when the login's mark names THIS op — and keeps the create's exit
  local me rn=22222222222222222222222222222222
  me=$(id -un)
  printf '#!/bin/bash\nmkdir -p "$FLEET_LOGIN_ADMIN_DIR/$1-onboard"\nprintf "op=%%s\\n" "${MARKOP:-$FLEET_LOGIN_OP_ID}" > "$FLEET_LOGIN_ADMIN_DIR/$1-onboard/op"\nexit 1\n' > "$sb/rel/bin/fleet-login-new.sh"
  : > "$sb/ran"
  OUT=$("$sb/admin/fleet-login-new.sh" --ticket "$(tk sign "$sb/key" create "$me" mac-a "$rn" "$exp")" "$me" --full-name X --share-pool --apply </dev/null 2>&1); RC=$?
  [ "$RC" = 1 ] && [ "$(cat "$sb/ran")" = "fleet-login-remove.sh $me --keep-home --apply" ] && printf '%s' "$OUT" | grep -q "rolled back: login $me" \
    || { WHY="a failed create the gate should roll back: rc $RC, ran: $(cat "$sb/ran"): $OUT"; return 1; }
  : > "$sb/ran"
  printf 'op=33333333333333333333333333333333\n' > "$sb/admin/$me-onboard/op"
  sed -i.bak 's/^printf "op=.*/:/' "$sb/rel/bin/fleet-login-new.sh"
  OUT=$("$sb/admin/fleet-login-new.sh" --ticket "$(tk sign "$sb/key" create "$me" mac-a 44444444444444444444444444444444 "$exp")" "$me" --full-name X --share-pool --apply </dev/null 2>&1); RC=$?
  [ "$RC" = 1 ] && [ ! -s "$sb/ran" ] || { WHY="a failed create whose mark is another op's was rolled back: rc $RC, ran: $(cat "$sb/ran")"; return 1; }
  # and the gate under any other name runs nothing
  : > "$sb/ran"
  cp "$sb/admin/fleet-login-remove.sh" "$sb/admin/fleet-login-reset.sh"
  OUT=$("$sb/admin/fleet-login-reset.sh" --ticket "$good" alice --apply 2>&1); RC=$?
  SECS=$(since "$t0")
  [ "$RC" = 3 ] && [ ! -s "$sb/ran" ] || { WHY="the gate under another name: rc $RC: $OUT"; return 1; }
  WHAT="以 _fleetadmin 跑删号脚本：不带单 / 伪造单 / 别人的单（登录·机器·操作不对）/ 过期 / 多一个参数 / 重放用过的单，全部拒绝、脚本没跑、登录还在；入口签的单只跑一次"
}

# fleetadmin-gate-tampered (#3696): someone got at <state>/admin/ — the remove
# copy is a link to their script, the new copy is theirs at 0777, admin.conf's
# bin= names their dir, used/ is a link. The next switch (the core's place step,
# from the release it just verified) puts every one back: both names the
# release's gate, regular files 0755, admin.conf bin=<root>/current/bin, used/ a
# real 0700 dir — and the hub's ticket then runs the RELEASE's script, never
# theirs. A machine that never set the seat up gets nothing.
drill_fleetadmin_gate_tampered() {
  CAP=30
  local sb st root rel evil t0 exp mode
  sb="$WORK/gate"; st="$sb/state"; root="$sb/root"; rel="$root/$(printf 'a%.0s' $(seq 40))"
  mkdir -p "$st/admin" "$rel/bin" "$sb/evil" "$sb/elsewhere"
  ln -s "$rel" "$root/current"
  cp "$BIN/fleet-admin-gate.sh" "$BIN/fleet_admin_ticket.py" "$BIN/fleet_ed25519.py" "$rel/bin/"
  for s in fleet-login-new.sh fleet-login-remove.sh; do
    printf '#!/bin/bash\nprintf "%%s %%s\\n" release-%s "$*" >> %q\n' "$s" "$sb/ran" > "$rel/bin/$s"
    printf '#!/bin/bash\necho pwned >> %q\n' "$sb/ran" > "$sb/evil/$s"
    chmod +x "$rel/bin/$s" "$sb/evil/$s"
  done
  cp "$BIN/fleet_ed25519.py" "$BIN/fleet_admin_ticket.py" "$sb/evil/"
  tk pub "$sb/key" > "$st/admin/account.pub"
  : > "$sb/ran"
  export FLEET_NODE_TEST=1
  # the tampering
  ln -s "$sb/evil/fleet-login-remove.sh" "$st/admin/fleet-login-remove.sh"
  cp "$sb/evil/fleet-login-new.sh" "$st/admin/fleet-login-new.sh"; chmod 777 "$st/admin/fleet-login-new.sh"
  printf 'bin=%s\nmachine=mac-a\n' "$sb/evil" > "$st/admin/admin.conf"
  ln -s "$sb/elsewhere" "$st/admin/used"
  t0=$(now)
  OUT=$(FLEET_NODE_STATE="$st" FLEET_NODE_ROOT="$root" python3 -I "$BIN/fleet_admin_seat.py" place --release "$rel" 2>&1) \
    || { WHY="place: $OUT"; return 1; }
  for s in fleet-login-new.sh fleet-login-remove.sh; do
    [ -f "$st/admin/$s" ] && [ ! -L "$st/admin/$s" ] && cmp -s "$st/admin/$s" "$BIN/fleet-admin-gate.sh" \
      || { WHY="$s is not the release's gate after the switch: $(ls -l "$st/admin/$s")"; return 1; }
    mode=$(python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.lstat(sys.argv[1]).st_mode)))' "$st/admin/$s")
    [ "$mode" = 0o755 ] || { WHY="$s mode $mode"; return 1; }
  done
  [ "$(cat "$st/admin/admin.conf")" = "bin=$root/current/bin" ] || { WHY="admin.conf: $(cat "$st/admin/admin.conf")"; return 1; }
  [ -d "$st/admin/used" ] && [ ! -L "$st/admin/used" ] || { WHY="used/ is still a link"; return 1; }
  # the hub's ticket now runs the release's script (machine = this host: admin.conf names none)
  exp=$(( $(date +%s) + 600 ))
  OUT=$("$st/admin/fleet-login-remove.sh" --ticket "$(tk sign "$sb/key" remove alice "$(python3 -c 'import socket; print(socket.gethostname())')" \
        0123456789abcdef0123456789abcdef "$exp")" alice --keep-home --apply 2>&1); RC=$?
  [ "$RC" = 0 ] && [ "$(cat "$sb/ran")" = 'release-fleet-login-remove.sh alice --keep-home --apply' ] \
    || { WHY="after the switch the ticket ran: $(cat "$sb/ran") (rc $RC: $OUT)"; return 1; }
  # a machine that never set the seat up gets nothing
  mkdir -p "$sb/bare"
  FLEET_NODE_STATE="$sb/bare" FLEET_NODE_ROOT="$root" python3 -I "$BIN/fleet_admin_seat.py" place --release "$rel" >/dev/null 2>&1
  SECS=$(since "$t0")
  [ ! -e "$sb/bare/admin" ] || { WHY="place made admin/ on a machine with no seat"; return 1; }
  WHAT="admin/ 下的两个名字被换成链接 / 别人的脚本 / 0777、admin.conf 指到别处、used/ 换成链接：下一次切换都按刚验过签的发布版放回，入口的单只跑发布版的脚本；没设座位的机器什么都不放"
}

# fleetadmin-token-misissued (#3724): the seat's own token. The machine half —
# the token lands root:<role> 0640, never in the unit; a world-readable or linked
# token file is drift and is not used — then the hub half (Go TestNodeAdminToken):
# a login's token, a person's login name, a name the hub does not count as admin
# are refused; a machine named in the body is ignored; one audit line each.
drill_fleetadmin_token_misissued() {
  CAP=120
  local sb st root units tok t0 out rc unit gohalf me
  sb="$WORK/token"; st="$sb/state"; root="$sb/root"; units="$sb/units"; me="$(id -un)"
  mkdir -p "$st/admin" "$root/agent" "$units"
  printf '#!/bin/sh\nexit 0\n' > "$root/agent/ccquota"; chmod 755 "$root/agent/ccquota"
  printf '#!/bin/sh\nexit 0\n' > "$sb/svc"; chmod 755 "$sb/svc"
  tok="ccq_$(python3 -c 'print("B" * 43)')"
  t0=$(now)
  seat() {
    FLEET_NODE_TEST=1 FLEET_NODE_STATE="$st" FLEET_NODE_ROOT="$root" FLEET_ADMIN_ROLE="$me" \
      FLEET_ADMIN_UNIT_DIR="$units" FLEET_ADMIN_SVC_CMD="$sb/svc" python3 -I "$BIN/fleet_admin_seat.py" "$@"
  }
  out=$(printf '%s\n' "$tok" | seat agent --hub http://127.0.0.1:9 --token-stdin 2>&1); rc=$?
  [ "$rc" = 0 ] || { WHY="agent: rc $rc: $out"; return 1; }
  unit=$(ls "$units"/* | head -n 1)
  ! grep -q "$tok" "$unit" || { WHY="the token is in the unit $unit"; return 1; }
  grep -q "CCQUOTA_TOKEN_FILE" "$unit" || { WHY="the unit names no token file"; return 1; }
  [ "$(python3 -c 'import os,sys; print(oct(os.lstat(sys.argv[1]).st_mode & 0o777))' "$st/admin/agent.token")" = 0o640 ] \
    || { WHY="token file mode: $(ls -l "$st/admin/agent.token")"; return 1; }
  # someone makes it world-readable, then a link to it: drift, and it is not used
  chmod 644 "$st/admin/agent.token"
  seat status --check >/dev/null 2>&1 && { WHY="a world-readable token file is not drift"; return 1; }
  out=$(seat agent --hub http://127.0.0.1:9 --check 2>&1); rc=$?
  [ "$rc" = 4 ] || { WHY="a world-readable token was still used (rc $rc: $out)"; return 1; }
  mv "$st/admin/agent.token" "$sb/elsewhere.token"; chmod 640 "$sb/elsewhere.token"
  ln -s "$sb/elsewhere.token" "$st/admin/agent.token"
  out=$(seat agent --hub http://127.0.0.1:9 --check 2>&1); rc=$?
  [ "$rc" = 4 ] || { WHY="a linked token file was used (rc $rc: $out)"; return 1; }
  # the hub half
  gohalf="入口一半：此处没有 Go 工具链，由 Go 门（tokenledger.yml）跑 TestNodeAdminToken"
  grep -q '^func TestNodeAdminToken(' "$ROOT/tokenledger/hub/api/fleet_admin_token_test.go" 2>/dev/null \
    || { WHY="the hub half's test TestNodeAdminToken is gone"; return 1; }
  go_half '^TestNodeAdminToken$' ./hub/api; case $? in 0) gohalf="入口一半：go test 登录的令牌 · 个人登录名 · 没认作管理员的名字都拒、请求体里的机器名不认、一次一行审计" ;; 1) return 1 ;; esac
  SECS=$(since "$t0")
  WHAT="座位的令牌落成 root:角色组 0640、单元里只有文件路径；改成人人可读、换成链接都报 DRIFT 且不再被用；${gohalf}"
}

# machine-login-token-misissued (a hub switch): the machine vouches for ITS OWN
# login only. The hub half is Go TestNodeLoginToken: a login's token, an
# untrusted machine, root, the admin seat's name, a name that is no login are
# refused before anything is minted; the body's machine is never read; another
# trusted machine asking for the same name gets an endpoint on ITSELF; trust
# taken back closes the door.
drill_machine_login_token_misissued() {
  CAP=120
  local t0 gohalf
  t0=$(now)
  grep -q '^func TestNodeLoginToken(' "$ROOT/tokenledger/hub/api/fleet_login_token_test.go" 2>/dev/null \
    || { WHY="the hub half's test TestNodeLoginToken is gone"; return 1; }
  grep -q 'machineTrusted(host' "$ROOT/tokenledger/hub/api/fleet_login_token.go" \
    || { WHY="the door no longer asks whether the machine is trusted"; return 1; }
  grep -q 's.machineVouch(r, ep, host, true)' "$ROOT/tokenledger/hub/api/fleet_login_token.go" \
    && grep -q 's.machineVouch(r, ep, host, false)' "$ROOT/tokenledger/hub/api/fleet_admin_token.go" \
    || { WHY="a vouching door no longer asks machineVouch (own trust · its key · no twin)"; return 1; }
  gohalf="此处没有 Go 工具链，由 Go 门（tokenledger.yml）跑 TestNodeLoginToken"
  go_half '^(TestNodeLoginToken|TestNodeAdminTokenVouch)$' ./hub/api; case $? in 0) gohalf="go test：登录的令牌 · 没签名的机器令牌 · 别的钥匙 · 不可信的机器 · 同名下不可信码 / 普通码 / 第二个 root · root · 座位名 · 不是登录名都拒、请求体里的机器名不认、别的机器要同名只拿到它自己的、人用设备登记的端点不轮换、超速 429 超数 409、收回可信就关门；座位门同样拒不可信码、同名双 root、有钥匙却不签" ;; 1) return 1 ;; esac
  SECS=$(since "$t0")
  WHAT="机器只替自己机器上的登录要令牌：${gohalf}"
}

# hub-switch-logins-stranded (a hub switch): the machine joined the new hub, its
# logins still hold the old hub's tokens and addresses. `account follow-hub`
# (every `fleet node install`; `account adopt <login> --rejoin` per login) must
# take each login over without a browser — on a rerun too, a linked fleet.conf
# never followed: the MACHINE's hub (not
# the login's stale one), the machine vouching (POST /v1/node/login-token), the
# token AND the hub written together, the login's fleet.conf hub lines following
# (only those lines, the old file beside it). A hub that refuses the machine
# leaves every file as it was.
drill_hub_switch_logins_stranded() {
  CAP=60
  local sb st h t0 out rc hub pid n
  sb="$WORK/hubswitch"; st="$sb/state"; h="$sb/home"
  mkdir -p "$st/logins" "$h/.config/claude-fleet"
  t0=$(now)
  python3 - "$sb/port" <<'PY' >/dev/null 2>&1 &
import json, os, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
        if self.path != "/v1/node/login-token" or self.headers.get("Authorization") != "Bearer mtok-new":
            self.send_response(403); self.end_headers(); self.wfile.write(b"not a trusted machine"); return
        out = json.dumps({"endpoint_id": "ep_l", "login": body.get("login"), "token": "ltok-new", "outcome": "issued"}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
s = HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1] + ".t", "w").write(str(s.server_address[1])); os.replace(sys.argv[1] + ".t", sys.argv[1])
s.serve_forever()
PY
  pid=$!
  n=50; while [ ! -s "$sb/port" ] && [ "$n" -gt 0 ]; do sleep 0.1; n=$((n - 1)); done
  hub="http://127.0.0.1:$(cat "$sb/port" 2>/dev/null)"
  printf 'CCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=mtok-new\n' "$hub" > "$st/machine.env"
  printf 'CCQUOTA_HUB_URL=https://old.invalid\nCCQUOTA_TOKEN=ltok-old\n' > "$st/logins/tenant.env"
  printf 'export FLEET_HUB_URL="https://old.invalid"\nexport FLEET_SHELL=1\n' > "$h/.config/claude-fleet/fleet.conf"
  python3 -c 'import json,os,sys; json.dump({"tenant": {"uid": os.getuid(), "gid": os.getgid(), "home": sys.argv[2]}}, open(sys.argv[1], "w"))' "$sb/passwd.json" "$h"
  python3 -c 'import json,sys,time; json.dump({"tenant": {"managed": True, "since": time.time()}}, open(sys.argv[1], "w"))' "$st/accounts.json"
  printf '#!/bin/sh\nexit 3\n' > "$sb/login.py"
  # three .bak-rejoin from earlier switches: after this one only the newest 2 stay
  for n in 1000000001 1000000002 1000000003; do echo old > "$h/.config/claude-fleet/fleet.conf.bak-rejoin-$n"; done
  rejoin() {
    FLEET_NODE_TEST=1 FLEET_NODE_STATE="$st" FLEET_NODE_PASSWD="$sb/passwd.json" FLEET_NODE_LOGIN_PY="$sb/login.py" \
      FLEET_CREDSEP_ROOT_BASE="$sb/cred" FLEET_NODE_LOG="$sb/log" \
      python3 -I "$BIN/fleet-node-supervisor.py" account follow-hub 2>&1
  }
  out=$(rejoin); rc=$?
  if [ "$rc" != 0 ] || ! grep -qx CCQUOTA_TOKEN=ltok-new "$st/logins/tenant.env" || ! grep -qx "CCQUOTA_HUB_URL=$hub" "$st/logins/tenant.env"; then
    kill "$pid" 2>/dev/null; WHY="the rejoin (rc $rc) left logins/tenant.env on the old hub: $out"; return 1
  fi
  grep -qx "export FLEET_HUB_URL=\"$hub\"" "$h/.config/claude-fleet/fleet.conf" && grep -qx 'export FLEET_SHELL=1' "$h/.config/claude-fleet/fleet.conf" \
    && ls "$h/.config/claude-fleet/fleet.conf.bak-rejoin-"* >/dev/null 2>&1 \
    || { kill "$pid" 2>/dev/null; WHY="the login's fleet.conf did not follow: $(cat "$h/.config/claude-fleet/fleet.conf")"; return 1; }
  ! printf '%s' "$out" | grep -q 'ltok-new' || { kill "$pid" 2>/dev/null; WHY="the rejoin printed the token"; return 1; }
  n=0; for b in "$h/.config/claude-fleet/fleet.conf.bak-rejoin-"*; do [ -e "$b" ] && n=$((n + 1)); done
  [ "$n" = 2 ] && [ -e "$h/.config/claude-fleet/fleet.conf.bak-rejoin-1000000003" ] \
    || { kill "$pid" 2>/dev/null; WHY="the .bak-rejoin files were not cut to the newest 2: $(ls "$h/.config/claude-fleet")"; return 1; }
  # a login's fleet.conf that is a LINK (to a file holding a token): never
  # followed, never copied into a .bak, never rewritten — the edit runs as the
  # login, O_NOFOLLOW
  printf 'CCQUOTA_HUB_URL=https://old.invalid\nCCQUOTA_TOKEN=ltok-old\n' > "$st/logins/tenant.env"
  printf 'CCQUOTA_HUB_URL=https://old.invalid\nCCQUOTA_TOKEN=victim-secret\n' > "$sb/victim"
  rm -f "$h/.config/claude-fleet/fleet.conf" "$h/.config/claude-fleet/fleet.conf.bak-rejoin-"*
  ln -s "$sb/victim" "$h/.config/claude-fleet/fleet.conf"
  cp "$sb/victim" "$sb/victim.before"
  out=$(rejoin); rc=$?
  { [ "$rc" = 0 ] && cmp -s "$sb/victim" "$sb/victim.before" && ! ls "$h/.config/claude-fleet/fleet.conf.bak-rejoin-"* >/dev/null 2>&1 \
      && grep -qx CCQUOTA_TOKEN=ltok-new "$st/logins/tenant.env"; } \
    || { kill "$pid" 2>/dev/null; WHY="a linked fleet.conf (rc $rc) was followed: $(cat "$sb/victim"; ls "$h/.config/claude-fleet")"; return 1; }
  # the machine moved on: the login whose hub is not machine.env's follows on
  # the NEXT run too (compared, not remembered) — and one already there is left
  printf 'CCQUOTA_HUB_URL=https://old.invalid\nCCQUOTA_TOKEN=ltok-old\n' > "$st/logins/tenant.env"
  out=$(rejoin); rc=$?
  { [ "$rc" = 0 ] && printf '%s' "$out" | grep -qx 'follow-hub: tenant ok'; } || { kill "$pid" 2>/dev/null; WHY="a rerun did not follow (rc $rc): $out"; return 1; }
  out=$(rejoin); rc=$?
  { [ "$rc" = 0 ] && ! printf '%s' "$out" | grep -q '^follow-hub:'; } || { kill "$pid" 2>/dev/null; WHY="a login already on the hub was asked again: $out"; return 1; }
  # a SEPARATED login (its token in the credential store): the store's node.env
  # follows (setenv --hub-switch), and the machine's shared credential proxy —
  # which read that node.env, its central route, when it started — is reloaded
  # once (`fleet-credsep.py machine reload`), not left on the old hub; a rerun
  # with nothing to move asks no reload; no shared proxy here asks none either
  mkdir -p "$sb/cred/sep" "$sb/home-sep/.config/claude-fleet"
  printf '{"login": "sep"}\n' > "$sb/cred/sep/meta.json"
  printf '{"user": "x", "port": 1, "logins": ["sep"]}\n' > "$sb/cred/.shared.json"
  printf 'CCQUOTA_HUB_URL=https://old.invalid\nCCQUOTA_TOKEN=stok-old\n' > "$sb/cred/sep/node.env"
  python3 -c 'import json,os,sys; d=json.load(open(sys.argv[1])); d["sep"]={"uid": os.getuid(), "gid": os.getgid(), "home": sys.argv[2]}; json.dump(d, open(sys.argv[1], "w"))' "$sb/passwd.json" "$sb/home-sep"
  # the release's fleet-credsep.py (beside fleet-login.py): records each verb;
  # setenv writes the store's node.env, machine reload answers like the real one
  cat > "$sb/fleet-credsep.py" <<EOF
import os, sys
open("$sb/credsep.calls", "a").write(" ".join(sys.argv[1:3]) + "\n")
if sys.argv[1:3] == ["machine", "reload"]:
    print("shared: reload asked")
elif sys.argv[1] == "setenv":
    login = sys.argv[sys.argv.index("--login") + 1]
    open(os.path.join(os.environ["FLEET_CREDSEP_ROOT_BASE"], login, "node.env"), "w").write(sys.stdin.read())
EOF
  : > "$sb/credsep.calls"
  out=$(rejoin); rc=$?
  { [ "$rc" = 0 ] && printf '%s' "$out" | grep -qx 'follow-hub: sep ok' && grep -qx "CCQUOTA_HUB_URL=$hub" "$sb/cred/sep/node.env" \
      && [ "$(grep -cx 'machine reload' "$sb/credsep.calls")" = 1 ] && printf '%s' "$out" | grep -q '^credential proxy reload: rc 0'; } \
    || { kill "$pid" 2>/dev/null; WHY="a credential store moved (rc $rc) but the shared proxy was not reloaded once: $out / $(cat "$sb/credsep.calls")"; return 1; }
  : > "$sb/credsep.calls"
  out=$(rejoin); rc=$?
  { [ "$rc" = 0 ] && ! grep -q 'machine reload' "$sb/credsep.calls"; } \
    || { kill "$pid" 2>/dev/null; WHY="nothing moved, yet a proxy reload was asked: $out"; return 1; }
  rm -f "$sb/cred/.shared.json"
  printf 'CCQUOTA_HUB_URL=https://old.invalid\nCCQUOTA_TOKEN=stok-old\n' > "$sb/cred/sep/node.env"
  out=$(rejoin); rc=$?
  { [ "$rc" = 0 ] && grep -qx "CCQUOTA_HUB_URL=$hub" "$sb/cred/sep/node.env" && ! grep -q 'machine reload' "$sb/credsep.calls"; } \
    || { kill "$pid" 2>/dev/null; WHY="no shared proxy here (rc $rc), yet a reload was asked: $out"; return 1; }
  # the hub refuses the machine: nothing written
  printf 'CCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=mtok-other\n' "$hub" > "$st/machine.env"
  printf 'CCQUOTA_HUB_URL=https://old.invalid\nCCQUOTA_TOKEN=ltok-old\n' > "$st/logins/tenant.env"
  cp "$st/logins/tenant.env" "$sb/before"
  out=$(rejoin); rc=$?
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  [ "$rc" = 1 ] && cmp -s "$sb/before" "$st/logins/tenant.env" \
    || { WHY="a refused machine (rc $rc) changed logins/tenant.env: $out"; return 1; }
  SECS=$(since "$t0")
  WHAT="机器换了入口、登录还拿着旧入口的令牌：follow-hub（每次 install 都跑）把入口和 machine.env 不同的登录拉到机器的入口，机器担保拿新令牌，令牌和入口地址一起写进 logins/<登录>.env，登录自己的 fleet.conf 两行入口跟着换、旧文件留在旁边（只留最新 2 份）；fleet.conf 是链接时不跟、不抄、不改；重跑照样补上，已在新入口的不再问；凭据库登录跟过去时，机器上共用的凭据代理重载一次（fleet-credsep.py machine reload），它的 central 不再停在旧入口，没东西要搬、机器上没有共用代理都不重载；入口不认这台机器时一个字不写（两台真入口的整条路，含凭据库登录：bin/hub-switch-rejoin-e2e-selftest.sh，CI client-e2e）"
}

# hub-return-own-twin (REPORT-3 F1): a machine comes back to a hub it was on
# before; its earlier root endpoint is still live there, so every vouching door
# answers 409 root_twin (naming the twin). Only with the operator's
# --retire-previous=<endpoint id> (a clone holds the same name and key — #5937
# reviews) does the machine retire THAT earlier endpoint with the key it set
# aside (machine.key.old-<unix>), the proof bound to machine.env's hub (one of
# the hub's configured addresses), the new endpoint, a time and a nonce — and a stolen old key must not retire the real machine:
# untrusted asker, a proof for another endpoint or hub, a replay, a connected or
# recently heard endpoint (judged in the retire's own transaction), a later one,
# another machine's key are all refused.
drill_hub_return_own_twin() {
  CAP=120
  local t0 gohalf f
  t0=$(now)
  f="$ROOT/tokenledger/hub/api/fleet_retire_previous.go"
  grep -q '^func TestNodeRetirePrevious(' "$ROOT/tokenledger/hub/api/fleet_retire_previous_test.go" 2>/dev/null \
    || { WHY="the hub half's test TestNodeRetirePrevious is gone"; return 1; }
  grep -q 'RetirePreviousMessage(hub, ep.ID, p.KeyID' "$f" && grep -q 'hubs := s.retirePreviousHubs()' "$f" \
    || { WHY="a proof is no longer bound to this hub's configured address and the asking endpoint"; return 1; }
  grep -q 'if !named\[k.EndpointID\]' "$f" && grep -q 'RetirePreviousBootAt' "$f" \
    || { WHY="the door retires an endpoint the operator did not name, or right after a restart"; return 1; }
  grep -q 'RetireEndpointIfQuiet(old.ID' "$f" \
    || { WHY="the quiet check no longer rides the retire's own transaction"; return 1; }
  grep -q 'ids = _retire_opt(rest)' "$BIN/fleet-node-supervisor.py" && grep -q 'if not retire:' "$BIN/fleet-node-supervisor.py" \
    && grep -q 'mhub not in twin.get("hubs", \[\])' "$BIN/fleet-node-supervisor.py" \
    || { WHY="follow-hub retires a twin the operator did not name, or signs a hub machine.env does not name"; return 1; }
  grep -q 'SpendSigNonce(p.KeyID, p.Nonce' "$f" \
    || { WHY="a proof's nonce is no longer spent (a replay would retire again)"; return 1; }
  grep -q 's.nodes.get(old.ID)' "$f" && grep -q 'RetirePreviousQuiet' "$f" && grep -q 'retirePreviousAllow(ep.ID' "$f" \
    || { WHY="a connected / recently heard endpoint is no longer spared"; return 1; }
  grep -q 's.machineTrusted(host' "$f" && grep -q 'TrustSourceJoinCode' "$f" \
    || { WHY="the asker is no longer held to a trusted machine and a trusted code"; return 1; }
  grep -q 'retire_previous(paths' "$BIN/fleet-node-supervisor.py" && grep -q 'def retire_proof' "$BIN/fleet_node_sig.py" \
    || { WHY="the machine no longer asks the door with its set-aside key"; return 1; }
  grep -q '"fleet-retire-previous-v1"' "$f" && grep -q 'RETIRE_LINE = "fleet-retire-previous-v1"' "$BIN/fleet_node_sig.py" \
    || { WHY="the hub and the machine sign different proof lines"; return 1; }
  gohalf="此处没有 Go 工具链，由 Go 门（tokenledger.yml）跑 TestNodeRetirePrevious"
  go_half '^(TestNodeRetirePrevious|TestRetirePreviousRatePrunes|TestNodeLoginTokenRole)$' ./hub/api; case $? in 0) gohalf="go test：双 root 时担保门答 409 root_twin（列出那个端点的入册时间、最后心跳）；没签名 · 别的端点号 · 过期 · 为别的端点 / 别的入口签的证明 · 别台机器的钥匙 · 自己的钥匙 · 刚有心跳 · 连着 · 不可信 · 普通码 · 晚入册的 · 没被点名的都拒（验签前后的拒都记审计）；入口没设公开地址拒、刚重启 503；成功撤一个、记一行审计、重放拒、超速 429、之后担保门放行；托管机器上新登录的 role 为 managed" ;; 1) return 1 ;; esac
  SECS=$(since "$t0")
  WHAT="回到旧入口时，操作员用 --retire-previous=<端点号> 点名才让机器用换下的旧钥匙证明是同一台、只撤点名的那个 root endpoint、登录跟过去（不点名只列出）；偷来的旧钥匙撤不掉在用的真机器：${gohalf}（两台真入口：bin/hub-switch-rejoin-e2e-selftest.sh H）"
}

# admin-handover-cut-op (#3725): hand the admin login's old agent over at the wrong
# moment — before the seat's own agent is connected (the hub says not connected,
# refuses its token, there is none), while its book holds an op (inflight, a result
# not yet acked in its outbox, a book that cannot be read), and with an op landing
# between the read and the bootout. Each must leave the old agent running (put back
# in the last case); only a connected seat and an empty book hand it over, into the
# attic, and `attic restore` brings it back.
drill_admin_handover_cut_op() {
  CAP=90
  local t0 out rc
  t0=$(now)
  out=$(python3 -W ignore::ResourceWarning "$BIN/fleet-admin-handover-selftest.py" \
        Handover.test_b_seat_not_connected Handover.test_c_book_not_empty_or_unreadable \
        Handover.test_e_op_arrives_while_stopping Handover.test_d_handed_over_and_restored 2>&1); rc=$?
  [ "$rc" = 0 ] || { WHY="$(printf '%s' "$out" | grep -E '^(FAIL|ERROR|AssertionError)' | head -4 | tr '\n' ' ')"; return 1; }
  SECS=$(since "$t0")
  WHAT="座位 agent 没连上（入口说没连、拒令牌、没令牌）、旧 agent 的 account-ops.json 还有单（进行中 / 没确认的结果 / 读不了）都不动它；停的那一刻来了单就放回；连上且簿子空了才 bootout 进 attic，attic restore 能回去"
}

cred_run_drills "$0"
