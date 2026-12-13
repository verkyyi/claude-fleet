#!/bin/bash
# fleet-node-install-selftest.sh — `fleet node install` in a sandbox (issue #2330,
# EPIC #2329 C1): bin/fleet-node-install.sh against a fake hub (a curl that
# answers from a fixture dir), a fake launchctl and sshd, and FLEET_NODE_STATE /
# FLEET_NODE_ROOT under a temp dir. The release fixtures and the fake ccquota
# are bin/fleet-node-update-selftest.py's (--make-release / --fake-ccquota); the
# runtime step runs the real bin/fleet-node-update.py, the daemon step the real
# bin/fleet-node-supervisor.py install. Nothing touches /Library, /var or /etc.
#
#   A  empty → converged in one run: every step ✓, exit 0, every part in place
#   B  the same command again: every step 跳过, no join spent, nothing rewritten
#   C  one part deleted → a rerun redoes only that part (machine.env, release.pub,
#      expected.json, current, the ssh CA key, the LaunchDaemon)
#   D  a step that fails stops there and leaves nothing half written: a bad code,
#      no release key, a release the hub cannot give, a missing role account,
#      `sshd -t` refusing (the old CA key comes back byte for byte); fixed, the
#      same command converges
#   E  piped from curl (no checkout beside it): the updater comes from the signed
#      release itself
#   G  the entry port (#3070): FLEET_ENTRY=1 on the command writes the switch into
#      machine.env and converges (host key, no config while nobody's home is here);
#      the same command 跳过; FLEET_ENTRY=0 takes it out
#   K  the machine's own key (#3699): made once 600, registered, kept on a rerun
#   H  a hub switch: the state tarred before the join, the old key's 409 (a key id
#      is unique across the hub) answered by a new key, every managed login
#      follows (account adopt --rejoin: the machine vouches) — hub, token, fleet.conf
#   L  Linux with no login (#4010): never 「已收敛」 — with account ops on (the
#      default) it says the hub opens the first one and how; with them off it
#      fails 账号 naming the --login rerun
#   U  under `umask 077` (#4010): the runtime it lays down is 0755 / 0644 all the same
#   R  the hub's credential relay (#4010): cred_relay_url in /v1/node/desired lands
#      in expected.json; with no login yet 跳过 中转 says it goes into each new one;
#      a hub without one: no 中转 line
#   F  the old roads on a managed machine: `fleet node join` / `fleet host on`
#      point at `fleet node install`; `fleet node install` dispatches here
#
# FNI_BASH=/bin/bash runs the installer under macOS's bash 3.2.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
INST="$BIN/fleet-node-install.sh"
TK="$BIN/fleet-node-update-selftest.py"
PASS=0 FAIL=0
export OUT=""   # the checks' sh -c read it
ok() { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       | /'; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d" "${OUT:-}"; fi; }

V1=$(printf '%040d' 0 | tr 0 1)
CODE1=fj_aaaaaaaaaaaaaaaaaaaaaaaaaa
CODE2=fj_bbbbbbbbbbbbbbbbbbbbbbbbbb
CODE3=fj_cccccccccccccccccccccccccc
KEY="ed25519 Z9pXbb/KZmF68CgH7UjbuVUMjx+/jEFCGsYlEd85ipQ="
CA="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFleetUserCaKeyForTheSelftestOnly000000 fleet-ca"

SB=""
cleanup() { [ -n "$SB" ] && rm -rf "$SB"; }

# sandbox — a fresh machine and a fresh hub
sandbox() {
  cleanup
  SB="$(mktemp -d "${TMPDIR:-/tmp}/fni.XXXXXX")"
  HUBD="$SB/hub"; mkdir -p "$HUBD/dist" "$SB/rel" "$SB/LaunchDaemons" "$SB/ssh" "$SB/fake" "$SB/Users"
  python3 "$TK" --fake-ccquota "$HUBD/dist/darwin-arm64" || exit 1
  python3 "$TK" --make-release "$SB/rel" "$V1" '{"claude":"2.1.1"}' || exit 1
  printf '%s\n' "$CODE1" > "$HUBD/codes"
  printf '%s\n' "$KEY" > "$HUBD/release.key"
  printf '%s\n' "$CA" > "$HUBD/ssh-ca.pub"
  printf '{"endpoint_id":"ep_1","version":2,"release":"%s","components":{},"accounts":[],"spare_accounts":0,"trust":"trusted","trust_source":"join_code","role":"managed"}\n' "$V1" > "$HUBD/desired.json"
  # the fake hub: one curl that answers each path from $HUBD
  cat > "$SB/fake/curl" <<'SH'
#!/bin/bash
out=/dev/stdout w="" hdr="" data="" auth="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift ;; -w) w=$2; shift ;; -D) hdr=$2; shift ;;
    --data-binary|-d) data=$2; shift ;;
    -H) case "$2" in
          # a signature (#3710) passes as the token when its key is the one registered
          "Authorization: FleetSig keyid="*) k=${2#*keyid=}; k=${k%%,*}
            [ -n "$k" ] && [ "$k" = "$(cat "$HUBD/nodekey" 2>/dev/null)" ] && auth=$(cat "$HUBD/token" 2>/dev/null) && echo signed >> "$HUBD/sigs" ;;
          Authorization:*) auth=${2#*Bearer } ;;
        esac; shift ;;
    -X|--max-time|-m) shift ;; -*) ;; *) url=$1 ;;
  esac
  shift
done
[ -f "$HUBD/down" ] && { [ -n "$w" ] && printf '000'; exit 7; }
path="/${url#*://*/}"
echo "$path" >> "$HUBD/calls"
tok=$(cat "$HUBD/token" 2>/dev/null)
code=200 body="" file=""
case "$path" in
  /v1/node/self) [ -n "$tok" ] && [ "$auth" = "$tok" ] && body='{"status":"online"}' || code=401 ;;
  /v1/node/join)
    c=$(sed -n 's/.*"code": *"\([^"]*\)".*/\1/p' "${data#@}")
    if grep -qx "$c" "$HUBD/codes" 2>/dev/null; then
      grep -vx "$c" "$HUBD/codes" > "$HUBD/codes.n"; mv "$HUBD/codes.n" "$HUBD/codes"
      n=$(( $(cat "$HUBD/joins" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$HUBD/joins"
      echo "tok-$n" > "$HUBD/token"
      body='{"endpoint_id":"ep_'$n'","label":"mac-a-root","token":"tok-'$n'","hub":"x","admin":false,"dist":["darwin-arm64"],"kind":"fixed"}'
    else code=401 body='{"error":"invalid join code"}'; fi ;;
  /v1/node/desired) [ "$auth" = "$tok" ] && file="$HUBD/desired.json" || code=401 ;;
  /v1/node/key) # the machine's signing key (#3699): GET says it, POST (a body) registers it
    if [ "$auth" != "$tok" ]; then code=401
    elif [ -n "$data" ]; then
      kid=$(python3 -c 'import base64,hashlib,json,sys; print("nk_" + hashlib.sha256(base64.b64decode(json.load(open(sys.argv[1]))["public_key"])).hexdigest()[:24])' "${data#@}") \
        || code=400
      # a key id is unique across the hub: one the hub holds for another endpoint (key409; a line
      # `*` = every key) is a 409 key_taken; keyfail = a 409 for another reason (never a new key)
      if [ "$code" = 200 ] && { grep -qx "$kid" "$HUBD/key409" 2>/dev/null || grep -qx '[*]' "$HUBD/key409" 2>/dev/null; }; then
        code=409 body='{"error":"key '$kid': registered to another endpoint, or was revoked","code":"key_taken"}'
      elif [ "$code" = 200 ] && [ -f "$HUBD/keyfail" ]; then
        code=409 body='{"error":"something else","code":"other"}'
      elif [ "$code" = 200 ]; then echo "$kid" > "$HUBD/nodekey"; body='{"key_id":"'$kid'","bearer_off":false}'; fi
    else body='{"key_id":"'$(cat "$HUBD/nodekey" 2>/dev/null)'","bearer_off":false}'; fi ;;
  /v1/fleet/release/key) file="$HUBD/release.key" ;;
  /v1/fleet/ssh-ca.pub) file="$HUBD/ssh-ca.pub" ;;
  /v1/node/dist/*) file="$HUBD/dist/${path##*/}"
    [ -f "$file" ] && [ -n "$hdr" ] && printf 'HTTP/1.1 200 OK\r\nX-Ccquota-Sha256: %s\r\n\r\n' "$(shasum -a 256 "$file" | awk '{print $1}')" > "$hdr" ;;
  *) code=404 ;;
esac
if [ -n "$file" ]; then [ -f "$file" ] && cat "$file" > "$out" || { code=404; : > "$out"; }
else printf '%s' "$body" > "$out"; fi
[ -n "$w" ] && printf '%s' "$code"
exit 0
SH
  # launchd: a plist bootstrapped is loaded until booted out
  cat > "$SB/fake/launchctl" <<SH
#!/bin/bash
echo "\$*" >> "$SB/launchctl.calls"
case "\$1" in
  bootstrap) touch "$SB/loaded" ;; bootout) rm -f "$SB/loaded" ;;
  print) [ -f "$SB/loaded" ] ;;
esac
SH
  # sshd: -t fails while $SB/sshd.bad exists; -T says what the drop-in says
  cat > "$SB/fake/sshd" <<SH
#!/bin/bash
case "\$1" in
  -t) [ ! -f "$SB/sshd.bad" ] || { echo "sshd: bad configuration line 3" >&2; exit 255; } ;;
  -T) awk '\$1 == "TrustedUserCAKeys" { print "trustedusercakeys " \$2 }' "$SB/ssh/sshd_config.d/"*.conf 2>/dev/null ;;
esac
SH
  chmod +x "$SB/fake/"*
  printf '{}\n' > "$SB/passwd.json"
  PYBIN="$(command -v python3)"; ME="$(id -un)"
  export HUBD FAKE_REL="$SB/rel" \
    FLEET_NODE_STATE="$SB/db" FLEET_NODE_ROOT="$SB/root" FLEET_NODE_LOG="$SB/log" \
    FLEET_NODE_DAEMON_DIR="$SB/LaunchDaemons" FLEET_NODE_USERS="$SB/Users" FLEET_NODE_PASSWD="$SB/passwd.json" \
    FLEET_NODE_LAUNCHCTL="$SB/fake/launchctl" FLEET_NODE_TEST=1 \
    FLEET_NODE_INSTALL_CURL="$SB/fake/curl" FLEET_NODE_INSTALL_OS=darwin FLEET_NODE_INSTALL_ARCH=arm64 \
    FLEET_NODE_PYTHON="$PYBIN" FLEET_NODE_SSH_DIR="$SB/ssh" FLEET_NODE_SSHD="$SB/fake/sshd" \
    FLEET_CREDSEP_ROLE="$ME" \
    FLEET_NODE_UPDATE_PLATFORM=darwin-arm64 FLEET_NODE_UPDATE_SETTLE=0 FLEET_NODE_UPDATE_LIB=/nonexistent
}

# sandbox_linux — the same, as a Linux machine (systemd, useradd, …, all shims;
# the daemon still the launchd seam): issue #4010's legs and drills
sandbox_linux() {
  sandbox
  mkdir -p "$SB/fakebin"
  for t in useradd groupadd ssh-keygen; do printf '#!/bin/sh\nexit 0\n' > "$SB/fakebin/$t"; done
  printf '#!/bin/sh\nexit 1\n' > "$SB/fakebin/systemctl"
  chmod +x "$SB/fakebin/"*
  cp "$HUBD/dist/darwin-arm64" "$HUBD/dist/linux-arm64"
  export PATH="$SB/fakebin:$PATH" FLEET_NODE_INSTALL_OS=linux FLEET_NODE_SYSTEMCTL="$SB/fakebin/systemctl"
}
# every directory under <dir> 0755 and every file 0644 / 0755: nothing a umask narrowed
umask_free() {
  python3 - "$1" <<'PY'
import os, stat, sys
for dp, dns, fns in os.walk(sys.argv[1]):
    for n in [dp] + [os.path.join(dp, f) for f in fns]:
        st = os.lstat(n)
        if stat.S_ISLNK(st.st_mode):
            continue
        m = stat.S_IMODE(st.st_mode)
        if (stat.S_ISDIR(st.st_mode) and m != 0o755) or (not stat.S_ISDIR(st.st_mode) and m & 0o044 != 0o044):
            print("%o %s" % (m, n)); sys.exit(1)
PY
}

run() { OUT="$(${FNI_BASH:-bash} "$INST" --hub https://hub.test "$@" 2>&1)"; RC=$?; }
line() { printf '%s\n' "$OUT" | grep -q "^$1"; }
# every step's line, in order, by its first word (✓ / 跳过 / ✗)
# (备份 — the state's tar before a join — has its own leg, H; it is not a step that converges)
shape() { printf '%s\n' "$OUT" | LC_ALL=C awk '/^(✓|跳过|✗) / && $2 !~ /^备份/ { s = $2; sub(/：.*/, "", s); printf "%s%s ", ($1 == "✓" ? "+" : ($1 == "跳过" ? "-" : "!")), s }'; }
# no half-written file anywhere in the sandbox
clean() { [ -z "$(find "$SB" \( -name '*.tmp-*' -o -name '*.partial' -o -name '.*.tmp*' \) 2>/dev/null | grep -v '/rel/')" ]; }
# the daemon's first tick after the switch: launchd brought it up on `current`
daemon_commits() {
  python3 -c 'import json,os,sys,time; json.dump({"supervisor":{"pid":os.getppid(),"heartbeat":time.time(),"runtime":sys.argv[2]}},open(sys.argv[1],"w"))' \
    "$SB/db/state.json" "$(basename "$(readlink "$SB/root/current")")"
  python3 "$SB/root/current/bin/fleet-node-update.py" tick >/dev/null 2>&1
  python3 -c 'import json,sys; sys.exit(json.load(open(sys.argv[1]))["result"] != "committed")' "$SB/db/update.json"
}
fp() { (cd "$SB" && find db root ssh LaunchDaemons -type f ! -name 'update.json' ! -name 'state.json' ! -name '*.log' -print0 2>/dev/null \
  | sort -z | xargs -0 shasum -a 256 2>/dev/null); }
mode() { python3 -c 'import os,sys; print("%o" % (os.stat(sys.argv[1]).st_mode & 0o777))' "$1"; }

# FNI_LIB=1: only the sandbox and its helpers (the BREAK-IT drill node-install-half)
[ "${FNI_LIB:-}" = 1 ] && return 0
trap cleanup EXIT

echo "A  empty → converged"
sandbox
run --join "$CODE1"
check "exit 0" [ "$RC" = 0 ]
check "every step ✓ (检查 加入 发布公钥 期望状态 ccquota 运行时; 角色用户 already there)" \
  [ "$(shape)" = "+检查 +加入 +发布公钥 +期望状态 +ccquota +运行时 -机器钥匙 -角色用户 +ssh -删号通道 +守护 -入口 " ]
check "says it converged" line "已收敛"
check "machine.env: the hub + the machine's token, root 600" \
  sh -c "grep -qx 'CCQUOTA_TOKEN=tok-1' '$SB/db/machine.env' && grep -qx 'CCQUOTA_HUB_URL=https://hub.test' '$SB/db/machine.env' && [ $(mode "$SB/db/machine.env") = 600 ]"
check "the token is never printed" sh -c "! printf '%s' \"\$OUT\" | grep -q tok-1"
check "hub-url: the hub's address alone, 0644 — what a login's join checks (one machine, one hub)" \
  sh -c "[ \"\$(cat '$SB/db/hub-url')\" = https://hub.test ] && [ $(mode "$SB/db/hub-url") = 644 ]"
check "release.pub pinned" [ "$(cat "$SB/db/release.pub")" = "$KEY" ]
check "expected.json: the hub's desired state, an empty accounts left out" \
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not (d["release"] == sys.argv[2] and d["version"] == 2 and "accounts" not in d))' "$SB/db/expected.json" "$V1"
check "current → the release expected.json names, staged whole" \
  sh -c "[ \"\$(basename \"\$(readlink '$SB/root/current')\")\" = $V1 ] && [ -f '$SB/root/current/.release/staged.json' ] && [ -x '$SB/root/current/bin/ccquota' ] && [ -x '$SB/root/current/tools/bin/tmux' ]"
check "the ssh CA + the drop-in the admin agent writes" \
  sh -c "[ \"\$(cat '$SB/ssh/fleet_user_ca.pub')\" = '$CA' ] && grep -qx 'TrustedUserCAKeys $SB/ssh/fleet_user_ca.pub' '$SB/ssh/sshd_config.d/100-fleet-user-ca.conf'"
check "the daemon's LaunchDaemon, bootstrapped" sh -c "[ -f '$SB/LaunchDaemons/com.claude-fleet.node.plist' ] && [ -f '$SB/loaded' ]"
check "logins/ ready for the node program" [ "$(mode "$SB/db/logins")" = 700 ]
check "one join spent" [ "$(cat "$HUBD/joins")" = 1 ]
check "nothing half written" clean
check "the daemon's first tick commits it" daemon_commits

echo "B  the same command again: nothing to do"
before="$(fp)"
calls0=$(grep -c . "$HUBD/calls")
run --join "$CODE2"
check "exit 0" [ "$RC" = 0 ]
check "every step 跳过" [ "$(shape)" = "+检查 -加入 -发布公钥 -期望状态 -ccquota -运行时 -机器钥匙 -角色用户 -ssh -删号通道 -守护 -入口 " ]
check "no join spent" sh -c "! sed -n '$((calls0 + 1)),\$p' '$HUBD/calls' | grep -q /v1/node/join"
check "nothing rewritten" [ "$(fp)" = "$before" ]
run
check "without a code too" sh -c "[ $RC = 0 ] && [ \"$(shape)\" = '+检查 -加入 -发布公钥 -期望状态 -ccquota -运行时 -机器钥匙 -角色用户 -ssh -删号通道 -守护 -入口 ' ]"

echo "C  one part gone → only that part comes back"
redo() { # <what> <step> <rm…>
  local what="$1" step="$2"; shift 2
  rm -rf "$@"
  run --join "$CODE2"
  local want="+检查 -加入 -发布公钥 -期望状态 -ccquota -运行时 -机器钥匙 -角色用户 -ssh -删号通道 -守护 -入口 "
  want="${want/-$step /+$step }"
  OUT="$OUT
(shape: $(shape))"
  check "$what → only $step" sh -c "[ $RC = 0 ] && [ \"$(shape)\" = \"$want\" ]"
}
rm -f "$SB/db/hub-url"; run --join "$CODE2"
check "hub-url gone → written back, no step redone" \
  sh -c "[ $RC = 0 ] && [ \"$(shape)\" = '+检查 -加入 -发布公钥 -期望状态 -ccquota -运行时 -机器钥匙 -角色用户 -ssh -删号通道 -守护 -入口 ' ] && [ \"\$(cat '$SB/db/hub-url')\" = https://hub.test ]"
redo "release.pub" 发布公钥 "$SB/db/release.pub"
redo "expected.json" 期望状态 "$SB/db/expected.json"
redo "the current link" 运行时 "$SB/root/current"
check "  … and current is the same release again" [ "$(basename "$(readlink "$SB/root/current")")" = "$V1" ]
daemon_commits >/dev/null 2>&1
redo "the ssh CA key" ssh "$SB/ssh/fleet_user_ca.pub"
redo "the LaunchDaemon" 守护 "$SB/LaunchDaemons/com.claude-fleet.node.plist"
rm -f "$SB/loaded"; run
check "the daemon unloaded → reloaded" sh -c "[ \"$(shape)\" = '+检查 -加入 -发布公钥 -期望状态 -ccquota -运行时 -机器钥匙 -角色用户 -ssh -删号通道 +守护 -入口 ' ] && [ -f '$SB/loaded' ]"
printf '%s\n' "$CODE2" >> "$HUBD/codes"; rm -f "$HUBD/token"
run --join "$CODE2"
check "the hub forgot the token → a new code joins again, nothing else redone" \
  sh -c "[ $RC = 0 ] && [ \"$(shape)\" = '+检查 +加入 -发布公钥 -期望状态 -ccquota -运行时 -机器钥匙 -角色用户 -ssh -删号通道 -守护 -入口 ' ] && grep -qx CCQUOTA_TOKEN=tok-2 '$SB/db/machine.env'"
rm -f "$HUBD/token"; run
check "… and without a code it says so" sh -c "[ $RC = 1 ] && printf '%s' \"\$OUT\" | grep -q '^✗ 加入：' && printf '%s' \"\$OUT\" | grep -q '重跑：sudo fleet node install --join <码>'"
check "nothing half written" clean

echo "D  a failing step stops there, leaves nothing half written"
sandbox
run --join fj_zzzzzzzzzzzzzzzzzzzzzzzzzz
check "a code the hub does not know: ✗ 加入, exit 1, no machine.env" \
  sh -c "[ $RC = 1 ] && [ \"$(shape)\" = '+检查 !加入 ' ] && [ ! -e '$SB/db/machine.env' ]"
check "the rerun line elides the code" sh -c "printf '%s' \"\$OUT\" | grep -q '重跑：sudo fleet node install --join <码> --hub https://hub.test' && ! printf '%s' \"\$OUT\" | grep -q fj_zzz"
mv "$HUBD/release.key" "$HUBD/release.key.off"
run --join "$CODE1"
check "the hub signs no releases: ✗ 发布公钥, no release.pub" \
  sh -c "[ $RC = 1 ] && [ \"$(shape)\" = '+检查 +加入 !发布公钥 ' ] && [ ! -e '$SB/db/release.pub' ]"
mv "$HUBD/release.key.off" "$HUBD/release.key"
mv "$SB/rel/$V1" "$SB/rel/off"
run
check "the release cannot be fetched: ✗ 运行时, no current, no half release" \
  sh -c "[ $RC = 1 ] && [ \"$(shape)\" = '+检查 -加入 +发布公钥 +期望状态 +ccquota !运行时 ' ] && [ ! -e '$SB/root/current' ] && [ ! -e '$SB/root/$V1' ]"
check "nothing half written" clean
mv "$SB/rel/off" "$SB/rel/$V1"
FLEET_CREDSEP_ROLE=_fleetnosuchrole run
check "no role account and none can be made: ✗ 角色用户" \
  sh -c "[ $RC = 1 ] && [ \"$(shape)\" = '+检查 -加入 -发布公钥 -期望状态 -ccquota +运行时 -机器钥匙 !角色用户 ' ]"
printf 'ssh-ed25519 AAAAoldkey old\n' > "$SB/ssh/fleet_user_ca.pub"; touch "$SB/sshd.bad"
run
check "sshd -t refuses: ✗ ssh CA, the old key back byte for byte, no drop-in" \
  sh -c "[ $RC = 1 ] && [ \"$(shape)\" = '+检查 -加入 -发布公钥 -期望状态 -ccquota -运行时 -机器钥匙 -角色用户 !ssh ' ] && [ \"\$(cat '$SB/ssh/fleet_user_ca.pub')\" = 'ssh-ed25519 AAAAoldkey old' ] && [ ! -e '$SB/ssh/sshd_config.d/100-fleet-user-ca.conf' ]"
check "no daemon yet" [ ! -e "$SB/LaunchDaemons/com.claude-fleet.node.plist" ]
check "nothing half written" clean
rm -f "$SB/sshd.bad"
run
check "fixed → the same command converges, doing only what was left" \
  sh -c "[ $RC = 0 ] && [ \"$(shape)\" = '+检查 -加入 -发布公钥 -期望状态 -ccquota -运行时 -机器钥匙 -角色用户 +ssh -删号通道 +守护 -入口 ' ]"

echo "E  piped from curl"
sandbox
cp -R "$SB/rel/$V1" "$SB/rel/stable"
OUT="$(cd "$SB" && bash -s -- --hub https://hub.test --join "$CODE1" < "$INST" 2>&1)"; RC=$?
check "converged with no checkout beside the script" sh -c "[ $RC = 0 ] && [ \"$(shape)\" = '+检查 +加入 +发布公钥 +期望状态 +ccquota +运行时 -机器钥匙 -角色用户 +ssh -删号通道 +守护 -入口 ' ]"
check "the updater came from the release (stable fetched first)" grep -qx stable "$SB/rel/.fetched"

echo "G  the entry port (#3070): FLEET_ENTRY=1 on the command → machine.env, converged; 0 → out"
sandbox
run --join "$CODE1"
QUIET="+检查 -加入 -发布公钥 -期望状态 -ccquota -运行时 -机器钥匙 -角色用户 -ssh -删号通道 -守护"
OUT="$(FLEET_ENTRY=1 FLEET_ENTRY_PORT=22977 ${FNI_BASH:-bash} "$INST" --hub https://hub.test 2>&1)"; RC=$?
check "FLEET_ENTRY=1 → only 入口, the switch written into machine.env (token kept)" \
  sh -c "[ $RC = 0 ] && [ \"$(shape)\" = '$QUIET +入口 ' ] && grep -qx FLEET_ENTRY=1 '$SB/db/machine.env' && grep -qx FLEET_ENTRY_PORT=22977 '$SB/db/machine.env' && grep -qx CCQUOTA_TOKEN=tok-1 '$SB/db/machine.env'"
check "  … its own host key; no config (no listener) while no login has its home here" \
  sh -c "[ -f '$SB/db/entry/ssh_host_ed25519_key' ] && [ ! -e '$SB/db/entry/sshd_config' ] && [ \"\$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' '$SB/db/machine.env')\" = 600 ]"
run
check "the same command again: 跳过 入口 (已开)" sh -c "[ $RC = 0 ] && [ \"$(shape)\" = '$QUIET -入口 ' ] && printf '%s' \"\$OUT\" | grep -q '^跳过 入口：已开'"
OUT="$(FLEET_ENTRY=0 ${FNI_BASH:-bash} "$INST" --hub https://hub.test 2>&1)"; RC=$?
check "FLEET_ENTRY=0 → 入口 off, the lines out, the token kept" \
  sh -c "[ $RC = 0 ] && [ \"$(shape)\" = '$QUIET +入口 ' ] && ! grep -q '^FLEET_ENTRY' '$SB/db/machine.env' && grep -qx CCQUOTA_TOKEN=tok-1 '$SB/db/machine.env'"
run
check "  … and again: 跳过 入口 (没开)" sh -c "[ $RC = 0 ] && [ \"$(shape)\" = '$QUIET -入口 ' ]"

echo "H  the root core (#3555): FLEET_NODE_CORE=1 installs it, 0 takes it out, neither on a machine without one = no line"
sandbox
run --join "$CODE1"
check "no core asked, none here: no 核心 line" sh -c "[ $RC = 0 ] && ! printf '%s' \"\$OUT\" | grep -q 核心"
CUR_BIN="$SB/root/current/bin"
for f in fleet-node-core.py fleet_node_core.py fleet_ed25519.py fleet-release-verify.py; do cp "$BIN/$f" "$CUR_BIN/"; done
OUT="$(FLEET_NODE_CORE=1 ${FNI_BASH:-bash} "$INST" --hub https://hub.test 2>&1)"; RC=$?
check "FLEET_NODE_CORE=1 → ✓ 核心, its LaunchDaemon written" \
  sh -c "[ $RC = 0 ] && printf '%s' \"\$OUT\" | grep -q '^✓ 核心' && [ -f '$SB/LaunchDaemons/com.claude-fleet.node-core.plist' ]"
OUT="$(FLEET_NODE_CORE=0 ${FNI_BASH:-bash} "$INST" --hub https://hub.test 2>&1)"; RC=$?
check "FLEET_NODE_CORE=0 → ✓ 核心 卸了, the LaunchDaemon gone" \
  sh -c "[ $RC = 0 ] && printf '%s' \"\$OUT\" | grep -q '^✓ 核心 卸了' && [ ! -e '$SB/LaunchDaemons/com.claude-fleet.node-core.plist' ]"
run
check "  … and again: no core, no 核心 line" sh -c "[ $RC = 0 ] && ! printf '%s' \"\$OUT\" | grep -q 核心"

echo "K  the machine's own key (#3699): made once (600), registered once, never printed"
sandbox
run --join "$CODE1"
check "a runtime that cannot sign: 跳过 机器钥匙, no key made" \
  sh -c "[ $RC = 0 ] && printf '%s' \"\$OUT\" | grep -q '^跳过 机器钥匙：运行时' && [ ! -e '$SB/db/machine.key' ]"
for f in fleet_node_sig.py fleet_ed25519.py; do cp "$BIN/$f" "$SB/root/current/bin/"; done
run
KID="$(python3 -I "$BIN/fleet_node_sig.py" keyid "$SB/db/machine.key" 2>/dev/null)"
check "✓ 机器钥匙: machine.key 600, its key id registered with the hub" \
  sh -c "[ $RC = 0 ] && printf '%s' \"\$OUT\" | grep -q '^✓ 机器钥匙 nk_' && [ $(mode "$SB/db/machine.key" 2>/dev/null || echo x) = 600 ] && [ -n '$KID' ] && [ \"\$(cat '$HUBD/nodekey')\" = '$KID' ]"
check "the private key is never printed" sh -c "! printf '%s' \"\$OUT\" | grep -qF \"\$(cat '$SB/db/machine.key')\""
keybefore="$(cat "$SB/db/machine.key")"
run
check "the same command again: 跳过 机器钥匙 (已登记), the key kept" \
  sh -c "[ $RC = 0 ] && printf '%s' \"\$OUT\" | grep -q '^跳过 机器钥匙：已登记' && [ \"\$(cat '$SB/db/machine.key')\" = '$keybefore' ]"
check "  … machine.key.ok says the hub took it, and that run signed its requests (#3710)" \
  sh -c "[ \"\$(cat '$SB/db/machine.key.ok' 2>/dev/null)\" = '$KID https://hub.test' ] && [ -s '$HUBD/sigs' ]"
rm -f "$HUBD/nodekey"
run
check "the hub forgot it: the signature's 401 falls back to the token, registered again with the same key" \
  sh -c "[ $RC = 0 ] && printf '%s' \"\$OUT\" | grep -q '^✓ 机器钥匙' && [ \"\$(cat '$HUBD/nodekey')\" = '$KID' ]"

echo "H  a hub switch: the state backed up first, the old key's 409 answered by a new key, every login follows"
sandbox
run --join "$CODE1"
for f in fleet_node_sig.py fleet_ed25519.py fleet-node-supervisor.py fleet-login.py; do cp "$BIN/$f" "$SB/root/current/bin/"; done
run
check "before the switch: converged on the first hub, its key registered" \
  sh -c "[ $RC = 0 ] && [ -s '$SB/db/machine.key' ] && [ -s '$HUBD/nodekey' ]"
# a login the daemon runs, holding the first hub's token; its own fleet.conf names that hub
LH="$SB/Users/tenant"; mkdir -p "$SB/db/logins" "$LH/.config/claude-fleet"
printf 'CCQUOTA_HUB_URL=https://hub.test\nCCQUOTA_TOKEN=ltok-old\nCCQUOTA_FLEET=1\n' > "$SB/db/logins/tenant.env"
printf 'export FLEET_HUB_URL="https://hub.test"\nexport FLEET_SHELL=1\n' > "$LH/.config/claude-fleet/fleet.conf"
python3 -c 'import json,os,sys; json.dump({"tenant": {"uid": os.getuid(), "gid": os.getgid(), "home": sys.argv[2]}}, open(sys.argv[1], "w"))' "$SB/passwd.json" "$LH"
python3 -c 'import json,sys,time; json.dump({"tenant": {"managed": True, "since": time.time()}}, open(sys.argv[1], "w"))' "$SB/db/accounts.json"
# the second hub's own door for the login (the supervisor asks it over HTTP): a
# 127.0.0.1 server that mints only for the machine's NEW token
python3 - "$SB/hub2.port" "$HUBD" > /dev/null 2>&1 <<'PY' &
import json, os, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
port_file, hubd = sys.argv[1], sys.argv[2]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
        tok = open(os.path.join(hubd, "token")).read().strip()
        kid = open(os.path.join(hubd, "nodekey")).read().strip()
        auth = self.headers.get("Authorization") or ""
        # the machine's token, or its signature by the key this hub took (as the fake curl)
        signed = bool(kid) and auth.startswith("FleetSig keyid=" + kid + ",")
        # $HUBD/twin: the live root endpoints under this name, one id a line;
        # twin-hubs: the addresses the hub says it is (default: this server's)
        twin = os.path.join(hubd, "twin")
        live = [l.strip() for l in open(twin)] if os.path.exists(twin) else []
        me = "http://127.0.0.1:%d" % self.server.server_address[1]
        hubs = [l.strip() for l in open(os.path.join(hubd, "twin-hubs"))] if os.path.exists(os.path.join(hubd, "twin-hubs")) else [me]
        if self.path == "/v1/node/retire-previous" and signed and body.get("endpoint_id") == "ep_new" and body.get("proofs"):
            # the named twins are retired, no other (what the real hub checks is the Go test's)
            named = body.get("retire") or []
            open(os.path.join(hubd, "retire.calls"), "a").write(" ".join(named) + "\n")
            gone = [i for i in live if i in named]
            open(twin, "w").write("".join(i + "\n" for i in live if i not in named))
            return self.answer(200 if gone else 409, {"machine": "mac-a", "hubs": hubs, "twins": len(live) - len(gone), "results": [{
                "key_id": body["proofs"][0].get("key_id"), "endpoint_id": i, "retired": True,
                "enrolled_at": "2026-01-01T00:00:00Z", "last_heartbeat": "2026-01-02T00:00:00Z"} for i in gone]})
        if self.path != "/v1/node/login-token" or not (auth == "Bearer " + tok or signed):
            self.send_response(401); self.end_headers(); return
        if live and os.path.exists(os.path.join(hubd, "twin-garbled")):  # a root_twin answer that is not JSON
            out = b'{"code":"root_twin","twins":[{"endpoint_id":"ep_prev"'
            self.send_response(409); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
            return
        if live:  # another live root endpoint under this name (409 root_twin) — the words long, as a hub's are
            return self.answer(409, {"error": "another live root endpoint is enrolled as mac-a " + "·" * 700, "code": "root_twin",
                                     "hubs": hubs, "twins": [{"endpoint_id": i, "enrolled_at": "2026-01-01T00:00:00Z",
                                                              "last_heartbeat": "2026-01-02T00:00:00Z", "connected": False} for i in live]})
        open(os.path.join(hubd, "login-token.calls"), "a").write(body.get("login", "") + "\n")
        open(os.path.join(hubd, "login-token.auth"), "a").write(auth.split(" ", 1)[0] + "\n")
        out = json.dumps({"endpoint_id": "ep_l", "login": body.get("login"), "machine": "mac-a", "token": "ltok-new",
                          "hub": "x", "outcome": "issued"}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
    def do_GET(self):
        kid = open(os.path.join(hubd, "nodekey")).read().strip()
        auth = self.headers.get("Authorization") or ""
        if self.path == "/v1/node/self" and kid and auth.startswith("FleetSig keyid=" + kid + ","):
            return self.answer(200, {"endpoint_id": "ep_new", "status": "online"})
        self.send_response(401); self.end_headers()
    def answer(self, code, obj):
        out = json.dumps(obj).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
s = HTTPServer(("127.0.0.1", 0), H)
open(port_file + ".tmp", "w").write(str(s.server_address[1])); os.replace(port_file + ".tmp", port_file)
s.serve_forever()
PY
H2PID=$!
n=50; while [ ! -s "$SB/hub2.port" ] && [ "$n" -gt 0 ]; do sleep 0.1; n=$((n - 1)); done
HUB2="http://127.0.0.1:$(cat "$SB/hub2.port")"
# the switch, first refused at the key: a hub that answers 409 key_taken for
# EVERY key — the new key is refused too, so the old one goes back
printf '*\n' > "$HUBD/key409"; : > "$HUBD/nodekey"
printf '%s\n' "$CODE2" >> "$HUBD/codes"
oldkey="$(cat "$SB/db/machine.key")"; oldok="$(cat "$SB/db/machine.key.ok")"
OUT="$(${FNI_BASH:-bash} "$INST" --hub "$HUB2" --join "$CODE2" 2>&1)"; RC=$?
BK="$(ls "$SB"/fleet-node-backups/fleet-node-*.tar.gz 2>/dev/null | head -n 1)"
check "✓ 备份 before the join: one tar of the state, 600 in a 700 directory, holding the OLD hub's machine.env" \
  sh -c "[ -n '$BK' ] && [ $(mode "$BK" 2>/dev/null || echo x) = 600 ] && [ $(mode "$SB/fleet-node-backups" 2>/dev/null || echo x) = 700 ] \
         && tar -xzOf '$BK' db/machine.env | grep -qx CCQUOTA_TOKEN=tok-1 && printf '%s' \"\$OUT\" | grep -q '^✓ 备份' \
         && ! ls '$SB'/fleet-node-backups/*.tmp >/dev/null 2>&1"
check "✗ 机器钥匙 when the NEW key is refused too: the old key AND its .ok put back, no machine.key.old-* left" \
  sh -c "[ $RC != 0 ] && printf '%s' \"\$OUT\" | grep -q '^✗ 机器钥匙.*旧钥匙已放回' \
         && [ \"\$(cat '$SB/db/machine.key')\" = '$oldkey' ] && [ \"\$(cat '$SB/db/machine.key.ok')\" = '$oldok' ] \
         && ! ls '$SB'/db/machine.key.old-* >/dev/null 2>&1"
check "  … the login still on the old hub (the run stopped before it)" grep -qx CCQUOTA_HUB_URL=https://hub.test "$SB/db/logins/tenant.env"
# a 409 that is not key_taken: the key is kept, nothing rotated
printf 'nk_none\n' > "$HUBD/key409"; : > "$HUBD/keyfail"
OUT="$(${FNI_BASH:-bash} "$INST" --hub "$HUB2" 2>&1)"; RC=$?
check "a 409 for another reason: ✗ 机器钥匙, the key kept, no new one made" \
  sh -c "[ $RC != 0 ] && printf '%s' \"\$OUT\" | grep -q '^✗ 机器钥匙' && [ \"\$(cat '$SB/db/machine.key')\" = '$oldkey' ] && ! ls '$SB'/db/machine.key.old-* >/dev/null 2>&1"
rm -f "$HUBD/keyfail"
# the rerun, NO code (the join is done): the hub holds only the old key for
# another endpoint — that 409 key_taken is answered by a new key, and the login
# that the failed run left behind follows now (compared, not remembered)
printf '%s\n' "$(python3 -I "$BIN/fleet_node_sig.py" keyid "$SB/db/machine.key")" > "$HUBD/key409"
# two keys set aside by earlier switches: with this one, only the newest 2 stay
for t in 1000000001 1000000002; do echo "seed-$t" > "$SB/db/machine.key.old-$t"; echo "x $t" > "$SB/db/machine.key.old-$t.ok"; done
OUT="$(${FNI_BASH:-bash} "$INST" --hub "$HUB2" 2>&1)"; RC=$?
newest=""
for k in "$SB"/db/machine.key.old-*; do case "$k" in *.ok) ;; *) [ -e "$k" ] && newest="$k" ;; esac; done
check "✓ 机器钥匙 after the 409 key_taken: the old key set aside as machine.key.old-*, a new one registered" \
  sh -c "[ $RC = 0 ] && printf '%s' \"\$OUT\" | grep -q 'key_taken' && [ -n '$newest' ] \
         && [ \"\$(cat '$newest')\" = '$oldkey' ] && [ \"\$(cat '$SB/db/machine.key')\" != '$oldkey' ] \
         && [ -s '$HUBD/nodekey' ] && ! grep -qxF \"\$(cat '$HUBD/nodekey')\" '$HUBD/key409'"
check "  … only the newest 2 set-aside keys kept (the oldest and its .ok gone), the old .ok not left behind" \
  sh -c "[ \"\$(ls '$SB'/db/machine.key.old-* | grep -vc '[.]ok$')\" = 2 ] && [ ! -e '$SB/db/machine.key.old-1000000001' ] \
         && [ ! -e '$SB/db/machine.key.old-1000000001.ok' ] && [ -e '$SB/db/machine.key.old-1000000002' ] && [ ! -e '$newest.ok' ]"
check "✓ 登录 tenant on the rerun: its token from the new hub (the machine vouched, signed), the new hub in logins/tenant.env and its fleet.conf" \
  sh -c "printf '%s' \"\$OUT\" | grep -q '^✓ 登录 tenant' && grep -qx CCQUOTA_TOKEN=ltok-new '$SB/db/logins/tenant.env' \
         && grep -qx 'CCQUOTA_HUB_URL=$HUB2' '$SB/db/logins/tenant.env' && grep -qx 'export FLEET_HUB_URL=\"$HUB2\"' '$LH/.config/claude-fleet/fleet.conf' \
         && grep -qx tenant '$HUBD/login-token.calls' && grep -q '^FleetSig' '$HUBD/login-token.auth' && printf '%s' \"\$OUT\" | grep -q 已收敛"
check "  … no token printed" sh -c "! printf '%s' \"\$OUT\" | grep -q 'ltok-new\|tok-2'"
OUT="$(${FNI_BASH:-bash} "$INST" --hub "$HUB2" 2>&1)"; RC=$?
check "  … and again: nothing to follow, no 登录 line, the door not asked again" \
  sh -c "[ $RC = 0 ] && ! printf '%s' \"\$OUT\" | grep -q 登录 && [ \"\$(wc -l < '$HUBD/login-token.calls' | tr -d ' ')\" = 1 ]"
# back on a hub that still holds other live root endpoints under this name
# (409 root_twin, REPORT-3 F1) — two of them, the answer far past 600 bytes
# (read whole, cut only for show — #5937 review 2 M2): named, never retired
# without the operator naming one (--retire-previous=<id>: a clone holds the
# same name and key — review 1 M1, review 2 M3)
printf 'CCQUOTA_HUB_URL=https://hub.test\nCCQUOTA_TOKEN=ltok-old\nCCQUOTA_FLEET=1\n' > "$SB/db/logins/tenant.env"
printf 'ep_prev\nep_clone\n' > "$HUBD/twin"
OUT="$(${FNI_BASH:-bash} "$INST" --hub "$HUB2" 2>&1)"; RC=$?
check "a 409 root_twin (two twins, a long answer) with no --retire-previous: 注意 旧身份 names both (id · enrolled · last heard · not connected) and how to name one; nothing retired" \
  sh -c "[ $RC = 0 ] && printf '%s' \"\$OUT\" | grep -q '^注意 旧身份.*409 root_twin' \
         && printf '%s' \"\$OUT\" | grep -qF 'ep_prev：入册 2026-01-01T00:00:00Z · 最后心跳 2026-01-02T00:00:00Z · 没连着' \
         && printf '%s' \"\$OUT\" | grep -qF 'ep_clone：入册' \
         && printf '%s' \"\$OUT\" | grep -qF -- '--retire-previous=<它的 id>' && [ ! -e '$HUBD/retire.calls' ] \
         && printf '%s' \"\$OUT\" | grep -q '^注意 登录.*tenant'"
OUT="$(${FNI_BASH:-bash} "$INST" --hub "$HUB2" --retire-previous 2>&1)"; RC=$?
check "  … a bare --retire-previous (a blanket yes): usage, exit 2, nothing asked" \
  sh -c "[ $RC = 2 ] && printf '%s' \"\$OUT\" | grep -q 'names an endpoint' && [ ! -e '$HUBD/retire.calls' ]"
OUT="$(${FNI_BASH:-bash} "$INST" --hub "$HUB2" --retire-previous=ep_elsewhere 2>&1)"; RC=$?
check "  … naming an id the hub did not list: 注意 旧身份 says so, nothing asked" \
  sh -c "printf '%s' \"\$OUT\" | grep -q '^注意 旧身份.*ep_elsewhere: not among the twins' && [ ! -e '$HUBD/retire.calls' ]"
: > "$HUBD/twin-garbled"
OUT="$(${FNI_BASH:-bash} "$INST" --hub "$HUB2" --retire-previous=ep_prev 2>&1)"; RC=$?
check "  … a root_twin answer that cannot be read: nothing retired, the reason said" \
  sh -c "printf '%s' \"\$OUT\" | grep -q '^注意 旧身份.*could not be read' && [ ! -e '$HUBD/retire.calls' ]"
rm -f "$HUBD/twin-garbled"
printf 'https://somewhere-else.invalid\n' > "$HUBD/twin-hubs"
OUT="$(${FNI_BASH:-bash} "$INST" --hub "$HUB2" --retire-previous=ep_prev 2>&1)"; RC=$?
check "  … a hub whose own addresses do not include machine.env's: nothing signed, nothing asked" \
  sh -c "printf '%s' \"\$OUT\" | grep -q '^注意 旧身份.*does not name' && [ ! -e '$HUBD/retire.calls' ]"
rm -f "$HUBD/twin-hubs"
OUT="$(${FNI_BASH:-bash} "$INST" --hub "$HUB2" --retire-previous=ep_prev 2>&1)"; RC=$?
check "  … --retire-previous=ep_prev: only ep_prev retired (✓ 旧身份 · enrolled · last heard), ep_clone left — the login still behind" \
  sh -c "printf '%s' \"\$OUT\" | grep -qF 'ep_prev（入册 2026-01-01T00:00:00Z，最后心跳 2026-01-02T00:00:00Z' \
         && [ \"\$(cat '$HUBD/retire.calls')\" = ep_prev ] && [ \"\$(cat '$HUBD/twin')\" = ep_clone ] \
         && ! printf '%s' \"\$OUT\" | grep -q '^✓ 登录 tenant' && printf '%s' \"\$OUT\" | grep -q '^注意 登录.*tenant'"
OUT="$(${FNI_BASH:-bash} "$INST" --hub "$HUB2" --retire-previous ep_clone 2>&1)"; RC=$?
check "  … then --retire-previous ep_clone (the space form): retired, the login follows" \
  sh -c "[ $RC = 0 ] && printf '%s' \"\$OUT\" | grep -qF '✓ 旧身份 入口撤掉了本机以前的 root endpoint ep_clone' \
         && [ ! -s '$HUBD/twin' ] && printf '%s' \"\$OUT\" | grep -q '^✓ 登录 tenant' \
         && grep -qx CCQUOTA_TOKEN=ltok-new '$SB/db/logins/tenant.env'"
kill "$H2PID" 2>/dev/null; wait "$H2PID" 2>/dev/null
# a login that cannot follow (the door is gone): a run that did not join — a
# container's every start, a rerun — says so and goes on (exit 0, the logins
# start with what they hold, the next run tries again); FLEET_NODE_SERVICE=
# foreground the same; only the run that JOINED fails
printf 'CCQUOTA_HUB_URL=https://hub.test\nCCQUOTA_TOKEN=ltok-old\nCCQUOTA_FLEET=1\n' > "$SB/db/logins/tenant.env"
OUT="$(${FNI_BASH:-bash} "$INST" --hub "$HUB2" 2>&1)"; RC=$?
check "follow-hub fails on a run that did not join: 注意 登录, exit 0, 已收敛 says who is behind" \
  sh -c "[ $RC = 0 ] && printf '%s' \"\$OUT\" | grep -q '^注意 登录.*tenant' && printf '%s' \"\$OUT\" | grep -q '^已收敛（登录还没跟上入口： tenant'"
OUT="$(FLEET_NODE_SERVICE=foreground ${FNI_BASH:-bash} "$INST" --hub "$HUB2" 2>&1)"; RC=$?
check "  … FLEET_NODE_SERVICE=foreground (a container's start): the same, exit 0" \
  sh -c "[ $RC = 0 ] && printf '%s' \"\$OUT\" | grep -q '^注意 登录'"
# the hub no longer knows this machine (its token, its key): a new join
echo stale > "$HUBD/token"; : > "$HUBD/nodekey"; printf '%s\n' "$CODE3" >> "$HUBD/codes"
OUT="$(${FNI_BASH:-bash} "$INST" --hub "$HUB2" --join "$CODE3" 2>&1)"; RC=$?
check "  … the run that joined: ✗ 登录, exit 1" sh -c "[ $RC = 1 ] && printf '%s' \"\$OUT\" | grep -q '^✗ 登录'"

echo "L  Linux with no login (#4010): never 已收敛, the next step named"
sandbox_linux
run --join "$CODE1"
check "account ops on (the default): exit 0, no 已收敛, the hub's first create named" \
  sh -c "[ $RC = 0 ] && ! printf '%s' \"\$OUT\" | grep -q 已收敛 && printf '%s' \"\$OUT\" | grep -q '^已加入，还没有账号' && printf '%s' \"\$OUT\" | grep -q 'fleet hub accounts assign'"
check "  … FLEET_NODE_ACCOUNT_OPS=1 written" grep -qx FLEET_NODE_ACCOUNT_OPS=1 "$SB/db/machine.env"
OUT="$(FLEET_NODE_ACCOUNT_OPS=0 ${FNI_BASH:-bash} "$INST" --hub https://hub.test 2>&1)"; RC=$?
check "account ops off: ✗ 账号, exit 1, the --login rerun named" \
  sh -c "[ $RC = 1 ] && printf '%s' \"\$OUT\" | grep -q '^✗ 账号' && printf '%s' \"\$OUT\" | grep -q -- '--login <账号> --login-join-file'"
printf 'CCQUOTA_TOKEN=t\n' > "$SB/db/logins/alice.env"
run
check "a login here: 已收敛" sh -c "[ $RC = 0 ] && printf '%s' \"\$OUT\" | grep -q '^已收敛'"

echo "U  under umask 077 (#4010): the runtime is 0755 / 0644 all the same"
sandbox_linux
OUT="$(umask 077; ${FNI_BASH:-bash} "$INST" --hub https://hub.test --join "$CODE1" 2>&1)"; RC=$?
check "installed" [ "$RC" = 0 ]
OUT="$(umask_free "$SB/root/$V1")"
check "every directory of the runtime 0755, every file readable by all" [ -z "$OUT" ]

echo "R  the hub's credential relay (#4010) → expected.json, into every login"
sandbox_linux
run --join "$CODE1"
check "a hub with no relay: no 中转 line, no cred_relay_url" \
  sh -c "! printf '%s' \"\$OUT\" | grep -q 中转 && ! grep -q cred_relay_url '$SB/db/expected.json'"
python3 - "$HUBD/desired.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["cred_relay_url"] = "https://relay.example.com"
json.dump(d, open(sys.argv[1], "w"))
PY
run
check "a hub with one: expected.json carries it, 跳过 中转 (no login yet: each new one gets it)" \
  sh -c "[ $RC = 0 ] && grep -q '\"cred_relay_url\": \"https://relay.example.com\"' '$SB/db/expected.json' && printf '%s' \"\$OUT\" | grep -q '^跳过 中转：入口的中转 https://relay.example.com'"

echo "W  a container holding its identity waits out a hub that does not answer (#5813)"
sandbox
run --join "$CODE1"
check "joined" [ "$RC" = 0 ]
touch "$HUBD/down"
( sleep 3; rm -f "$HUBD/down" ) &
OUT="$(FLEET_NODE_UPDATE_OWNER=sidecar FLEET_NODE_JOIN_WAIT=60 bash "$INST" --hub https://hub.test 2>&1)"; RC=$?
wait
check "the hub came back: 跳过 加入, no exit, no re-enrol" \
  sh -c "printf '%s' \"\$OUT\" | grep -q '^… 加入：入口暂时没有答（000）' && printf '%s' \"\$OUT\" | grep -q '^跳过 加入' && [ \"\$(cat '$HUBD/joins')\" = 1 ]"
touch "$HUBD/down"
OUT="$(FLEET_NODE_UPDATE_OWNER=sidecar FLEET_NODE_JOIN_WAIT=1 bash "$INST" --hub https://hub.test 2>&1)"; RC=$?
rm -f "$HUBD/down"
check "a hub still silent after FLEET_NODE_JOIN_WAIT: ✗ 加入 as before" \
  sh -c "[ $RC = 1 ] && printf '%s' \"\$OUT\" | grep -q '^✗ 加入：persisted machine identity'"
echo "tok-gone" > "$HUBD/token"
t0=$(date +%s)
OUT="$(FLEET_NODE_UPDATE_OWNER=sidecar FLEET_NODE_JOIN_WAIT=60 bash "$INST" --hub https://hub.test 2>&1)"; RC=$?
check "the hub's own 401: ✗ 加入 at once, no wait" \
  sh -c "[ $RC = 1 ] && [ \$(( \$(date +%s) - $t0 )) -lt 20 ] && ! printf '%s' \"\$OUT\" | grep -q '暂时没有答'"

echo "F  the old roads on a managed machine"
OUT="$(FLEET_CONF_DIR="$SB/conf" bash "$BIN/fleet-node.sh" join --help 2>&1 >/dev/null)"
check "fleet node join points at fleet node install" sh -c "printf '%s' \"\$OUT\" | grep -q '托管机器.*sudo fleet node install --join'"
rm "$SB/db/machine.env"
OUT="$(FLEET_CONF_DIR="$SB/conf" bash "$BIN/fleet-node.sh" join --help 2>&1 >/dev/null)"
check "… not on an unmanaged one" [ -z "$OUT" ]
grep -q 'managed_hint$' <(sed -n '/^cmd_on() {/,/^}/p' "$BIN/fleet-host.sh")
check "fleet host on says it too" [ $? = 0 ]
OUT="$(bash "$BIN/fleet-node.sh" install --help 2>&1)"
check "fleet node install dispatches to fleet-node-install.sh" sh -c "printf '%s' \"\$OUT\" | grep -q 'make this Mac a MANAGED machine'"

echo "P  a new person's pod: its state holds only its own lock, its parent is the image's (no 备份, the join goes on)"
sandbox
mkdir -p "$SB/db" "$SB/ro"; : > "$SB/db/container.lock"; chmod 555 "$SB/ro"
OUT="$(FLEET_NODE_SERVICE=foreground FLEET_NODE_BACKUP_DIR="$SB/ro/fleet-node-backups" ${FNI_BASH:-bash} "$INST" --hub https://hub.test --join "$CODE1" 2>&1)"; RC=$?
chmod 755 "$SB/ro"
check "a container's first join: ✓ 加入, no 备份 line, nothing made beside the state" \
  sh -c "printf '%s' \"\$OUT\" | grep -q '^✓ 加入' && ! printf '%s' \"\$OUT\" | grep -q '备份' && [ ! -e '$SB/ro/fleet-node-backups' ]"

echo
echo "fleet-node-install-selftest: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
