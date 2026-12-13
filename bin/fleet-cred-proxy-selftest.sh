#!/usr/bin/env bash
# fleet-cred-proxy-selftest.sh — the credential proxy's three routes, on loopback
# only (issue #1970, EPIC #1967 C3). Drives bin/fleet-cred-proxy.sh +
# bin/fleet-cred-proxy.py against ONE fake server playing every far end:
# the providers (direct), the Singapore relay, the cluster's central proxy and
# the hub's /v1/node/self — all on 127.0.0.1, sandbox HOME + FLEET_CONF_DIR.
#
#   A  FLEET_CRED_PROXY=0: no proxy process, no port, no socket (the degenerate);
#      the per-login launcher's old entry `run` starts nothing (issue #4674)
#   B  direct  — trusted + reachable: Claude + Codex, real token put in, x-api-key
#                dropped, chatgpt-account-id overwritten, body byte for byte, streamed
#   C  relay   — probe unreachable: Claude + Codex via the relay with X-Fleet-Relay
#   D  central — the hub says untrusted: Claude + Codex with the hub credential and
#                the credential files unreadable; no hub credential → 403
#   D2 central — trusted, but a person's pod (node.env CCQUOTA_FLEET_CREDS=0 +
#                FLEET_CRED_CENTRAL_URL): central all the same (issue #4290)
#   D3 central — trusted, the hub says cred_route=central (fleet.cred_route.<machine>):
#                every session central, never direct or relay, no credential file
#                read; the key gone → direct again (BREAK-IT mac-central-leaks-direct)
#   D4 the switch under a running session: a pre-switch fcp1. session goes on
#                central with a hub pass the proxy minted for it ONCE (no 403);
#                after a rollback it goes on direct, central again reuses the
#                pass; a forged / expired / revoked fcp1. gets no mint; a failing
#                mint is the old 403 reopen; the session's revoke ends the pass
#   DS DeepSeek (task J7BN): /deepseek/<path> on a trusted machine goes to the
#      central proxy's /v1/proxy/deepseek/<path> with the session's hub pass; a
#      session with no hub pass is a 403 that reached nothing
#   E  a region 403 on direct moves the SAME request to relay (route_switch logged)
#   F  three sessions at once never cross accounts; rebind / revoke
#   G  rails: ctl.sock 0600, 127.0.0.1 only, no token in the log
#   H  the machine mode a person's pod runs (issue #4674): the same proxy as
#      `serve --shared` with the login its one tenant (fleet-node-linux.py's
#      POD_PROXY writes its file), on the login's old cred-proxy/ — the same
#      port; a session's hub pass from before the switch goes on, a new one goes
#      central (Codex + Claude); nothing is read from a credential file
#   I  an upstream 401 (token_revoked) on a Codex home's token lands in that
#      home's .ccquota-upstream.json for `ccquota codex list` (issue #1920), a
#      2xx clears it, and the record holds no token
#   J  per-person budget (issue #1977): every answer's usage (cache reads left
#      out) is reported to the hub's /v1/node/usage; over the person's budget the
#      next request is refused 403 person_budget_exceeded with the hub's line and
#      reaches nothing; the window passing lets them back in
#   J2 by session (issue #3376): each report entry names the session's worker_id
#      (minted with --worker), its account and model, input / cache writes /
#      cache reads / output apart with tokens = in + cache writes + out (the
#      budget's count, unchanged); a session minted without one reports none;
#      a revoke forgets the worker_id
#   L  a compressed answer is metered (issue #3407): the upstream is asked only
#      for codings the meter opens (gzip, deflate — never br / zstd), a gzip'd
#      Claude event stream reaches the client byte for byte AND its usage
#      reaches the hub; one the meter cannot open is a `meter_miss` (status +
#      doctor WARN), and a flush with no node token says so (log once, status,
#      doctor) instead of returning silently
#   K  binding never asks DNS for its own name (issue #2319): with getfqdn made
#      to hang, the proxy's server still binds at once
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
SB=$(mktemp -d "${TMPDIR:-/tmp}/cred-proxy-st.XXXXXX")
PROXY_PID=''
cleanup() {
  [ -n "$PROXY_PID" ] && kill "$PROXY_PID" 2>/dev/null
  [ -n "${RUNPID:-}" ] && kill "$RUNPID" 2>/dev/null
  kill "$(cat "$SB/conf/cred-proxy/pid" 2>/dev/null)" 2>/dev/null
  kill "$(cat "$SB/fake.pid" 2>/dev/null)" 2>/dev/null
  rm -rf "$SB"
}
trap cleanup EXIT
export HOME="$SB/home" FLEET_CONF_DIR="$SB/conf" XDG_CONFIG_HOME="$SB/xdg"
mkdir -p "$HOME" "$FLEET_CONF_DIR" "$XDG_CONFIG_HOME"
unset FLEET_HUB_URL CCQUOTA_HUB_URL CCQUOTA_TOKEN FLEET_PROBE_FORCE_UNREACHABLE

FAIL=0
pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; FAIL=1; }

# ── A: switched off ⇒ no process ─────────────────────────────────────────────
out=$(FLEET_CRED_PROXY=0 bash "$BIN/fleet-cred-proxy.sh" ensure 2>&1); rc=$?
[ "$rc" = 3 ] && pass "A off: ensure refuses (exit 3)" || fail "A off: ensure rc=$rc ($out)"
for sw in 0 1; do
  out=$(FLEET_CRED_PROXY=$sw bash "$BIN/fleet-cred-proxy.sh" run 2>&1); rc=$?
  if [ "$rc" = 2 ] && [ ! -e "$FLEET_CONF_DIR/cred-proxy/port" ] && [ ! -e "$FLEET_CONF_DIR/cred-proxy/ctl.sock" ]; then
    pass "A run (FLEET_CRED_PROXY=$sw): the per-login launcher's old entry is gone (exit 2), starts nothing (#4674, #4790)"
  else fail "A run (FLEET_CRED_PROXY=$sw) rc=$rc: $out"; ls -la "$FLEET_CONF_DIR/cred-proxy" 2>&1; fi
done

# ── the fake far end ─────────────────────────────────────────────────────────
cat > "$SB/fake.py" <<'PY'
import gzip, hashlib, json, os, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
SB = sys.argv[1]
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def reply(self, code, obj, chunks=1):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("transfer-encoding", "chunked")
        self.end_headers()
        n = max(1, len(b) // chunks + 1)
        for i in range(0, len(b), n):
            self.wfile.write(b"%x\r\n%s\r\n" % (len(b[i:i+n]), b[i:i+n])); self.wfile.flush()
            time.sleep(0.02)
        self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
    def do_GET(self): self.handle_any()
    def do_POST(self): self.handle_any()
    def do_DELETE(self): self.handle_any()
    def handle_any(self):
        n = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(n) if n else b""
        p = self.path
        h = {k.lower(): v for k, v in self.headers.items()}
        if p == "/v1/fleet/session-cred" and self.command == "POST":
            # the hub's pass for a session (D4): the node token + a worker
            # assertion signed with the token's hash, as the hub checks it
            import base64, hmac
            with open(os.path.join(SB, "adopt.asks"), "a") as f:
                f.write("ask\n")
            if h.get("authorization") != "Bearer nodetok":
                return self.reply(401, {"error": "node token"})
            if os.path.exists(os.path.join(SB, "adopt-fail")):
                return self.reply(503, {"error": "session_cred_off"})
            a = h.get("x-fleet-worker", "")
            parts = a.split(".")
            kh = hashlib.sha256(b"nodetok").hexdigest().encode()
            if len(parts) != 3 or parts[0] != "fwa1":
                return self.reply(401, {"error": "unauthenticated"})
            want = base64.urlsafe_b64encode(hmac.new(kh, (parts[0] + "." + parts[1]).encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
            if not hmac.compare_digest(want, parts[2]):
                return self.reply(401, {"error": "unauthenticated"})
            c = json.loads(base64.urlsafe_b64decode(parts[1] + "=" * (-len(parts[1]) % 4)))
            fl, fid = c["worker_id"].split("/", 1)
            if c.get("v") != 1 or c.get("fleet_uuid") != fl or c.get("fid") != fid or c["exp"] <= time.time():
                return self.reply(401, {"error": "unauthenticated"})
            req = json.loads(body or b"{}")
            n = len(open(os.path.join(SB, "adopt.mints")).read().splitlines()) if os.path.exists(os.path.join(SB, "adopt.mints")) else 0
            pid = "sc_%d" % (n + 1)
            now = int(time.time())
            cl = base64.urlsafe_b64encode(json.dumps({"id": pid, "iat": now, "exp": now + 14400}).encode()).rstrip(b"=").decode()
            with open(os.path.join(SB, "adopt.mints"), "a") as f:
                f.write(json.dumps({"id": pid, "worker_id": c["worker_id"], "key": c.get("key", ""),
                                    "providers": req.get("providers"), "kind": req.get("kind")}, sort_keys=True) + "\n")
            return self.reply(200, {"cred": "fcp-h1.%s.sig" % cl, "id": pid, "principal_id": "gh:1",
                                    "worker_id": c["worker_id"]})
        if p.startswith("/v1/fleet/session-cred/") and self.command == "DELETE":
            if h.get("authorization") != "Bearer nodetok":
                return self.reply(401, {"error": "node token"})
            with open(os.path.join(SB, "adopt.drops"), "a") as f:
                f.write(p.rsplit("/", 1)[1] + "\n")
            return self.reply(200, {"ok": True})
        if p == "/v1/node/self":
            if h.get("authorization") != "Bearer nodetok":
                return self.reply(401, {"error": "node token"})
            t = open(os.path.join(SB, "trust")).read().strip()
            ans = {"endpoint_id": "e1"} if t == "absent" else {"endpoint_id": "e1", "trust": t}
            try:  # the operator's fleet.cred_route.<machine> (D3)
                ans["cred_route"] = open(os.path.join(SB, "cred_route")).read().strip()
            except OSError:
                pass
            return self.reply(200, ans)
        if p == "/v1/node/usage":
            # the hub's budget (issue #1977): usage.total accumulates the
            # reports, budget.limit (absent = none) is the person's 5h budget
            if h.get("authorization") != "Bearer nodetok":
                return self.reply(401, {"error": "node token"})
            tf, lf = os.path.join(SB, "usage.total"), os.path.join(SB, "budget.limit")
            tot = int(open(tf).read() or 0) if os.path.exists(tf) else 0
            us = json.loads(body or b"{}").get("usage", [])
            for u in us:
                tot += int(u["tokens"])
            open(tf, "w").write(str(tot))
            with open(os.path.join(SB, "usage.entries"), "a") as f:
                for u in us:
                    f.write(json.dumps(u, sort_keys=True) + "\n")
            lim = int(open(lf).read()) if os.path.exists(lf) else 0
            over = bool(lim) and tot >= lim
            st = {"principal": "gh:1", "used_5h": tot, "limit_5h": lim, "over": over}
            if over:
                st.update(window="5h", error="person_budget_exceeded", reset_at="2030-01-01T05:00:00Z",
                          message="已达个人额度：近 5 小时已用 %d / 上限 %d token（person_budget_exceeded）" % (tot, lim))
            return self.reply(200, st)
        via = p.split("/")[1]
        prov = "codex" if ("codex" in p) else "claude"
        enc = ""
        for m in ("gzip", "br"):
            if os.path.exists(os.path.join(SB, "sse-" + m)):
                enc = m
        if via == "direct-anthropic" and enc:
            # leg L (issue #3407): Anthropic gzips its event stream for a client
            # that asks — and "br" is gzip bytes labelled br, which the meter
            # cannot open
            open(os.path.join(SB, "ae.seen"), "w").write(h.get("accept-encoding", "-"))
            sse = ("event: message_start\ndata: " + json.dumps({"type": "message_start", "message": {
                       "model": "m-gz", "usage": {"input_tokens": 70, "cache_creation_input_tokens": 5,
                                                  "cache_read_input_tokens": 4000, "output_tokens": 1}}}) +
                   "\n\nevent: message_delta\ndata: " + json.dumps({"type": "message_delta",
                       "usage": {"output_tokens": 25}}) + "\n\n").encode()
            b = gzip.compress(sse)
            open(os.path.join(SB, "gz.sent"), "wb").write(b)
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("content-encoding", enc)
            self.send_header("transfer-encoding", "chunked")
            self.end_headers()
            for i in range(0, len(b), 17):
                self.wfile.write(b"%x\r\n%s\r\n" % (len(b[i:i+17]), b[i:i+17])); self.wfile.flush()
            self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
            return
        if via == "direct-anthropic" or via == "direct-codex":
            if os.path.exists(os.path.join(SB, "region-direct")):
                if prov == "codex":
                    return self.reply(403, {"detail": {"code": "unsupported_country_region_territory"}})
                return self.reply(403, {"type": "error", "error": {"type": "forbidden", "message": "Request not allowed"}})
            if prov == "codex" and os.path.exists(os.path.join(SB, "revoked-codex")):
                return self.reply(401, {"error": {"message": "Your authentication token has been invalidated.",
                                                  "code": "token_revoked"}})
            via = "direct"
        elif via == "relay":
            if h.get("x-fleet-relay") != "relaytok":
                return self.reply(401, {"error": "relay credential"})
        elif via == "central":
            if not h.get("authorization", "").startswith("Bearer fcp-h1."):
                return self.reply(401, {"error": "central wants a hub credential"})
        else:
            return self.reply(404, {"error": p})
        self.reply(200, {"via": via, "prov": prov, "path": p, "auth": h.get("authorization", ""),
                         "xkey": "x-api-key" in h, "acct_id": h.get("chatgpt-account-id", ""),
                         "relay_hdr": h.get("x-fleet-relay", ""), "beta": h.get("anthropic-beta", ""),
                         "sha": hashlib.sha256(body).hexdigest(), "model": "m-" + prov,
                         "usage": {"input_tokens": 100, "cache_read_input_tokens": 9000, "output_tokens": 50}}, chunks=4)
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
open(os.path.join(SB, "fake.port"), "w").write(str(srv.server_address[1]))
open(os.path.join(SB, "fake.pid"), "w").write(str(os.getpid()))
srv.serve_forever()
PY
echo trusted > "$SB/trust"
python3 -I "$SB/fake.py" "$SB" & disown
i=0; while [ ! -s "$SB/fake.port" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done   # a CI mac can take seconds
[ -s "$SB/fake.port" ] || { fail "start: the fake far end never came up"; exit 1; }
FP=$(cat "$SB/fake.port")
U="http://127.0.0.1:$FP"

# accounts: a1..a3 for Claude (the hub lease layout) and Codex (codex homes)
for a in a1 a2 a3; do
  mkdir -p "$FLEET_CONF_DIR/accounts/$a.hub" "$SB/codex-homes/$a"
  printf '{"claudeAiOauth":{"accessToken":"sk-ant-oat-REAL-%s"}}' "$a" > "$FLEET_CONF_DIR/accounts/$a.hub/.credentials.json"
  printf '{"tokens":{"access_token":"cx-REAL-%s","account_id":"acct-%s"}}' "$a" "$a" > "$SB/codex-homes/$a/auth.json"
done
printf 'CCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=nodetok\n' "$U" > "$FLEET_CONF_DIR/node.env"
probe() { printf '{"loc":"US","anthropic":"%s","openai":"%s","verdict":"ok"}\n' "$1" "$1" > "$FLEET_CONF_DIR/node-probe.json"; }
probe reachable
cat > "$FLEET_CONF_DIR/fleet.conf" <<EOF
FLEET_CRED_PROXY=1
FLEET_CRED_ANTHROPIC_URL=$U/direct-anthropic
FLEET_CRED_CODEX_URL=$U/direct-codex
FLEET_CRED_RELAY_URL=$U/relay
FLEET_CRED_CENTRAL_URL=$U/central
FLEET_CRED_CODEX_HOMES=$SB/codex-homes
FLEET_CRED_PROXY_LOG=$SB/proxy.log
FLEET_CRED_BUDGET_SECS=1
EOF
printf 'FLEET_CRED_RELAY_TOKEN=relaytok\n' > "$FLEET_CONF_DIR/secrets.env"
printf '. "%s/secrets.env"\n' "$FLEET_CONF_DIR" >> "$FLEET_CONF_DIR/fleet.conf"

PORT=$(bash "$BIN/fleet-cred-proxy.sh" ensure --max-seconds 300 2>"$SB/ensure.err") \
  || { cat "$SB/ensure.err"; fail "start: ensure"; exit 1; }
PROXY_PID=$(cat "$FLEET_CONF_DIR/cred-proxy/pid")
CP() { bash "$BIN/fleet-cred-proxy.sh" "$@"; }

# ── N: another PID namespace (issue #4172) ───────────────────────────────────
# A person's pod: the proxy in `fleet`, the door's login in `sshd` — one disk, two
# process tables. The pid file names a process this side cannot see; the control
# socket still answers, so the proxy is up. A socket nobody listens on is down.
( exit 0 ) & DEADPID=$!; wait "$DEADPID" 2>/dev/null
cp "$FLEET_CONF_DIR/cred-proxy/pid" "$SB/pid.real"
printf '%s\n' "$DEADPID" > "$FLEET_CONF_DIR/cred-proxy/pid"
out=$(CP port 2>&1)
[ "$out" = "$PORT" ] && pass "N pid unseen, ctl.sock answers → up (port $PORT)" \
  || fail "N pid unseen: port said '$out', not $PORT"
out=$(CP ensure 2>&1)
[ "$out" = "$PORT" ] && pass "N ensure keeps the serving proxy (no second serve)" || fail "N ensure: '$out'"
mv "$FLEET_CONF_DIR/cred-proxy/ctl.sock" "$SB/ctl.sock.away"
python3 -I -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$FLEET_CONF_DIR/cred-proxy/ctl.sock"
CP port >/dev/null 2>&1 && fail "N a dead socket + an unseen pid still read up" || pass "N dead socket + unseen pid → down"
rm -f "$FLEET_CONF_DIR/cred-proxy/ctl.sock"
mv "$SB/ctl.sock.away" "$FLEET_CONF_DIR/cred-proxy/ctl.sock"
cp "$SB/pid.real" "$FLEET_CONF_DIR/cred-proxy/pid"

# ── the driver: one request, its JSON verdict ────────────────────────────────
cat > "$SB/req.py" <<'PY'
import hashlib, http.client, json, sys
port, path, tok = int(sys.argv[1]), sys.argv[2], sys.argv[3]
extra = dict(a.split("=", 1) for a in sys.argv[4:])
body = (b'{"model":"m","messages":[{"role":"user","content":"Reply: PONG \xe4\xb8\xad"}]}' * 3)
h = {"content-type": "application/json", "authorization": "Bearer " + tok, "x-api-key": tok}
h.update(extra)
c = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
c.request("POST", path, body=body, headers=h)
r = c.getresponse()
chunks, data = 0, b""
while True:
    d = r.read1(65536)
    if not d: break
    chunks += 1; data += d
try: j = json.loads(data)
except ValueError: j = {"raw": data.decode("utf-8", "replace")}
j["_status"], j["_chunks"], j["_sent_sha"] = r.status, chunks, hashlib.sha256(body).hexdigest()
print(json.dumps(j))
PY
R() { python3 -I "$SB/req.py" "$PORT" "$@"; }
jf() { python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d.get(sys.argv[2], ""))' "$1" "$2"; }

check() { # check <leg> <route> <provider> <json> <acct>
  local leg="$1" want="$2" prov="$3" j="$4" a="$5" st via auth
  st=$(jf "$j" _status); via=$(jf "$j" via); auth=$(jf "$j" auth)
  if [ "$st" != 200 ] || [ "$via" != "$want" ]; then fail "$leg $want $prov: status=$st via=$via ($j)"; return 1; fi
  [ "$(jf "$j" sha)" = "$(jf "$j" _sent_sha)" ] || { fail "$leg $want $prov: body changed"; return 1; }
  [ "$(jf "$j" xkey)" = False ] || { fail "$leg $want $prov: x-api-key reached upstream"; return 1; }
  case "$want" in
    central) case "$auth" in "Bearer fcp-h1."*) ;; *) fail "$leg central $prov: auth=$auth"; return 1 ;; esac ;;
    *) if [ "$prov" = codex ]; then
         [ "$auth" = "Bearer cx-REAL-$a" ] && [ "$(jf "$j" acct_id)" = "acct-$a" ] \
           || { fail "$leg $want codex: auth=$auth acct=$(jf "$j" acct_id)"; return 1; }
       else
         [ "$auth" = "Bearer sk-ant-oat-REAL-$a" ] || { fail "$leg $want claude: auth=$auth"; return 1; }
         case "$(jf "$j" beta)" in *oauth-2025-04-20*) ;; *) fail "$leg $want claude: no oauth beta"; return 1 ;; esac
       fi ;;
  esac
  [ "$want" = relay ] && { [ "$(jf "$j" relay_hdr)" = relaytok ] || { fail "$leg relay: no X-Fleet-Relay"; return 1; }; }
  return 0
}

T1=$(CP mint --account a1 --sid s1)
case "$T1" in fcp1.*) ;; *) fail "mint: $T1"; exit 1 ;; esac

# ── B: direct ────────────────────────────────────────────────────────────────
r=$(CP route); case "$r" in direct*) ;; *) fail "B route: $r" ;; esac
jc=$(R /v1/messages "$T1"); jx=$(R /codex/responses "$T1" chatgpt-account-id=acct-EVIL)
if check B direct claude "$jc" a1 && check B direct codex "$jx" a1; then
  [ "$(jf "$jc" _chunks)" -ge 2 ] && pass "route direct: Claude + Codex (real token in, x-api-key out, account id pinned, body intact, streamed)" \
    || fail "B direct: response not streamed (chunks=$(jf "$jc" _chunks))"
fi

# ── I: the upstream's word on a Codex token (issue #1920) ───────────────────────
vf="$SB/codex-homes/a1/.ccquota-upstream.json"
vfp=$(python3 -c 'import hashlib; print(hashlib.sha256(b"cx-REAL-a1\0").hexdigest())')
vread() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("state",""), d.get("error",""), d.get("credential_version","")==sys.argv[2], d.get("by",""))' "$vf" "$vfp" 2>/dev/null; }
touch "$SB/revoked-codex"
j=$(R /codex/responses "$T1")
if [ "$(jf "$j" _status)" = 401 ] && [ "$(vread)" = "rejected token_revoked True proxy" ]; then
  pass "I upstream 401 token_revoked → recorded for that exact credential, the 401 still reaches the session"
else fail "I rejection: status=$(jf "$j" _status) verdict=$(vread)"; fi
grep -q 'REAL-a\|invalidated' "$vf" && fail "I the verdict file holds a token or the upstream's message"
rm -f "$SB/revoked-codex"
j=$(R /codex/responses "$T1")
[ "$(jf "$j" _status)" = 200 ] && [ "$(vread)" = "accepted  True proxy" ] \
  && pass "I a 2xx on the same credential clears the refusal" || fail "I clear: $(vread)"

# ── C: relay ─────────────────────────────────────────────────────────────────
probe unreachable
r=$(CP route); case "$r" in relay*) ;; *) fail "C route: $r" ;; esac
r=$(CP route --provider codex); case "$r" in relay*) ;; *) fail "C route codex: $r" ;; esac
jc=$(R /v1/messages "$T1"); jx=$(R /codex/responses "$T1")
check C relay claude "$jc" a1 && check C relay codex "$jx" a1 \
  && pass "route relay: Claude + Codex (probe unreachable → relay, X-Fleet-Relay carried)"

# ── D: central ───────────────────────────────────────────────────────────────
probe reachable
echo untrusted > "$SB/trust"
r=$(CP route --refresh); case "$r" in central*) ;; *) fail "D route: $r" ;; esac
TD=$(CP mint --account a1 --sid sd)
jn=$(R /v1/messages "$TD")
[ "$(jf "$jn" _status)" = 403 ] && pass "D central with no hub credential → 403 (not retried)" || fail "D no hub cred: $jn"
printf 'fcp-h1.hubsigned.sd\n' | CP attach --sid sd >/dev/null || fail "D attach"
chmod 000 "$FLEET_CONF_DIR/accounts/a1.hub/.credentials.json" "$SB/codex-homes/a1/auth.json"
mv "$FLEET_CONF_DIR/accounts" "$FLEET_CONF_DIR/accounts.away"; mv "$SB/codex-homes" "$SB/codex-homes.away"
jc=$(R /v1/messages "$TD"); jx=$(R /codex/responses "$TD")
jh=$(R /v1/messages "fcp-h1.direct-hub-cred")
if check D central claude "$jc" a1 && check D central codex "$jx" a1 && check D central claude "$jh" a1; then
  if grep '"ev": "fwd"' "$SB/proxy.log" | grep '"route": "central"' | grep -q '"cred": "file"'; then
    fail "D central: a central request read a credential file"
  else pass "route central: Claude + Codex (untrusted → central, no credential file read)"; fi
fi
mv "$FLEET_CONF_DIR/accounts.away" "$FLEET_CONF_DIR/accounts"; mv "$SB/codex-homes.away" "$SB/codex-homes"
chmod 600 "$FLEET_CONF_DIR/accounts/a1.hub/.credentials.json" "$SB/codex-homes/a1/auth.json"

# ── D2: a person's pod the hub calls trusted (issue #4290) ────────────────────
# node.env CCQUOTA_FLEET_CREDS=0 + FLEET_CRED_CENTRAL_URL: nothing is leased in, so
# a trusted word must still send it central (before: direct, 403 nocred per turn)
echo trusted > "$SB/trust"
probe unsupported_region
cp "$FLEET_CONF_DIR/node.env" "$SB/node.env.d2"
printf 'CCQUOTA_FLEET_CREDS=0\n' >> "$FLEET_CONF_DIR/node.env"
r=$(CP route --refresh --provider codex); case "$r" in central*) ;; *) fail "D2 route codex (trusted pod): $r" ;; esac
r=$(CP route --provider claude); case "$r" in central*) ;; *) fail "D2 route claude (trusted pod): $r" ;; esac
TE=$(CP mint --account a1 --sid se)
printf 'fcp-h1.hubsigned.se\n' | CP attach --sid se >/dev/null || fail "D2 attach"
mv "$SB/codex-homes" "$SB/codex-homes.away"
jx=$(R /codex/responses "$TE")
check D2 central codex "$jx" a1 && pass "D2 trusted pod with nothing leased in (CCQUOTA_FLEET_CREDS=0) → central, no credential file read"
mv "$SB/codex-homes.away" "$SB/codex-homes"
cp "$SB/node.env.d2" "$FLEET_CONF_DIR/node.env"
probe reachable
r=$(CP route --provider codex); case "$r" in central*) fail "D2 a leasing login went central: $r" ;; esac

# ── D3: a trusted machine the operator put on the central route ───────────────
# (BREAK-IT mac-central-leaks-direct): the hub's /v1/node/self says
# cred_route=central — every request goes central, none direct or relay, no
# credential file read, even with the probe saying reachable and the files there
probe reachable
r=$(CP route --refresh --provider claude); case "$r" in direct*) ;; *) fail "D3 before: route $r" ;; esac
# sessions that started before the switch (fcp1.): Claude (named by its
# worker_id + key, as fleet-session-cred.sh mints it), Codex, one whose launcher
# recorded no worker_id, one that runs out, one revoked, one whose mint fails
D3U=f0000000-0000-4000-8000-00000000000d
TF=$(CP mint --account a1 --sid sf --worker "$D3U/fid-sf" --worker-key issue-7)
TFX=$(CP mint --account a1 --sid sfx --worker "$D3U/fid-sfx")
TFN=$(CP mint --account a1 --sid sfn)
TFE=$(CP mint --account a1 --sid sfe --worker "$D3U/fid-sfe" --ttl 1)
TFR=$(CP mint --account a1 --sid sfr --worker "$D3U/fid-sfr")
TFF=$(CP mint --account a1 --sid sff --worker "$D3U/fid-sff")
echo central > "$SB/cred_route"
nleak() { grep '"ev": "fwd"' "$SB/proxy.log" 2>/dev/null | grep -c -E '"route": "(direct|relay)"'; }
# the switch reaches the proxy through the lease that follows the write (the
# hub pushes TypeCreds → the agent's `prune`), never only on the 300 s refresh:
# central BEFORE the copies go, so no window in which a session goes direct
d3_prune() { # <keep json> — the agent's lease hand-off
  python3 -I - "$FLEET_CONF_DIR/cred-proxy/ctl.sock" "$1" <<'PY' >/dev/null
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.settimeout(30)
s.sendall((json.dumps({"op": "prune", "keep": json.loads(sys.argv[2]), "paused": {}}) + "\n").encode())
s.makefile().readline()
PY
}
# an ordinary lease (every subscription kept) reads no route: one broadcast is
# a lease on every node, never N reads of the roster
d3_prune '{"claude": ["a1", "a2", "a3"], "codex": ["a1", "a2", "a3"]}'
r=$(CP route --provider claude); case "$r" in direct*) pass "D3 a lease that changes nothing asks the hub nothing (still $r)" ;; *) fail "D3 an ordinary lease read the route: $r" ;; esac
# the central lease: the GitHub row only, no subscription
d3_prune '{"claude": [], "codex": []}'
r=$(CP route --provider claude); case "$r" in central*) pass "D3 the lease hand-off (prune) read the route: central with no --refresh" ;; *) fail "D3 route claude after the lease: $r" ;; esac
r=$(CP route --provider codex); case "$r" in central*) ;; *) fail "D3 route codex: $r" ;; esac
CP status --json | grep -q '"trust": "trusted"' || fail "D3 the trust moved: $(CP status --json)"
CP status --json | grep -q '"cred_route": "central"' || fail "D3 status does not say the route: $(CP status --json)"
case "$(CP doctor 2>&1)" in *"路由：中心（hub 设置"*) ;; *) fail "D3 doctor does not say the route: $(CP doctor 2>&1)" ;; esac
grep -q '"route": "central"' "$FLEET_CONF_DIR/cred-proxy/trust.json" 2>/dev/null \
  || fail "D3 the route is not cached beside the trust"
n0=$(nleak)
# the switch window: the subscriptions already gone from the machine — the
# pre-switch session goes on central (D4): the proxy mints it a hub pass on its
# behalf, ONCE, by the road a new session's mint takes; nothing goes direct
mv "$FLEET_CONF_DIR/accounts" "$FLEET_CONF_DIR/accounts.away"; mv "$SB/codex-homes" "$SB/codex-homes.away"
mints() { [ -f "$SB/adopt.mints" ] && wc -l < "$SB/adopt.mints" | tr -d ' ' || echo 0; }
asks() { [ -f "$SB/adopt.asks" ] && wc -l < "$SB/adopt.asks" | tr -d ' ' || echo 0; }
jn=$(R /v1/messages "$TF"); jn2=$(R /v1/messages "$TF"); jnx=$(R /codex/responses "$TFX")
if check D4 central claude "$jn" a1 && check D4 central claude "$jn2" a1 && check D4 central codex "$jnx" a1; then
  m1=$(grep -c '"worker_id": "'"$D3U"'/fid-sf"' "$SB/adopt.mints" 2>/dev/null)
  if [ "$(mints)" = 2 ] && [ "$m1" = 1 ] \
     && grep '"worker_id": "'"$D3U"'/fid-sf"' "$SB/adopt.mints" | grep -q '"key": "issue-7".*"kind": "fcp-h2", "providers": \["claude"\]' \
     && grep '"worker_id": "'"$D3U"'/fid-sfx"' "$SB/adopt.mints" | grep -q '"providers": \["codex"\]' \
     && [ "$(jf "$jn" auth)" = "$(jf "$jn2" auth)" ]; then
    pass "D4 a session from before the switch goes on central — no 403: a hub pass minted for it once (its worker_id + key, fcp-h2, its provider), reused"
  else fail "D4 pre-switch mints: $(cat "$SB/adopt.mints" 2>/dev/null)"; fi
fi
CP status --json | grep -q '"adopted": 2' || fail "D4 status does not count the adopted sessions: $(CP status --json)"
# no mint for what this proxy cannot prove it issued: a forged fcp1. (another
# key), one past its stamp with no live wrapper, a revoked one — 401, the hub
# never asked; a live one whose launcher recorded no worker_id — the old 403
a0=$(asks)
FORGED=$(python3 -I -c '
import base64, hashlib, hmac, json, os, time
b = lambda x: base64.urlsafe_b64encode(x).rstrip(b"=").decode()
p = json.dumps({"sid": "sf", "acct": "a1", "exp": int(time.time()) + 3600, "n": "ffff"}, separators=(",", ":")).encode()
print("fcp1." + b(p) + "." + b(hmac.new(os.urandom(32), p, hashlib.sha256).digest()))')
CP revoke --sid sfr >/dev/null
sleep 2   # sfe runs out (--ttl 1, no wrapper)
jf1=$(R /v1/messages "$FORGED"); je=$(R /v1/messages "$TFE"); jr=$(R /v1/messages "$TFR"); jnw=$(R /v1/messages "$TFN")
case "$(jf "$jf1" _status)/$(jf "$je" _status)/$(jf "$jr" _status)/$(jf "$jnw" _status) $jnw" in
  401/401/401/403*reopen*)
    [ "$(asks)" = "$a0" ] && pass "D4 a forged, an expired or a revoked fcp1. gets no mint (401, the hub never asked); no worker_id recorded → the old 403 reopen" \
      || fail "D4 the hub was asked for an unproven credential ($a0 → $(asks))" ;;
  *) fail "D4 unproven credentials: $jf1 / $je / $jr / $jnw" ;;
esac
# the mint failing: the old 403, and the hub not asked again at once
touch "$SB/adopt-fail"
a0=$(asks)
jff=$(R /v1/messages "$TFF"); jff2=$(R /v1/messages "$TFF")
case "$(jf "$jff" _status)/$(jf "$jff2" _status) $jff" in
  403/403*reopen*)
    [ "$(asks)" = $((a0 + 1)) ] && pass "D4 the mint failing → the old 403 reopen (fail closed), asked once, not retried at once" \
      || fail "D4 a failing mint was asked $(( $(asks) - a0 )) times" ;;
  *) fail "D4 a failing mint: $jff / $jff2" ;;
esac
rm -f "$SB/adopt-fail"
grep -q '"ev": "adopt_err"' "$SB/proxy.log" || fail "D4 a failing mint is not logged"
TG=$(CP mint --account a1 --sid sg)
printf 'fcp-h1.hubsigned.sg\n' | CP attach --sid sg >/dev/null || fail "D3 attach"
jc=$(R /v1/messages "$TG"); jx=$(R /codex/responses "$TG")
if check D3 central claude "$jc" a1 && check D3 central codex "$jx" a1; then
  if [ "$(nleak)" != "$n0" ]; then fail "D3 a request went direct or relay with cred_route=central"
  elif grep '"ev": "fwd"' "$SB/proxy.log" | grep '"route": "central"' | grep -q '"cred": "file"'; then
    fail "D3 a central request read a credential file"
  else pass "D3 trusted + cred_route=central, subscriptions gone → central only, never direct / relay, no credential file read"; fi
fi
# a session opened in the window: fleet-session-cred.sh mints by the proxy's
# route word — central (a hub pass), never a local fcp1. credential
r1=$(CP route --provider claude); r2=$(CP route --provider codex)
case "$r1/$r2" in central*/central*) pass "D3 the switch window: a new session is told central for both (a hub pass, no local credential)" ;;
  *) fail "D3 the switch window: route $r1 / $r2 with the subscriptions gone" ;; esac
mv "$FLEET_CONF_DIR/accounts.away" "$FLEET_CONF_DIR/accounts"; mv "$SB/codex-homes.away" "$SB/codex-homes"
rm -f "$SB/cred_route"
r=$(CP route --refresh --provider claude); case "$r" in direct*) pass "D3 the key gone → direct again" ;; *) fail "D3 after the key went: $r" ;; esac
# rollback (D4): the pre-switch session goes on with its local credential;
# central once more, it takes the pass it was given — no second mint
m0=$(mints)
jb=$(R /v1/messages "$TF")
echo central > "$SB/cred_route"; CP route --refresh >/dev/null
jc2=$(R /v1/messages "$TF")
rm -f "$SB/cred_route"; CP route --refresh >/dev/null
if check D4 direct claude "$jb" a1 && check D4 central claude "$jc2" a1 && [ "$(mints)" = "$m0" ] \
   && [ "$(jf "$jc2" auth)" = "$(jf "$jn" auth)" ]; then
  pass "D4 after a rollback to direct the pre-switch session goes on with its local credential; central again reuses its one pass (no second mint)"
else fail "D4 rollback: $jb / $jc2 (mints $m0 → $(mints))"; fi
CP revoke --sid sf >/dev/null
for _ in $(seq 1 50); do grep -q '^sc_1$' "$SB/adopt.drops" 2>/dev/null && break; sleep 0.1; done
grep -q '^sc_1$' "$SB/adopt.drops" 2>/dev/null && ! grep -q '"sf"' "$FLEET_CONF_DIR/cred-proxy/adopted.json" \
  && pass "D4 the session's revoke ends the pass minted for it (dropped here, revoked at the hub)" \
  || fail "D4 revoke: drops=$(cat "$SB/adopt.drops" 2>/dev/null) adopted=$(cat "$FLEET_CONF_DIR/cred-proxy/adopted.json" 2>/dev/null)"
grep -q '"route"' "$FLEET_CONF_DIR/cred-proxy/trust.json" 2>/dev/null && fail "D3 no route, yet the cache names one"
CP status --json | grep -q '"cred_route"' && fail "D3 no route, yet status names one"
# trust.json (and every write_json file) has many writers in one process —
# route --refresh for every login, the 300 s tick, a prune: a temp name of the
# pid alone let one thread's rename take another's half-written file
wj=$(python3 -I - "$BIN/fleet-cred-proxy.py" "$SB/wj" <<'PY' 2>&1
import importlib.util, json, os, sys, threading
spec = importlib.util.spec_from_file_location("fcp", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
os.makedirs(sys.argv[2], exist_ok=True); p = os.path.join(sys.argv[2], "trust.json"); errs = []
def w(i):
    for k in range(200):
        try:
            m.write_json(p, {"trust": "trusted", "why": "x" * (i * 50), "ts": k})
        except Exception as e:
            errs.append(repr(e))
ths = [threading.Thread(target=w, args=(i,)) for i in range(8)]
[t.start() for t in ths]; [t.join() for t in ths]
json.load(open(p)); left = [f for f in os.listdir(sys.argv[2]) if f.endswith(".tmp")]
print("errs=%d left=%d %s" % (len(errs), len(left), (errs or [""])[0]))
PY
)
[ "$wj" = "errs=0 left=0 " ] && pass "D3 trust.json: 8 threads × 200 writes, no collision, no temp left" \
  || fail "D3 concurrent write_json: $wj"

# ── DS: DeepSeek is central only (task J7BN, P0) ──────────────────────────────
# a TRUSTED machine (its Claude goes direct): /deepseek/ still goes to the cluster's
# /v1/proxy/deepseek/<rest> with the session's hub pass — no pass is a 403 that
# reached nothing, never the direct road, the relay or a credential file
r=$(CP route --refresh); case "$r" in direct*) ;; *) fail "DS route: $r" ;; esac
TS=$(CP mint --account a1 --sid sds)
jn=$(R /deepseek/v1/messages "$TS")
case "$(jf "$jn" _status) $jn" in
  "403 "*"only through the central proxy"*"no hub pass"*) pass "DS deepseek with no hub pass → 403 naming the central-only rule" ;;
  *) fail "DS no hub pass: $jn" ;;
esac
grep '"ev": "fwd"' "$SB/proxy.log" | grep -q '"sid": "sds"' && fail "DS a refused deepseek request reached an upstream"
printf 'fcp-h1.hubsigned.sds\n' | CP attach --sid sds >/dev/null || fail "DS attach"
js=$(R /deepseek/v1/messages "$TS" anthropic-beta=context-1m)
jh=$(R /deepseek/v1/messages "fcp-h1.direct-hub-cred")
if check DS central deepseek "$js" a1 && check DS central deepseek "$jh" a1 \
   && [ "$(jf "$js" path)" = /central/v1/proxy/deepseek/v1/messages ] \
   && [ "$(jf "$jh" path)" = /central/v1/proxy/deepseek/v1/messages ] \
   && [ "$(jf "$js" auth)" = "Bearer fcp-h1.hubsigned.sds" ] && [ "$(jf "$js" beta)" = context-1m ]; then
  pass "DS deepseek → <central>/v1/proxy/deepseek/v1/messages with the hub pass (no oauth beta, no x-api-key)"
else fail "DS central: $js | $jh"; fi
grep '"ev": "fwd"' "$SB/proxy.log" | grep '"provider": "deepseek"' | grep -qv '"route": "central"' \
  && fail "DS a deepseek request took a road other than central"
jb=$(R /deepseek/../v1/messages "$TS")
[ "$(jf "$jb" _status)" = 403 ] && pass "DS a /deepseek/ path that is not plain → 403" || fail "DS dotted path: $jb"

# ── E: a region refusal switches the same session's route ───────────────────
echo absent > "$SB/trust"      # a hub that names no trust: fail closed (T600 took the pre-#1968 «trusted»)
CP route --refresh >/dev/null
CP status --json | grep -q '"trust": "untrusted"' || fail "E0 no trust in /v1/node/self is not untrusted: $(CP status --json)"
echo trusted > "$SB/trust"
r=$(CP route --refresh); case "$r" in direct*) ;; *) fail "E route (trusted): $r" ;; esac
touch "$SB/region-direct"
TE=$(CP mint --account a2 --sid se)
jc=$(R /v1/messages "$TE"); jx=$(R /codex/responses "$TE")
if check E relay claude "$jc" a2 && check E relay codex "$jx" a2 \
   && grep '"ev": "route_switch"' "$SB/proxy.log" | grep -q '"sid": "se"'; then
  n0=$(grep -c '"route": "direct"' "$SB/proxy.log")
  jc=$(R /v1/messages "$TE")
  n1=$(grep -c '"route": "direct"' "$SB/proxy.log")
  check E relay claude "$jc" a2 && [ "$n0" = "$n1" ] \
    && pass "E region 403 → same request on relay, route_switch logged, session stays on relay" \
    || fail "E session went back to direct"
else fail "E no route_switch"; fi
rm -f "$SB/region-direct"

# ── F: concurrency, rebind, revoke ──────────────────────────────────────────
T2=$(CP mint --account a2 --sid s2); T3=$(CP mint --account a3 --sid s3)
cpids=''
for s in 1 2 3; do
  case "$s" in 1) tok="$T1" ;; 2) tok="$T2" ;; *) tok="$T3" ;; esac
  ( for _ in 1 2 3 4; do R /v1/messages "$tok"; R /codex/responses "$tok"; done > "$SB/conc.$s" ) &
  cpids="$cpids $!"
done
for p in $cpids; do wait "$p"; done   # never a bare `wait`: the fake server is a child too
bad=0
for s in 1 2 3; do
  while read -r line; do
    a=$(jf "$line" auth)
    case "$a" in "Bearer sk-ant-oat-REAL-a$s"|"Bearer cx-REAL-a$s") ;; *) bad=$((bad + 1)) ;; esac
  done < "$SB/conc.$s"
  [ "$(wc -l < "$SB/conc.$s" | tr -d ' ')" = 8 ] || bad=$((bad + 1))
done
[ "$bad" = 0 ] && pass "F 3 sessions × 8 concurrent requests: no account crossed" || fail "F crossed/missing: $bad"
CP rebind --sid s1 --account a3 >/dev/null
j=$(R /v1/messages "$T1"); [ "$(jf "$j" auth)" = "Bearer sk-ant-oat-REAL-a3" ] && pass "F rebind: next request on the new account" || fail "F rebind: $j"
CP revoke --sid s1 >/dev/null
j=$(R /v1/messages "$T1"); [ "$(jf "$j" _status)" = 401 ] && pass "F revoke → 401" || fail "F revoke: $j"
j=$(R /v1/messages "fcp1.forged.sig"); [ "$(jf "$j" _status)" = 401 ] || fail "F forged: $j"
CP mint --account a9 --sid s9 > "$SB/t9"; j=$(R /v1/messages "$(cat "$SB/t9")")
[ "$(jf "$j" _status)" = 403 ] && pass "F no credential for the account → 403 (permanent, never 503)" || fail "F nocred: $j"

# ── G: rails ─────────────────────────────────────────────────────────────────
mode=$(stat -c %a "$FLEET_CONF_DIR/cred-proxy/ctl.sock" 2>/dev/null || stat -f %Lp "$FLEET_CONF_DIR/cred-proxy/ctl.sock")   # GNU first: GNU `stat -f` is filesystem status
[ "$mode" = 600 ] && pass "G ctl.sock 0600" || fail "G ctl.sock mode $mode"
if command -v lsof >/dev/null 2>&1; then
  l=$(lsof -nP -a -p "$PROXY_PID" -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR>1{print $9}')
  case "$l" in "127.0.0.1:$PORT") pass "G listens on 127.0.0.1 only" ;; *) fail "G listen: $l" ;; esac
fi
if grep -Eq 'REAL-a|relaytok|nodetok|fcp1\.|fcp-h1\.' "$SB/proxy.log"; then
  fail "G a credential reached the log"; grep -Eo '.{40}(REAL-a|relaytok|nodetok|fcp1\.|fcp-h1\.).{10}' "$SB/proxy.log" | head -3
else pass "G no credential in the log (redacted)"; fi

# ── J: per-person budget (issue #1977) ──────────────────────────────────────
bwait() { local i=0; while [ "$i" -lt 100 ]; do CP status --json | grep -q "$1" && return 0; sleep 0.1; i=$((i + 1)); done; return 1; }
utot() { cat "$SB/usage.total" 2>/dev/null; }
waitn() { local i=0; while [ "$i" -lt 100 ]; do [ "$(utot)" = "$1" ] && return 0; sleep 0.1; i=$((i + 1)); done; return 1; }
bwait '"pending": 0' || fail "J the earlier legs' usage never reached the hub"
[ "$(utot)" -gt 0 ] 2>/dev/null && pass "J usage reported to the hub with no budget set, nothing refused" || fail "J no usage reported ($(utot))"
rm -f "$SB/usage.total"; echo 300 > "$SB/budget.limit"
TJ=$(CP mint --account a2 --sid sj)
j1=$(R /v1/messages "$TJ"); j2=$(R /codex/responses "$TJ")
if [ "$(jf "$j1" _status)" = 200 ] && [ "$(jf "$j2" _status)" = 200 ] && waitn 300; then
  pass "J two answers under budget → 300 tokens reported (input + output; cache reads left out)"
else fail "J under budget: $(jf "$j1" _status)/$(jf "$j2" _status) total=$(utot)"; fi
bwait '"over": true' || fail "J the proxy never learned the person is over"
n0=$(grep -c '"ev": "fwd"' "$SB/proxy.log")
j=$(R /v1/messages "$TJ"); jx=$(R /codex/responses "$TJ")
n1=$(grep -c '"ev": "fwd"' "$SB/proxy.log")
jerr() { python3 -c 'import json,sys; e=json.loads(sys.argv[1]).get("error",{}); print(e.get("code",""), e.get("reset_at",""), e.get("message",""))' "$1"; }
if [ "$(jf "$j" _status)" = 403 ] && [ "$(jf "$jx" _status)" = 403 ] && [ "$n0" = "$n1" ] \
   && case "$(jerr "$j")" in "person_budget_exceeded 2030-01-01T05:00:00Z cred-proxy: 已达个人额度"*) true ;; *) false ;; esac; then
  pass "J over budget → 403 person_budget_exceeded「已达个人额度…」+ the hub's reset_at, nothing sent upstream"
else fail "J over: $j / $jx (fwd ${n0}→$n1)"; fi
rm -f "$SB/usage.total"      # the window passes
bwait '"over": false' || fail "J the proxy never learned the window passed"
j=$(R /v1/messages "$TJ")
[ "$(jf "$j" _status)" = 200 ] && pass "J the window passes → the person is back in" || fail "J after reset: $j"
rm -f "$SB/budget.limit"

# ── J2: reported by session (issue #3376) ───────────────────────────────────
bwait '"pending": 0' || fail "J2 J's usage never left the proxy"
rm -f "$SB/usage.entries" "$SB/usage.total"
WA='fleet-uuid-a/7d1c0f00-0000-4000-8000-00000000000a'; WB='fleet-uuid-a/7d1c0f00-0000-4000-8000-00000000000b'
TA=$(CP mint --account a1 --sid swa --worker "$WA"); TB=$(CP mint --account a2 --sid swb --worker "$WB")
TN=$(CP mint --account a1 --sid swn)
R /v1/messages "$TA" >/dev/null; R /v1/messages "$TA" >/dev/null; R /codex/responses "$TB" >/dev/null; R /v1/messages "$TN" >/dev/null
waitn 600 || fail "J2 four answers never reached the hub (total=$(utot))"
j2=$(python3 - "$SB/usage.entries" "$WA" "$WB" <<'PY2'
import json, sys
es = [json.loads(l) for l in open(sys.argv[1])]
wa, wb = sys.argv[2], sys.argv[3]
def one(w, p):
    # the proxy may flush a session's answers in more than one report: sum its entries
    m = [e for e in es if e.get("worker_id", "") == w and e["provider"] == p]
    if not m or len({(e["account"], e["model"], "worker_id" in e) for e in m}) != 1:
        return None
    s = dict(m[0])
    for k in ("requests", "in", "cache_write", "cache_read", "out", "tokens"):
        s[k] = sum(e[k] for e in m)
    return s
a, b, n = one(wa, "claude"), one(wb, "codex"), one("", "claude")
bad = []
if not a or (a["account"], a["model"], a["requests"], a["in"], a["cache_write"], a["cache_read"], a["out"], a["tokens"]) != ("a1", "m-claude", 2, 200, 0, 18000, 100, 300):
    bad.append("A %s" % a)
if not b or (b["account"], b["model"], b["requests"], b["cache_read"], b["tokens"]) != ("a2", "m-codex", 1, 9000, 150):
    bad.append("B %s" % b)
if not n or "worker_id" in n or n["requests"] != 1 or n["tokens"] != 150:
    bad.append("no worker %s" % n)
for e in es:
    if e["tokens"] != e["in"] + e["cache_write"] + e["out"]:
        bad.append("tokens != in + cache_write + out: %s" % e)
print("; ".join(bad) or "ok")
PY2
)
[ "$j2" = ok ] && pass "J2 one entry per session (worker_id · account · model · in / cache write / cache read / out), tokens unchanged; none named → no worker_id" \
  || fail "J2 $j2 :: $(cat "$SB/usage.entries" 2>/dev/null | head -5)"
CP revoke --sid swa >/dev/null
grep -q swa "$FLEET_CONF_DIR/cred-proxy/workers.json" 2>/dev/null && fail "J2 a revoked session's worker_id stays in workers.json" \
  || pass "J2 revoke forgets the session's worker_id"

# ── L: a compressed answer is metered (issue #3407) ─────────────────────────
bwait '"pending": 0' || fail "L J2's usage never left the proxy"
rm -f "$SB/usage.entries" "$SB/usage.total"
cat > "$SB/gzreq.py" <<'PY'
import hashlib, http.client, sys
c = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=30)
c.request("POST", "/v1/messages", body=b'{"stream":true}', headers={
    "authorization": "Bearer " + sys.argv[2], "accept-encoding": "gzip, deflate, br, zstd"})
r = c.getresponse(); data = r.read()
print(r.status, r.getheader("content-encoding", "-"), hashlib.sha256(data).hexdigest())
PY
WL='fleet-uuid-a/7d1c0f00-0000-4000-8000-00000000000c'
TL=$(CP mint --account a3 --sid sgz --worker "$WL")
touch "$SB/sse-gzip"
read -r lst lenc lsha <<<"$(python3 -I "$SB/gzreq.py" "$PORT" "$TL")"
gsha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$SB/gz.sent" 2>/dev/null)
if [ "$lst" = 200 ] && [ "$lenc" = gzip ] && [ "$lsha" = "$gsha" ]; then
  pass "L a gzip'd Claude stream reaches the client byte for byte (content-encoding gzip)"
else fail "L client got $lst $lenc (sha match: $([ "$lsha" = "$gsha" ] && echo y || echo n))"; fi
[ "$(cat "$SB/ae.seen" 2>/dev/null)" = "gzip, deflate" ] && pass "L the upstream is asked only for gzip, deflate (br / zstd dropped)" \
  || fail "L upstream saw accept-encoding: $(cat "$SB/ae.seen" 2>/dev/null)"
waitn 100 || fail "L the gzip'd answer's usage never reached the hub (total=$(utot))"
lj=$(python3 - "$SB/usage.entries" "$WL" <<'PY2'
import json, sys
es = [json.loads(l) for l in open(sys.argv[1])]
m = [e for e in es if e.get("worker_id") == sys.argv[2]]
e = m[0] if len(m) == 1 else {}
want = {"provider": "claude", "model": "m-gz", "in": 70, "cache_write": 5, "cache_read": 4000, "out": 25, "tokens": 100, "requests": 1}
print("ok" if all(e.get(k) == v for k, v in want.items()) else "got %s" % e)
PY2
)
[ "$lj" = ok ] && pass "L its usage is reported under the session's worker_id (in 70 · cache write 5 · out 25 = 100)" || fail "L $lj"
rm -f "$SB/sse-gzip"; touch "$SB/sse-br"
python3 -I "$SB/gzreq.py" "$PORT" "$TL" >/dev/null
rm -f "$SB/sse-br"
bwait '"misses": 1' && grep -q '"meter_miss": "unreadable:br"' "$SB/proxy.log" \
  && pass "L an answer the meter cannot open is a meter_miss (log + status), never silent" \
  || fail "L no meter_miss for a br answer: $(CP status --json | grep -o '"misses[^,]*')"
dl=$(CP doctor 2>&1)
case "$dl" in WARN*"读不出用量"*) pass "L doctor WARNs on the miss" ;; *) fail "L doctor: $dl" ;; esac
mv "$FLEET_CONF_DIR/node.env" "$FLEET_CONF_DIR/node.env.off"
if bwait '"err": "no node token'; then pass "L no node token: the flush says so in status"
else fail "L no node token: status err $(CP status --json | grep -o '"err[^,]*')"; fi
sleep 2.5   # two more flushes: still said once
n=$(grep -c '"ev": "budget_err"' "$SB/proxy.log")
[ "$n" = 1 ] && pass "L … logged once (budget_err), not every tick" || fail "L budget_err logged $n times"
dl=$(CP doctor 2>&1)
case "$dl" in WARN*"用量没报上入口"*) pass "L doctor WARNs: usage not reaching the hub" ;; *) fail "L doctor (no token): $dl" ;; esac
mv "$FLEET_CONF_DIR/node.env.off" "$FLEET_CONF_DIR/node.env"
bwait '"err": ""' && pass "L the token back → the next flush clears it" || fail "L err never cleared"

# ── H: the machine mode a person's pod runs (issue #4674) ────────────────────
# The pod's login no longer runs a proxy of its own: the node daemon's child runs
# `fleet-cred-proxy.py serve --shared <conf>/cred-proxy/machine.json`, written by
# fleet-node-linux.py's POD_PROXY (driven here as it is there), on the same dir.
OLDPORT=$PORT
# a pod session carries its hub pass itself (fleet-session-cred.sh mint, central)
HP=$(python3 -c 'import base64, json, time; n = int(time.time())
c = json.dumps({"v": 1, "id": "pod-pass", "iat": n, "exp": n + 3600}).encode()
print("fcp-h1." + base64.urlsafe_b64encode(c).rstrip(b"=").decode() + ".sig")')
echo untrusted > "$SB/trust"; CP route --refresh >/dev/null 2>&1
jx=$(R /codex/responses "$HP")
check H central codex "$jx" a1 || fail "H before the switch: the per-login proxy did not take the pod's pass"
kill "$PROXY_PID" 2>/dev/null; PROXY_PID=''
i=0; while [ -e "$FLEET_CONF_DIR/cred-proxy/ctl.sock" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
printf 'CCQUOTA_FLEET_CREDS=0\n' >> "$FLEET_CONF_DIR/node.env"     # a pod: nothing is leased in
out=$(python3 -I - "$BIN/fleet-node-linux.py" "$FLEET_CONF_DIR" "$HOME" "$(id -u)" "$(id -un)" "$U/central" <<'PY' 2>&1
import re, subprocess, sys
src = open(sys.argv[1]).read()
code = eval("(" + re.search(r"POD_PROXY = \((.*?)\)\n\n\ndef pod_login_open", src, re.S).group(1) + ")")
subprocess.check_call([sys.executable, "-c", code] + sys.argv[2:])
PY
) || fail "H POD_PROXY did not write the pod's machine file: $out"
MJ="$FLEET_CONF_DIR/cred-proxy/machine.json"
# FLEET_CREDSEP_TEST: the sandbox's plain-http loopback hub (a pod's is its in-cluster Service)
FLEET_CREDSEP_TEST=1 python3 -I "$BIN/fleet-cred-proxy.py" serve --shared "$MJ" --max-seconds 120 2>"$SB/machine.err" & PROXY_PID=$!
i=0; while ! { [ -S "$FLEET_CONF_DIR/cred-proxy/ctl.sock" ] && [ -s "$FLEET_CONF_DIR/cred-proxy/pid" ] \
               && [ "$(cat "$FLEET_CONF_DIR/cred-proxy/pid")" = "$PROXY_PID" ]; } && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
st=$(CP status --json 2>&1)
case "$st" in *'"shared": true'*) pass "H the pod's machine proxy serves (serve --shared, one tenant: $(id -un))" ;;
  *) fail "H machine mode did not come up: $st $(tail -3 "$SB/machine.err")" ;; esac
[ "$(CP port 2>&1)" = "$OLDPORT" ] && pass "H the same port as the per-login proxy it replaced ($OLDPORT)" \
  || fail "H port moved: $(CP port 2>&1) (want $OLDPORT)"
r=$(CP route --refresh --provider codex); case "$r" in central*) ;; *) fail "H route (pod): $r" ;; esac
mv "$SB/codex-homes" "$SB/codex-homes.away"; mv "$FLEET_CONF_DIR/accounts" "$FLEET_CONF_DIR/accounts.away"
jx=$(R /codex/responses "$HP")
check H central codex "$jx" a1 && pass "H the session's hub pass from before the switch goes on, unregistered (central)"
HP2=$(python3 -c 'import base64, json, time; n = int(time.time())
c = json.dumps({"v": 1, "id": "pod-pass-2", "iat": n, "exp": n + 3600}).encode()
print("fcp-h1." + base64.urlsafe_b64encode(c).rstrip(b"=").decode() + ".sig")')
jx=$(R /codex/responses "$HP2"); jc=$(R /v1/messages "$HP2")
check H central codex "$jx" a1 && check H central claude "$jc" a1 && pass "H a new session's hub pass goes central (Codex + Claude)"
echo trusted > "$SB/trust"
mv "$SB/codex-homes.away" "$SB/codex-homes"; mv "$FLEET_CONF_DIR/accounts.away" "$FLEET_CONF_DIR/accounts"
grep -h '"ev": "fwd"' "$SB/proxy.log" "$FLEET_CONF_DIR/logs/cred-proxy.log" 2>/dev/null | grep '"route": "central"' | grep -q '"cred": "file"' \
  && fail "H a central request read a credential file"
kill "$PROXY_PID" 2>/dev/null; PROXY_PID=''

# ── K: no getfqdn on bind (issue #2319) ──────────────────────────────────────
out=$(python3 -I - "$BIN/fleet-cred-proxy.py" <<'PY' 2>&1
import importlib.util, socket, sys, time
socket.getfqdn = lambda *a: time.sleep(30) or "slow"
spec = importlib.util.spec_from_file_location("fcp", sys.argv[1]); m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
t = time.time(); s = m.Server(("127.0.0.1", 0), m.BaseHTTPRequestHandler); s.server_close()
print("%.1f" % (time.time() - t))
PY
)
case "$out" in 0.[0-9]) pass "K bind never waits on getfqdn (${out}s)" ;; *) fail "K bind waited on getfqdn: $out" ;; esac

[ "$FAIL" = 0 ] && echo "fleet-cred-proxy-selftest: OK" || echo "fleet-cred-proxy-selftest: FAILED"
exit "$FAIL"
