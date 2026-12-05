#!/bin/bash
# fleet-node-selftest.sh — `fleet node join` / `fleet node status` (issue #1627):
# bin/fleet → bin/fleet-node.sh → bin/fleet-login.py node (the scan) →
# bin/fleet-node-join.sh --joined --ui, against a fake hub on 127.0.0.1. Fully
# hermetic: HOME is a sandbox, the hub is a tiny python server answering the
# device flow (/v1/fleet/login/start + poll) and the node endpoints
# (/v1/node/self, /v1/node/dist/<os>-<arch>) the way tokenledger does, and the
# "ccquota" it serves is a stub whose `agent` checks in with node.env's token —
# so "online" means the agent really started on the pass the scan returned.
# The agent runs --service detached (FLEET_NODE_JOIN_ARGS, never launchd from a
# test) and is killed by its pid file.
#
# What it pins:
#   A. join      `fleet node join` with NO argument (the hub comes from
#                fleet.conf, like `fleet login`): the start carries
#                purpose=node, the login and the device name, with the key
#                `fleet login` uses (~/.ssh/fleet-cert, made here); exit 0;
#                node.env 0600 with the scan's token; the agent online;
#                FLEET_HOST=0 (a join is not 承载, #1806); the token never printed; the output is
#                the fixed snapshot below — and its scan half is line for line
#                `fleet login`'s against the same hub
#                and (issue #1719) node.env says CCQUOTA_FLEET_COMPUTE=0, the
#                ssh snippet carries the peer-certificate Match for every other
#                machine and peer/machines lists them; and (issue #1720) the
#                join ends with the probe's line + 「可以打开：fleet host on」
#   B. rerun     a second `fleet node join` does not scan again (no new start)
#                and says it is already a node
#   C. resume    a run that fails mid-way (the agent's hash) prints ONE ✗ line
#                and 「重跑同一条命令即可」; the rerun of the same command
#                does not scan again and finishes only what was missing
#   D. denied    「不是我」 on the page: exit 1, no node.env
#   E. status    `fleet node status`: online → ✓ and exit 0; not a node → the
#                「fleet node join」 hint and exit 1
#
# And the join script on its own (bin/fleet-node-join.sh --token, issue #1418;
# the old fleet-node-join-selftest.sh), the same fake hub answering
# /v1/node/join with its own token; the no-GitHub join is
# dist-no-github-selftest.sh's node-join leg (issue #2862):
#   JA. join      a fresh login: exit 0, `online:` line; node.env is 0600 with
#                the hub URL, the node pass, and both CCQUOTA_FLEET and CCQUOTA_FLEET_ADMIN on;
#                ccquota came from the hub; the token is never printed
#   JB. rerun     a second run with a NEW code reuses the saved registration and
#                leaves the code unspent (one redemption on the hub)
#   JC. refused   a code the hub refuses: exit 1, the "mint a new one" line, no
#                node.env
#   JD. sha       a binary whose SHA-256 does not match the header is refused,
#                nothing installed
#   JE. format    a malformed code exits 2 before any request reaches the hub
#   JF. no-admin  --no-admin writes no CCQUOTA_FLEET_ADMIN line
#   JH. one hub   a managed machine (<state>/machine.env) whose hub-url names
#                another hub: the join exits 3 before any request, naming the
#                whole-machine road; the machine's own hub passes; the drill
#                hatch FLEET_JOIN_OTHER_HUB=1 says itself; no hub-url → a readable
#                machine.env decides, an unreadable one is a note; `fleet node
#                join` refuses before its scan, `fleet host on` passes the 3 on
#   JG. kind      the SPOT nodes are gone (issue #4797): a join an older hub
#                answers "kind":"ephemeral" writes no CCQUOTA_FLEET_NODE_KIND,
#                and a rerun drops the line an older join wrote
set -u
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
SB="$(mktemp -d "${TMPDIR:-/tmp}/fleet-node-st.XXXXXX")"
HUB_PID=""
cleanup() {
  for p in "$SB"/[hj]*/.ccquota/agent.pid; do [ -f "$p" ] && kill "$(cat "$p")" 2>/dev/null; done
  [ -n "$HUB_PID" ] && kill "$HUB_PID" 2>/dev/null
  rm -rf "$SB"
}
trap cleanup EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

for c in python3 curl ssh-keygen; do command -v "$c" >/dev/null || { echo "skip: no $c"; exit 0; }; done

cat >"$SB/ccquota" <<EOF
#!/bin/sh
case "\$1" in
  version) echo "ccquota stub" ;;
  agent)
    printf '%s %s\n' "\${CCQUOTA_FLEET:-}" "\${CCQUOTA_FLEET_ADMIN:-}" > "$SB/agent-env"
    curl -fsS -H "Authorization: Bearer \$CCQUOTA_TOKEN" "\$CCQUOTA_HUB_URL/fake/hello" >/dev/null
    exec sleep 20 ;;
esac
EOF
chmod 755 "$SB/ccquota"

cat >"$SB/hub.py" <<'PY'
import hashlib, json, os, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
SB = sys.argv[1]
BIN = open(os.path.join(SB, "ccquota"), "rb").read()
TOKEN = "ccq_nodepass0123456789abcdefXYZ"        # the scan's node pass
JTOKEN = "ccq_testtoken0123456789abcdefXYZ"       # a join code's (fleet-node-join.sh --token)
state = {"starts": 0, "polls": {}, "online": False, "last_start": None, "codes": {},
         "redeemed": 0, "online_join": False, "requests": 0}
def flag(n): return os.path.exists(os.path.join(SB, n))
def save(): json.dump(state, open(os.path.join(SB, "state.json"), "w"))
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, code, obj, headers=None):
        b = json.dumps(obj, separators=(",", ":")).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        for k, v in (headers or {}).items(): self.send_header(k, v)
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_POST(self):
        state["requests"] += 1
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/v1/node/join":
            if flag("refuse"):
                save(); return self.reply(401, {"error": "join code is unknown, used or expired"})
            state["redeemed"] += 1; state["last_join"] = body; save()
            return self.reply(200, {"endpoint_id": "ep_1", "label": body["hostname"] + "-" + body["os_user"],
                "token": JTOKEN, "hub": "x", "admin": True, "ssh_ca": "ssh-ed25519 AAAA test-ca",
                "dist": ["darwin-arm64", "darwin-amd64", "linux-amd64", "linux-arm64"],
                "kind": "ephemeral" if flag("ephemeral") else "fixed"})
        if self.path == "/v1/fleet/login/start":
            state["starts"] += 1; state["last_start"] = body
            dc = "dc%d" % state["starts"]; state["codes"][dc] = body; save()
            return self.reply(200, {"device_code": dc, "user_code": "BCDF-GHJK",
                "verification_uri": "http://hub.test/fleet/login?code=BCDF-GHJK", "expires_in": 30,
                "interval": 1, "key_fingerprint": "SHA256:testfp", "qr": ["#.#", ".#.", "#.#"]})
        if self.path == "/v1/fleet/login/poll":
            dc = body["device_code"]; n = state["polls"].get(dc, 0) + 1; state["polls"][dc] = n; save()
            if n == 1:
                return self.reply(202, {"status": "authorization_pending"})
            if flag("deny"):
                return self.reply(403, {"error": "access_denied"})
            st = state["codes"][dc]
            res = {"certificate": "ssh-ed25519-cert-v01@openssh.com AAAAfake\n", "serial": "1", "key_id": "gh:Alice",
                   "principals": ["alice"], "valid_after": "2026-10-05T00:00:00Z", "valid_before": "2026-10-05T12:00:00Z",
                   "ssh_config": "# fleet-ssh-config v1\n\nHost mac-a fleet-mac-a\n  HostName 127.0.0.1\n  User alice\n", "hub": "x"}
            if st.get("purpose") == "node":
                res["node"] = {"endpoint_id": "ep_1", "label": st["device_name"] + "-" + st["os_user"], "token": TOKEN,
                    "hub": "x", "admin": False, "dist": ["darwin-arm64", "darwin-amd64", "linux-amd64", "linux-arm64"], "kind": "fixed"}
            return self.reply(200, res)
        self.reply(404, {"error": "no"})
    def do_GET(self):
        state["requests"] += 1
        auth = self.headers.get("Authorization")
        if auth not in ("Bearer " + TOKEN, "Bearer " + JTOKEN):
            save(); return self.reply(401, {"error": "unrecognised enrollment token"})
        joined = auth == "Bearer " + JTOKEN
        if self.path.startswith("/v1/node/dist/"):
            sha = "0" * 64 if flag("badsha") else hashlib.sha256(BIN).hexdigest()
            self.send_response(200); self.send_header("X-Ccquota-Sha256", sha)
            self.send_header("Content-Length", str(len(BIN))); self.end_headers(); self.wfile.write(BIN)
            save(); return
        if self.path == "/fake/hello":
            state["online_join" if joined else "online"] = True; save(); return self.reply(200, {})
        if self.path == "/v1/node/self":
            save()
            if joined:
                if state["online_join"]:
                    return self.reply(200, {"endpoint_id": "ep_1", "status": "online", "admin": True, "ssh_ca": "trusted"})
                return self.reply(200, {"endpoint_id": "ep_1", "status": "never"})
            st = "online" if state["online"] else "never"
            return self.reply(200, {"endpoint_id": "ep_1", "hostname": "box", "status": st})
        self.reply(404, {"error": "no"})
srv = HTTPServer(("127.0.0.1", 0), H)
open(os.path.join(SB, "port"), "w").write(str(srv.server_port))
srv.serve_forever()
PY
python3 "$SB/hub.py" "$SB" & HUB_PID=$!
for _ in $(seq 300); do [ -s "$SB/port" ] && break; sleep 0.1; done
[ -s "$SB/port" ] || { echo "FAIL fake hub never started"; exit 1; }
HUB="http://127.0.0.1:$(cat "$SB/port")"
hubstate() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$SB/state.json" "$1" 2>/dev/null; }

# fleet <home> <args…> — the installed entry point, in a sandbox HOME whose
# fleet.conf already names the hub (what the install line leaves behind:
# fleet-conf.sh set-hub, issue #1623).
# The probe a join ends with (issue #1720) sees a supported egress where both
# providers answer — no network from a test.
cat >"$SB/probe-curl" <<'EOF'
#!/bin/sh
for a in "$@"; do case "$a" in
  *cdn-cgi/trace) echo loc=US; exit 0 ;;
  *ipinfo.io*) echo US; exit 0 ;;
  https://api.*) printf 401; exit 0 ;;
esac; done
EOF
chmod 755 "$SB/probe-curl"

fleet_in() {
  local h="$SB/$1"; shift
  mkdir -p "$h/.config/claude-fleet"
  [ -f "$h/.config/claude-fleet/fleet.conf" ] || HOME="$h" FLEET_CONF_DIR="$h/.config/claude-fleet" \
    "$BIN/fleet-conf.sh" set-hub "$HUB" --role client >/dev/null 2>&1
  HOME="$h" FLEET_CONF_DIR="$h/.config/claude-fleet" XDG_CONFIG_HOME="$h/.config" FLEET_HUB_URL="" FLEET_LOGIN_BROWSER=0 \
    FLEET_NODE_STATE="${JSTATE:-$SB/not-managed}" FLEET_JOIN_POLL=1 FLEET_JOIN_SUDO="" FLEET_NODE_JOIN_ARGS="--no-deps --no-fleet --service detached --wait 15" \
    FLEET_PROBE_CURL="$SB/probe-curl" FLEET_PROBE_PMSET=false FLEET_PROBE_OS=Darwin \
    "$BIN/fleet" "$@" >"$SB/out" 2>&1 </dev/null
  rc=$?
}
# norm — what varies run to run (home, hub port, host, login) → placeholders;
# the QR block rows → one <QR> line.
norm() {
  sed -e "s#$SB/h[0-9]#<HOME>#g" -e "s#$HUB#<HUB>#g" -e "s#$(hostname -s 2>/dev/null || hostname)#<HOST>#g" \
      -e "s#$(id -un)#<ME>#g" | awk '/^  [ █▀▄]+$/ { if (!q) print "<QR>"; q=1; next } { q=0; print }'
}

# ── A. join ──────────────────────────────────────────────────────────────
fleet_in h1 node join
ENVF="$SB/h1/.config/claude-fleet/node.env"
[ "$rc" = 0 ] && st_ok_all "A fleet node join (no argument) exits 0" || bad "A rc=$rc: $(cat "$SB/out")"
python3 - "$SB/state.json" "$SB/h1/.ssh/fleet-cert.pub" <<'PY' && st_ok_all "A the scan is purpose=node, with fleet login's key, the login and the device name" || bad "A start body: $(hubstate last_start)"
import json, sys
st = json.load(open(sys.argv[1]))["last_start"]
pub = open(sys.argv[2]).read().strip()
sys.exit(0 if st["purpose"] == "node" and st["os_user"] and st["device_name"] and st["public_key"] == pub else 1)
PY
mode=$(python3 -c 'import os,sys;print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$ENVF" 2>/dev/null)
grep -qx 'CCQUOTA_TOKEN=ccq_nodepass0123456789abcdefXYZ' "$ENVF" 2>/dev/null && grep -qx "CCQUOTA_HUB_URL=$HUB" "$ENVF" && [ "$mode" = 600 ] \
  && st_ok_all "A node.env (0600) holds the scan's node pass" || bad "A node.env mode=$mode: $(cat "$ENVF" 2>/dev/null)"
[ "$(hubstate online)" = True ] && st_ok_all "A the agent checked in with it" || bad "A the agent never checked in"
grep -q 'ccq_nodepass' "$SB/out" && bad "A the token was printed" || st_ok_all "A the token is never printed"
# issue #1806: a join that only coordinates is not 承载 — FLEET_HOST=0, and the
# old FLEET_ROLE key is never written again
if grep -qx 'FLEET_HOST=0' "$SB/h1/.config/claude-fleet/fleet.conf" && ! grep -q 'FLEET_ROLE' "$SB/h1/.config/claude-fleet/fleet.conf"; then
  st_ok_all "A fleet.conf: FLEET_HOST=0 (joined, only coordinates), no FLEET_ROLE"
else bad "A fleet.conf: $(cat "$SB/h1/.config/claude-fleet/fleet.conf")"; fi
# issue #1719: a first join only coordinates, and the scan wrote the
# machine-to-machine Match for every other machine (here mac-a, from a hub that
# predates `machines`: the alias stands for the hostname).
grep -qx 'CCQUOTA_FLEET_COMPUTE=0' "$ENVF" 2>/dev/null && st_ok_all "A node.env says CCQUOTA_FLEET_COMPUTE=0 (只协调)" \
  || bad "A node.env compute: $(grep COMPUTE "$ENVF" 2>/dev/null)"
SNIP="$SB/h1/.ssh/fleet-ssh-config"
PBIN=$(cd "$BIN" && pwd -P)   # `fleet` runs its siblings by their physical path (/var → /private/var on macOS)
if grep -qF "Match originalhost mac-a,mac-a-*,fleet-mac-a,fleet-mac-a-* exec \"'$PBIN/fleet-peer-cert.sh' mac-a view" "$SNIP" 2>/dev/null \
   && grep -q '^  IdentityFile ~/.ssh/fleet-peer$' "$SNIP" && grep -qx 'mac-a mac-a' "$SB/h1/.config/claude-fleet/peer/machines" 2>/dev/null; then
  st_ok_all "A the ssh snippet carries the peer Match for mac-a; peer/machines lists it"
else bad "A peer section: $(cat "$SNIP" 2>/dev/null) / $(cat "$SB/h1/.config/claude-fleet/peer/machines" 2>/dev/null)"; fi
norm <"$SB/out" >"$SB/node.out"
cat >"$SB/node.want" <<'EOF'

用手机扫码，登录（微信、邮箱或 GitHub）后点「确认签发」（验证码 BCDF-GHJK）：

<QR>

  链接：http://hub.test/fleet/login?code=BCDF-GHJK
  密钥指纹 SHA256:testfp

✓ 证书已写入 <HOME>/.ssh/fleet-cert-cert.pub（2026-10-05T12:00:00Z 前有效，账号 alice）
✓ ssh 配置 <HOME>/.ssh/fleet-ssh-config（已在 ~/.ssh/config 末尾 Include）
✓ 到其它机器的 ssh 段已写好（1 台，每次连接先向入口要 5 分钟证书）
✓ 已登记到入口：<HOST>-<ME>（ep_1）
✓ agent 已装好：<HOME>/.local/bin/ccquota
! agent 已在后台运行，但重启后不会自己起来（--service detached）
✓ 入口看到它在线：<HUB>/app/nodes
! 入口没把 <ME> 列为管理登录：这台机器不开账号、不装 SSH CA（要的话在入口的 CCQUOTA_FLEET_ADMIN_USERS 里加上它）
✓ 只协调：入口不往这台派会话、不借账号（本机跑会话用自己的账号）
✓ 已上线：<HOST>/<ME> 连着 <HUB>
本机判断：合适 — 出口 US，Anthropic / OpenAI 都能直连
可以打开：fleet host on
EOF
diff "$SB/node.want" "$SB/node.out" >"$SB/diff" && st_ok_all "A output matches the snapshot" || bad "A output snapshot:
$(cat "$SB/diff")"
# The scan half is fleet login's own, line for line.
fleet_in h9 login
norm <"$SB/out" >"$SB/login.out"
if [ "$rc" = 0 ] && [ "$(head -n 10 "$SB/login.out")" = "$(head -n 10 "$SB/node.out")" ]; then
  st_ok_all "A the scan and certificate lines are fleet login's, line for line"
else bad "A fleet login vs fleet node join:
$(diff <(head -n 10 "$SB/login.out") <(head -n 10 "$SB/node.out"))"; fi

# ── B. rerun ─────────────────────────────────────────────────────────────
kill "$(cat "$SB/h1/.ccquota/agent.pid")" 2>/dev/null
starts=$(hubstate starts)
fleet_in h1 node join
if [ "$rc" = 0 ] && [ "$(hubstate starts)" = "$starts" ] && grep -q "^✓ 已登记在 $HUB" "$SB/out" \
   && ! grep -q 用手机扫码 "$SB/out"; then
  st_ok_all "B a rerun does not scan again"
else bad "B rc=$rc starts ${starts}→$(hubstate starts): $(cat "$SB/out")"; fi

# ── C. resume ────────────────────────────────────────────────────────────
touch "$SB/badsha"
fleet_in h2 node join
if [ "$rc" = 1 ] && [ "$(grep -c '^✗' "$SB/out")" = 1 ] && grep -q '^✗ 装 agent失败：' "$SB/out" \
   && grep -q '^  重跑同一条命令即可：fleet node join' "$SB/out" && ! grep -q '^agent:' "$SB/out"; then
  st_ok_all "C a mid-way failure is one ✗ line + 重跑同一条命令即可"
else bad "C rc=$rc: $(cat "$SB/out")"; fi
rm -f "$SB/badsha"
starts=$(hubstate starts)
fleet_in h2 node join
if [ "$rc" = 0 ] && [ "$(hubstate starts)" = "$starts" ] && grep -q '^✓ 已上线' "$SB/out"; then
  st_ok_all "C the same command again finishes it without a new scan"
else bad "C rerun rc=$rc starts ${starts}→$(hubstate starts): $(cat "$SB/out")"; fi

# ── D. denied ────────────────────────────────────────────────────────────
touch "$SB/deny"
fleet_in h3 node join
if [ "$rc" = 1 ] && [ ! -e "$SB/h3/.config/claude-fleet/node.env" ]; then
  st_ok_all "D a denied scan exits 1, writes no node.env"
else bad "D rc=$rc: $(cat "$SB/out")"; fi
rm -f "$SB/deny"

# ── E. status ────────────────────────────────────────────────────────────
fleet_in h1 node status
[ "$rc" = 0 ] && grep -q "^✓ .* 连着 ${HUB}：在线" "$SB/out" && st_ok_all "E status: online" || bad "E status rc=$rc: $(cat "$SB/out")"
fleet_in h4 node status
[ "$rc" = 1 ] && grep -q '还没登记到入口 — 运行：fleet host on' "$SB/out" && st_ok_all "E status: not a node" || bad "E status (none) rc=$rc: $(cat "$SB/out")"

# ── J. fleet-node-join.sh --token ─────────────────────────────────────────
CODE1=fj_abcdefghijklmnopqrstuvwxyz
CODE2=fj_zyxwvutsrqponmlkjihgfedcba

run_join() { # $1 = home dir name, rest = extra args
  local h="$SB/$1"; shift
  mkdir -p "$h"
  HOME="$h" FLEET_CONF_DIR="$h/.config/claude-fleet" FLEET_JOIN_POLL=1 FLEET_JOIN_SUDO="" \
    FLEET_NODE_STATE="${JSTATE:-$SB/not-managed}" "$BIN/fleet-node-join.sh" --hub "$HUB" \
    --no-deps --no-fleet --service detached --wait 15 "$@" >"$SB/out" 2>&1
  rc=$?
}

# ── JA. join ──────────────────────────────────────────────────────────────
run_join j1 --token "$CODE1"
ENVF="$SB/j1/.config/claude-fleet/node.env"
if [ "$rc" = 0 ] && grep -q '^online: the hub sees this login · admin agent · ssh CA: trusted' "$SB/out"; then st_ok_all "JA join exits 0 and reports online"; else bad "JA join rc=$rc: $(cat "$SB/out")"; fi
mode=$(python3 -c 'import os,sys;print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$ENVF")
[ "$mode" = 600 ] && st_ok_all "JA node.env is 0600" || bad "JA node.env mode $mode"
if grep -qx "CCQUOTA_HUB_URL=$HUB" "$ENVF" && grep -qx 'CCQUOTA_TOKEN=ccq_testtoken0123456789abcdefXYZ' "$ENVF" \
   && grep -qx 'CCQUOTA_FLEET=1' "$ENVF" && grep -qx 'CCQUOTA_FLEET_ADMIN=1' "$ENVF"; then
  st_ok_all "JA node.env carries hub, token, fleet + admin"
else bad "JA node.env: $(cat "$ENVF")"; fi
grep -q NODE_KIND "$ENVF" && bad "JA a fixed join wrote a node kind: $(grep NODE_KIND "$ENVF")" || st_ok_all "JA a fixed join writes no node kind"
[ "$(cat "$SB/agent-env" 2>/dev/null)" = "1 1" ] && st_ok_all "JA the agent started with node.env's settings" || bad "JA agent env: $(cat "$SB/agent-env" 2>/dev/null)"
cmp -s "$SB/ccquota" "$SB/j1/.local/bin/ccquota" && grep -q '^agent: ccquota-.* from the hub (sha256 ' "$SB/out" \
  && st_ok_all "JA ccquota installed from the hub, hash checked" || bad "JA ccquota not from the hub: $(grep '^agent:' "$SB/out")"
grep -q ccq_testtoken "$SB/out" && bad "JA the token was printed" || st_ok_all "JA the token is never printed"
[ "$(hubstate redeemed)" = 1 ] && st_ok_all "JA one redemption" || bad "JA redemptions: $(hubstate redeemed)"
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]))["last_join"];sys.exit(0 if d["code"]==sys.argv[2] and d["os_user"] else 1)' "$SB/state.json" "$CODE1" \
  && st_ok_all "JA join sent the code, hostname and login" || bad "JA join body: $(hubstate last_join)"

# ── JB. rerun ─────────────────────────────────────────────────────────────
kill "$(cat "$SB/j1/.ccquota/agent.pid")" 2>/dev/null
run_join j1 --token "$CODE2"
if [ "$rc" = 0 ] && grep -q '^join: already registered' "$SB/out" && [ "$(hubstate redeemed)" = 1 ]; then
  st_ok_all "JB rerun reuses the registration, code unspent"
else bad "JB rerun rc=$rc redeemed=$(hubstate redeemed): $(cat "$SB/out")"; fi

# ── JC. refused ───────────────────────────────────────────────────────────
touch "$SB/refuse"
run_join j2 --token "$CODE1"
if [ "$rc" = 1 ] && grep -q 'refused the code.*Mint a new one' "$SB/out" && [ ! -e "$SB/j2/.config/claude-fleet/node.env" ]; then
  st_ok_all "JC a refused code exits 1, writes nothing"
else bad "JC rc=$rc: $(cat "$SB/out")"; fi
rm -f "$SB/refuse"

# ── JD. sha ───────────────────────────────────────────────────────────────
touch "$SB/badsha"
run_join j3 --token "$CODE1"
if [ "$rc" = 1 ] && grep -q 'did not match its SHA-256' "$SB/out" && [ ! -e "$SB/j3/.local/bin/ccquota" ]; then
  st_ok_all "JD a hash mismatch is refused, nothing installed"
else bad "JD rc=$rc: $(cat "$SB/out")"; fi
rm -f "$SB/badsha"

# ── JE. format ────────────────────────────────────────────────────────────
before=$(hubstate requests)
run_join j4 --token "fj_TOO-short"
if [ "$rc" = 2 ] && [ "$(hubstate requests)" = "$before" ]; then st_ok_all "JE a malformed code exits 2, no request"; else bad "JE rc=$rc: $(cat "$SB/out")"; fi

# ── JF. no-admin ──────────────────────────────────────────────────────────
run_join j5 --token "$CODE1" --no-admin
if [ "$rc" = 0 ] && ! grep -q ADMIN "$SB/j5/.config/claude-fleet/node.env"; then
  st_ok_all "JF --no-admin writes no admin line"
else bad "JF rc=$rc: $(cat "$SB/j5/.config/claude-fleet/node.env" 2>/dev/null)"; fi

# ── JG. kind ──────────────────────────────────────────────────────────────
# The SPOT nodes are gone (issue #4797): an older hub's "kind":"ephemeral"
# writes no kind line, and a rerun drops one an older join left behind.
touch "$SB/ephemeral"
run_join j6 --token "$CODE1"
if [ "$rc" = 0 ] && ! grep -q 'NODE_KIND' "$SB/j6/.config/claude-fleet/node.env" \
   && ! grep -q 'SPOT' "$SB/out"; then
  st_ok_all "JG an ephemeral answer writes no node kind"
else bad "JG rc=$rc: $(cat "$SB/j6/.config/claude-fleet/node.env" 2>/dev/null; grep join: "$SB/out")"; fi
rm -f "$SB/ephemeral"
printf 'CCQUOTA_FLEET_NODE_KIND=ephemeral\n' >> "$SB/j6/.config/claude-fleet/node.env"
run_join j6 --token "$CODE2"
if [ "$rc" = 0 ] && ! grep -q 'NODE_KIND' "$SB/j6/.config/claude-fleet/node.env"; then
  st_ok_all "JG a rerun drops an old node kind"
else bad "JG rerun rc=$rc: $(cat "$SB/j6/.config/claude-fleet/node.env" 2>/dev/null)"; fi

# ── JH. one machine, one hub (the 2026-12-04 incident) ───────────────────
# A managed machine (<state>/machine.env) whose hub-url names ANOTHER hub: a
# login's own join is refused (exit 3) with the one road — move the whole
# machine — before any request; the machine's own hub passes; the drill hatch
# says itself; an unreadable machine is a note, never a guess.
MS="$SB/managed"; mkdir -p "$MS"
printf 'CCQUOTA_HUB_URL=https://other-hub.example\nCCQUOTA_TOKEN=machine-secret\n' > "$MS/machine.env"
printf 'https://other-hub.example\n' > "$MS/hub-url"
red0=$(hubstate redeemed)
JSTATE="$MS" run_join jh --token "$CODE1"
if [ "$rc" = 3 ] && grep -q '这台托管机器属于入口 https://other-hub.example，登录不能单独加入' "$SB/out" \
   && grep -qF "sudo fleet node install --join <码> --hub $HUB" "$SB/out" && grep -q 'account adopt <登录>' "$SB/out" \
   && [ ! -e "$SB/jh/.config/claude-fleet/node.env" ] && [ "$(hubstate redeemed)" = "$red0" ] \
   && ! grep -q 'machine-secret' "$SB/out"; then
  st_ok_all "JH a managed machine on another hub: join refused (3), the whole-machine road named, nothing spent"
else bad "JH other hub rc=$rc redeemed ${red0}→$(hubstate redeemed): $(cat "$SB/out")"; fi
mcheck() { FLEET_NODE_STATE="$MS" "$BIN/fleet-node-join.sh" --hub "$HUB" --machine-check >"$SB/out" 2>&1; rc=$?; }
printf '%s/\n' "$HUB" > "$MS/hub-url"
mcheck
[ "$rc" = 0 ] && [ ! -s "$SB/out" ] && st_ok_all "JH the machine's own hub passes (a trailing / is the same hub)" \
  || bad "JH same hub rc=$rc: $(cat "$SB/out")"
printf 'https://other-hub.example\n' > "$MS/hub-url"
FLEET_JOIN_OTHER_HUB=1 mcheck
[ "$rc" = 0 ] && grep -q 'FLEET_JOIN_OTHER_HUB=1：这台托管机器属于 https://other-hub.example' "$SB/out" \
  && st_ok_all "JH FLEET_JOIN_OTHER_HUB=1 lets a drill through, and says so" || bad "JH hatch rc=$rc: $(cat "$SB/out")"
FLEET_JOIN_OTHER_HUB=0 mcheck
[ "$rc" = 3 ] && st_ok_all "JH the hatch is off unless it is 1" || bad "JH hatch=0 rc=$rc"
rm -f "$MS/hub-url"
mcheck
[ "$rc" = 3 ] && st_ok_all "JH no hub-url: a readable machine.env (root) is the machine's hub" || bad "JH machine.env fallback rc=$rc: $(cat "$SB/out")"
if [ "$(id -u)" != 0 ]; then
  chmod 000 "$MS/machine.env"
  mcheck
  [ "$rc" = 0 ] && grep -q '读不到整机的入口地址' "$SB/out" && st_ok_all "JH unreadable and no hub-url: one note, not refused" \
    || bad "JH unreadable rc=$rc: $(cat "$SB/out")"
  chmod 600 "$MS/machine.env"
fi
rm -f "$MS/machine.env"
mcheck
[ "$rc" = 0 ] && [ ! -s "$SB/out" ] && st_ok_all "JH no machine.env (not managed): the guard says nothing" || bad "JH unmanaged rc=$rc: $(cat "$SB/out")"
# `fleet node join` asks the guard BEFORE any scan; `fleet host on` passes the 3 on
printf 'CCQUOTA_HUB_URL=https://other-hub.example\n' > "$MS/machine.env"; printf 'https://other-hub.example\n' > "$MS/hub-url"
starts=$(hubstate starts)
JSTATE="$MS" fleet_in h9 node join
if [ "$rc" = 3 ] && [ "$(hubstate starts)" = "$starts" ] && grep -q '登录不能单独加入' "$SB/out" \
   && [ ! -e "$SB/h9/.config/claude-fleet/node.env" ]; then
  st_ok_all "JH fleet node join on a machine of another hub: exit 3, no scan"
else bad "JH fleet node join rc=$rc starts ${starts}→$(hubstate starts): $(cat "$SB/out")"; fi
sed -n '/^cmd_on() {/,/^}/p' "$BIN/fleet-host.sh" | grep -q '\[ "\$rc" = 3 \] && return 3' \
  && st_ok_all "JH fleet host on passes the refusal on (no 「重跑」 line)" || bad "JH fleet host on swallows exit 3"

[ "$fail" = 0 ] && echo "PASS fleet-node-selftest" || echo "FAIL fleet-node-selftest"
exit "$fail"
