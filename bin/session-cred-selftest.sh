#!/usr/bin/env bash
# session-cred-selftest.sh — every session through this login's credential proxy,
# and an account change that closes nothing (issue #1972, EPIC #1967 C5).
#
# Drives bin/fleet-session-cred.sh, bin/fleet-claude.sh and bin/fleet-codex.sh
# (fake `claude` / `codex` on PATH that dump their environment and send one
# request), the real bin/fleet-cred-proxy.py, and ONE fake far end on 127.0.0.1
# playing the providers and the hub — sandbox HOME + FLEET_CONF_DIR.
#
#   A  FLEET_CRED_PROXY=0 — byte for byte: `on` says no, `mint` exits 3; with no
#      FLEET_CRED_SID fleet-claude.sh exports the account's own token as before and
#      no ANTHROPIC_BASE_URL; fleet-codex.sh keeps CODEX_HOME and adds no provider
#   B  Claude, trusted (direct): ANTHROPIC_BASE_URL on 127.0.0.1, an fcp1. token,
#      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1, no CLAUDE_SECURESTORAGE_CONFIG_DIR;
#      the scan: no real token anywhere in the session's environment; the request
#      reaches the provider with the account's real token
#   C  rebind (what migrate does): the SAME session's next request runs on another
#      account (a hub-leased one); revoke at exit → 401
#   D  Codex: a credential-free CODEX_HOME (no auth.json, threads linked to the
#      real home, `.fleet-real-home`), the `fleet` custom provider + plugins / apps /
#      analytics off, an fcp1. in FLEET_CODEX_SESSION_CRED, the window records the
#      real home; the request carries the account's real token + account id;
#      a recorded mirror maps back to the real home on --codex-home
#   E  central (an untrusted machine): an fcp-h1. pass from the hub (node token +
#      the session's assertion), no account needed; revoke DELETEs the pass; a hub
#      with the relay key answers the node's ask with fcp-h2., which goes central too
#   DS DeepSeek (task J7BN): FLEET_MODEL=deepseek on a trusted machine mints a
#      deepseek hub pass and goes to the central /v1/proxy/deepseek road
#   F  fleet-migrate.sh moves no account in place any more (T550): no
#      migrate_rebind — a session's subscription is the pool's pick
#   G  the Codex daemon a session leaves behind: a PPID=1 app-server holding a file
#      in the session's home is a reap candidate only once its session is revoked
#   H  the ambient login (no account) on a trusted route: exit 4, launch as before;
#      the proxy refusing → the launch refuses (never falls back to a credential)
#   I  no Codex launch pins a local profile (T560, EPIC T542 C5): an old fleet.conf
#      still saying FLEET_FAILOVER=1 never reaches fleet-account.sh — a separated
#      login mints through the proxy (#3713), an unseparated one runs its own home
#   J  a person's own pod (central route) under FLEET_FAILOVER=1: no planner (#3554)
#   K  mint --continues <fleet uuid>/<fleet id> (BREAK-IT `cred-codex-shell-continue`):
#      a session outside any fleet session that reopens one of this login's own is
#      minted as a new opening of that session's worker — direct: the proxy files
#      the sid under it (workers.json) and one opening's revoke leaves another's
#      credential good; central: the hub is asked with an assertion for that worker
#      (bin/fleet-run-assert.py --worker, the node token's sha256), and a hub that
#      refuses it is asked again as before; a bad shape is exit 2 and mints nothing;
#      a session with a worker of its own (FLEET_WORKER_CRED) never reads the flag
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
SB=$(mktemp -d /tmp/scs.XXXXXX)   # short: the proxy's ctl.sock must fit a unix socket path (104 bytes on macOS)
SB=$(cd "$SB" && pwd -P)
TSOCK="$SB/tmux.sock"
cleanup() {
  kill "$(cat "$SB/conf/cred-proxy/pid" 2>/dev/null)" 2>/dev/null
  kill "$(cat "$SB/fake.pid" 2>/dev/null)" 2>/dev/null
  [ -n "${DPID:-}" ] && kill "$DPID" 2>/dev/null
  tmux -S "$TSOCK" kill-server 2>/dev/null
  rm -rf "$SB"
}
trap cleanup EXIT
export FLEET_PS_CACHE_DIR="$SB/ps-cache"
export HOME="$SB/home" FLEET_CONF_DIR="$SB/conf" XDG_CONFIG_HOME="$SB/xdg"
mkdir -p "$HOME/.local/bin" "$FLEET_CONF_DIR" "$XDG_CONFIG_HOME" "$SB/out"
unset FLEET_HUB_URL CCQUOTA_HUB_URL CCQUOTA_TOKEN FLEET_PROBE_FORCE_UNREACHABLE TMUX TMUX_PANE \
      FLEET_CRED_SID FLEET_WORKER_CRED FLEET_WORKER_ASSERT CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_BASE_URL \
      CLAUDE_SECURESTORAGE_CONFIG_DIR CODEX_HOME FLEET_CODEX_HOME FLEET_CODEX_ACCOUNTS FLEET_CODEX_PROFILE
export FLEET_MCP=0 FLEET_PRETRUST=0 FLEET_AGENT_CFG=0 FLEET_MOD=0 FLEET_CODEX_VERSION_CHECK=0 \
       FLEET_CODEX_NATIVE_SKILLS=0 FLEET_CODEX_SERVER=0 FLEET_FAILOVER=0 FLEET_MODEL='' FLEET_AGENT=claude
FAIL=0
pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; FAIL=1; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — expected [$2], got [$3]"; fi; }

# ── the fake far end: providers + hub ────────────────────────────────────────
cat > "$SB/fake.py" <<'PY'
import base64, json, os, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
SB = sys.argv[1]
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def reply(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self): self.any()
    def do_POST(self): self.any()
    def do_DELETE(self): self.any()
    def any(self):
        n = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(n) if n else b""
        h = {k.lower(): v for k, v in self.headers.items()}
        p = self.path
        with open(os.path.join(SB, "hits"), "a") as f:
            f.write("%s %s\n" % (self.command, p))
        if p == "/v1/node/self":
            return self.reply(200, {"endpoint_id": "e1", "trust": open(os.path.join(SB, "trust")).read().strip()})
        if p == "/v1/fleet/session-cred" and self.command == "POST":
            if h.get("authorization") != "Bearer nodetok" or not h.get("x-fleet-worker", "").startswith("fwa1."):
                return self.reply(401, {"error": "node token + assertion"})
            # every assertion asked with, in order — and a fleet this node does not run
            # (<SB>/foreign names it) is the hub's 404 «no such session on this node»
            wa = h["x-fleet-worker"]
            with open(os.path.join(SB, "asserts"), "a") as f:
                f.write(wa + "\n")
            try:
                part = wa.split(".")[1]
                fl = json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))).get("fleet_uuid", "")
            except Exception:
                fl = ""
            try:
                foreign = open(os.path.join(SB, "foreign")).read().strip()
            except OSError:
                foreign = ""
            if fl and fl == foreign:
                return self.reply(404, {"error": "not_found"})
            req = json.loads(body or b"{}")
            prov = req.get("providers", [])
            # fcp-h2 only for a node that asks, and only once the hub has the key (#3698)
            kind = "fcp-h2" if req.get("kind") == "fcp-h2" and os.path.exists(os.path.join(SB, "h2")) else "fcp-h1"
            return self.reply(200, {"cred": "%s.PASS-%s.sig" % (kind, "-".join(prov)), "id": "pass-1"})
        if p.startswith("/v1/fleet/session-cred/") and self.command == "DELETE":
            return self.reply(200, {"revoked": True})
        if p.startswith("/direct-") or p.startswith("/central"):
            return self.reply(200, {"path": p, "auth": h.get("authorization", ""),
                                    "acct_id": h.get("chatgpt-account-id", "")})
        self.reply(404, {"error": p})
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
open(os.path.join(SB, "fake.port"), "w").write(str(srv.server_address[1]))
open(os.path.join(SB, "fake.pid"), "w").write(str(os.getpid()))
srv.serve_forever()
PY
echo trusted > "$SB/trust"
python3 -I "$SB/fake.py" "$SB" & disown
i=0; while [ ! -s "$SB/fake.port" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
[ -s "$SB/fake.port" ] || { fail "start: the fake far end never came up"; exit 1; }
U="http://127.0.0.1:$(cat "$SB/fake.port")"
export FLEET_CRED_ANTHROPIC_URL="$U/direct-anthropic" FLEET_CRED_CODEX_URL="$U/direct-codex" \
       FLEET_CRED_CODEX_HOMES="$HOME/.codex-accounts" FLEET_CRED_CODEX_AUTH="$HOME/.codex/auth.json" \
       FLEET_CRED_CENTRAL_URL="$U/central" FLEET_CRED_PROXY_LOG="$SB/cred-proxy.log"

# accounts: a1 a plain setup token, a2 hub-leased; Codex homes default + cx1
mkdir -p "$FLEET_CONF_DIR/accounts/a2.hub" "$HOME/.codex" "$HOME/.codex-accounts/cx1/sessions"
printf 'sk-ant-oat-REAL-a1\n' > "$FLEET_CONF_DIR/accounts/a1"
printf 'hub:a2\n' > "$FLEET_CONF_DIR/accounts/a2"
printf '{"claudeAiOauth":{"accessToken":"sk-ant-oat-REAL-a2"}}' > "$FLEET_CONF_DIR/accounts/a2.hub/.credentials.json"
printf '{"tokens":{"access_token":"cx-REAL-cx1","account_id":"acct-cx1"}}' > "$HOME/.codex-accounts/cx1/auth.json"
printf 'model = "gpt-test"\n' > "$HOME/.codex-accounts/cx1/config.toml"
printf '{"tokens":{"access_token":"cx-REAL-default","account_id":"acct-default"}}' > "$HOME/.codex/auth.json"

# fake agents: dump the environment + argv, send one request through what they were given
cat > "$HOME/.local/bin/claude" <<'EOF'
#!/bin/bash
env > "$OUT/env"; printf '%s\n' "$@" > "$OUT/argv"
[ -n "${ANTHROPIC_BASE_URL:-}" ] || exit 0
python3 -I - "$OUT/resp" <<'PY'
import os, sys, urllib.request, urllib.error
req = urllib.request.Request(os.environ["ANTHROPIC_BASE_URL"] + "/v1/messages", data=b'{"m":1}', method="POST",
      headers={"Authorization": "Bearer " + os.environ["CLAUDE_CODE_OAUTH_TOKEN"], "x-api-key": "junk"})
try:
    out = urllib.request.urlopen(req, timeout=20).read().decode()
except urllib.error.HTTPError as e:
    out = "HTTP %d" % e.code
open(sys.argv[1], "w").write(out)
PY
EOF
cat > "$HOME/.local/bin/codex" <<'EOF'
#!/bin/bash
env > "$OUT/env"; printf '%s\n' "$@" > "$OUT/argv"
base=$(printf '%s\n' "$@" | sed -n 's/.*base_url="\([^"]*\)".*/\1/p' | head -n 1)
[ -n "$base" ] || exit 0
python3 -I - "$OUT/resp" "$base" <<'PY'
import os, sys, urllib.request, urllib.error
req = urllib.request.Request(sys.argv[2] + "/responses", data=b'{"m":1}', method="POST",
      headers={"Authorization": "Bearer " + os.environ["FLEET_CODEX_SESSION_CRED"], "chatgpt-account-id": "spoof"})
try:
    out = urllib.request.urlopen(req, timeout=20).read().decode()
except urllib.error.HTTPError as e:
    out = "HTTP %d" % e.code
open(sys.argv[1], "w").write(out)
PY
EOF
chmod +x "$HOME/.local/bin/claude" "$HOME/.local/bin/codex"
export PATH="$HOME/.local/bin:$PATH"
envv() { sed -n "s/^$1=//p" "$OUT/env" | head -n 1; }
has_real() { grep -c 'REAL-' "$OUT/env" | tr -d ' '; }
resp() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get(sys.argv[2],""))' "$OUT/resp" "$1" 2>/dev/null || cat "$OUT/resp"; }
run_claude() { # <dir> [env…] — fleet-claude.sh --version with FLEET_ACCOUNT_LABEL etc. from the args
  OUT="$SB/out/$1"; mkdir -p "$OUT"; rm -f "$OUT"/*; shift
  env OUT="$OUT" "$@" bash "$BIN/fleet-claude.sh" --version >"$OUT/stdout" 2>"$OUT/stderr"; echo $? > "$OUT/rc"
}
run_codex() { # <dir> [env…] [-- launcher args…]
  local e=()
  OUT="$SB/out/$1"; mkdir -p "$OUT"; rm -f "$OUT"/*; shift
  while [ $# -gt 0 ] && [ "$1" != -- ]; do e+=("$1"); shift; done
  [ $# -gt 0 ] && shift
  env OUT="$OUT" FLEET_AGENT=codex ${e[@]+"${e[@]}"} bash "$BIN/fleet-claude.sh" "$@" >"$OUT/stdout" 2>"$OUT/stderr"; echo $? > "$OUT/rc"
}

# ── A: switched off ⇒ the launch as it always was ────────────────────────────
FLEET_CRED_PROXY=0 bash "$BIN/fleet-session-cred.sh" on; check "A off: \`on\` says no" 1 "$?"
FLEET_CRED_PROXY=0 bash "$BIN/fleet-session-cred.sh" mint --provider claude --sid s1 --account a1 >/dev/null 2>&1
check "A off: mint exits 3" 3 "$?"
run_claude a0 FLEET_CRED_PROXY=0 FLEET_ACCOUNT_LABEL=a1
OUT="$SB/out/a0"
check "A off: Claude gets the account's own token (today's wiring)" "sk-ant-oat-REAL-a1" "$(envv CLAUDE_CODE_OAUTH_TOKEN)"
check "A off: no ANTHROPIC_BASE_URL" "" "$(envv ANTHROPIC_BASE_URL)"
run_codex ax0 FLEET_CRED_PROXY=0 CODEX_HOME="$HOME/.codex-accounts/cx1"
OUT="$SB/out/ax0"
check "A off: Codex keeps its account CODEX_HOME" "$HOME/.codex-accounts/cx1" "$(envv CODEX_HOME)"
check "A off: Codex gets no fleet provider" 0 "$(grep -c 'model_provider' "$OUT/argv" | tr -d ' ')"
check "A off: no proxy was started" no "$([ -e "$FLEET_CONF_DIR/cred-proxy/pid" ] && echo yes || echo no)"

export FLEET_CRED_PROXY=1

# ── B: Claude, trusted (no hub = a standalone login = trusted) → direct ──────
run_claude b FLEET_CRED_SID=sB FLEET_ACCOUNT_LABEL=a1
OUT="$SB/out/b"
check "B: launch rc" 0 "$(cat "$OUT/rc")"
case "$(envv ANTHROPIC_BASE_URL)" in http://127.0.0.1:[0-9]*) pass "B: ANTHROPIC_BASE_URL is the loopback proxy" ;; *) fail "B: ANTHROPIC_BASE_URL=$(envv ANTHROPIC_BASE_URL) ($(cat "$OUT/stderr"))" ;; esac
case "$(envv CLAUDE_CODE_OAUTH_TOKEN)" in fcp1.*) pass "B: the session holds an fcp1. session credential" ;; *) fail "B: CLAUDE_CODE_OAUTH_TOKEN is not fcp1." ;; esac
check "B: CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1" 1 "$(envv CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC)"
check "B: no CLAUDE_SECURESTORAGE_CONFIG_DIR" 0 "$(grep -c '^CLAUDE_SECURESTORAGE_CONFIG_DIR=' "$OUT/env" | tr -d ' ')"
check "B: scan — no real token in the session's environment" 0 "$(has_real)"
check "B: the provider got a1's real token" "Bearer sk-ant-oat-REAL-a1" "$(resp auth)"
check "B: the session record says direct" route=direct "$(grep '^route=' "$FLEET_CONF_DIR/cred-proxy/sessions/sB")"
grep -q 'REAL-' "$FLEET_CONF_DIR/cred-proxy/sessions/sB" && fail "B: a credential in the session record" || pass "B: no credential in the session record"
TOK_B=$(envv CLAUDE_CODE_OAUTH_TOKEN); PORT=$(cat "$FLEET_CONF_DIR/cred-proxy/port")

send_b() { # → the auth the provider saw (or HTTP code) for session B's credential
  python3 -I - "$PORT" "$TOK_B" <<'PY'
import json, sys, urllib.request, urllib.error
req = urllib.request.Request("http://127.0.0.1:%s/v1/messages" % sys.argv[1], data=b"{}", method="POST",
      headers={"Authorization": "Bearer " + sys.argv[2]})
try:
    print(json.loads(urllib.request.urlopen(req, timeout=20).read())["auth"])
except urllib.error.HTTPError as e:
    print("HTTP %d" % e.code)
PY
}
# ── C: rebind, then revoke ──────────────────────────────────────────────────
bash "$BIN/fleet-session-cred.sh" rebind --sid sB --account a2
check "C: rebind exits 0" 0 "$?"
check "C: the same session's next request runs on a2 (hub-leased)" "Bearer sk-ant-oat-REAL-a2" "$(send_b)"
grep -q '"ev": "rebind".*"acct": "a2"' "$SB/cred-proxy.log" && pass "C: the proxy log names the new acct" || fail "C: no rebind/acct line in the proxy log"
bash "$BIN/fleet-session-cred.sh" revoke --sid sB
check "C: after revoke the credential is refused" "HTTP 401" "$(send_b)"
check "C: the session record is gone" no "$([ -e "$FLEET_CONF_DIR/cred-proxy/sessions/sB" ] && echo yes || echo no)"

# ── D: Codex ─────────────────────────────────────────────────────────────────
mkdir -p "$HOME/.codex-accounts/cx1/app-server-control"
printf 'original\n' > "$HOME/.codex-accounts/cx1/app-server-control/sentinel"
run_codex d FLEET_CRED_SID=sD CODEX_HOME="$HOME/.codex-accounts/cx1"
OUT="$SB/out/d"
check "D: launch rc" 0 "$(cat "$OUT/rc")"
CH=$(envv CODEX_HOME)
check "D: CODEX_HOME is the session's own" "$FLEET_CONF_DIR/cred-proxy/codex-homes/sD" "$CH"
check "D: no auth.json in it" no "$([ -e "$CH/auth.json" ] && echo yes || echo no)"
check "D: threads stay the account home's" "$(cd "$HOME/.codex-accounts/cx1/sessions" && pwd -P)" "$(cd "$CH/sessions" && pwd -P)"
check "D: .fleet-real-home names it" "$(cd "$HOME/.codex-accounts/cx1" && pwd -P)" "$(cat "$CH/.fleet-real-home")"
check "D: app-server-control is a private directory, not a symlink" yes "$([ -d "$CH/app-server-control" ] && [ ! -L "$CH/app-server-control" ] && echo yes || echo no)"
check "D: real home runtime files are not shared" no "$([ -e "$CH/app-server-control/sentinel" ] && echo yes || echo no)"
rmdir "$CH/app-server-control"
ln -s "$HOME/.codex-accounts/cx1/app-server-control" "$CH/app-server-control"
bash "$BIN/fleet-session-cred.sh" codex-home --sid sD --real "$HOME/.codex-accounts/cx1" >/dev/null
check "D: a legacy runtime symlink is replaced" yes "$([ -d "$CH/app-server-control" ] && [ ! -L "$CH/app-server-control" ] && echo yes || echo no)"
check "D: legacy repair leaves the real runtime intact" original "$(cat "$HOME/.codex-accounts/cx1/app-server-control/sentinel")"
check "D: model_provider=fleet" 1 "$(grep -c '^model_provider="fleet"$' "$OUT/argv" | tr -d ' ')"
check "D: the provider is the loopback proxy by env_key" 1 "$(grep -c "base_url=\"http://127.0.0.1:$PORT/codex\",env_key=\"FLEET_CODEX_SESSION_CRED\"" "$OUT/argv" | tr -d ' ')"
check "D: the provider carries web search (S9F7)" 1 "$(grep -c 'supports_standalone_web_search=true' "$OUT/argv" | tr -d ' ')"
check "D: standalone web search is on (S9F7)" 1 "$(grep -c '^features.standalone_web_search=true$' "$OUT/argv" | tr -d ' ')"
for k in features.plugins=false features.apps=false analytics.enabled=false; do
  check "D: $k" 1 "$(grep -cx "$k" "$OUT/argv" | tr -d ' ')"
done
case "$(envv FLEET_CODEX_SESSION_CRED)" in fcp1.*) pass "D: FLEET_CODEX_SESSION_CRED is an fcp1." ;; *) fail "D: no fcp1. for Codex ($(cat "$OUT/stderr"))" ;; esac
check "D: scan — no real token in the session's environment" 0 "$(has_real)"
check "D: the provider got cx1's real token" "Bearer cx-REAL-cx1" "$(resp auth)"
check "D: … and cx1's account id, never the session's" acct-cx1 "$(resp acct_id)"
run_codex d2 FLEET_CRED_SID=sD2 -- --codex-home "$CH"
OUT="$SB/out/d2"
check "D: a recorded mirror maps back to the real home" "$FLEET_CONF_DIR/cred-proxy/codex-homes/sD2" "$(envv CODEX_HOME)"
check "D: … and its mirror is cx1's again" "$(cat "$CH/.fleet-real-home")" "$(cat "$FLEET_CONF_DIR/cred-proxy/codex-homes/sD2/.fleet-real-home")"

# ── E: central — the hub says untrusted ──────────────────────────────────────
printf 'CCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=nodetok\n' "$U" > "$FLEET_CONF_DIR/node.env"
echo untrusted > "$SB/trust"
bash "$BIN/fleet-cred-proxy.sh" route --refresh >/dev/null 2>&1
run_claude e FLEET_CRED_SID=sE FLEET_WORKER_ASSERT=fwa1.test.sig
OUT="$SB/out/e"
check "E: launch rc (no account needed)" 0 "$(cat "$OUT/rc")"
check "E: the session holds the hub's pass" "fcp-h1.PASS-claude.sig" "$(envv CLAUDE_CODE_OAUTH_TOKEN)"
check "E: the request went central with the pass" "Bearer fcp-h1.PASS-claude.sig" "$(resp auth)"
check "E: the record keeps the pass id (never the pass)" "hub_id=pass-1" "$(grep '^hub_id=' "$FLEET_CONF_DIR/cred-proxy/sessions/sE")"
check "E: scan — no real token in the session's environment" 0 "$(has_real)"
bash "$BIN/fleet-session-cred.sh" rebind --sid sE --account a1 2>/dev/null; check "E: a central session is never rebound" 1 "$?"
bash "$BIN/fleet-session-cred.sh" revoke --sid sE
check "E: revoke DELETEs the pass on the hub" 1 "$(grep -c '^DELETE /v1/fleet/session-cred/pass-1$' "$SB/hits" | tr -d ' ')"
: > "$SB/h2"
run_claude e2 FLEET_CRED_SID=sE2 FLEET_WORKER_ASSERT=fwa1.test.sig
OUT="$SB/out/e2"
check "E: fcp-h2 — launch rc" 0 "$(cat "$OUT/rc")"
check "E: fcp-h2 — the session holds the hub's fcp-h2 pass" "fcp-h2.PASS-claude.sig" "$(envv CLAUDE_CODE_OAUTH_TOKEN)"
check "E: fcp-h2 — the request went central with it" "Bearer fcp-h2.PASS-claude.sig" "$(resp auth)"
bash "$BIN/fleet-session-cred.sh" revoke --sid sE2
rm -f "$SB/h2"
# DeepSeek (task J7BN): on a TRUSTED machine a FLEET_MODEL=deepseek session still
# borrows a hub pass (providers [deepseek]) and its request goes to the cluster's
# /v1/proxy/deepseek road with it — never direct, never an account
echo trusted > "$SB/trust"
bash "$BIN/fleet-cred-proxy.sh" route --refresh >/dev/null 2>&1
run_claude ds FLEET_CRED_SID=sDS FLEET_WORKER_ASSERT=fwa1.test.sig FLEET_MODEL=deepseek
OUT="$SB/out/ds"
check "DS: launch rc" 0 "$(cat "$OUT/rc")"
check "DS: the session holds a deepseek hub pass" "fcp-h1.PASS-deepseek.sig" "$(envv CLAUDE_CODE_OAUTH_TOKEN)"
case "$(envv ANTHROPIC_BASE_URL)" in http://127.0.0.1:[0-9]*/deepseek) pass "DS: ANTHROPIC_BASE_URL is the proxy's /deepseek road" ;; *) fail "DS: ANTHROPIC_BASE_URL=$(envv ANTHROPIC_BASE_URL) ($(cat "$OUT/stderr"))" ;; esac
check "DS: ANTHROPIC_MODEL" "claude-opus-5-5[1m]" "$(envv ANTHROPIC_MODEL)"
check "DS: the request reached the central deepseek road" "/central/v1/proxy/deepseek/v1/messages" "$(resp path)"
check "DS: …carrying the pass" "Bearer fcp-h1.PASS-deepseek.sig" "$(resp auth)"
check "DS: the record says central" route=central "$(grep '^route=' "$FLEET_CONF_DIR/cred-proxy/sessions/sDS")"
check "DS: no --model reached claude" 0 "$(grep -c -- '^--model$' "$OUT/argv" | tr -d ' ')"
bash "$BIN/fleet-session-cred.sh" revoke --sid sDS
rm -f "$FLEET_CONF_DIR/node.env"
bash "$BIN/fleet-cred-proxy.sh" route --refresh >/dev/null 2>&1

# ── F: no account move in place (T550) ───────────────────────────────────────
# The proxy's `rebind` stays (root pins, an older caller), but fleet-migrate.sh no
# longer moves a session onto another account: there is none to move onto.
out=$(
  # shellcheck source=/dev/null
  . "$BIN/fleet-migrate.sh"
  if declare -f migrate_rebind >/dev/null 2>&1; then echo present; else echo gone; fi
)
check "F: fleet-migrate.sh has no in-place account move" gone "$out"

# ── G: the Codex daemon a session leaves behind ──────────────────────────────
bash "$BIN/fleet-session-cred.sh" mint --provider codex --sid sG --codex-home "$HOME/.codex-accounts/cx1" >/dev/null
GH=$(bash "$BIN/fleet-session-cred.sh" codex-home --sid sG --real "$HOME/.codex-accounts/cx1")
mkdir -p "$GH/tmp" "$SB/dbin"
cat > "$SB/dbin/fake-codex-app-server.py" <<'PY'
import sys, time
f = open(sys.argv[1], "w")
open(sys.argv[2], "w").write("up")
time.sleep(120)
PY
( python3 "$SB/dbin/fake-codex-app-server.py" "$GH/tmp/daemon.sock" "$SB/daemon.up" </dev/null >/dev/null 2>&1 & echo $! > "$SB/daemon.pid" )
DPID=$(cat "$SB/daemon.pid")
i=0; while [ ! -s "$SB/daemon.up" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
rows() { ( . "$BIN/fleet-lib.sh"; _fleet_agent_cred_daemons ) | awk -F'\t' -v p="$DPID" '$1==p {print $3 " " $4}'; }
check "G: a live session's daemon is not a candidate" "" "$(rows)"
bash "$BIN/fleet-session-cred.sh" revoke --sid sG
check "G: the session's .revoked mark" yes "$([ -e "$GH/.revoked" ] && echo yes || echo no)"
check "G: once revoked its daemon is a candidate (kind codexhome, key the sid)" "codexhome sG" "$(rows)"
kill "$DPID" 2>/dev/null; DPID=''

# ── H: the ambient login, and a proxy that will not serve ────────────────────
bash "$BIN/fleet-session-cred.sh" mint --provider claude --sid sH >/dev/null 2>&1
check "H: trusted route, no account → exit 4 (nothing to bind)" 4 "$?"
mkdir -p "$SB/no-accounts"
run_claude h FLEET_CRED_SID=sH FLEET_ACCOUNT_LABEL='' FLEET_ACCOUNTS_DIR="$SB/no-accounts"
OUT="$SB/out/h"
check "H: … and the launch goes on as before (no base URL)" "0:" "$(cat "$OUT/rc"):$(envv ANTHROPIC_BASE_URL)"
run_claude h2 FLEET_CRED_SID=sH2 FLEET_ACCOUNT_LABEL=bad/label
OUT="$SB/out/h2"
check "H: the proxy will not mint → the launch refuses" 1 "$(cat "$OUT/rc")"
check "H: … and never ran the agent" no "$([ -e "$OUT/env" ] && echo yes || echo no)"
grep -q 'REAL-' "$SB/cred-proxy.log" && fail "rails: a real token in the proxy log" || pass "rails: no real token in the proxy log"

# ── I: FLEET_FAILOVER=1 in an old fleet.conf pins no Codex profile (T560) ─────
# The pin (`fleet-account.sh profile`) is gone: a Codex session's subscription is
# the pool's pick through the proxy, else its home's own login. The key is written
# where an old login still has it — the global fleet.conf every launcher sources —
# and the ccquota it would have exec'd is missing, so a pin would exit 1 here.
printf 'FLEET_FAILOVER=1\n' >> "$FLEET_CONF_DIR/fleet.conf"
printf '{"separated": true}\n' > "$FLEET_CONF_DIR/credsep.json"
run_codex i FLEET_CRED_SID=sI FLEET_QUOTA_BIN=/nonexistent CODEX_HOME="$HOME/.codex-accounts/cx1"
OUT="$SB/out/i"
check "I: separated + failover — no local profile pin" 0:0 "$(cat "$OUT/rc"):$(grep -c 'fleet-account' "$OUT/stderr" | tr -d ' ')"
check "I: … the proxy minted it (the fleet provider)" 1 "$(grep -c 'model_provider="fleet"' "$OUT/argv" | tr -d ' ')"
rm -f "$FLEET_CONF_DIR/credsep.json"
run_codex i2 FLEET_CRED_PROXY=0 FLEET_QUOTA_BIN=/nonexistent CODEX_HOME="$HOME/.codex-accounts/cx1"
OUT="$SB/out/i2"
check "I: unseparated + failover — no pin either, its own home runs" "0:0:$HOME/.codex-accounts/cx1" \
  "$(cat "$OUT/rc"):$(grep -c 'fleet-account' "$OUT/stderr" | tr -d ' '):$(envv CODEX_HOME)"
check "I: … and no subscription is stamped into its environment" "" "$(envv FLEET_CODEX_SUBSCRIPTION)"
sed -i.bak '/^FLEET_FAILOVER=1$/d' "$FLEET_CONF_DIR/fleet.conf" && rm -f "$FLEET_CONF_DIR/fleet.conf.bak"

# ── J: a person's own pod routes CENTRAL under FLEET_FAILOVER=1 (issue #3554) ──
# No credsep.json there (nothing is separated: the hub's central proxy picks), so
# the launchers' «separated» test missed it: the failover planner ran, found no
# login of its own on the pod and refused every new session («accounts · all
# capped · login needed: codex/ no_credentials»). A central route is the proxy's
# pick just the same.
cp "$FLEET_CONF_DIR/node.env" "$SB/node.env.keep" 2>/dev/null || rm -f "$SB/node.env.keep"
{ grep -sv '^CCQUOTA_FLEET_CREDS=' "$SB/node.env.keep"; echo CCQUOTA_FLEET_CREDS=0; } > "$FLEET_CONF_DIR/node.env"   # the pod's: nothing leased
run_codex j FLEET_CRED_SID=sJ FLEET_FAILOVER=1 FLEET_CRED_CENTRAL_URL=http://127.0.0.1:9 FLEET_ACCOUNTS_DIR="$SB/no-accounts" FLEET_ACCOUNTS= CODEX_HOME="$HOME/.codex-accounts/cx1"
OUT="$SB/out/j"
check "J: central + failover (Codex) — no planner, no local pin" 0 "$(grep -c '^fleet-account:' "$OUT/stderr" | tr -d ' ')"
run_claude j2 FLEET_CRED_SID=sJ2 FLEET_FAILOVER=1 FLEET_CRED_CENTRAL_URL=http://127.0.0.1:9 FLEET_ACCOUNTS_DIR="$SB/no-accounts" FLEET_ACCOUNTS=
OUT="$SB/out/j2"
check "J: central + failover (Claude) — no planner" 0 "$(grep -c '^fleet-account:' "$OUT/stderr" | tr -d ' ')"
if [ -f "$SB/node.env.keep" ]; then cp "$SB/node.env.keep" "$FLEET_CONF_DIR/node.env"; else rm -f "$FLEET_CONF_DIR/node.env"; fi

# ── K: mint --continues — a new opening of the worker it names ───────────────
# 2026-12-23, a managed node: `codex exec fork <id of a fleet session>` typed at the
# login's shell was 409 «Codex continuation source unknown» — bin/fleet-pool-run.sh
# minted it under a new sid with no worker, and a continuation is routed by what
# was recorded under the session's WORKER. The runner now hands mint the origin
# worker (bin/fleet-pool-origin.py finds it); here: what mint does with it.
KW="aaaaaaaa-1111-4111-8111-111111111111/bbbbbbbb-2222-4222-8222-222222222222"
KF="99999999-1111-4111-8111-111111111111/bbbbbbbb-2222-4222-8222-222222222222"   # a fleet this node does not run
kworker() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' \
              "$FLEET_CONF_DIR/cred-proxy/workers.json" "$1" 2>/dev/null; }
ksend() { # <credential> → the HTTP status a Codex request with it gets
  python3 -I - "$PORT" "$1" <<'PY'
import sys, urllib.request, urllib.error
req = urllib.request.Request("http://127.0.0.1:%s/codex/responses" % sys.argv[1], data=b'{"input":"hi"}', method="POST",
      headers={"Authorization": "Bearer " + sys.argv[2], "Content-Type": "application/json"})
try:
    print(urllib.request.urlopen(req, timeout=20).status)
except urllib.error.HTTPError as e:
    print(e.code)
PY
}
row=$(bash "$BIN/fleet-session-cred.sh" mint --provider codex --sid sK --codex-home "$HOME/.codex-accounts/cx1" --continues "$KW" 2>"$SB/k.err")
check "K: direct — mint --continues exits 0" 0 "$?"
check "K: direct — the route is still the machine's" direct "${row%%	*}"
check "K: direct — the proxy files the sid under the worker it continues" "$KW" "$(kworker sK)"
TOK_K=${row##*	}
row=$(bash "$BIN/fleet-session-cred.sh" mint --provider codex --sid sK2 --codex-home "$HOME/.codex-accounts/cx1" --continues "$KW" 2>/dev/null)
TOK_K2=${row##*	}
check "K: direct — both openings answer" "200 200" "$(ksend "$TOK_K") $(ksend "$TOK_K2")"
bash "$BIN/fleet-session-cred.sh" revoke --sid sK
check "K: direct — revoking one opening ends it and leaves the other's credential good" "401 200" "$(ksend "$TOK_K") $(ksend "$TOK_K2")"
check "K: direct — … and only its own row of the worker table goes" ":$KW" "$(kworker sK):$(kworker sK2)"
bash "$BIN/fleet-session-cred.sh" revoke --sid sK2
# without the flag: no worker, as before
bash "$BIN/fleet-session-cred.sh" mint --provider codex --sid sK0 --codex-home "$HOME/.codex-accounts/cx1" >/dev/null 2>&1
check "K: no --continues — the sid has no worker, as before" "0:" "$?:$(kworker sK0)"
bash "$BIN/fleet-session-cred.sh" revoke --sid sK0
# a session with a worker of its own never takes another's: the flag is not read
FLEET_WORKER_CRED=fwc1.not.verified bash "$BIN/fleet-session-cred.sh" mint --provider codex --sid sK3 \
  --codex-home "$HOME/.codex-accounts/cx1" --continues "$KW" >/dev/null 2>&1
check "K: FLEET_WORKER_CRED set — --continues is not read" "0:" "$?:$(kworker sK3)"
bash "$BIN/fleet-session-cred.sh" revoke --sid sK3
# the shape, strictly: two lowercase UUIDs around one slash — anything else is usage
for bad in x "${KW%?}" "${KW}0" "$KW/x" "${KW%%/*}" "${KW%%/*}/issue-12" "$(printf '%s' "$KW" | tr 'a-f' 'A-F')" \
           "../../$KW" "$KW --account a1" ''; do
  bash "$BIN/fleet-session-cred.sh" mint --provider codex --sid sKbad --codex-home "$HOME/.codex-accounts/cx1" --continues "$bad" >/dev/null 2>&1
  check "K: --continues [$bad] is refused (exit 2), nothing minted" "2:no" "$?:$([ -e "$FLEET_CONF_DIR/cred-proxy/sessions/sKbad" ] && echo yes || echo no)"
done
# central: the hub pass is borrowed with an assertion for THAT worker
printf 'CCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=nodetok\n' "$U" > "$FLEET_CONF_DIR/node.env"
echo untrusted > "$SB/trust"
bash "$BIN/fleet-cred-proxy.sh" route --refresh >/dev/null 2>&1
kverify() { # <assertion> <worker id> — an fwa1 for that worker, signed with the node token's sha256, ≤ 5 min
  python3 -I - "$1" "$2" <<'PY'
import base64, hashlib, hmac, json, sys
a, wid = sys.argv[1], sys.argv[2]
h = hashlib.sha256(b"nodetok").hexdigest()
head, _, sig = a.rpartition(".")
want = base64.urlsafe_b64encode(hmac.new(h.encode(), head.encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
assert head.startswith("fwa1.") and sig == want, "signature"
p = head.split(".")[1]
c = json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))
fleet, fid = wid.split("/")
assert c["v"] == 1 and c["worker_id"] == wid and c["fleet_uuid"] == fleet and c["fid"] == fid, c
assert 0 < c["exp"] - c["iat"] <= 300, c
PY
}
: > "$SB/asserts"
row=$(FLEET_WORKER_ASSERT=fwa1.generic.sig bash "$BIN/fleet-session-cred.sh" mint --provider codex --sid sK5 --continues "$KW" 2>"$SB/k.err")
check "K: central — mint --continues exits 0 with the hub's pass" "0:central:fcp-h1.PASS-codex.sig" "$?:${row%%	*}:${row##*	}"
check "K: central — the hub was asked once" 1 "$(grep -c . "$SB/asserts" | tr -d ' ')"
kverify "$(tail -n 1 "$SB/asserts")" "$KW" 2>/dev/null && pass "K: central — the assertion names the worker it continues, signed with the node token's sha256" \
  || fail "K: central — the hub got [$(tail -n 1 "$SB/asserts" | cut -c1-24)…], not an assertion for $KW"
grep -rq 'fwa1\.' "$FLEET_CONF_DIR/cred-proxy/sessions" "$SB/cred-proxy.log" 2>/dev/null \
  && fail "K: central — an assertion in the session record or the proxy log" || pass "K: central — the assertion is in no record or log"
bash "$BIN/fleet-session-cred.sh" revoke --sid sK5
# a hub that will not take it (the fleet is not this node's): asked again as before
printf '%s\n' "${KF%%/*}" > "$SB/foreign"; : > "$SB/asserts"
row=$(FLEET_WORKER_ASSERT=fwa1.generic.sig bash "$BIN/fleet-session-cred.sh" mint --provider codex --sid sK6 --continues "$KF" 2>"$SB/k.err")
check "K: central — refused for that worker, the pass is borrowed as before" "0:fcp-h1.PASS-codex.sig:fwa1.generic.sig" "$?:${row##*	}:$(tail -n 1 "$SB/asserts")"
check "K: central — … after one ask for the worker, and not a word about it" "2:" "$(grep -c . "$SB/asserts" | tr -d ' '):$(cat "$SB/k.err")"
bash "$BIN/fleet-session-cred.sh" revoke --sid sK6
bash "$BIN/fleet-session-cred.sh" mint --provider codex --sid sK7 --continues "$KF" >/dev/null 2>"$SB/k.err"
check "K: central — refused and no assertion of its own: the old refusal, exit 1" 1 "$?"
grep -q 'this session has no worker assertion' "$SB/k.err" && pass "K: central — … in the old words" || fail "K: central — the refusal changed: $(cat "$SB/k.err")"
rm -f "$SB/foreign"; : > "$SB/asserts"
FLEET_WORKER_CRED=fwc1.not.verified FLEET_WORKER_ASSERT=fwa1.own.sig bash "$BIN/fleet-session-cred.sh" mint --provider codex --sid sK8 --continues "$KW" >/dev/null 2>&1
check "K: central — a session's own assertion is used, --continues not read" "0:fwa1.own.sig" "$?:$(cat "$SB/asserts")"
bash "$BIN/fleet-session-cred.sh" revoke --sid sK8
rm -f "$FLEET_CONF_DIR/node.env"; echo trusted > "$SB/trust"
bash "$BIN/fleet-cred-proxy.sh" route --refresh >/dev/null 2>&1

[ "$FAIL" = 0 ] && { echo "session-cred selftest: OK"; exit 0; }
echo "session-cred selftest: FAILED"; exit 1
