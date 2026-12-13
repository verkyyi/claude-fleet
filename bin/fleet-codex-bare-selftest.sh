#!/usr/bin/env bash
# fleet-codex-bare-selftest.sh — `codex` on a person's own pod with no session behind
# it (bin/pod-agent/codex → bin/fleet-codex-bare.sh): a pass from the hub and the
# proxy's credential-free mirror, never OpenAI's sign-in screen.
#
# Drives the shim from a sandbox release tree (bin/ = this checkout's, tools/bin/codex
# = a fake that dumps its environment + argv and sends one request through what it
# was given), the real bin/fleet-session-cred.sh + bin/fleet-cred-proxy.py, and ONE
# fake far end on 127.0.0.1 playing the hub and the central proxy.
#
#   A  not such a pod (no region, nothing named — a Mac, a shared machine): the
#      release's Codex with the person's argv only, nothing asked of the hub
#   B  a Codex-only pod (FLEET_EXEC_REGION=cn-codex): a pass from POST
#      /v1/fleet/session-cred/pod with the node token and NO worker assertion; the
#      `fleet` provider on 127.0.0.1, CODEX_HOME a credential-free mirror; the
#      request reaches the central proxy carrying the pass; at exit the pass is
#      DELETEd and the record gone; no pass in the record
#   C  opted in by FLEET_POD_BARE_AGENTS=codex in /etc/fleet-devnet.env; a pod
#      naming other agents only passes Codex through
#   D  the hub refuses (not a person's own pod / another person's login): ONE
#      sentence, exit 1, Codex never started
#   E  the hub unreachable: ONE sentence, exit 1, Codex never started
#   F  inside a fleet session (FLEET_CRED_SID / FLEET_WORKER_CRED): passed through,
#      nothing asked of the hub; --version too
#   G  every run mints its own pass; a run killed outright left its record — the
#      next run revokes that pass
#   R  a pass near its end mid-run is renewed by the pod's proxy: the central proxy
#      sees the renewed pass
#   L  ~/.local/bin first on PATH (fleet-login-bootstrap.sh's ~/.zshrc line, or a
#      ~/.zshenv of the person's own): fleet-node-update.py link-account points
#      ~/.local/bin/codex at the shim on a Codex-only pod, so a plain `codex` in an
#      interactive zsh still gets a pass; on any other machine at the release's
#      binary, as before; a session through that link still runs the binary;
#      `codex mcp list` (the launcher's config read) needs no pass
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
SB=$(mktemp -d /tmp/cbs.XXXXXX)   # short: the proxy's ctl.sock must fit a unix socket path
SB=$(cd "$SB" && pwd -P)
cleanup() {
  kill "$(cat "$SB/conf/cred-proxy/pid" 2>/dev/null)" 2>/dev/null
  kill "$(cat "$SB/fake.pid" 2>/dev/null)" 2>/dev/null
  rm -rf "$SB"
}
trap cleanup EXIT
export FLEET_PS_CACHE_DIR="$SB/ps-cache"
export HOME="$SB/home" FLEET_CONF_DIR="$SB/conf" XDG_CONFIG_HOME="$SB/xdg"
mkdir -p "$HOME/.codex" "$FLEET_CONF_DIR" "$XDG_CONFIG_HOME" "$SB/out" "$SB/rel/tools/bin"
unset FLEET_HUB_URL CCQUOTA_HUB_URL CCQUOTA_TOKEN TMUX TMUX_PANE FLEET_CRED_SID FLEET_WORKER_CRED \
      FLEET_WORKER_ASSERT CODEX_HOME FLEET_CODEX_HOME FLEET_CODEX_SESSION_CRED FLEET_CODEX_LAUNCHER_PID \
      FLEET_CODEX_BARE_SID FLEET_EXEC_REGION FLEET_POD_BARE_AGENTS FLEET_RAW_AGENT FLEET_HUB_INTERNAL_URL
export FLEET_DEVNET_ENV=/dev/null FLEET_CRED_MINT_WAIT=3
FAIL=0
pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; FAIL=1; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — expected [$2], got [$3]"; fi; }

# ── the fake far end: the hub + the central proxy ────────────────────────────
cat > "$SB/fake.py" <<'PY'
import base64, json, os, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
SB = sys.argv[1]
N = [0]
def b64(d):
    return base64.urlsafe_b64encode(json.dumps(d).encode()).decode().rstrip("=")
def mkpass(pid, iat, exp):
    return "fcp-h2.%s.sig" % b64({"v": 2, "id": pid, "iat": iat, "exp": exp, "principal": "gh:7"})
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
            f.write("%s %s worker=%s\n" % (self.command, p, "yes" if h.get("x-fleet-worker") else "no"))
        if p == "/v1/node/self":
            return self.reply(200, {"endpoint_id": "e1", "trust": "untrusted"})
        if p == "/v1/fleet/session-cred/pod" and self.command == "POST":
            if h.get("authorization") != "Bearer nodetok":
                return self.reply(401, {"error": "unauthenticated"})
            if os.path.exists(os.path.join(SB, "refuse")):
                return self.reply(403, {"error": "not_own_pod", "message": "machine mac-1 is not a person's own pod: an agent started outside a session gets a pass only there"})
            req = json.loads(body or b"{}")
            with open(os.path.join(SB, "asked"), "a") as f:
                f.write(json.dumps(req) + "\n")
            N[0] += 1
            now = int(time.time())
            pid = "pass-%d" % N[0]
            if os.path.exists(os.path.join(SB, "near-end")):
                c = mkpass(pid, now - 14000, now + 400)   # past its renew point
            else:
                c = mkpass(pid, now, now + 14400)
            return self.reply(200, {"cred": c, "id": pid})
        if p == "/v1/fleet/session-cred/renew" and self.command == "POST":
            old = json.loads(body or b"{}").get("cred", "")
            c = json.loads(base64.urlsafe_b64decode(old.split(".")[1] + "=="))
            now = int(time.time())
            new = mkpass(c["id"], now, now + 14400)
            open(os.path.join(SB, "renewed"), "w").write(new)
            return self.reply(200, {"cred": new, "id": c["id"]})
        if p.startswith("/v1/fleet/session-cred/") and self.command == "DELETE":
            return self.reply(200, {"revoked": True})
        if p.startswith("/central"):
            return self.reply(200, {"path": p, "auth": h.get("authorization", "")})
        self.reply(404, {"error": p})
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
open(os.path.join(SB, "fake.port"), "w").write(str(srv.server_address[1]))
open(os.path.join(SB, "fake.pid"), "w").write(str(os.getpid()))
srv.serve_forever()
PY
python3 -I "$SB/fake.py" "$SB" & disown
i=0; while [ ! -s "$SB/fake.port" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
[ -s "$SB/fake.port" ] || { fail "start: the fake far end never came up"; exit 1; }
U="http://127.0.0.1:$(cat "$SB/fake.port")"
export FLEET_CRED_CENTRAL_URL="$U/central" FLEET_CRED_CODEX_URL="$U/direct-codex" \
       FLEET_CRED_PROXY_LOG="$SB/cred-proxy.log" FLEET_CRED_CODEX_AUTH="$HOME/.codex/auth.json"
printf 'CCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=nodetok\n' "$U" > "$FLEET_CONF_DIR/node.env"
printf 'model = "gpt-test"\n' > "$HOME/.codex/config.toml"
mkdir -p "$HOME/.codex/sessions"

# the sandbox release: this checkout's bin/, a fake tools/bin/codex
ln -s "$BIN" "$SB/rel/bin"
cat > "$SB/rel/tools/bin/codex" <<'EOF'
#!/bin/bash
env > "$OUT/env"; printf '%s\n' "$@" > "$OUT/argv"
base=$(printf '%s\n' "$@" | sed -n 's/.*base_url="\([^"]*\)".*/\1/p' | head -n 1)
[ -n "$base" ] || exit 0
ls -A "$CODEX_HOME" > "$OUT/home"
python3 -I - "$OUT/resp" "$base" <<'PY'
import os, sys, urllib.request, urllib.error
req = urllib.request.Request(sys.argv[2] + "/responses", data=b'{"m":1}', method="POST",
      headers={"Authorization": "Bearer " + os.environ["FLEET_CODEX_SESSION_CRED"]})
try:
    out = urllib.request.urlopen(req, timeout=20).read().decode()
except urllib.error.HTTPError as e:
    out = "HTTP %d" % e.code
open(sys.argv[1], "w").write(out)
PY
exit 0
EOF
chmod +x "$SB/rel/tools/bin/codex"
SHIM="$SB/rel/bin/pod-agent/codex"
# a symlink to it, as the image's /usr/local/bin/codex is
mkdir -p "$SB/usr-local-bin" && ln -s "$SHIM" "$SB/usr-local-bin/codex"

envv() { sed -n "s/^$1=//p" "$OUT/env" | head -n 1; }
resp() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get(sys.argv[2],""))' "$OUT/resp" "$1" 2>/dev/null || cat "$OUT/resp" 2>/dev/null; }
hits() { grep -c "$1" "$SB/hits" 2>/dev/null | tr -d ' '; }
run() { # <dir> <command> [env…] [-- codex args…]
  local e=() cmd
  OUT="$SB/out/$1"; mkdir -p "$OUT"; rm -f "$OUT"/*; cmd="$2"; shift 2
  while [ $# -gt 0 ] && [ "$1" != -- ]; do e+=("$1"); shift; done
  [ $# -gt 0 ] && shift
  env OUT="$OUT" ${e[@]+"${e[@]}"} "$cmd" "$@" >"$OUT/stdout" 2>"$OUT/stderr"; echo $? > "$OUT/rc"
}
: > "$SB/hits"

# ── A: not a pod that hands codex a pass ─────────────────────────────────────
run a "$SHIM" -- exec "say hi"
check "A: rc" 0 "$(cat "$OUT/rc")"
check "A: the release's Codex got the person's argv only" "exec|say hi" "$(paste -sd'|' "$OUT/argv")"
check "A: no session pass" "" "$(envv FLEET_CODEX_SESSION_CRED)"
check "A: nothing asked of the hub" 0 "$(hits session-cred/pod)"
run a2 "$SHIM" FLEET_EXEC_REGION=cn -- hello
check "A: a DeepSeek-only (cn) pod: passed through" "hello" "$(cat "$OUT/argv")"

# ── B: a Codex-only pod ──────────────────────────────────────────────────────
run b "$SB/usr-local-bin/codex" FLEET_EXEC_REGION=cn-codex -- exec "say hi"
check "B: rc" 0 "$(cat "$OUT/rc")"
case "$(envv FLEET_CODEX_SESSION_CRED)" in fcp-h2.*) pass "B: Codex holds the hub's pass (env only)" ;; *) fail "B: FLEET_CODEX_SESSION_CRED=$(envv FLEET_CODEX_SESSION_CRED) ($(cat "$OUT/stderr"))" ;; esac
check "B: asked at /pod with NO worker assertion" 1 "$(hits 'POST /v1/fleet/session-cred/pod worker=no')"
check "B: … for codex" '{"providers": ["codex"], "kind": "fcp-h2"}' "$(head -n 1 "$SB/asked")"
check "B: the fleet provider" 1 "$(grep -c '^model_provider="fleet"$' "$OUT/argv" | tr -d ' ')"
case "$(grep '^model_providers.fleet=' "$OUT/argv")" in *'base_url="http://127.0.0.1:'*'/codex"'*'env_key="FLEET_CODEX_SESSION_CRED"'*) pass "B: base_url on the loopback proxy, the pass by env_key" ;; *) fail "B: provider line: $(grep '^model_providers' "$OUT/argv")" ;; esac
check "B: the person's argv last, untouched" "exec|say hi" "$(tail -n 2 "$OUT/argv" | paste -sd'|' -)"
case "$(envv CODEX_HOME)" in "$FLEET_CONF_DIR/cred-proxy/codex-homes/bare-"*) pass "B: CODEX_HOME is the proxy's credential-free mirror" ;; *) fail "B: CODEX_HOME=$(envv CODEX_HOME)" ;; esac
check "B: no auth.json in the mirror" 0 "$(grep -c '^auth.json$' "$OUT/home" | tr -d ' ')"
check "B: the mirror carries the real config" 1 "$(grep -c '^config.toml$' "$OUT/home" | tr -d ' ')"
check "B: the request reached the central proxy" "/central/v1/proxy/codex/responses" "$(resp path)"
case "$(resp auth)" in "Bearer fcp-h2."*) pass "B: … carrying the pass" ;; *) fail "B: central auth=$(resp auth)" ;; esac
check "B: at exit the pass was revoked" 1 "$(hits 'DELETE /v1/fleet/session-cred/pass-1 ')"
left=0; for f in "$FLEET_CONF_DIR"/cred-proxy/sessions/bare-*; do [ -e "$f" ] && left=$((left + 1)); done
check "B: the run's record is gone" 0 "$left"
check "B: no login screen wording on stderr" 0 "$(grep -ci 'sign in' "$OUT/stderr" | tr -d ' ')"

# ── C: opted in through /etc/fleet-devnet.env ────────────────────────────────
printf 'FLEET_POD_BARE_AGENTS=codex\n' > "$SB/devnet.env"
run c "$SHIM" FLEET_DEVNET_ENV="$SB/devnet.env" -- hello
case "$(envv FLEET_CODEX_SESSION_CRED)" in fcp-h2.*) pass "C: FLEET_POD_BARE_AGENTS=codex in the devnet file: a pass" ;; *) fail "C: no pass ($(cat "$OUT/stderr"))" ;; esac
run c2 "$SHIM" FLEET_POD_BARE_AGENTS=other FLEET_EXEC_REGION=cn-codex -- hello
check "C: a pod naming other agents only: passed through" "hello" "$(cat "$OUT/argv")"

# ── D: the hub refuses ───────────────────────────────────────────────────────
: > "$SB/refuse"
run d "$SHIM" FLEET_EXEC_REGION=cn-codex -- hello
check "D: rc 1" 1 "$(cat "$OUT/rc")"
check "D: Codex never started" no "$([ -e "$OUT/argv" ] && echo yes || echo no)"
check "D: one line" 1 "$(wc -l < "$OUT/stderr" | tr -d ' ')"
case "$(cat "$OUT/stderr")" in "codex: this pod may not start Codex outside a session: machine mac-1 is not a person's own pod"*) pass "D: the hub's sentence" ;; *) fail "D: stderr=$(cat "$OUT/stderr")" ;; esac
rm -f "$SB/refuse"

# ── E: the hub unreachable ───────────────────────────────────────────────────
cp "$FLEET_CONF_DIR/node.env" "$SB/node.env.ok"
printf 'CCQUOTA_HUB_URL=http://127.0.0.1:9\nCCQUOTA_TOKEN=nodetok\n' > "$FLEET_CONF_DIR/node.env"
run e "$SHIM" FLEET_EXEC_REGION=cn-codex -- hello
check "E: rc 1" 1 "$(cat "$OUT/rc")"
check "E: Codex never started" no "$([ -e "$OUT/argv" ] && echo yes || echo no)"
check "E: one line" 1 "$(wc -l < "$OUT/stderr" | tr -d ' ')"
case "$(cat "$OUT/stderr")" in "codex: no pass from the fleet hub ("*"not starting"*) pass "E: says so" ;; *) fail "E: stderr=$(cat "$OUT/stderr")" ;; esac
cp "$SB/node.env.ok" "$FLEET_CONF_DIR/node.env"

# ── F: inside a fleet session ────────────────────────────────────────────────
n0=$(hits session-cred/pod)
run f "$SHIM" FLEET_EXEC_REGION=cn-codex FLEET_CRED_SID=w-1-2 -- hello
check "F: a session: passed through" "hello" "$(cat "$OUT/argv")"
run f2 "$SHIM" FLEET_EXEC_REGION=cn-codex FLEET_WORKER_CRED=x -- hello
check "F: a session's credential: passed through" "hello" "$(cat "$OUT/argv")"
run f3 "$SHIM" FLEET_EXEC_REGION=cn-codex FLEET_CODEX_SESSION_CRED=fcp1.x -- hello
check "F: a session's pass in the environment: passed through" "hello" "$(cat "$OUT/argv")"
run f4 "$SHIM" FLEET_EXEC_REGION=cn-codex -- --version
check "F: --version passed through" "--version" "$(cat "$OUT/argv")"
check "F: nothing asked of the hub" "$n0" "$(hits session-cred/pod)"

# ── G: a fresh pass each run; a killed run's pass revoked by the next ────────
mkdir -p "$FLEET_CONF_DIR/cred-proxy/sessions"
printf 'hub_id=pass-dead\nroute=central\nprovider=codex\nwrap=999999\n' > "$FLEET_CONF_DIR/cred-proxy/sessions/bare-999999-1"
run g "$SHIM" FLEET_EXEC_REGION=cn-codex -- hello
case "$(envv FLEET_CODEX_SESSION_CRED)" in fcp-h2.*) pass "G: a pass" ;; *) fail "G: no pass ($(cat "$OUT/stderr"))" ;; esac
check "G: a new pass for this run (re-minted, never reused)" 1 "$(hits 'DELETE /v1/fleet/session-cred/pass-[3-9] ')"
check "G: the killed run's pass was revoked" 1 "$(hits 'DELETE /v1/fleet/session-cred/pass-dead ')"
check "G: … and its record gone" no "$([ -e "$FLEET_CONF_DIR/cred-proxy/sessions/bare-999999-1" ] && echo yes || echo no)"

# ── R: a pass near its end mid-run: the pod's proxy renews it ────────────────
: > "$SB/near-end"
run r "$SHIM" FLEET_EXEC_REGION=cn-codex -- hello
rm -f "$SB/near-end"
check "R: the proxy renewed it with the hub" 1 "$(hits 'POST /v1/fleet/session-cred/renew')"
check "R: the central proxy saw the renewed pass" "Bearer $(cat "$SB/renewed" 2>/dev/null)" "$(resp auth)"

# ── L: ~/.local/bin first — the login's account link ─────────────────────────
NR="$SB/noderoot"; LH="$SB/lhome"
mkdir -p "$NR" "$LH" && ln -s "$SB/rel" "$NR/current"
printf 'FLEET_EXEC_REGION=cn-codex\n' > "$SB/devnet-cnx.env"
link() { # <devnet file> — link-account as the login would run it
  env -u FLEET_EXEC_REGION -u FLEET_POD_BARE_AGENTS HOME="$LH" FLEET_NODE_ROOT="$NR" FLEET_DEVNET_ENV="$1" \
    python3 -I "$BIN/fleet-node-update.py" link-account "$(id -un)" >"$SB/out/link.log" 2>&1
}
link /dev/null
check "L: not such a pod: ~/.local/bin/codex → the release's binary, as before" "$NR/current/tools/bin/codex" "$(readlink "$LH/.local/bin/codex")"
link "$SB/devnet-cnx.env"
check "L: a Codex-only pod: ~/.local/bin/codex → the shim" "$NR/current/bin/pod-agent/codex" "$(readlink "$LH/.local/bin/codex")"
check "L: … claude still → the release's binary" "$NR/current/tools/bin/claude" "$(readlink "$LH/.local/bin/claude")"
bash "$BIN/fleet-login-bootstrap.sh" --print-path-line > "$LH/.zshrc"
cp "$LH/.zshrc" "$SB/pathline"
cat > "$SB/izsh" <<EOF
#!/bin/bash
# an interactive login shell of the person's: the image puts the shim first
# (/usr/local/bin), then ~/.zshrc puts ~/.local/bin before it
export HOME="$LH" ZDOTDIR="$LH" PATH="$SB/usr-local-bin:\$PATH"
if command -v zsh >/dev/null 2>&1; then exec zsh -i -c 'codex "\$@"' codex "\$@"; fi
exec bash --rcfile "$LH/.zshrc" -i -c 'codex "\$@"' codex "\$@"
EOF
chmod +x "$SB/izsh"
run l "$SB/izsh" FLEET_EXEC_REGION=cn-codex -- exec "say hi"
case "$(envv PATH)" in "$LH/.local/bin:"*) pass "L: the shell put ~/.local/bin first" ;; *) fail "L: PATH=$(envv PATH)" ;; esac
case "$(envv FLEET_CODEX_SESSION_CRED)" in fcp-h2.*) pass "L: plain codex in an interactive zsh: a pass, no sign-in screen" ;; *) fail "L: interactive zsh ran Codex with no pass ($(cat "$OUT/stderr" 2>/dev/null | tail -n 2))" ;; esac
check "L: … the request reached the central proxy" "/central/v1/proxy/codex/responses" "$(resp path)"
if command -v zsh >/dev/null 2>&1; then
  rm -f "$LH/.zshrc"; cp "$SB/pathline" "$LH/.zshenv"
  run l2 env FLEET_EXEC_REGION=cn-codex HOME="$LH" ZDOTDIR="$LH" PATH="$SB/usr-local-bin:$PATH" zsh -c 'codex hello'
  case "$(envv FLEET_CODEX_SESSION_CRED)" in fcp-h2.*) pass "L: ~/.zshenv puts ~/.local/bin first: still a pass" ;; *) fail "L: ~/.zshenv: no pass ($(tail -n 2 "$OUT/stderr" 2>/dev/null))" ;; esac
fi
n0=$(hits session-cred/pod)
run l3 "$LH/.local/bin/codex" FLEET_EXEC_REGION=cn-codex FLEET_CODEX_LAUNCHER_PID=1 -- hello
check "L: a session through the link: the binary, the argv untouched" "hello" "$(cat "$OUT/argv")"
run l4 "$LH/.local/bin/codex" FLEET_EXEC_REGION=cn-codex -- -c x=1 mcp list --json
check "L: codex mcp list: passed through" "-c|x=1|mcp|list|--json" "$(paste -sd'|' - < "$OUT/argv")"
check "L: … nothing asked of the hub" "$n0" "$(hits session-cred/pod)"

[ "$FAIL" = 0 ] && echo "fleet-codex-bare-selftest: all passed" || echo "fleet-codex-bare-selftest: FAILED"
exit "$FAIL"
