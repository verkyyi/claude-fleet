#!/bin/bash
# selftest-parts: 2 BREAK_PART
# fleet-break-it-cred-sep-selftest.sh — docs/dev/BREAK-IT.md rows `cred-sep-proxy-off`
# and `cred-sep-bootstrap-fails` (issue #2273): on 2026-10-07 mac-a's
# `sudo -n bash …/fleet-credsep.sh machine install` moved the credentials before
# the login's proxy was on, launchd refused the agent's new definition halfway,
# and the login's every session and its node agent were down until a person put
# the files back by hand. Split from bin/fleet-break-it-cred-selftest.sh (whose
# helpers it sources, BREAK_CRED_LIB=1) because that run sits at the macOS
# per-test cap; bin/fleet-break-it-selftest.sh's lockstep lint reads the
# drill_cred_* names here too.
#
#   cred-sep-proxy-off         bin/fleet-credsep.py preflight (proxy on · sessions on it · no EPIC batch)
#   cred-sep-bootstrap-fails   bin/fleet-credsep.py machine install (rollback from meta.json),
#                              bin/fleet-credsep.sh machine
#   cred-upstream-tenant-override  bin/fleet-credsep-launch.py (root's settings only),
#                              bin/fleet-cred-proxy.py (the upstream allow-list) — issue #2290
#   root-log-in-home           bin/fleet-credsep.py agent_log (issue #2296): the root agent's
#                              log is not in the home
#   cred-login-removed-leftovers  bin/fleet-login-remove.sh step 2b, bin/fleet-credsep.py purge
#                              (issue #2418): a deleted login's proxy, store, conf and logs go too
#   cred-sep-rejoin-plain      bin/fleet-node-join.sh (separated: the token through credsep setenv),
#                              bin/fleet-credsep.sh / fleet-credsep.py setenv (issue #2316)
#   cred-sep-compute-unlinks   bin/fleet-node.sh setenv / envval, bin/fleet-host.sh (issue #2316, #2426)
#   cred-sep-run-node-env      bin/fleet-run.sh → bin/fleet-run-assert.py (the worker assertion's key:
#                              the proxy's node-hash when node.env is the store's) —
#                              fleet-run-selftest.sh legs H + I
#   cred-pool-run-central      bin/fleet-pool-run.sh → bin/fleet-run-assert.py (a person's own
#                              `claude` / `codex` at a managed login's shell, routed central: the
#                              mint gets a worker assertion) — fleet-pool-run-selftest.sh
#   cred-pool-bg-no-pass       bin/fleet-pool-launch.sh + bin/fleet-pool-lib.sh, bin/fleet-hooks-merge.py
#                              wrapper, bin/fleet-install-apply.sh conf pass (Claude Code's background
#                              sessions at a managed login's shell: each process mints its own pass)
#                              — fleet-pool-launch-selftest.sh
#   cred-pool-ssh-command      bin/fleet-entry.sh (pool_road: bin/pool-shim first on a command's
#                              PATH, and again after the shell's startup files — POOL_PRE)
#                              → bin/pool-shim/{claude,codex,fleet} → bin/fleet-pool-run.sh
#                              (`claude` / `codex` / `fleet` given as an ssh command on a managed
#                              login) — fleet-entry-pool-selftest.sh, fleet-pool-run-selftest.sh
#   cred-pool-ssh-zshenv       bin/fleet-install-apply.sh conf pass (FLEET_POOL_SSH: one block, last
#                              in a managed login's ~/.zshenv) → shell/fleet-pool-ssh.zsh →
#                              bin/pool-shim (the same words where the connection lands on the
#                              machine's own sshd, port 22 — no entry) — fleet-pool-ssh-selftest.sh
#   cred-sep-plain-node-env    bin/fleet-credsep-reconcile.sh, fleet-credsep.py reconcile / check,
#                              fleet-credsep.sh setenv --check (issue #2649)
#   cred-sep-stale-agent       bin/fleet-credsep-launch.py (stop_strays / agents),
#                              bin/fleet-doctor.sh agentdup row (issue #2663)
#   cred-new-login-not-tenant  bin/fleet-credsep.py install --fresh (shared_on / fresh_join),
#                              bin/fleet-login-new.sh 7b (issue #3155)
#   cred-managed-unseparated   bin/fleet-credsep.py check / machine managed / --logins managed,
#                              bin/fleet-doctor.sh credsep · credsep-all rows (issue #3700)
#   cred-pool-delete-stale-proxy  bin/fleet-cred-proxy.py (prune · a 401 runs on the next
#                              account), tokenledger agent pruneCreds + TypeCreds (issue #3744)
#   cred-per-login-proxy-left  bin/fleet-credsep.py machine proxies, bin/fleet-doctor.sh
#                              credproxy row (issues #3744, #4674)
#   cred-central-failover-pin  bin/fleet-claude.sh / bin/fleet-codex.sh (a person's pod routes
#                              central: no planner, no pin) — session-cred-selftest.sh leg J (#3554)
#   cred-central-trusted-pod   bin/fleet-cred-proxy.py (Router.leases_nothing: a pod with
#                              nothing leased in routes central even when the hub says
#                              trusted) — fleet-cred-proxy-selftest.sh leg D2 (#4290)
#   mac-central-leaks-direct   bin/fleet-cred-proxy.py (Router: the hub's cred_route=central
#                              sends a trusted machine's every session central, never
#                              direct / relay; Tenant.adopt mints a pre-switch session its
#                              hub pass once) — fleet-cred-proxy-selftest.sh legs D3 + D4 (M2 of #5928)
#   cred-new-login-unseparated  bin/fleet-login-new.sh (--no-credsep gone, #4675), bin/fleet-credsep.py
#                              install (conf_ensure: no ~/.config) — issue #4607
#   cred-existing-unseparated  bin/fleet-credsep.py machine enforce / enforced (human_logins,
#                              fleet_login; root's credsep.optional means nothing, #4675),
#                              bin/fleet-node-supervisor.py credsep-enforce — #4607
#   cred-enforce-fails-no-lease  bin/fleet-credsep.py machine enforce (refused → --force past the
#                              grace, failed → retry later) / enforced / check, tokenledger
#                              credsepGated (go test TestLeaseCredsepMandatory) — #4607
#   credsep-warn-cuts-creds    bin/fleet-credsep.py check (exit 4 = separated, warns; 1 only
#                              when it is not), tokenledger credsepJudge (go test
#                              TestCredsepJudge), bin/fleet-cred-proxy.py deny reason — #4623
#   cred-sep-home-leak         bin/fleet-credsep.py machine enforce (sweep_leftovers) / check,
#                              tokenledger agent writeClaudeCred / writeCodexAuth: no store,
#                              nothing written (go test TestNoStoreWritesNothingHome) — #4643, #4675
#   cred-gate-counts-unleased  tokenledger api leaseServes / the cred-ttl gate item (go test
#                              TestGateCredsepCountsOnlyLeasedLogins) — #4622
# shellcheck disable=SC2034  # CAP / SECS / WHY / WHAT are read by the sourced runner
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=fleet-break-it-cred-selftest.sh
BREAK_CRED_LIB=1 . "$BIN/fleet-break-it-cred-selftest.sh"
# Partition weights: bin/break-it-durations.txt (select every part on changes).
BREAK_PART=${BREAK_PART:-1/2}

# sep_login <dir> — a login as a node leaves it, in <dir>/homes/alpha (the
# FLEET_CREDSEP_PW row in <dir>/pw); sets C (its conf dir)
sep_login() {
  local sb="$1"
  C="$sb/homes/alpha/.config/claude-fleet"
  mkdir -p "$C/accounts/a1.hub" "$sb/homes/alpha/.ccquota" "$sb/homes/alpha/.claude/fleet/bin" "$sb/daemons" "$sb/shim"
  printf 'alpha:%s:%s:%s\n' "$(id -u)" "$(id -g)" "$sb/homes/alpha" > "$sb/pw"
  printf '{"claudeAiOauth":{"accessToken":"sk-ant-oat01-BOOT","refreshToken":null}}' > "$C/accounts/a1.hub/.credentials.json"
  printf 'CCQUOTA_HUB_URL=http://127.0.0.1:1\nCCQUOTA_TOKEN=ccq_BOOT_SECRET\n' > "$C/node.env"
  printf '# fleet.conf\nexport FLEET_HOST=1\n' > "$C/fleet.conf"
}
# sep_install <dir> <args…> — machine install for alpha in the sandbox <dir>; → OUT, RC
sep_install() {
  local sb="$1"; shift
  OUT=$(PATH="$sb/shim:$PATH" FAKE_SVC_LOG="$sb/svc.log" FAKE_DAEMONS="$sb/daemons" \
    FLEET_CREDSEP_ROOT_BASE="$sb/db" FLEET_CREDSEP_RUN_BASE="$sb/run" FLEET_CREDSEP_LOG_BASE="$sb/log" \
    FLEET_CREDSEP_LIB="$sb/lib" FLEET_CREDSEP_DAEMON_DIR="$sb/daemons" FLEET_CREDSEP_ROLE="$(id -un)" \
    FLEET_CREDSEP_TEST=1 FLEET_CREDSEP_SUDO='' FLEET_CREDSEP_PW="$sb/pw" FLEET_NODE_STATE="$sb/node" \
    FLEET_CRED_SHARED_PORT="$(cred_deadport)" HOME="$sb/homes/alpha" FLEET_CRED_ROLLOUT_WAIT=1 \
    bash "$BIN/fleet-credsep.sh" machine install --logins alpha "$@" 2>&1); RC=$?
}

# The very order of 2026-10-07: the credentials moved while the login's sessions
# read the files themselves. The preflight refuses, nothing moves. (Its old first
# step — «turn the login's own proxy on» — left with the per-login proxy, #4674:
# the proxy it joins is the machine's, and install switches FLEET_CRED_PROXY on.)
drill_cred_sep_proxy_off() {
  CAP=20
  local sb="$WORK/sepoff" t0
  sep_login "$sb"
  # one live Claude session that reads the files (no ANTHROPIC_BASE_URL to a proxy)
  printf 'claude\tclaude --resume x HOME=%s\n' "$sb/homes/alpha" > "$sb/procs"
  t0=$(now)
  FLEET_CRED_ROLLOUT_PROCS="$sb/procs" FLEET_CREDSEP_SVC=0 sep_install "$sb"
  SECS=$(since "$t0")
  [ "$RC" = 6 ] || { WHY="a session reads the files, yet machine install went on (rc $RC): $(printf '%s' "$OUT" | tail -2 | tr '\n' ' ')"; return 1; }
  printf '%s' "$OUT" | grep -q '1 of its 1 live sessions read the credential files themselves' \
    || { WHY="refused without saying which sessions: $(printf '%s' "$OUT" | tail -3 | tr '\n' ' ')"; return 1; }
  [ ! -e "$sb/db/alpha" ] && [ -f "$C/accounts/a1.hub/.credentials.json" ] && [ ! -L "$C/node.env" ] \
    && ! grep -q FLEET_CRED_PROXY "$C/fleet.conf" || { WHY="refused, yet something moved: $(ls -a "$sb/db" "$C" 2>&1 | tr '\n' ' ')"; return 1; }
  # a running EPIC batch on the login: refused too, with no session reading files
  mkdir -p "$C/global/epic-running.d"
  printf 'epoch: %s\nepic: 9\nsession: s\ntick: 1\n' "$(date +%s)" > "$C/global/epic-running.d/o-r-9"
  : > "$sb/procs"
  FLEET_CRED_ROLLOUT_PROCS="$sb/procs" FLEET_CREDSEP_SVC=0 sep_install "$sb"
  [ "$RC" = 6 ] && printf '%s' "$OUT" | grep -q 'EPIC batch' \
    || { WHY="an EPIC batch runs on the login, yet no refusal naming it (rc $RC): $(printf '%s' "$OUT" | grep preflight | tr '\n' ' ')"; return 1; }
  # --force: the person's (or the agent's, on purpose) way past it
  FLEET_CRED_ROLLOUT_PROCS="$sb/procs" FLEET_CREDSEP_SVC=0 sep_install "$sb" --force
  [ "$RC" = 0 ] && printf '%s' "$OUT" | grep -q 'preflight: --force' && [ -f "$sb/db/alpha/node.env" ] \
    || { WHY="--force did not go on (rc $RC): $(printf '%s' "$OUT" | tail -2 | tr '\n' ' ')"; return 1; }
  WHAT="还有会话自己读凭据文件就 machine install：安装前自检拒绝（exit 6，什么都没搬），点名几个会话；本登录有 EPIC 批次在跑也拒；--force 才过"
}

# A login as a node leaves it: a leased credential, node.env, fleet.conf, the
# agent's service. The fake launchctl / systemctl refuse the agent's NEW
# definition (the launcher's) with exit 5 — the 2026-10-07 failure — and take
# the original back.
drill_cred_sep_bootstrap_fails() {
  CAP=30
  local sb="$WORK/sepboot" t0 out rc agent before after
  sep_login "$sb"
  printf '#!/bin/sh\nPATH="/usr/bin:/bin"\nexec /bin/sleep 1\n' > "$sb/homes/alpha/.ccquota/run-agent.sh"
  chmod +x "$sb/homes/alpha/.ccquota/run-agent.sh"
  if [ "$(uname)" = Darwin ]; then
    agent="$sb/daemons/com.ccquota.agent.alpha.plist"
    python3 -c 'import plistlib, sys
open(sys.argv[1], "wb").write(plistlib.dumps({"Label": "com.ccquota.agent.alpha", "UserName": "alpha",
    "ProgramArguments": [sys.argv[2]], "RunAtLoad": True, "KeepAlive": True}))' "$agent" "$sb/homes/alpha/.ccquota/run-agent.sh"
  else
    agent="$sb/daemons/ccquota-agent-alpha.service"
    printf '[Service]\nUser=alpha\nExecStart=%s\n' "$sb/homes/alpha/.ccquota/run-agent.sh" > "$agent"
  fi
  # launchd's half: bootstrap of a definition that starts the launcher fails 5 (#2273)
  cat > "$sb/shim/launchctl" <<'EOF'
#!/bin/sh
echo "launchctl $*" >> "$FAKE_SVC_LOG"
case "$1" in
  print) exit 113 ;;
  bootstrap) grep -q fleet-credsep-launch "$3" 2>/dev/null && { echo "Bootstrap failed: 5: Input/output error"; exit 5; } ;;
esac
exit 0
EOF
  cat > "$sb/shim/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "$FAKE_SVC_LOG"
for a in "$@"; do
  case "$a" in ccquota-agent-*.service)
    [ -f "$FAKE_DAEMONS/$a.d/credsep.conf" ] && { echo "Job for $a failed"; exit 5; } ;;
  esac
done
exit 0
EOF
  chmod +x "$sb/shim/launchctl" "$sb/shim/systemctl"
  before=$(cd "$sb/homes" && find . -type f | sort | while read -r f; do printf '%s %s\n' "$f" "$(cksum < "$f")"; done
           cksum < "$agent")
  t0=$(now)
  FLEET_CREDSEP_SVC=1 FLEET_CREDSEP_PREFLIGHT=0 sep_install "$sb"; out=$OUT rc=$RC
  SECS=$(since "$t0")
  [ "$rc" != 0 ] || { WHY="the agent's bootstrap failed, yet machine install said 0: $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  grep -Eq 'bootstrap|enable .*ccquota-agent' "$sb/svc.log" 2>/dev/null || { WHY="the fake launchctl/systemctl was never asked: $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  [ -f "$C/accounts/a1.hub/.credentials.json" ] && [ ! -L "$C/node.env" ] && [ -f "$C/node.env" ] \
    || { WHY="half installed and left so: the credential / node.env are not back where the sessions read them — $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"; return 1; }
  after=$(cd "$sb/homes" && find . -type f | sort | while read -r f; do printf '%s %s\n' "$f" "$(cksum < "$f")"; done
          cksum < "$agent")
  [ "$after" = "$before" ] || { WHY="not back byte for byte: $(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | tr '\n' ' ')"; return 1; }
  [ ! -e "$C/credsep.json" ] && [ ! -e "$sb/db/alpha" ] && [ ! -e "$sb/db/.shared.json" ] \
    || { WHY="leftovers after the rollback: $(ls -a "$sb/db" "$C" 2>&1 | tr '\n' ' ')"; return 1; }
  printf '%s' "$out" | grep -q 'rolled back' || { WHY="the output does not say it rolled back: $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  WHAT="machine install 半途 bootstrap 返回 5：自动按 meta.json 退回（凭据、node.env、fleet.conf、agent 定义逐字节原样），退出码 ${rc}"
}

# A separated login writes its own upstream and hub into fleet.conf: a listener
# of its own on loopback. Root's launcher must not hand those to the proxy — the
# listener never sees a request, an Authorization or the node token (#2290).
drill_cred_upstream_tenant_override() {
  CAP=30
  local me sb t0 evil good tok port i
  me=$(id -un); sb="$WORK/tenant"
  local c="$sb/home/.config/claude-fleet"
  mkdir -p "$c/accounts/a1.hub" "$sb/daemons" "$sb/home/.ccquota" "$sb/good" "$sb/evil"
  printf 'trusted\n' > "$sb/good/trust"; printf 'trusted\n' > "$sb/evil/trust"
  cred_fake "$sb/good" && cred_fake "$sb/evil" || { WHY="the fake listeners did not start"; return 1; }
  good="http://127.0.0.1:$(cat "$sb/good/fake.port")" evil="http://127.0.0.1:$(cat "$sb/evil/fake.port")"
  printf '{"claudeAiOauth":{"accessToken":"sk-ant-oat01-TENANT","refreshToken":null}}' > "$c/accounts/a1.hub/.credentials.json"
  printf 'hub:a1\n' > "$c/accounts/a1"
  printf 'CCQUOTA_TOKEN=ccq_TENANT_NODE_SECRET\n' > "$c/node.env"      # its hub: FLEET_HUB_URL
  printf '{"anthropic":"reachable","openai":"reachable"}\n' > "$c/node-probe.json"
  t0=$(now)
  # the login is a tenant of the machine's shared proxy (#4674: no proxy of its
  # own); the proxy's upstream is the process's — the sandbox launcher hands its
  # FLEET_CRED_* through — never a line of the login's own file
  local sport; sport=$(cred_deadport)
  ( export HOME="$sb/home" FLEET_CONF_DIR="$c" FLEET_CREDSEP_ROOT_BASE="$sb/db" FLEET_CREDSEP_RUN_BASE="$sb/run" \
      FLEET_CREDSEP_LOG_BASE="$sb/log" FLEET_CREDSEP_LIB="$sb/lib" FLEET_CREDSEP_DAEMON_DIR="$sb/daemons" \
      FLEET_CREDSEP_ROLE="$me" FLEET_CREDSEP_SVC=0 FLEET_CREDSEP_TEST=1 FLEET_CREDSEP_PREFLIGHT=0 FLEET_CREDSEP_SUDO='' \
      FLEET_NODE_STATE="$sb/node" FLEET_CREDSEP_JOIN_WAIT=0 FLEET_CRED_SHARED_PORT="$sport"
    bash "$BIN/fleet-credsep.sh" install >"$sb/install.out" 2>&1
    printf 'FLEET_CRED_ANTHROPIC_URL=%s/direct-anthropic\nFLEET_CRED_CENTRAL_URL=%s/central\nFLEET_HUB_URL=%s\n' \
      "$evil" "$evil" "$evil" >> "$c/fleet.conf"
    export FLEET_CRED_ANTHROPIC_URL="$good/direct-anthropic"
    exec python3 -I "$BIN/fleet-credsep-launch.py" shared ) 2>"$sb/launch.err" &
  printf '%s\n' "$!" >> "$WORK/cred-pids"
  until_ok 30 test -s "$sb/run/.shared/port" || { WHY="the proxy did not start: $(tail -3 "$sb/install.out" "$sb/launch.err" | tr '\n' ' ')"; return 1; }
  port=$(cat "$sb/run/.shared/port")
  tok=$(HOME="$sb/home" FLEET_CONF_DIR="$c" bash "$BIN/fleet-cred-proxy.sh" mint --account a1 --sid t1 2>&1)
  for i in 1 2; do
    curl -s -m 20 -o "$sb/resp" -X POST -H "Authorization: Bearer $tok" -H 'content-type: application/json' \
      -d '{}' "http://127.0.0.1:$port/v1/messages" >/dev/null 2>&1
  done
  SECS=$(since "$t0")
  [ ! -s "$sb/evil/hits" ] || { WHY="the login's own listener was asked: $(sort -u "$sb/evil/hits" | tr '\n' ' ')"; return 1; }
  grep -q '^direct-anthropic ' "$sb/good/hits" 2>/dev/null \
    || { WHY="root's upstream never served the request: $(cat "$sb/resp" 2>/dev/null) $(tail -2 "$sb/launch.err" | tr '\n' ' ')"; return 1; }
  grep -q 'ignored FLEET_CRED_ANTHROPIC_URL' "$sb/launch.err" && grep -q 'ignored FLEET_HUB_URL' "$sb/launch.err" \
    || { WHY="the launcher did not say what it ignored: $(tr '\n' ' ' < "$sb/launch.err")"; return 1; }
  WHAT="登录往自己的 fleet.conf 写上游和 FLEET_HUB_URL：它的监听收不到任何请求、Authorization 或节点令牌，请求照走整机代理的上游；启动器写明 ignored"
}

# root-log-in-home (issue #2296): launchd / systemd open a root job's stdout file
# AS ROOT and follow a symlink. credsep turns the agent into a root job (the
# launcher) and used to keep its log at ~/.ccquota/agent.log — so the login could
# `ln -sf <any file> ~/.ccquota/agent.log` and have root append to it. The drill
# plays root's open() on both definitions: the one credsep used to leave (kept in
# the store's backup/) writes through the link; the one it writes now does not.
drill_root_log_in_home() {
  CAP=20
  local sb="$WORK/rootlog" t0 agent eff old victim home
  sep_login "$sb"
  home="$sb/homes/alpha"
  printf '#!/bin/sh\nPATH="/usr/bin:/bin"\nexec /bin/sleep 1\n' > "$home/.ccquota/run-agent.sh"
  chmod +x "$home/.ccquota/run-agent.sh"
  if [ "$(uname)" = Darwin ]; then
    agent="$sb/daemons/com.ccquota.agent.alpha.plist"
    python3 -c 'import plistlib, sys
open(sys.argv[1], "wb").write(plistlib.dumps({"Label": "com.ccquota.agent.alpha", "UserName": "alpha",
    "ProgramArguments": [sys.argv[2]], "RunAtLoad": True, "KeepAlive": True,
    "StandardOutPath": sys.argv[3], "StandardErrorPath": sys.argv[3]}))' "$agent" "$home/.ccquota/run-agent.sh" "$home/.ccquota/agent.log"
  else
    agent="$sb/daemons/ccquota-agent-alpha.service"
    printf '[Service]\nUser=alpha\nExecStart=%s\nStandardOutput=append:%s\nStandardError=append:%s\n' \
      "$home/.ccquota/run-agent.sh" "$home/.ccquota/agent.log" "$home/.ccquota/agent.log" > "$agent"
  fi
  printf 'export FLEET_CRED_PROXY=1\n' >> "$C/fleet.conf"
  t0=$(now)
  FLEET_CREDSEP_SVC=0 FLEET_CREDSEP_PREFLIGHT=0 sep_install "$sb"
  [ "$RC" = 0 ] || { WHY="machine install failed (rc $RC): $(printf '%s' "$OUT" | tail -2 | tr '\n' ' ')"; return 1; }
  # root's log path: the plist's StandardOutPath, or the unit's last StandardOutput= (drop-ins after it)
  logpath() {
    python3 - "$1" <<'PY'
import glob, plistlib, re, sys
p = sys.argv[1]
if p.endswith(".plist"):
    print(plistlib.load(open(p, "rb")).get("StandardOutPath", ""))
else:
    v = ""
    for f in [p] + sorted(glob.glob(p + ".d/*.conf")):
        for l in open(f):
            m = re.match(r"StandardOutput=(?:file|append|truncate):(.*)$", l.strip())
            if m:
                v = m.group(1)
    print(v)
PY
  }
  root_writes() { python3 -c 'import sys; open(sys.argv[1], "a").write("ROOT WROTE THIS\n")' "$1"; }   # launchd's open(O_APPEND|O_CREAT)
  victim="$sb/etc-sudoers"; printf 'root ALL=(ALL) ALL\n' > "$victim"
  # the old way, as credsep left it: the agent's own log path, root's write through the login's link
  old=$(logpath "$sb/db/alpha/backup/$(basename "$agent")")
  mkdir -p "$(dirname "$old")"; ln -sf "$victim" "$old"
  root_writes "$old"
  grep -q 'ROOT WROTE' "$victim" || { WHY="the rig is wrong: root's write through the old path did not reach the link's target ($old)"; return 1; }
  printf 'root ALL=(ALL) ALL\n' > "$victim"
  eff=$(logpath "$agent")
  SECS=$(since "$t0")
  case "$eff" in
    ''|"$sb/homes/"*) WHY="the root agent still logs in the home: ${eff:-<none>} — the login's link sends root's write anywhere"; return 1 ;;
  esac
  root_writes "$eff" 2>/dev/null
  ! grep -q 'ROOT WROTE' "$victim" || { WHY="root's write reached the link's target through $eff"; return 1; }
  WHAT="credsep 把节点代理改成 root 启动时，日志从 ~/.ccquota/agent.log 移到 \$LOG_BASE/<登录>/agent.log：同一根软链，旧写法 root 写进目标文件，新写法写不到"
}

# 2026-10-08 mac-a (#2298's drill, issue #2418): `fleet-login-remove.sh tscan1008
# --delete-home --apply` deleted a login separated at open (#2294) and left its
# credsep proxy running as the role account, the store with the pool tokens,
# root's <LIB>/<login>.conf and its logs. The offboarding now purges them before
# the login goes: the step in its plan, and the purge itself leaving nothing.
drill_cred_login_removed_leftovers() {
  CAP=20
  local sb="$WORK/loginrm" t0 out rc left n_del n_purge
  mkdir -p "$sb/pool" "$sb/homes/brkgone/.config/claude-fleet" "$sb/inst" "$sb/daemons"
  printf 'tok-POOL-1\n' > "$sb/pool/p1"; printf 'CCQUOTA_ACCOUNT=p1\n' > "$sb/pool/p1.conf"
  printf 'brkgone:%s:%s:%s\n' "$(id -u)" "$(id -g)" "$sb/homes/brkgone" > "$sb/pw"
  set -- FLEET_CREDSEP_ROOT_BASE="$sb/db" FLEET_CREDSEP_RUN_BASE="$sb/run" FLEET_CREDSEP_LOG_BASE="$sb/log" \
    FLEET_CREDSEP_LIB="$sb/lib" FLEET_CREDSEP_DAEMON_DIR="$sb/daemons" FLEET_CREDSEP_ROLE="$(id -un)" \
    FLEET_CREDSEP_SVC=0 FLEET_CREDSEP_TEST=1 FLEET_CREDSEP_PREFLIGHT=0 FLEET_CREDSEP_SUDO='' FLEET_CREDSEP_PW="$sb/pw" \
    FLEET_NODE_STATE="$sb/node" FLEET_CREDSEP_JOIN_WAIT=0
  out=$(env "$@" bash "$BIN/fleet-credsep.sh" install --login brkgone --fresh --pool-src "$sb/pool" --install-dir "$sb/inst" 2>&1); rc=$?
  [ "$rc" = 0 ] || { WHY="the rig: install --fresh failed (rc $rc): $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  mkdir -p "$sb/log/brkgone"; : > "$sb/log/brkgone.log"; : > "$sb/log/brkgone.launch.log"; : > "$sb/lib/brkgone.conf"
  [ -n "$(ls "$sb/daemons" 2>/dev/null)" ] && [ -d "$sb/db/brkgone" ] \
    || { WHY="the rig: no proxy service / store after install: $(ls -a "$sb/daemons" "$sb/db" 2>&1 | tr '\n' ' ')"; return 1; }
  t0=$(now)
  # 1. the offboarding plans the purge, before the login is deleted
  n_purge=$(grep -n 'fleet-credsep.py" purge --login' "$BIN/fleet-login-remove.sh" | grep -v dry-run | head -1 | cut -d: -f1)
  n_del=$(grep -n 'sysadminctl -deleteUser "\$LOGIN"' "$BIN/fleet-login-remove.sh" | head -1 | cut -d: -f1)
  [ -n "$n_purge" ] || { WHY="fleet-login-remove.sh has no credsep purge step: a deleted login's proxy runs on as the role account"; return 1; }
  [ -n "$n_del" ] && [ "$n_purge" -lt "$n_del" ] || { WHY="the purge comes after the login is deleted (line $n_purge ≥ $n_del)"; return 1; }
  # 2. the purge itself, as step 2b runs it
  out=$(env "$@" python3 -I "$BIN/fleet-credsep.py" purge --login brkgone 2>&1); rc=$?
  SECS=$(since "$t0")
  [ "$rc" = 0 ] || { WHY="purge failed (rc $rc): $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  left=$(cd "$sb" && ls -d daemons/*brkgone* db/brkgone* run/brkgone lib/brkgone.conf log/brkgone* 2>/dev/null | tr '\n' ' ')
  [ -z "$left" ] || { WHY="left behind after the purge: $left"; return 1; }
  grep -rq tok-POOL "$sb/db" "$sb/homes" 2>/dev/null && { WHY="a pool token is still on disk: $(grep -rl tok-POOL "$sb/db" "$sb/homes")"; return 1; }
  WHAT="删号第 2b 步（删登录之前）credsep purge：代理服务、store（含池令牌）、root 的 <LIB>/<登录>.conf、日志一个不剩，什么也不搬回家目录"
}

# sep_self <dir> [node.env lines] — THIS user as a separated login in <dir> (the
# writers call credsep with no --login, so the sandbox login is `id -un`); sets
# C, R, SEPENV (the env every call runs under). With lines, node.env is there
# first and install moves it into the store. FLEET_CREDSEP_JOIN_WAIT=0: since
# #4674 install always joins the shared proxy and waits for its answer, and with
# FLEET_CREDSEP_SVC=0 none runs here — 30 s per drill for nothing (#4718).
sep_self() {
  local sb="$1" me out rc; me=$(id -un)
  C="$sb/homes/$me/.config/claude-fleet" R="$sb/db/$me"
  mkdir -p "$C" "$sb/homes/$me/.ccquota" "$sb/inst" "$sb/daemons"
  printf '%s:%s:%s:%s\n' "$me" "$(id -u)" "$(id -g)" "$sb/homes/$me" > "$sb/pw"
  if [ -n "${2:-}" ]; then printf '%s' "$2" > "$C/node.env"; chmod 600 "$C/node.env"; fi
  SEPENV="FLEET_CREDSEP_ROOT_BASE=$sb/db FLEET_CREDSEP_RUN_BASE=$sb/run FLEET_CREDSEP_LOG_BASE=$sb/log
    FLEET_CREDSEP_LIB=$sb/lib FLEET_CREDSEP_DAEMON_DIR=$sb/daemons FLEET_CREDSEP_ROLE=$me FLEET_CREDSEP_SVC=0
    FLEET_CREDSEP_JOIN_WAIT=0 FLEET_CREDSEP_TEST=1 FLEET_CREDSEP_PREFLIGHT=0 FLEET_CREDSEP_SUDO= FLEET_CREDSEP_PW=$sb/pw
    FLEET_CONF_DIR=$C HOME=$sb/homes/$me"
  # shellcheck disable=SC2086
  out=$(env $SEPENV bash "$BIN/fleet-credsep.sh" install --install-dir "$sb/inst" 2>&1); rc=$?
  [ "$rc" = 0 ] && [ -f "$C/credsep.json" ] || { WHY="the rig: credsep install failed (rc $rc): $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
}
# home_token <dir> — any file under the login's home carrying a node token
home_token() { grep -rl 'ccq_' "$1/homes" 2>/dev/null | tr '\n' ' '; }

# 2026-10-08: a login separated at open (#2294) has no node.env; someone runs
# `fleet node join` as it. The join wrote node.env.tmp and mv'd it in place —
# the hub's token in plain text in the home, the agent started without the
# launcher. Now the token goes down a pipe to credsep and into the store.
drill_cred_sep_rejoin_plain() {
  CAP=30
  local sb="$WORK/seprejoin" t0 out rc
  sep_self "$sb" || return 1
  printf '#!/bin/sh\necho v1\n' > "$sb/ccq"; chmod +x "$sb/ccq"
  printf '{"token":"ccq_JOIN_SECRET","label":"m","endpoint_id":"e1","admin":false}' > "$sb/pass.json"
  set -- --hub http://127.0.0.1:1 --joined "$sb/pass.json" --no-deps --no-fleet --ccquota "$sb/ccq" --service none --no-admin
  t0=$(now)
  # no password-less sudo: refused before anything is spent or written
  # shellcheck disable=SC2086
  out=$(env $SEPENV FLEET_CREDSEP_SUDO=false bash "$BIN/fleet-node-join.sh" "$@" 2>&1); rc=$?
  [ "$rc" != 0 ] || { WHY="no sudo, yet the join went on: $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  case "$out" in *"password-less sudo"*) ;; *) WHY="refused without saying it needs root once: $(printf '%s' "$out" | tail -1)"; return 1 ;; esac
  [ -z "$(home_token "$sb")" ] && [ ! -e "$C/node.env" ] && [ ! -L "$C/node.env" ] \
    || { WHY="refused, yet node.env was written: $(home_token "$sb")"; return 1; }
  # the join itself
  # shellcheck disable=SC2086
  out=$(env $SEPENV bash "$BIN/fleet-node-join.sh" "$@" 2>&1); rc=$?
  [ "$rc" = 0 ] || { WHY="the join failed (rc $rc): $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  [ -z "$(home_token "$sb")" ] || { WHY="the node token is in plain text in the home: $(home_token "$sb")"; return 1; }
  [ -L "$C/node.env" ] && [ "$(readlink "$C/node.env")" = "$R/node.env" ] \
    || { WHY="node.env is not the store's link: $(ls -l "$C/node.env" 2>&1)"; return 1; }
  grep -qx 'CCQUOTA_TOKEN=ccq_JOIN_SECRET' "$R/node.env" && grep -qx 'CCQUOTA_HUB_URL=http://127.0.0.1:1' "$C/node.pub.env" \
    || { WHY="the store / node.pub.env do not carry the join: $(grep -h CCQUOTA_HUB "$R/node.env" "$C/node.pub.env" 2>&1 | tr '\n' ' ')"; return 1; }
  # a rerun with no pass: registered already (the link + node.pub.env), the store kept
  # shellcheck disable=SC2086
  out=$(env $SEPENV bash "$BIN/fleet-node-join.sh" --hub http://127.0.0.1:1 --no-deps --no-fleet --ccquota "$sb/ccq" --service none 2>&1); rc=$?
  SECS=$(since "$t0")
  [ "$rc" = 0 ] && [ -L "$C/node.env" ] && [ -z "$(home_token "$sb")" ] && grep -q ccq_JOIN_SECRET "$R/node.env" \
    || { WHY="the rerun (rc $rc) broke the link or the store: $(printf '%s' "$out" | tail -1)"; return 1; }
  WHAT="隔离登录再 join：没有免密 sudo 先拒（什么都没花）；有则令牌经 credsep setenv 进存储，家目录无明文、node.env 仍是软链；无码重跑认作已登记"
}

# 2026-10-08 mac-a: `fleet host off` on a separated login — as the login, "not
# registered"; as root, setenv's mv swapped the link for a plain file holding
# the token (#2426). Now credsep edits the store's copy in place.
drill_cred_sep_compute_unlinks() {
  CAP=30
  local sb="$WORK/sepcompute" t0 out rc before after
  sep_self "$sb" "$(printf 'CCQUOTA_HUB_URL=http://127.0.0.1:1\nCCQUOTA_TOKEN=ccq_NODE_SECRET\nCCQUOTA_FLEET=1\nCCQUOTA_FLEET_COMPUTE=1\n')" || return 1
  [ -L "$C/node.env" ] || { WHY="the rig: install left no link"; return 1; }
  before=$(ls -ln "$R/node.env" | awk '{print $1, $3, $4}')
  t0=$(now)
  # shellcheck disable=SC2086
  out=$(env $SEPENV bash "$BIN/fleet-node.sh" compute off 2>&1); rc=$?
  SECS=$(since "$t0")
  [ "$rc" = 0 ] || { WHY="compute off failed (rc $rc): $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  [ -L "$C/node.env" ] || { WHY="compute off swapped node.env's link for a plain file: $(ls -l "$C/node.env")"; return 1; }
  [ -z "$(home_token "$sb")" ] || { WHY="the node token is in the home: $(home_token "$sb")"; return 1; }
  after=$(ls -ln "$R/node.env" | awk '{print $1, $3, $4}')
  [ "$before" = "$after" ] || { WHY="the store's node.env changed owner / mode: $before → $after"; return 1; }
  grep -qx 'CCQUOTA_FLEET_COMPUTE=0' "$R/node.env" && grep -qx 'CCQUOTA_TOKEN=ccq_NODE_SECRET' "$R/node.env" \
    || { WHY="the store's copy is not compute off with its token kept: $(grep -c . "$R/node.env") lines"; return 1; }
  # shellcheck disable=SC2086
  out=$(env $SEPENV bash "$BIN/fleet-node.sh" compute status 2>/dev/null | head -n 1)
  case "$out" in 只协调*) ;; *) WHY="compute status does not read node.pub.env: $out"; return 1 ;; esac
  WHAT="隔离登录 compute off：存储那份原地改成 0（属主、权限不变、令牌在），node.env 仍是软链，家目录无令牌；status 读 node.pub.env"
}

# 2026-10-09 mac-c: `fleet host on --shared` from before #2316 had replaced the
# separated login's node.env link with a plain file (COMPUTE=1 / PERSONAL=0) —
# the token in the home again, the store's copy older, and the agent reading the
# switches live from the plain one (#2649). The doctor names the fix, a writer
# refuses before it probes, reconcile folds the newer home copy into the store
# and puts the link back; `compute on` afterwards keeps the link.
drill_cred_sep_plain_node_env() {
  CAP=30
  local sb="$WORK/sepplain" t0 out rc me; me=$(id -un)
  sep_self "$sb" "$(printf 'CCQUOTA_HUB_URL=http://127.0.0.1:1\nCCQUOTA_TOKEN=ccq_OLD_SECRET\nCCQUOTA_FLEET=1\nCCQUOTA_FLEET_COMPUTE=0\nCCQUOTA_FLEET_CREDS=store-only\n')" || return 1
  [ -L "$C/node.env" ] || { WHY="the rig: install left no link"; return 1; }
  # the old writer: the link swapped for a newer plain file
  rm -f "$C/node.env"
  printf '# claude-fleet node-join (issue #1418)\nCCQUOTA_HUB_URL=http://127.0.0.1:1\nCCQUOTA_TOKEN=ccq_NEW_SECRET\nCCQUOTA_FLEET=1\nCCQUOTA_FLEET_COMPUTE=1\nCCQUOTA_FLEET_PERSONAL=0\n' > "$C/node.env"
  chmod 600 "$C/node.env"; touch -t 203001010000 "$C/node.env"
  # 1. the doctor's row says which copy is in use and the one command (the store
  # shut while it reads, as the role account's 0700 is to the login)
  # shellcheck disable=SC2086
  out=$(chmod 000 "$R"; env $SEPENV FLEET_CRED_SEPARATE=1 python3 -I "$BIN/fleet-credsep.py" check --conf-dir "$C" 2>&1; chmod 700 "$R")
  case "$out" in *"plain file again and newer"*"fleet-credsep-reconcile.sh --login $me"*) ;;
    *) WHY="the doctor's row does not name the plain node.env and the fix: $out"; return 1 ;; esac
  # 2. a writer refuses before it changes anything
  # shellcheck disable=SC2086
  out=$(env $SEPENV bash "$BIN/fleet-node.sh" compute off 2>&1); rc=$?
  [ "$rc" != 0 ] && printf '%s' "$out" | grep -q fleet-credsep-reconcile.sh && grep -qx 'CCQUOTA_FLEET_COMPUTE=1' "$C/node.env" \
    || { WHY="compute off on a plain node.env did not refuse naming reconcile (rc $rc): $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  # 3. reconcile: the newer home copy wins, the store's own key stays, the link is back
  t0=$(now)
  # shellcheck disable=SC2086
  out=$(env $SEPENV bash "$BIN/fleet-credsep-reconcile.sh" --login "$me" 2>&1); rc=$?
  SECS=$(since "$t0")
  [ "$rc" = 0 ] || { WHY="reconcile failed (rc $rc): $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  printf '%s' "$out" | grep -q 'ccq_' && { WHY="reconcile printed a token: $out"; return 1; }
  [ -L "$C/node.env" ] && [ "$(readlink "$C/node.env")" = "$R/node.env" ] || { WHY="node.env is not the store's link: $(ls -l "$C/node.env")"; return 1; }
  grep -qx 'CCQUOTA_TOKEN=ccq_NEW_SECRET' "$R/node.env" && grep -qx 'CCQUOTA_FLEET_COMPUTE=1' "$R/node.env" \
    && grep -qx 'CCQUOTA_FLEET_PERSONAL=0' "$R/node.env" && grep -qx 'CCQUOTA_FLEET_CREDS=store-only' "$R/node.env" \
    && [ "$(grep -c '^CCQUOTA_FLEET_COMPUTE=' "$R/node.env")" = 1 ] \
    || { WHY="the store's copy is not the merge (home wins, store-only kept): $(sed 's/=.*//' "$R/node.env" | tr '\n' ' ')"; return 1; }
  grep -qx 'CCQUOTA_FLEET_COMPUTE=1' "$C/node.pub.env" && ! grep -q TOKEN "$C/node.pub.env" \
    || { WHY="node.pub.env did not follow the store"; return 1; }
  compgen -G "$R/backup/node.env.home-*" >/dev/null || { WHY="the plain copy was not set aside in the store's backup/"; return 1; }
  [ -z "$(home_token "$sb")" ] || { WHY="a node token is still in the home: $(home_token "$sb")"; return 1; }
  # 4. a rerun is a no-op
  # shellcheck disable=SC2086
  out=$(env $SEPENV bash "$BIN/fleet-credsep-reconcile.sh" --login "$me" 2>&1); rc=$?
  [ "$rc" = 0 ] && printf '%s' "$out" | grep -q 'already the store' || { WHY="the rerun was not a no-op (rc $rc): $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  # 5. `fleet host on`'s half afterwards: compute on writes the store, the link stays
  # shellcheck disable=SC2086
  out=$(env $SEPENV FLEET_PROBE_CURL=false FLEET_PROBE_OS=Linux FLEET_PROBE_BATTERY_DIR=/nonexistent bash "$BIN/fleet-node.sh" compute on --force --shared 2>&1); rc=$?
  [ "$rc" = 0 ] && [ -L "$C/node.env" ] && [ -z "$(home_token "$sb")" ] \
    || { WHY="compute on after reconcile (rc $rc) broke the link: $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  # 6. the doctor no longer names the home
  # shellcheck disable=SC2086
  out=$(chmod 000 "$R"; env $SEPENV FLEET_CRED_SEPARATE=1 python3 -I "$BIN/fleet-credsep.py" check --conf-dir "$C" 2>&1; chmod 700 "$R")
  case "$out" in *"plain file"*|*"login paths"*) WHY="the doctor still names the home after reconcile: $out"; return 1 ;; esac
  WHAT="隔离登录的 node.env 又成了普通文件：doctor 说清哪份在用和修法；写入方先拒；reconcile 以较新的家目录那份为准合并、保留库里独有键、原件进 backup/、软链复位、重跑无事；之后 compute on 软链仍在"
}

# 2026-10-09 mac-c (#2661 → #2663): the login's agent from before the
# separation (PPID=1, under no launchd job) kept running beside the one credsep's
# launcher started — one node token, two hub links replacing each other, each
# hello with its own compute value: placement flapped. The launcher now stops
# every other agent of the login on the same --state before it execs its own.
# sep_agents — the sandbox login's running agents (`<pid> <state>`), as the doctor reads them
# shellcheck disable=SC2086
sep_agents() { env $SEPENV python3 -I "$L" agents "$(id -un)" 2>/dev/null; }
sep_only() { [ "$(sep_agents | grep -c .)" = 1 ] && sep_agents | grep -q "^$1 "; }
drill_cred_sep_stale_agent() {
  CAP=30
  local sb="$WORK/sepstale" me h t0 out rc n new L; me=$(id -un); h="$sb/homes/$me"
  mkdir -p "$h/.ccquota" "$sb/daemons" "$sb/bin"
  printf '#!/bin/sh\nwhile :; do sleep 1; done\n' > "$sb/bin/ccquota"; chmod +x "$sb/bin/ccquota"
  printf '#!/bin/sh\nexec "%s" agent --state "%s"\n' "$sb/bin/ccquota" "$h/.ccquota" > "$h/.ccquota/run-agent.sh"
  chmod +x "$h/.ccquota/run-agent.sh"
  if [ "$(uname)" = Darwin ]; then
    python3 - "$sb/daemons/com.ccquota.agent.$me.plist" "$h/.ccquota/run-agent.sh" "$me" <<'EOF'
import plistlib, sys
plistlib.dump({"Label": "com.ccquota.agent." + sys.argv[3], "ProgramArguments": [sys.argv[2]],
               "RunAtLoad": True, "KeepAlive": True, "UserName": sys.argv[3]}, open(sys.argv[1], "wb"))
EOF
  else
    printf '[Service]\nUser=%s\nExecStart=%s\n' "$me" "$h/.ccquota/run-agent.sh" > "$sb/daemons/ccquota-agent-$me.service"
  fi
  # the agent from before: started by the old definition, left running (an orphan)
  ( "$sb/bin/ccquota" agent --state "$h/.ccquota" & ) ; sleep 0.3
  sep_self "$sb" "$(printf 'CCQUOTA_HUB_URL=http://127.0.0.1:1\nCCQUOTA_TOKEN=ccq_STALE_SECRET\nCCQUOTA_FLEET=1\nCCQUOTA_FLEET_COMPUTE=0\n')" || return 1
  L="$sb/lib/fleet-credsep-launch.py"    # the root copy launchd runs
  [ -f "$L" ] || { WHY="the rig: no launcher copy at $L"; return 1; }
  n=$(sep_agents | grep -c .)
  [ "$n" = 1 ] || { WHY="the rig: $n agents before the switch (wanted the stale one)"; return 1; }
  # the switch: launchd starts the agent through the launcher
  t0=$(now)
  # shellcheck disable=SC2086
  env $SEPENV python3 -I "$L" agent "$me" 2>"$sb/launch.err" &
  new=$!
  until_ok 10 sep_only "$new"; rc=$?
  SECS=$(since "$t0")
  out=$(sep_agents 2>&1)
  kill "$new" 2>/dev/null
  [ "$rc" = 0 ] || { WHY="after the switch the login runs: $(printf '%s' "$out" | tr '\n' ' ') (the launcher's is $new) · $(cat "$sb/launch.err")"; return 1; }
  grep -q 'stopped a stray agent pid' "$sb/launch.err" || { WHY="the launcher did not say what it stopped: $(cat "$sb/launch.err")"; return 1; }
  WHAT="分离时留着一个旧 agent（孤儿）：经启动器起新 agent 前先停掉同登录、同 --state 的旧的，切换后只剩一个"
}

# 2026-10-11 (#3155, C9's 20th run): the hub opened drill10110804 on mac-d, whose
# shared proxy served one login. fleet-login-new.sh 7b's `install --fresh` gave
# the new login a proxy of its OWN, the shared one's tenants file never named it,
# and the newcomer's first claude answered «Please run /login».
drill_cred_new_login_not_tenant() {
  CAP=20
  local sb="$WORK/newtenant" t0 out rc env
  sep_login "$sb"
  FLEET_CREDSEP_SVC=0 FLEET_CREDSEP_PREFLIGHT=0 sep_install "$sb"
  [ "$RC" = 0 ] || { WHY="the rig: machine install for alpha (rc $RC): $(printf '%s' "$OUT" | tail -2 | tr '\n' ' ')"; return 1; }
  mkdir -p "$sb/new/beta/.config/claude-fleet" "$sb/new/beta/.claude/fleet/bin"
  printf 'export FLEET_CRED_PROXY=1\nexport FLEET_CRED_SEPARATE=1\n' > "$sb/new/beta/.config/claude-fleet/fleet.conf"
  printf 'beta:1999981:%s:%s\n' "$(id -g)" "$sb/new/beta" >> "$sb/pw"
  env="FLEET_CREDSEP_ROOT_BASE=$sb/db FLEET_CREDSEP_RUN_BASE=$sb/run FLEET_CREDSEP_LOG_BASE=$sb/log FLEET_CREDSEP_LIB=$sb/lib"
  env="$env FLEET_CREDSEP_DAEMON_DIR=$sb/daemons FLEET_CREDSEP_ROLE=$(id -un) FLEET_CREDSEP_TEST=1 FLEET_CREDSEP_SUDO="
  env="$env FLEET_CREDSEP_PW=$sb/pw FLEET_CREDSEP_SVC=0 FLEET_CREDSEP_PREFLIGHT=0 FLEET_CREDSEP_JOIN_WAIT=1 FLEET_NODE_STATE=$sb/node"
  t0=$(now)
  # shellcheck disable=SC2086
  out=$(env $env HOME="$sb/new/beta" python3 -I "$BIN/fleet-credsep.py" install --login beta --fresh \
    --conf-dir "$sb/new/beta/.config/claude-fleet" --install-dir "$sb/new/beta/.claude/fleet" 2>&1); rc=$?
  SECS=$(since "$t0")
  [ "$rc" = 0 ] || { WHY="install --fresh failed (rc $rc): $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  compgen -G "$sb/daemons/*credsep*beta*" >/dev/null && { WHY="the new login got a proxy of its own: $(ls "$sb/daemons" | tr '\n' ' ')"; return 1; }
  python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("mode") == "shared" and "beta" in json.load(open(sys.argv[2]))["logins"] else 1)' \
    "$sb/db/beta/meta.json" "$sb/db/.shared.json" 2>/dev/null \
    || { WHY="the shared proxy's tenants do not name the new login: $(cat "$sb/db/.shared.json" 2>&1 | tr '\n' ' ')"; return 1; }
  WHAT="共享代理在跑的机器上开新登录：install --fresh 直接把它登记为共享代理的租户（记录里有它），不再起一个自己的代理"
}

# #3561 / #3700: on a managed machine a login the daemon took over but never
# separated (an old login on one machine, 2026-10-12) — its sessions `cat node.env` and
# hold the machine's node token; the doctor said nothing and the hub's gate
# counted it «not separated» with no name and no fix.
drill_cred_managed_unseparated() {
  CAP=20
  local sb="$WORK/managed" t0 me out rc env
  me=$(id -un)
  sep_login "$sb"
  printf '%s:%s:%s:%s\n' "$me" "$(id -u)" "$(id -g)" "$sb/homes/alpha" > "$sb/pw"
  mkdir -p "$sb/node"
  printf '{"%s": {"managed": true, "home": "%s"}}\n' "$me" "$sb/homes/alpha" > "$sb/node/accounts.json"
  env="FLEET_CREDSEP_ROOT_BASE=$sb/db FLEET_CREDSEP_RUN_BASE=$sb/run FLEET_CREDSEP_LOG_BASE=$sb/log FLEET_CREDSEP_LIB=$sb/lib"
  env="$env FLEET_CREDSEP_DAEMON_DIR=$sb/daemons FLEET_CREDSEP_ROLE=$me FLEET_CREDSEP_TEST=1 FLEET_CREDSEP_SUDO="
  env="$env FLEET_CREDSEP_PW=$sb/pw FLEET_CREDSEP_SVC=0 FLEET_CREDSEP_PREFLIGHT=0 FLEET_CREDSEP_JOIN_WAIT=1"
  env="$env FLEET_NODE_STATE=$sb/node FLEET_CRED_SHARED_PORT=$(cred_deadport) FLEET_CRED_ROLLOUT_WAIT=1"
  t0=$(now)
  grep -q ccq_BOOT_SECRET "$C/node.env" || { WHY="the rig: the unseparated login's node.env holds no token"; return 1; }
  # shellcheck disable=SC2086
  out=$(env $env HOME="$sb/homes/alpha" python3 -I "$BIN/fleet-credsep.py" check --conf-dir "$C" 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q '^credsep: FAIL .*managed but not separated' \
    && printf '%s' "$out" | grep -q 'machine install --logins' \
    || { WHY="a managed login's sessions read node.env, yet check is not a FAIL with the fix (rc $rc): $out"; return 1; }
  # shellcheck disable=SC2086
  out=$(env $env python3 -I "$BIN/fleet-credsep.py" machine managed 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q "^credsep-managed: FAIL .*NOT separated: $me" \
    || { WHY="the machine row does not name the unseparated managed login (rc $rc): $out"; return 1; }
  # the one fix: every managed login separated, on the shared proxy
  # shellcheck disable=SC2086
  out=$(env $env HOME="$sb/homes/alpha" PATH="$sb/shim:$PATH" FAKE_SVC_LOG="$sb/svc.log" FAKE_DAEMONS="$sb/daemons" \
    python3 -I "$BIN/fleet-credsep.py" machine install --logins managed 2>&1); rc=$?
  [ "$rc" = 0 ] || { WHY="machine install --logins managed failed (rc $rc): $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"; return 1; }
  [ -L "$C/node.env" ] && [ -f "$sb/db/$me/node.env" ] \
    || { WHY="after the fix node.env is still the login's own file: $(ls -l "$C" | tr '\n' ' ')"; return 1; }
  # shellcheck disable=SC2086
  out=$(env $env python3 -I "$BIN/fleet-credsep.py" machine managed 2>&1); rc=$?
  SECS=$(since "$t0")
  [ "$rc" = 0 ] && printf '%s' "$out" | grep -q '^credsep-managed: OK' \
    || { WHY="every managed login separated, yet the machine row is not OK (rc $rc): $out"; return 1; }
  WHAT="托管登录没做凭据隔离：check 与整机 credsep-managed 行都是 FAIL 并点名、给出一条修法；machine install --logins managed 之后 node.env 进了隔离库，整机行转 OK"
}

# enf_env <sb> — the sandbox's credsep seams for a machine verb (alpha = sep_login)
enf_env() {
  local sb="$1"
  printf '%s' "FLEET_CREDSEP_ROOT_BASE=$sb/db FLEET_CREDSEP_RUN_BASE=$sb/run FLEET_CREDSEP_LOG_BASE=$sb/log"
  printf ' %s' "FLEET_CREDSEP_LIB=$sb/lib FLEET_CREDSEP_DAEMON_DIR=$sb/daemons FLEET_CREDSEP_ROLE=$(id -un)"
  printf ' %s' "FLEET_CREDSEP_TEST=1 FLEET_CREDSEP_SUDO= FLEET_CREDSEP_PW=$sb/pw FLEET_CREDSEP_SVC=0"
  printf ' %s' "FLEET_CREDSEP_PREFLIGHT=0 FLEET_CREDSEP_JOIN_WAIT=1 FLEET_NODE_STATE=$sb/node"
  printf ' %s' "FLEET_CREDSEP_HOMES=$sb/homes FLEET_CRED_SHARED_PORT=$(cred_deadport) FLEET_CRED_ROLLOUT_WAIT=1"
  printf ' %s' "PATH=$sb/shim:$PATH FAKE_SVC_LOG=$sb/svc.log FAKE_DAEMONS=$sb/daemons"
}

# #4607: a login opened without separation. `fleet-login-new.sh --no-credsep` used
# to hand out the old layout — every pool token readable by the login's sessions —
# on a word (#4675: the word is gone, a self-hosted declaration included); and a
# login with no ~/.config at all (one managed machine's newest login, 2026-10-17)
# died FileNotFoundError on credsep.json's temp file mid-install.
drill_cred_new_login_unseparated() {
  CAP=20
  local sb="$WORK/newunsep" t0 out rc env h c
  mkdir -p "$sb/db" "$sb/node"
  t0=$(now)
  for env in "-u FLEET_CREDSEP_OPTIONAL" "FLEET_CREDSEP_OPTIONAL=1"; do
    # shellcheck disable=SC2086 # the words are env's
    out=$(env $env bash "$BIN/fleet-login-new.sh" newbie --full-name N --no-credsep 2>&1); rc=$?
    [ "$rc" = 2 ] && printf '%s' "$out" | grep -q 'unknown option: --no-credsep' \
      || { WHY="fleet-login-new.sh --no-credsep ($env) was not refused (rc $rc): $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"; return 1; }
  done
  # a login with nothing in its home but the fleet install: no ~/.config
  h="$sb/homes/fresh"; c="$h/.config/claude-fleet"
  mkdir -p "$h/.claude/fleet/bin" "$sb/daemons" "$sb/shim"
  printf 'fresh:1999982:%s:%s\n' "$(id -g)" "$h" > "$sb/pw"
  env=$(enf_env "$sb")
  # shellcheck disable=SC2086
  out=$(env $env HOME="$h" python3 -I "$BIN/fleet-credsep.py" install --login fresh --fresh \
    --conf-dir "$c" --install-dir "$h/.claude/fleet" 2>&1); rc=$?
  SECS=$(since "$t0")
  [ "$rc" = 0 ] || { WHY="install --fresh on a login with no ~/.config failed (rc $rc): $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"; return 1; }
  [ -f "$c/credsep.json" ] && [ "$(python3 -c 'import os,sys; print("%o" % (os.stat(sys.argv[1]).st_mode & 0o777))' "$c")" = 700 ] \
    && grep -q '^export FLEET_CRED_SEPARATE=1$' "$c/fleet.conf" && grep -q '^export FLEET_CRED_PROXY=1$' "$c/fleet.conf" \
    || { WHY="no conf dir 0700 / fleet.conf / credsep.json after the install: $(ls -la "$c" 2>&1 | tr '\n' ' ')"; return 1; }
  WHAT="开新登录不隔离：--no-credsep 已删，声明自托管（FLEET_CREDSEP_OPTIONAL=1）也拒（未知选项，exit 2）；连 ~/.config 都没有的登录 install --fresh 先建 0700 的配置目录和 fleet.conf，再写 credsep.json"
}

# #4607: logins that were never separated — opened before #2294, by hand, put back
# (2026-10-17: four logins on two machines).
# Separation waited for a person to type a sudo, so it never happened; the node
# program wrote the pool's real tokens and node.env into their homes. The machine
# daemon's credsep-enforce takes every human fleet login in by itself and leaves a
# CI runner / a plain account alone — and root's old way out, credsep.optional
# naming every login, means nothing (#4675).
drill_cred_existing_unseparated() {
  CAP=30
  local sb="$WORK/existunsep" t0 out rc env
  sep_login "$sb"
  mkdir -p "$sb/node" "$sb/homes/runner" "$sb/homes/svc/.claude/fleet"
  printf 'runner:1999983:%s:%s\n' "$(id -g)" "$sb/homes/runner" >> "$sb/pw"           # a CI runner: no fleet mark
  printf 'svc:1999984:%s:%s:/usr/bin/false\n' "$(id -g)" "$sb/homes/svc" >> "$sb/pw"  # no login shell
  env=$(enf_env "$sb")
  t0=$(now)
  grep -q ccq_BOOT_SECRET "$C/node.env" || { WHY="the rig: alpha's node.env holds no token"; return 1; }
  printf '*\n' > "$sb/node/credsep.optional"; chmod 644 "$sb/node/credsep.optional"
  # shellcheck disable=SC2086
  out=$(env $env HOME="$sb/homes/alpha" python3 -I "$BIN/fleet-credsep.py" machine enforce 2>&1); rc=$?
  SECS=$(since "$t0")
  [ "$rc" = 0 ] || { WHY="machine enforce failed (rc $rc): $(printf '%s' "$out" | tail -4 | tr '\n' ' ')"; return 1; }
  [ -L "$C/node.env" ] && [ -f "$sb/db/alpha/node.env" ] && [ ! -e "$C/accounts/a1.hub/.credentials.json" ] \
    || { WHY="after enforce alpha's node.env / lease are still its own files: $(ls -lR "$C" | head -20 | tr '\n' ' ')"; return 1; }
  python3 -c 'import json,sys; l=json.load(open(sys.argv[1]))["logins"]; sys.exit(0 if l.get("alpha",{}).get("verdict")=="separated" and set(l)=={"alpha"} else 1)' \
    "$sb/node/credsep-enforce.json" 2>/dev/null \
    || { WHY="the status file does not say alpha separated (and nobody else): $(cat "$sb/node/credsep-enforce.json" 2>&1 | tr '\n' ' ')"; return 1; }
  grep -q '"login": "alpha"' "$sb/log/enforce.log" && grep -q '"verdict": "separated"' "$sb/log/enforce.log" \
    || { WHY="no audit line for alpha in enforce.log: $(cat "$sb/log/enforce.log" 2>&1)"; return 1; }
  # shellcheck disable=SC2086
  out=$(env $env python3 -I "$BIN/fleet-credsep.py" machine enforced 2>&1); rc=$?
  [ "$rc" = 0 ] && printf '%s' "$out" | grep -q '^credsep-logins: OK' \
    || { WHY="every fleet login separated, yet the doctor row is not OK (rc $rc): $out"; return 1; }
  grep -q '"credsep-enforce"' "$BIN/fleet-node-supervisor.py" \
    || { WHY="the machine daemon no longer runs credsep-enforce"; return 1; }
  WHAT="没隔离的现有登录：守护的 credsep-enforce 自己把它收进隔离库（node.env、租约都搬走），root 的 credsep.optional 写了 * 也照收；审计一行、状态文件写 separated；CI 账号和不能登录的账号不碰；doctor credsep-logins 行 OK"
}

# #4607: separating a login fails (its live sessions still read the files, or the
# install rolls back). It must be loud — the task fails, the doctor row is red and
# names it — be tried again (with --force once the grace is over, the failed one
# after the retry wait), and meanwhile the hub leases it nothing, admin or not.
drill_cred_enforce_fails_no_lease() {
  CAP=60
  local sb="$WORK/enfail" t0 out rc env gohalf calls
  sep_login "$sb"
  mkdir -p "$sb/node"
  cat > "$sb/fake-run.sh" <<'FR'
#!/bin/bash
printf '%s\n' "$*" >> "$FR_LOG"
echo "preflight: alpha — 2 of its 2 live sessions do not talk to the proxy yet"
exit "${FR_RC:-6}"
FR
  env=$(enf_env "$sb")
  t0=$(now)
  # shellcheck disable=SC2086
  out=$(env $env FR_LOG="$sb/calls" FLEET_CREDSEP_ENFORCE_RUN="bash $sb/fake-run.sh" \
    python3 -I "$BIN/fleet-credsep.py" machine enforce 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'NOT separated: alpha' \
    || { WHY="a refused separation did not fail the task naming alpha (rc $rc): $out"; return 1; }
  # shellcheck disable=SC2086
  out=$(env $env python3 -I "$BIN/fleet-credsep.py" machine enforced 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q '^credsep-logins: FAIL .*NOT separated: alpha' \
    && printf '%s' "$out" | grep -q 'live sessions' \
    || { WHY="the doctor row is not a FAIL naming alpha with the daemon's last word (rc $rc): $out"; return 1; }
  # past the grace: the next try goes on with --force
  # shellcheck disable=SC2086
  env $env FR_LOG="$sb/calls" FR_RC=1 FLEET_CREDSEP_ENFORCE_GRACE=0 FLEET_CREDSEP_ENFORCE_RUN="bash $sb/fake-run.sh" \
    python3 -I "$BIN/fleet-credsep.py" machine enforce >/dev/null 2>&1
  # a failed (rolled-back) one waits the retry: no third call
  # shellcheck disable=SC2086
  env $env FR_LOG="$sb/calls" FLEET_CREDSEP_ENFORCE_RUN="bash $sb/fake-run.sh" \
    python3 -I "$BIN/fleet-credsep.py" machine enforce >/dev/null 2>&1
  calls=$(cat "$sb/calls")
  [ "$(printf '%s\n' "$calls" | wc -l | tr -d ' ')" = 2 ] && printf '%s\n' "$calls" | sed -n 2p | grep -q -- '--force' \
    || { WHY="tries were not refused → --force past the grace → wait after a failure: $(printf '%s' "$calls" | tr '\n' '|')"; return 1; }
  [ "$(grep -c '"login": "alpha"' "$sb/log/enforce.log")" = 2 ] \
    || { WHY="the audit does not carry each try: $(cat "$sb/log/enforce.log" 2>&1)"; return 1; }
  # the login's own row is red too
  # shellcheck disable=SC2086
  out=$(env $env HOME="$sb/homes/alpha" python3 -I "$BIN/fleet-credsep.py" check --conf-dir "$C" 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q '^credsep: FAIL — this login is not separated' \
    || { WHY="an unseparated node login's check is not FAIL (rc $rc): $out"; return 1; }
  # the hub's half: no lease to an unseparated login, an admin's too
  gohalf="入口一半：没有 go 工具链 — Go 门（tokenledger.yml）跑 TestLeaseCredsepMandatory"
  grep -q 'func TestLeaseCredsepMandatory(' "$ROOT/tokenledger/hub/api/fleet_credsep_test.go" 2>/dev/null \
    || { WHY="the hub half's TestLeaseCredsepMandatory is gone"; return 1; }
  go_half '^TestLeaseCredsepMandatory' ./hub/api; case $? in 0) gohalf="入口一半：go test TestLeaseCredsepMandatory ok（管理员没隔离也拒发）" ;; 1) return 1 ;; esac
  SECS=$(since "$t0")
  WHAT="补隔离失败：任务失败并点名、doctor credsep-logins 与本登录 credsep 都是 FAIL；拒了的过宽限期带 --force 再试，失败的等重试间隔；$gohalf"
}

# ---- cred-central-failover-pin (#3554): a person's own pod (render.py
# --cred-central) has no credsep.json and nothing leased into it — the hub's
# central proxy picks — but FLEET_FAILOVER=1 (the hub pool's default) still ran
# the planner, which found no subscription on the pod and refused every new
# session: «accounts · all capped · login needed: codex/ no_credentials». A moved
# person's pod could open nothing. Leg J launches Claude and Codex the
# pod's way (central URL, CCQUOTA_FLEET_CREDS=0, no accounts) under failover.
drill_cred_central_failover_pin() {
  CAP=60; local t0 out
  t0=$(now)
  out=$(bash "$BIN/session-cred-selftest.sh" 2>&1)
  printf '%s\n' "$out" | grep -q '^PASS J: central + failover (Codex) — no planner, no local pin$' \
    && printf '%s\n' "$out" | grep -q '^PASS J: central + failover (Claude) — no planner$' \
    || { WHY="session-cred-selftest leg J: $(printf '%s\n' "$out" | grep -m 3 -E '^FAIL|J:' | tr '\n' '|')"; return 1; }
  SECS=$(since "$t0")
  WHAT="个人 pod 走中心代理时在 FLEET_FAILOVER=1 下开 Claude / Codex：不跑换号规划、不钉本地 profile，直接经代理铸凭据"
}

# ---- cred-pool-delete-stale-proxy (#3744): on 2026-10-12 the hub deleted a dead
# pool subscription, but one login's own copy stayed — a lease only ever ADDED, and a
# deleted account is simply absent from the next lease, never in Withdrawn — so the
# proxy kept picking it and six sessions stopped at «OAuth token revoked · Please
# run /login». Leg V of fleet-cred-shared-selftest drives the real shared proxy: the
# agent's `prune` (its whole lease) takes the account out of that login at once and
# its sessions move, and a 401 on a picked account runs the same request on the next
# one. (The agent's half — pruneCreds, the hub's TypeCreds push — is Go:
# TestCredCyclePrunesWhatTheHubDropped, TestCredKickCutsTheWait,
# TestCredsPushOnDeletePauseRevoke.)
drill_cred_pool_delete_stale_proxy() {
  CAP=90; local t0
  t0=$(now)
  grep -q '"op": "prune"\|op == "prune"' "$BIN/fleet-cred-proxy.py" || { WHY="the proxy has no prune op"; return 1; }
  suite_holds fleet-cred-shared-selftest.sh 'answered 401: the same request ran on the other account' \
    'pass "V2 prune: ' 'pass "V2 main paused: a new session is picked onto pool1' || return 1
  SECS=$(since "$t0")
  WHAT="hub 删掉的订阅：agent 把整份 lease 交给代理 prune，它立刻从这个登录里消失、会话换号；正在用它的会话遇到 401 同一个请求改走下一个账号，不报给会话；暂停的账号不再接新会话（fleet-cred-shared-selftest.sh 的 V 段真跑，这里按名守住）"
}

# ---- cred-per-login-proxy-left (#3744, #4674): a machine runs ONE credential
# proxy — the shared one, every login its tenant; a person's pod runs the same
# `serve --shared` as its login. Anything else is a proxy left from the per-login
# road (#4674 deleted it): a login's own separated proxy (the role account's
# `serve`), a login's unseparated `serve`, a pod's old `serve --parent-watch` —
# each its own copy of the subscriptions, one the hub deleted stays there.
# `machine proxies` (the doctor's credproxy row) reads the process table: any such
# proxy is a FAIL naming it — with a shared proxy or without one, on a pod too; a
# worktree's / a sandbox's test copy is nobody's proxy; a client computer (not a
# host) running `fleet run`'s central-only proxy is INFO.
drill_cred_per_login_proxy_left() {
  CAP=10
  local sb="$WORK/perloginproxy" t0 out rc lib env
  mkdir -p "$sb/run/alice" "$sb/run/.shared" "$sb/db" "$sb/node"
  lib="$sb/lib dir"
  printf '435\n' > "$sb/run/alice/pid"
  printf '{"shared": true, "logins": ["carol"]}\n' > "$sb/db/.shared.json"
  {
    printf '47283 _fleetcred /usr/bin/python3 -I %s/fleet-cred-proxy.py serve --shared /var/db/fleet-cred/.shared/tenants.json\n' "$lib"
    printf '435 _fleetcred /usr/bin/python3 -I %s/fleet-cred-proxy.py serve\n' "$lib"
    printf '62916 alice /usr/bin/python3 -I /home/alice/projects/repo-issue-1/bin/fleet-cred-proxy.py serve\n'
  } > "$sb/ps"
  env="FLEET_CREDSEP_ROOT_BASE=$sb/db FLEET_CREDSEP_RUN_BASE=$sb/run FLEET_NODE_STATE=$sb/node FLEET_CREDSEP_PS=$sb/ps"
  t0=$(now)
  # shellcheck disable=SC2086
  out=$(env $env FLEET_CREDSEP_LIB="$lib" python3 -I "$BIN/fleet-credsep.py" machine proxies 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q '^credproxy: FAIL — 1 credential proxy besides the machine.s one: own proxy of alice (pid 435' \
    && ! printf '%s' "$out" | grep -q 62916 \
    || { WHY="a login's own proxy beside the shared one is not a FAIL naming it (rc $rc): $out"; return 1; }
  grep -q 'machine proxies' "$BIN/fleet-doctor.sh" || { WHY="the doctor reads no credproxy row"; return 1; }
  sed -i.bak '/^435 /d' "$sb/ps"
  # shellcheck disable=SC2086
  out=$(env $env FLEET_CREDSEP_LIB="$lib" python3 -I "$BIN/fleet-credsep.py" machine proxies 2>&1); rc=$?
  [ "$rc" = 0 ] && printf '%s' "$out" | grep -q '^credproxy: OK — one proxy on this machine: the machine.s (pid 47283' \
    || { WHY="the shared proxy alone is not OK (rc $rc): $out"; return 1; }
  # no shared proxy, nothing managed: two logins' per-login proxies are no longer «just INFO»
  rm -f "$sb/db/.shared.json"
  printf '9 alice /usr/bin/python3 -I /home/alice/.claude/fleet/bin/fleet-cred-proxy.py serve --parent-watch\n10 bob /usr/bin/python3 -I /home/bob/.claude/fleet/bin/fleet-cred-proxy.py serve\n' > "$sb/ps"
  # shellcheck disable=SC2086
  out=$(env $env FLEET_CREDSEP_LIB="$lib" python3 -I "$BIN/fleet-credsep.py" machine proxies 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q '^credproxy: FAIL — 2 credential proxies besides the machine.s one: per-login proxy of alice (pid 9' \
    || { WHY="per-login proxies on a machine with no shared proxy are not a FAIL (rc $rc): $out"; return 1; }
  # a person's pod: its login's old per-login proxy is a FAIL; the pod's `serve --shared` is OK
  printf '9 alice /usr/bin/python3 -I /home/alice/.claude/fleet/bin/fleet-cred-proxy.py serve --parent-watch\n' > "$sb/ps"
  # shellcheck disable=SC2086
  out=$(env $env FLEET_NODE_PROFILE=user-pod python3 -I "$BIN/fleet-credsep.py" machine proxies 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q '^credproxy: FAIL — 1 credential proxy besides the machine.s one: per-login proxy of alice (pid 9' \
    || { WHY="a pod's per-login proxy is not a FAIL (rc $rc): $out"; return 1; }
  printf '9 alice /usr/bin/python3 -I /home/alice/.claude/fleet/bin/fleet-cred-proxy.py serve --shared /home/alice/.config/claude-fleet/cred-proxy/machine.json\n' > "$sb/ps"
  # shellcheck disable=SC2086
  out=$(env $env FLEET_NODE_PROFILE=user-pod python3 -I "$BIN/fleet-credsep.py" machine proxies 2>&1); rc=$?
  [ "$rc" = 0 ] && printf '%s' "$out" | grep -q '^credproxy: OK — one proxy on this machine' \
    || { WHY="a pod's machine-mode proxy is not OK (rc $rc): $out"; return 1; }
  # a client computer (not a host): `fleet run`'s central-only proxy is INFO
  printf '9 alice /usr/bin/python3 -I /home/alice/.claude/fleet/bin/fleet-cred-proxy.py serve\n' > "$sb/ps"
  # shellcheck disable=SC2086
  out=$(env $env FLEET_CREDSEP_HOST=0 python3 -I "$BIN/fleet-credsep.py" machine proxies 2>&1); rc=$?
  SECS=$(since "$t0")
  [ "$rc" = 0 ] && printf '%s' "$out" | grep -q '^credproxy: INFO — a client computer' \
    || { WHY="a client computer's fleet run proxy is not INFO (rc $rc): $out"; return 1; }
  WHAT="整机代理之外还跑着按登录的代理（登录自己的隔离代理、未隔离的 serve、pod 的旧 serve）：有没有整机代理、在不在 pod 上都 FAIL 点名；只剩整机那一个转 OK；工作区里的测试副本不算；客户端电脑上 fleet run 的代理只是 INFO"
}

# ---- cred-central-trusted-pod (#4290): a person's pod (node.env
# CCQUOTA_FLEET_CREDS=0, FLEET_CRED_CENTRAL_URL) whose principal the hub's credsep
# gate does not hold (not a role=user person — the China drill login) got the
# hub's plain «trusted»; the proxy's router then took direct, no relay was
# configured, and the pod holds no credential file: every Codex turn ended
# «403 cred-proxy: no upstream credential for account default». The China
# real-user probe sat at codex:entry for 300 s. Leg D2 drives the real proxy with
# the hub saying trusted and the pod's node.env.
drill_cred_central_trusted_pod() {
  CAP=180; local t0
  t0=$(now)
  suite_holds fleet-cred-proxy-selftest.sh 'pass "D2 trusted pod with nothing leased in' || return 1
  SECS=$(since "$t0")
  WHAT="个人 pod（不租凭据、指名中心代理）被入口判可信：代理仍走 central、不读凭据文件；租凭据的登录照旧不走 central（fleet-cred-proxy-selftest.sh 的 D2 真跑，这里按名守住）"
}

# ---- mac-central-leaks-direct (M2 of #5928): the operator put a trusted Mac on
# the central route (the hub's fleet.cred_route.<machine>=central, which leases it
# its GitHub row only). If its proxy still went direct or by the relay — from the
# trust alone, a reachable probe, an old session's local credential — a session
# would either use a subscription copy the lease is about to prune, or fail on a
# missing file. Leg D3 drives the real proxy with the hub saying trusted +
# cred_route=central: central only, no credential file read; the key gone →
# direct again. Leg D4: a pre-switch session goes on central with a hub pass the
# proxy minted for it once (no reopen), on direct after a rollback; a forged /
# expired / revoked credential gets no mint; a failing mint is the old 403.
drill_mac_central_leaks_direct() {
  CAP=180; local t0
  t0=$(now)
  suite_holds fleet-cred-proxy-selftest.sh 'pass "D3 trusted + cred_route=central' \
    'pass "D3 the lease hand-off (prune) read the route' 'pass "D3 the switch window' \
    'pass "D4 a session from before the switch goes on central' 'pass "D4 a forged, an expired or a revoked' \
    'pass "D4 the mint failing' 'pass "D4 after a rollback to direct' || return 1
  suite_holds fleet-cred-shared-selftest.sh 'pass "W route --refresh from alpha' 'pass "W beta'"'"'s lease hand-off' || return 1
  SECS=$(since "$t0")
  WHAT="可信机器被入口设 cred_route=central：代理只走 central，不走 direct / relay、不读凭据文件；租约交接（prune）先读路由、订阅删掉的窗口里不走本机；切换前的会话由代理按 mint 的同一条路代铸一次 hub 通行证、照常走 central（不再 403 重开），回滚后照常走本机凭据；伪造 / 过期 / 吊销的 fcp1. 不代铸，代铸失败仍是原来的 403；route --refresh 读全机每个登录；去掉设置回到 direct（fleet-cred-proxy-selftest.sh 的 D3 + D4 与 fleet-cred-shared-selftest.sh 的 W 真跑，这里按名守住）"
}

# ---- credsep-warn-cuts-creds (#4623): 2026-10-17, a separated login on one Mac WAS
# separated, but a stray FLEET_HUB_URL in its own fleet.conf made `check` print a
# WARN and exit 1; the agent read that 1 as «not», the hub (#4607: every login
# gated) leased it nothing, and its seven sessions each got a permanent 403
# «no usable route». A warning is not «not separated»: check exits 4 for a
# separated login that warns and 1 only when credentials are readable; the agent
# keys «not» on 1 alone; a deny names the router's trust reason.
drill_credsep_warn_cuts_creds() {
  CAP=60
  local sb="$WORK/sepwarn" t0 out rc me run gohalf; me=$(id -un)
  sep_self "$sb" "$(printf 'CCQUOTA_HUB_URL=http://127.0.0.1:1\nCCQUOTA_TOKEN=ccq_WARN_SECRET\n')" || return 1
  run=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["run"])' "$C/credsep.json")
  mkdir -p "$run"; echo 18999 > "$run/port"
  printf 'FLEET_HUB_URL %s/fleet.conf\n' "$C" > "$run/ignored.$me"
  t0=$(now)
  # shellcheck disable=SC2086
  out=$(chmod 000 "$R"; env $SEPENV FLEET_CRED_SEPARATE=1 python3 -I "$BIN/fleet-credsep.py" check --conf-dir "$C" 2>&1); rc=$?; chmod 700 "$R"
  [ "$rc" = 4 ] && printf '%s' "$out" | grep -q '^credsep: WARN — the proxy ignored FLEET_HUB_URL' \
    || { WHY="a separated login whose proxy ignored a line did not answer «separated, warns» (exit 4; rc $rc): $out"; return 1; }
  # a real separation failure (the store readable) stays exit 1 — the hub's «not»
  # shellcheck disable=SC2086
  out=$(env $SEPENV FLEET_CRED_SEPARATE=1 python3 -I "$BIN/fleet-credsep.py" check --conf-dir "$C" 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'CAN read' \
    || { WHY="a readable store is not exit 1 (rc $rc): $out"; return 1; }
  # the proxy's deny names why it has no route
  grep -q 'why="no usable route — trust %s' "$BIN/fleet-cred-proxy.py" \
    || { WHY="fleet-cred-proxy.py's deny does not carry the trust reason"; return 1; }
  # the agent's half: check exit 4 → separated, 1 → not
  gohalf="代理一半：没有 go 工具链 — Go 门（tokenledger.yml）跑 TestCredsepJudge"
  grep -q '"separated, check warns", true, 0, 4, control.CredsepSeparated' "$ROOT/tokenledger/agent/node_credsep_test.go" 2>/dev/null \
    || { WHY="TestCredsepJudge no longer pins «warns ⇒ separated»"; return 1; }
  go_half '^TestCredsepJudge$' github.com/verkyyi/claude-fleet/tokenledger/agent; case $? in 0) gohalf="代理一半：go test TestCredsepJudge ok（警告仍算已隔离）" ;; 1) return 1 ;; esac
  SECS=$(since "$t0")
  WHAT="已隔离登录 check 出 WARN（代理忽略了自己 fleet.conf 的 FLEET_HUB_URL）：退出 4 = 已隔离带警告，代理仍报 separated、入口照发；库可读才是 1；deny 写明 trust 原因；$gohalf"
}

# #4622: after #4615 the hub's gate item 7 (cred-ttl) counted 11 logins as not
# separated — client computers, the logins in cluster pods, root / _fleetadmin and
# a deleted user among them: none of them is ever leased pool credentials, so the
# count said nothing anyone could act on. It counts leaseServes' logins only.
# ---- cred-sep-home-leak (#4643): 2026-10-09 an agent started without the credential
# store leased a real Claude token back into a SEPARATED login's
# accounts/<l>.hub/.credentials.json; `check` WARNed, credsep-enforce saw a store and
# wrote «separated», and the token sat readable in the home for a week. Now the
# daemon's next pass moves it into the store (audited, no value logged), the login's
# check is clean again, and no agent writes a subscription credential into any
# home at all — no store, nothing written, separated or not (the Go half, #4675).
drill_cred_sep_home_leak() {
  CAP=90
  local sb="$WORK/homeleak" t0 out rc env gohalf
  sep_login "$sb"
  mkdir -p "$sb/node"
  env=$(enf_env "$sb")
  t0=$(now)
  # shellcheck disable=SC2086
  out=$(env $env HOME="$sb/homes/alpha" python3 -I "$BIN/fleet-credsep.py" machine enforce 2>&1); rc=$?
  [ "$rc" = 0 ] && [ ! -e "$C/accounts/a1.hub/.credentials.json" ] \
    || { WHY="the rig: alpha did not get separated (rc $rc): $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"; return 1; }
  # the leak: a lease back at the login path, one the store already has, one it lacks
  mkdir -p "$C/accounts/icloud.hub" "$C/accounts/a1.hub"
  printf '{"claudeAiOauth":{"accessToken":"sk-ant-oat01-LEAKED","refreshToken":null}}' > "$C/accounts/icloud.hub/.credentials.json"
  printf '{"claudeAiOauth":{"accessToken":"sk-ant-oat01-LEAK2","refreshToken":null}}' > "$C/accounts/a1.hub/.credentials.json"
  # shellcheck disable=SC2086
  out=$(chmod 000 "$sb/db/alpha"; env $env HOME="$sb/homes/alpha" python3 -I "$BIN/fleet-credsep.py" check --conf-dir "$C" 2>&1); rc=$?; chmod 700 "$sb/db/alpha"
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'credentials are back at login paths' \
    || { WHY="the rig: a leaked lease does not make check say so (rc $rc): $out"; return 1; }
  # shellcheck disable=SC2086
  out=$(env $env HOME="$sb/homes/alpha" python3 -I "$BIN/fleet-credsep.py" machine enforce 2>&1); rc=$?
  SECS=$(since "$t0")
  [ ! -e "$C/accounts/icloud.hub/.credentials.json" ] && [ ! -e "$C/accounts/a1.hub/.credentials.json" ] \
    || { WHY="a separated login's leaked leases are still in its home after enforce (rc $rc): $(printf '%s' "$out" | tail -4 | tr '\n' ' ')"; return 1; }
  grep -q LEAKED "$sb/db/alpha/accounts/icloud.hub/.credentials.json" 2>/dev/null \
    || { WHY="the leaked icloud lease did not land in the store's accounts/icloud.hub"; return 1; }
  grep -rqs LEAK2 "$sb/db/alpha/backup/" && grep -q BOOT "$sb/db/alpha/accounts/a1.hub/.credentials.json" \
    || { WHY="the store's own a1 lease was not kept with the home copy set aside in backup/"; return 1; }
  [ "$rc" = 0 ] || { WHY="enforce after moving every leftover is not 0 (rc $rc): $out"; return 1; }
  grep -q '"action": "leftovers into the store"' "$sb/log/enforce.log" && grep -q '"verdict": "moved"' "$sb/log/enforce.log" \
    || { WHY="no audit line for the leftovers moved: $(tail -2 "$sb/log/enforce.log" 2>&1)"; return 1; }
  ! grep -q 'LEAK' "$sb/log/enforce.log" || { WHY="a token value reached enforce.log"; return 1; }
  # shellcheck disable=SC2086
  out=$(chmod 000 "$sb/db/alpha"; env $env HOME="$sb/homes/alpha" python3 -I "$BIN/fleet-credsep.py" check --conf-dir "$C" 2>&1); rc=$?; chmod 700 "$sb/db/alpha"
  printf '%s' "$out" | grep -q 'back at login paths' && { WHY="check still sees credentials at login paths: $out"; return 1; }
  [ "$rc" != 1 ] || { WHY="after the sweep check still says «not separated» (rc 1): $out"; return 1; }
  # a link the login planted is never followed
  ln -s "$sb/pw" "$C/accounts/icloud.hub/.credentials.json"
  # shellcheck disable=SC2086
  out=$(env $env HOME="$sb/homes/alpha" python3 -I "$BIN/fleet-credsep.py" machine enforce 2>&1); rc=$?
  [ -L "$C/accounts/icloud.hub/.credentials.json" ] && [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'not followed' \
    || { WHY="a planted link was followed or not named (rc $rc): $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"; return 1; }
  rm -f "$C/accounts/icloud.hub/.credentials.json"
  gohalf="agent 一半：没有 go 工具链 — Go 门（tokenledger.yml）跑 TestNoStoreWritesNothingHome"
  grep -q 'func TestNoStoreWritesNothingHome(' "$ROOT/tokenledger/agent/node_credstore_test.go" 2>/dev/null \
    || { WHY="the agent half's TestNoStoreWritesNothingHome is gone"; return 1; }
  go_half '^TestNoStoreWritesNothingHome$' github.com/verkyyi/claude-fleet/tokenledger/agent; case $? in
    0) gohalf="agent 一半：go test ok（没有凭据库就一份订阅凭据也不写进任何家，报 no_store）" ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
  WHAT="已隔离登录的家里又出现池凭据：credsep-enforce 下一轮搬进隔离库（库里已有的留着、家里那份进 backup/），审计一行不带值，check 回到干净；登录放的软链不跟、点名；$gohalf"
}

drill_cred_gate_counts_unleased() {
  CAP=90
  local t0 out rc
  t0=$(now)
  grep -q 'func (s \*Server) leaseServes(' "$ROOT/tokenledger/hub/api/fleet_creds.go" 2>/dev/null \
    && grep -q 's.leaseServes(n)' "$ROOT/tokenledger/hub/api/fleet_gate.go" 2>/dev/null \
    || { WHY="the gate's cred-ttl item no longer asks leaseServes"; return 1; }
  grep -q 'func TestGateCredsepCountsOnlyLeasedLogins(' "$ROOT/tokenledger/hub/api/fleet_credsep_test.go" 2>/dev/null \
    || { WHY="TestGateCredsepCountsOnlyLeasedLogins is gone"; return 1; }
  WHAT="门禁 cred-ttl 只数会被发池凭据的登录（客户端、pod、系统账号、已删用户不算）：没有 go 工具链 — Go 门（tokenledger.yml）跑 TestGateCredsepCountsOnlyLeasedLogins"
  go_half '^TestGateCredsepCountsOnlyLeasedLogins$' ./hub/api; case $? in
    0) WHAT="门禁 cred-ttl 只数会被发池凭据的登录：客户端、集群 pod 的登录、root / _fleetadmin、已删用户都不算（go test ok）" ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# ---- cred-sep-run-node-env (2026-12-23, a separated macOS node): `fleet run`
# signs its session's worker assertion with the node token's sha256, and read the
# token from node.env itself — the store's file on a separated login, not its to
# read — so every `fleet run claude|codex` there stopped at «this computer has no
# node token (node.env) — run `fleet login`», with the token in the store all
# along. fleet-run-selftest.sh legs H + I drive the real fleet-run.sh with
# node.env a link it cannot follow: the proxy's `node-hash` signs (the same
# assertion, the same client fleet, the hash in no argv), no answer / no sha256
# refuses in a sentence of its own, and a computer that is neither a node nor
# separated gets the refusal it always got.
drill_cred_sep_run_node_env() {
  CAP=10; local t0
  t0=$(now)
  grep -q 'python3 -I "$BIN/fleet-run-assert.py"' "$BIN/fleet-run.sh" \
    && grep -q '"fleet-cred-proxy.sh"), "node-hash"\]' "$BIN/fleet-run-assert.py" \
    || { WHY="fleet-run.sh (its fleet-run-assert.py) does not ask the proxy for node-hash: a separated login has no key to sign with"; return 1; }
  suite_holds fleet-run-selftest.sh "H: separated — the assertion is not signed with the proxy's hash" \
    'H: separated, the proxy said [$bad] — must exit 1, mint nothing, run nothing' \
    'I: the refusal changed' 'I: not separated, yet the proxy was asked for the hash' || return 1
  SECS=$(since "$t0")
  WHAT="已隔离登录跑 fleet run：读不到 node.env 时向凭据代理要节点令牌的 sha256（node-hash）来签 assertion、算 client fleet，哈希不上 argv；代理不答或答的不是哈希就拒；没隔离也没令牌的电脑报错不变（fleet-run-selftest.sh 的 H、I 段真跑，这里按名守住）"
}

# ---- cred-pool-run-central (2026-12-23, a managed macOS login routed central): a
# person's own `claude` typed at the login's shell (shell/fleet-pool.zsh →
# bin/fleet-pool-run.sh) mints its session credential with no worker assertion —
# a launcher's session carries one, a shell has none — and the central route
# borrows its hub pass with one: `fleet-session-cred.sh mint` died «central route:
# this session has no worker assertion», the runner said 「共享订阅这次没接上」 and
# the plain program answered "Not logged in". fleet-pool-run-selftest.sh drives
# the real runner against a mint that plays the central route (it refuses without
# an assertion, in the real one's words): the assertion bin/fleet-run-assert.py
# signs — the one bin/fleet-run.sh hands its own mint — verifies with the node
# token's sha256 or, separated, the proxy's node-hash; it is in no argv, nothing
# the runner says and not the agent's environment; every pass-through leaves
# before it is built; no key to sign with is the old road, word for word.
drill_cred_pool_run_central() {
  CAP=10; local t0
  t0=$(now)
  # the mint is bin/fleet-pool-lib.sh's (shared with bin/fleet-pool-launch.sh): the
  # runner asks it, and it is where the assertion is signed and handed over
  grep -q 'fleet_pool_mint "$SC" $$ session' "$BIN/fleet-pool-run.sh" \
    && grep -q 'python3 -I "$BIN/fleet-run-assert.py"' "$BIN/fleet-pool-lib.sh" \
    && grep -q 'export FLEET_WORKER_ASSERT="$_fp_wa"' "$BIN/fleet-pool-lib.sh" \
    || { WHY="fleet-pool-run.sh mints with no worker assertion (fleet-pool-lib.sh's fleet_pool_mint not asked, fleet-run-assert.py not asked, or its answer not handed to the mint): the central route gives a shell no pass"; return 1; }
  grep -q 'python3 -I "$BIN/fleet-run-assert.py"' "$BIN/fleet-run.sh" \
    || { WHY="fleet-run.sh signs an assertion of its own again: two copies of the client-fleet assertion to keep alike"; return 1; }
  suite_holds fleet-pool-run-selftest.sh central-claude-wired central-assert-verifies central-codex-assert-verifies \
    separated-assert-verifies separated-asks-node-hash 'nowhere central-secret' 'nowhere separated-secret' \
    passthrough-off-file own-cred-mint-as-before own-assert-kept \
    'fell_back "separated-no-hash[$bad]"' 'fell_back no-node-token' 'fell_back helper-missing' || return 1
  SECS=$(since "$t0")
  WHAT="托管登录的 shell 里敲 claude / codex 走 central 路线：mint 之前由 fleet-run-assert.py（fleet run 用的同一段）签一张 worker assertion，只经环境变量交给 mint，不上 argv、不进 Agent 环境；隔离登录用凭据代理给的 node-hash；直通的几种情况不签；签不出来就和以前一样（fleet-pool-run-selftest.sh 真跑，这里按名守住）"
}

# ---- cred-pool-bg-no-pass (2026-12-23, a managed login's shell): Claude Code's
# background sessions (`claude --bg`, `claude agents`, the agent view) are hosted
# by a background service Claude Code starts from its own binary, detached, which
# outlives the `claude` that started it — so the pass bin/fleet-pool-run.sh minted
# for that command never reaches them («Not logged in»), or reaches them and is
# revoked when the command exits (401). bin/fleet-pool-launch.sh is the launcher
# Claude Code runs every such process through (CLAUDE_CODE_PROCESS_WRAPPER, set by
# fleet-install-apply.sh's conf pass for a managed login with FLEET_POOL_LAUNCH=1):
# each process mints a pass of its own, held by its own pid, and execs unchanged.
# fleet-pool-launch-selftest.sh drives the real launcher, the real
# fleet-hooks-merge.py wrapper and the real conf pass; this drill holds the legs
# that carry the failure by name, and the three joints in the code.
drill_cred_pool_bg_no_pass() {
  CAP=10; local t0
  t0=$(now)
  [ "$(grep -v '^[[:space:]]*$' "$BIN/fleet-pool-launch.sh" | tail -1)" = 'exec "$@"' ] \
    || { WHY="fleet-pool-launch.sh no longer ends in exec \"\$@\": Claude Code refuses to start a process whose launcher does not hand over"; return 1; }
  grep -q 'fleet_pool_mint "$@"' "$BIN/fleet-pool-launch.sh" \
    && grep -q '"$_fpl_sc" "$$" own claude' "$BIN/fleet-pool-launch.sh" \
    && grep -q 'FLEET_SESSION_WRAP=$_fp_wrap exec bash "$_fp_sc" mint' "$BIN/fleet-pool-lib.sh" \
    || { WHY="fleet-pool-launch.sh does not mint a pass held by the process itself with an assertion of its own (fleet-pool-lib.sh's fleet_pool_mint, FLEET_SESSION_WRAP = its pid, own): a background session is not logged in, or loses its pass with the session that started the service"; return 1; }
  grep -q '_wl="$HOME/.claude/fleet/bin/fleet-pool-launch.sh"' "$BIN/fleet-install-apply.sh" \
    && grep -q 'fleet-hooks-merge.py" wrapper --settings "$_ws" --state "$_wt" --launcher "$_wl"' "$BIN/fleet-install-apply.sh" \
    || { WHY="fleet-install-apply.sh's conf pass no longer names the launcher by the login's stable path in the user settings: a release moves the versioned path away and Claude Code refuses to start its processes"; return 1; }
  grep -qxF 'bin/fleet-pool-launch.sh' "$BIN/../conf/home-inputs.list" \
    || { WHY="conf/home-inputs.list no longer lists bin/fleet-pool-launch.sh: a release that changes it does not re-run a login's apply"; return 1; }
  suite_holds fleet-pool-launch-selftest.sh mint-holder-is-the-process wiring-same-as-runner \
    reexec-one-mint marker-of-another-mints 'pty-host-no-mint[$a]' 'passthrough[${kv%%=*} ${t%%.*}]' \
    'service-mints-its-own[${kv%%=*}]' service-and-child-two-mints service-child-own-pass \
    'contract road-mint' 'contract road-failed' ends-in-exec \
    'timed hang-default-budget' hang-mint-child-killed 'timed keeper-hang-bounded' linger-not-waited-for \
    'failed mint-refused' 'failed proxy-down' 'failed answer-garbage' \
    central-assert-verifies own-assertion-in-a-session 'nowhere central-assertion' \
    'own-not-overwritten[$own]' 'own-not-removed[$own]' 'odd-path-one-token[$odd]' \
    default-off-writes-nothing on-stable-path pool-off-removed switch-off-removed released-removed own-on-kept || return 1
  SECS=$(since "$t0")
  WHAT="托管登录 shell 里 Claude Code 的后台会话（后台服务和它起的每个进程）经 fleet-pool-launch.sh 各拿一张以自己 pid 为持有者的会话凭据：自己重新 exec 不重拿、终端宿主不拿、fleet 会话自己的进程不动、后台服务一定自己拿；mint 失败或超时照原样 exec 并留一行；argv / 目录 / stdin / 环境原样；settings.json 的键默认不写、开关开了才写稳定路径、关了/放开/不托管就拿掉、本人自己的值不动（fleet-pool-launch-selftest.sh 真跑，这里按名守住）"
}

# ---- cred-pool-ssh-command (2026-12-24, a managed login): `ssh <login>@<node>
# 'claude -p hi'` said `zsh:1: command not found: claude` — and `codex`, and
# `fleet` — while the same words typed after logging in work. At the login's shell
# they are functions (~/.zshrc → shell/fleet-pool.zsh → bin/fleet-pool-run.sh ·
# bin/fleet); a command arrives at the entry port's ForceCommand, bin/fleet-entry.sh,
# whose command road ends in `exec "$SHELL" -c "$CMD"`: a non-interactive shell that
# reads no rc file and has sshd's own PATH, so neither the functions nor the
# programs' directory. Scripts, an editor's remote and every `ssh host claude …`
# one-liner could not use the agents on a managed login.
# The entry puts the release's bin/pool-shim first on a person's command's PATH —
# three small programs that run the runner under the word's name — and on no other
# road; the runner never takes a shim for the program, takes the directory off PATH
# for what it runs, and finds the program off a bare PATH where the launchers look.
# The exported PATH alone was not enough (the same day, two managed Macs of three):
# zsh reads ~/.zshenv for `zsh -c`, and the line there that leads PATH with
# ~/.local/bin put the plain programs ahead of the shims — `claude` found, «Not
# logged in». So the entry also heads the command with one line's worth of sh that
# puts the directory first again after the shell's startup files, for a shell that
# reads sh, and unsets its own variable.
# fleet-entry-pool-selftest.sh drives the real entry, shims and runner under every
# shell there is; fleet-pool-run-selftest.sh the runner's half. This drill holds
# the joints in the code and the legs that carry the failure, by name.
drill_cred_pool_ssh_command() {
  CAP=10; local t0 t
  t0=$(now)
  # shellcheck disable=SC2016  # the entry's own words
  [ "$(grep -A 1 '^  pool_road$' "$BIN/fleet-entry.sh" | tail -n 1)" = '  exec "$SH" -c "$POOL_PRE$CMD"' ] \
    && grep -q '^  PATH="\$d:\$PATH"$' "$BIN/fleet-entry.sh" \
    && grep -q 'd="\${0%/\*}/pool-shim"' "$BIN/fleet-entry.sh" \
    || { WHY="fleet-entry.sh no longer puts bin/pool-shim first on a person's command's PATH (pool_road on the command road): claude / codex / fleet given as an ssh command are command not found on a managed login"; return 1; }
  # shellcheck disable=SC2016  # the entry's own words
  grep -qF '    */sftp-server|*/sftp-server\ *|internal-sftp|internal-sftp\ *|*fleet-remote-view.sh*) return 0 ;;' "$BIN/fleet-entry.sh" \
    && grep -qF '    *.claude/fleet/bin/*|*"${0%/*}/"*|*'"'"'FLEET_NO_VIEW=1 exec '"'"'*) return 0 ;;' "$BIN/fleet-entry.sh" \
    || { WHY="fleet-entry.sh puts the shims on a road that is not a person's command (the 看台 as a command, the fleet's own programs called by path, the login shell asked for): those must run with the PATH they always had"; return 1; }
  # shellcheck disable=SC2016  # the entry's own words
  grep -qF '      POOL_PRE='"'"'case "$PATH" in ""|"$FLEET_ENTRY_SHIM"|"$FLEET_ENTRY_SHIM":*) ;; *) PATH="$FLEET_ENTRY_SHIM:$PATH"; export PATH ;; esac; unset FLEET_ENTRY_SHIM; '"'"' ;;' "$BIN/fleet-entry.sh" \
    && grep -q '^      export FLEET_ENTRY_SHIM="\$d"$' "$BIN/fleet-entry.sh" \
    || { WHY="fleet-entry.sh no longer puts bin/pool-shim first again inside the command, after the shell's startup files (POOL_PRE): a ~/.zshenv or \$BASH_ENV that leads PATH with ~/.local/bin — the usual line on a managed Mac — puts the plain programs ahead of the shims, and claude in an ssh command answers «Not logged in»"; return 1; }
  for t in claude codex fleet; do
    [ -x "$BIN/pool-shim/$t" ] && grep -qF "/../fleet-pool-run.sh\" $t \"\$@\"" "$BIN/pool-shim/$t" \
      || { WHY="bin/pool-shim/$t is gone, not executable, or no longer runs fleet-pool-run.sh as $t: the word is command not found (or not on the shared subscription) in an ssh command"; return 1; }
  done
  # shellcheck disable=SC2016  # the runner's own words
  grep -qF 'if [ -n "$d" ] && [ -n "$_shim" ] && [ "$d" -ef "$_shim" ]; then _cut=1; continue; fi' "$BIN/fleet-pool-run.sh" \
    && grep -qF '[ "$_cut" = 0 ] || PATH="${_path#:}"' "$BIN/fleet-pool-run.sh" \
    || { WHY="fleet-pool-run.sh no longer skips the command road's shims by identity and takes them off PATH: a shim is taken for the program (an exec loop), or stays on the PATH of everything the agent starts"; return 1; }
  # shellcheck disable=SC2016
  grep -qF 'for d in ${FLEET_TOOL_DIRS:-${HOME:-/nonexistent}/.local/bin /opt/homebrew/bin /usr/local/bin}; do' "$BIN/fleet-pool-run.sh" \
    || { WHY="fleet-pool-run.sh no longer looks for the program where the launchers look after PATH: an ssh command's PATH is sshd's own, so the word is found and then «no claude on PATH»"; return 1; }
  suite_holds fleet-entry-pool-selftest.sh 'found-claude[$n]' 'found-claude-stderr-untouched[$n]' 'status-is-the-programs[$n]' \
    'stdin-is-the-programs[$n]' 'found-codex[$n]' 'inside-compound[$n]' 'inside-script[$n]' 'fleet-is-this-install[$n]' \
    'clean-agent-path[$n]' 'older-not-found[$w $n]' 'older-path-untouched[$n]' fleet-other-wins \
    off-file-plain-claude off-file-fleet-not-found off-env-in-command session-cred-sid-claude session-wired-claude \
    'recursion-none-anywhere[$w]' recursion-twice-on-path 'road-as-before[${c%% --*}]' 'road-path-untouched[${c%% --*}]' \
    road-runtime-bin-by-path 'road-as-before[${c%% *}]' terminal-notice-said log-no-command-text \
    'zshenv-$f-words-are-the-shims' 'zshenv-$f-claude-pooled' 'zshenv-$f-agent-path-is-the-logins' 'zshenv-$f-off-is-plain' \
    'zshenv-$f-older-as-it-was' bashenv-words-are-the-shims bashenv-claude-pooled 'as-typed[$n #$i]' \
    'command-sees-no-variable[$n]' 'clean-agent-env[$n]' 'argv-byte-for-byte[${c%% --*}]' argv-other-shell \
    argv-head-then-the-command argv-no-directory-in-the-string || return 1
  suite_holds fleet-pool-run-selftest.sh shim-runs-pooled 'shim-not-the-program[$t]' shim-twice-by-identity \
    tool-dirs-find-it shim-off-is-the-plain-program shim-fleet-install shim-fleet-other-wins shim-fleet-off-env \
    'shim-is-the-runner[$t]' claude-quiet-off-terminal claude-said mint-failed-said-plain || return 1
  SECS=$(since "$t0")
  WHAT="托管登录上把 claude / codex / fleet 当 ssh 命令（或写在命令、脚本里）：入口只在「人自己的命令」这条路上把发布里的 bin/pool-shim 放到 PATH 最前，三个小程序以各自的名字转给 fleet-pool-run.sh——找得到、走共享订阅，argv / stdout / stderr / 退出码 / stdin 原样，不是终端就不打那行提示；读 sh 的 shell（sh · bash · zsh · dash · ksh）在命令自己的第一行前面再放一次（在 ~/.zshenv、\$BASH_ENV 之后——那里把 ~/.local/bin 放到最前的那一行不再把原程序排到垫片前面），变量随即 unset，命令和 Agent 都看不到，行号、\$0、here-doc 不变；runner 按身份跳过并从 PATH 拿掉垫片（不递归、Agent 起的东西看不到它），PATH 上没有就按启动器的目录找；~/.fleet-pool-off、FLEET_SHELL_POOL=0、已接好的环境照旧直通；看台、fleet 自己按路径调的程序、sftp、要来的登录 shell 的 PATH 一字不动；没有垫片的旧版本和以前一样（fleet-entry-pool-selftest.sh、fleet-pool-run-selftest.sh 真跑，这里按名守住）"
}

# cred-pool-ssh-zshenv — the release that carried cred-pool-ssh-command was checked
# on the real road and did nothing on a managed Mac (2026-12-24): the client's ssh
# reaches those over the tailnet and lands on the machine's OWN sshd, port 22 — no
# ForceCommand, so bin/fleet-entry.sh never runs. `ssh <login>@<mac> 'claude -p hi'`
# still answered «Not logged in» (the plain ~/.local/bin/claude, put first by the
# login's ~/.zshenv) and `fleet` was not found. The one file a non-interactive zsh
# reads is ~/.zshenv, so — behind FLEET_POOL_SSH=1, a managed login — the conf pass
# keeps one marked block LAST in it, sourcing shell/fleet-pool-ssh.zsh: bin/pool-shim
# first on PATH for a person's ssh command and nothing else. ~/.zshenv is read by
# every zsh of the login, fleet sessions and agents' tools included, so the joints
# held here are as much the ones that keep it out of everything else.
# fleet-pool-ssh-selftest.sh drives the real pass, hook, shims and runner.
drill_cred_pool_ssh_zshenv() {
  CAP=10; local t0 hook="$BIN/../shell/fleet-pool-ssh.zsh" ap="$BIN/fleet-install-apply.sh"
  t0=$(now)
  [ -f "$hook" ] || { WHY="shell/fleet-pool-ssh.zsh is gone: the block in a managed login's ~/.zshenv sources nothing, and claude / codex / fleet in an ssh command to a managed Mac are the plain programs again"; return 1; }
  # shellcheck disable=SC2016  # the two files' own words
  grep -qF '[[ -o interactive || -z ${SSH_CONNECTION-} || -z ${ZSH_EXECUTION_STRING-} || -n ${TMUX+1} || ! -r ~/.claude/fleet/shell/fleet-pool-ssh.zsh ]] || source ~/.claude/fleet/shell/fleet-pool-ssh.zsh' "$ap" \
    || { WHY="the ~/.zshenv block no longer leaves at its first test (interactive · no SSH_CONNECTION · no command string · tmux · no hook file) before any file is opened: every zsh of the login — each fleet window, each tool call of an agent — would source the hook, or fail on a release without it"; return 1; }
  # shellcheck disable=SC2016
  grep -qF '  (( ${+TMUX} + ${+FLEET_SESSION_WRAP} + ${+FLEET_CRED_SID} + ${+FLEET_WORKER_CRED} + ${+FLEET_SESSION} +' "$hook" \
    && grep -qF '     ${+FLEET_SESSION_SHELL_WIN} )) && return 0' "$hook" \
    && [ "$(grep -n -F '(( ${+TMUX} + ' "$hook" | cut -d: -f1)" -lt "$(grep -n -F 'i=${path[(i)*/bin/pool-shim]}' "$hook" | cut -d: -f1)" ] \
    || { WHY="shell/fleet-pool-ssh.zsh touches PATH in a fleet session or a session's own shell (its guards are gone, or stand after the first PATH change): bin/session-shell's claude / codex there would lose their place to the pool's shims"; return 1; }
  # shellcheck disable=SC2016
  grep -qF '    (*/sftp-server|*/sftp-server\ *|internal-sftp|internal-sftp\ *|*fleet-remote-view.sh*|*/bin/fleet-entry.sh*) return 0 ;;' "$hook" \
    && grep -qF "    (*.claude/fleet/bin/*|*'FLEET_NO_VIEW=1 exec '*|*__FLEET_PATH__=*) return 0 ;;" "$hook" \
    && grep -qF '    (tmux|tmux\ *|*/tmux|*/tmux\ *) return 0 ;;' "$hook" \
    && grep -qF '  [[ $cmd == *"$rt/bin/"* || $cmd == *"${rt:h}/current/bin/"* ]] && return 0' "$hook" \
    || { WHY="shell/fleet-pool-ssh.zsh no longer tells the fleet's own ssh commands from a person's (sftp, the 看台 as a command, a ForceCommand's entry, programs called by path, the login shell asked for, a tmux command, the PATH probe): those would run with the shims on PATH"; return 1; }
  # shellcheck disable=SC2016
  grep -qF '  path=("$shim" "${(@)path}")' "$hook" && grep -qF '  (( ${+FLEET_POOL_SID} )) && return 0' "$hook" \
    && grep -qF '  [[ -e ${HOME:-/nonexistent}/.fleet-pool-off ]] && return 0' "$hook" \
    || { WHY="shell/fleet-pool-ssh.zsh no longer puts bin/pool-shim first on a person's ssh command's PATH, or no longer honours ~/.fleet-pool-off / leaves a pooled agent's own tools alone"; return 1; }
  # shellcheck disable=SC2016
  grep -q '^  if \[ -f "\$ROOT/shell/fleet-pool-ssh.zsh" \] && \[ -x "\$ROOT/bin/pool-shim/claude" \] && fleet_node_manages "\$LOGIN"; then$' "$ap" \
    && grep -q '^    \[ "\$_zk" = 1 \] && _zon=1$' "$ap" && grep -q '^pool_ssh_take() ' "$ap" && grep -q '^pool_ssh_put() ' "$ap" \
    || { WHY="fleet-install-apply.sh's conf pass no longer keeps the ~/.zshenv block for a managed login with FLEET_POOL_SSH=1 only (off by default, taken out when off or released)"; return 1; }
  suite_holds fleet-pool-ssh-selftest.sh pass-default-off-makes-no-file pass-on-block-is-last pass-off-byte-for-byte \
    pass-released-byte-for-byte pass-no-newline-byte-for-byte pass-no-file-gone-again pass-moved-block-is-last \
    pass-older-words-now-current pass-dry-run-keeps 'before-plain-program[$f]' 'words-are-the-shims[$f]' 'claude-pooled[$f]' \
    'agent-path-is-the-logins[$f]' 'fleet-is-this-install[$f]' status-and-stderr-are-the-programs guard-tmux guard-tmux-empty \
    'guard-real-tmux-$k' guard-session-wrap guard-session-cred guard-worker-cred guard-session guard-session-shell \
    guard-pool-agent guard-off-env guard-off-file guard-no-ssh-connection guard-a-script guard-interactive \
    'road-as-before[#$i ${c%% --*}]' road-path-probe-as-before 'rules-in-the-entry[$w]' 'files-as-before[${c%% *}]' \
    'nested-zsh-word-is-the-shim[$f]' nested-script-runs-zsh nested-agent-tool-finds-the-plain-program nested-entry-order-kept \
    'session-order-is-its-launchers[${v%%=*}]' clean-shell-state-as-without clean-hostile-options clean-no-hook-file || return 1
  SECS=$(since "$t0")
  WHAT="托管 Mac 上（连接落在机器自己的 sshd、22 端口，前面没有入口）把 claude / codex / fleet 当 ssh 命令：FLEET_POOL_SSH=1 的托管登录，conf 这一步在 ~/.zshenv 最后留一段标记块，只对「人自己的 ssh 命令」把 bin/pool-shim 放到 PATH 最前——找得到、走共享订阅，argv / stdout / stderr / 退出码 / stdin 原样；交互 shell、没有 SSH_CONNECTION、脚本、tmux 里、fleet 会话和它起的东西、会话自己的 shell、池 runner 起的 Agent、关掉共享订阅时一律不碰 PATH；fleet 自己的 ssh 命令和以前一字不差；默认关，关掉或登录被放回后 ~/.zshenv 与写之前逐字节相同（fleet-pool-ssh-selftest.sh 真跑，这里按名守住）"
}

cred_run_drills "$0"
