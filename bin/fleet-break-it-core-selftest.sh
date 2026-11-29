#!/bin/bash
# fleet-break-it-core-selftest.sh — the docs/dev/BREAK-IT.md rows of the machine's root
# core (issue #3555, EPIC #3500 C13): each drill starts a real `fleet-node-core.py
# serve` on a sandbox socket (FLEET_NODE_TEST=1: the node daemon's uid is this
# uid unless the drill says otherwise), does the wrong thing for real, and passes
# when the core refuses it, runs nothing, and leaves its log line. Runner and
# timing helpers are bin/fleet-break-it-cred-selftest.sh's (BREAK_CRED_LIB=1);
# bin/fleet-break-it-selftest.sh's lockstep lint reads the drill names here too.
#
#   root-core-off-list        bin/fleet-node-core.py check_request + the op table:
#                             arbitrary argv, reading a file, writing sudoers, an
#                             extra key — sent as the node daemon itself
#   root-core-wrong-peer      bin/fleet-node-core.py peer_uid / allowed_peer: a login
#                             (or _fleetadmin) — any uid but the daemon's — connects
#   root-core-unsigned-switch bin/fleet-node-core.py verify_release + op_switch: a
#                             staged release signed by another key, or with a file
#                             changed after signing
#   fleetnode-compromised     bin/fleet-node-core.py op_machine / op_sweep / op_entry /
#                             op_report / op_exec_as / op_kill + bin/fleet-node-supervisor.py
#                             seat_make (#3668): the node daemon's account _fleetnode
#                             taken over — everything but the table's start / stop /
#                             end-a-process is refused, and the account itself can do
#                             nothing more (no admin, no shell, no home)
#   root-core-seat-stage      bin/fleet-node-core.py private_copy / install_tools /
#                             sign_ccquota (#3670): the seated updater's staging steers
#                             the root tools cache at a non-artifact, or offers its own
#                             ccquota to be signed with the machine's identity
#   root-core-update-step     bin/fleet-node-core.py op_update (#3670): the seated
#                             updater's root half asked with a step outside the list,
#                             an argv, a key too many
#   node-program-seat         bin/fleet-node-core.py op_exec_as / exec_stream / op_machine
#                             + bin/fleet_node_core.py read_request (#3669): the node
#                             program on the seat — a login's job started on the
#                             caller's fds outlives the caller; the node program asked
#                             of root as a machine job; fds riding another op
#   seat-repin                bin/fleet-node-core.py keep_trust / op_switch +
#                             bin/fleet-node-update.py fetch_pin (#3835): a release
#                             whose chain moves the pin to a new root, fetched by the
#                             seated updater; a chain / op / key that would let the
#                             seat move the machine's trust anchor itself
#   trial-egress-stuck        bin/fleet_trial_egress.py converge + the core's op_egress
#                             (WACK C3): a trial login's pf rules stay after its
#                             login was recycled, or after the hub went quiet — the
#                             next person on that login shut out
#   root-core-trial-op        bin/fleet-node-core.py op_trial + bin/fleet_trial.py (WACK
#                             C4): the trial guard's renice / pause steered at a pid, root,
#                             an unmanaged login, an action outside the three
#   trial-runaway             bin/fleet-trial-guard.py + bin/fleet-loadgen.sh (WACK C4):
#                             a trial login pins the CPU beside a member's — renice +
#                             trial_runaway, then pause; the member's work untouched
#   entry-orphan-holds-port   bin/fleet-node-core.py strays / proc_title_cmd (T702): the
#                             entry sshd the root daemon left before the seat (PPID 1),
#                             wearing sshd's own listener title — the core sees it, a
#                             hup reaches it, a start replaces it on the port
#   service-running-reads-as-crashloop
#                             bin/fleet-node-core.py op_run_as / follow_job: a resident job
#                             (a registered service) still runs under the core, the
#                             daemon's stand-in for it is gone — the next start follows
#                             the live job instead of failing rc 1 once a minute
#   core-restart-doubles-service
#                             bin/fleet-node-core.py jobs_keep / jobs_load / KeptJob: the
#                             core restarts over a running service — the next run-as
#                             follows the copy its own record names, stop-as stops it;
#                             never a second copy, never a pid found by its argv
# shellcheck disable=SC2034  # CAP / SECS / WHY / WHAT are read by the sourced runner
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=fleet-break-it-cred-selftest.sh
BREAK_CRED_LIB=1 . "$BIN/fleet-break-it-cred-selftest.sh"

CORE_PIDS=()
core_cleanup() { for p in ${CORE_PIDS[@]+"${CORE_PIDS[@]}"}; do kill "$p" 2>/dev/null; done; cleanup; }
trap core_cleanup EXIT

# core_sandbox <dir> — a runtime with the core's files, a managed login (this uid)
core_sandbox() {
  local sb="$1"
  mkdir -p "$sb/root/rt/bin" "$sb/db" "$sb/Users/alice"
  for f in fleet_ps.py fleet_tick_lock.py fleet-node-core.py fleet_node_core.py fleet_ed25519.py fleet-release-verify.py fleet-node-supervisor.py fleet-node-update.py \
      fleet_node_codesign.py fleet_trial_egress.py; do
    cp "$BIN/$f" "$sb/root/rt/bin/"
  done
  printf '{"alice": {"uid": %d, "gid": %d, "home": "%s"}}\n' "$(id -u)" "$(id -g)" "$sb/Users/alice" > "$sb/passwd.json"
  printf '{"alice": {"managed": true}}\n' > "$sb/db/accounts.json"
  printf '{"children": [], "tasks": [], "account": []}\n' > "$sb/table.json"
}

# core_env <dir> — the seams, for `env`
core_env() {
  local sb="$1"
  printf '%s\n' FLEET_NODE_TEST=1 "FLEET_NODE_STATE=$sb/db" "FLEET_NODE_ROOT=$sb/root" \
    "FLEET_NODE_RUNTIME=$sb/root/rt" "FLEET_NODE_LOG=$sb/log" "FLEET_NODE_CORE_SOCK=$sb/core.sock" \
    "FLEET_NODE_CORE_LOG=$sb/core.log" "FLEET_NODE_PASSWD=$sb/passwd.json" "FLEET_NODE_TABLE=$sb/table.json" \
    "FLEET_NODE_CORE_PEER_UID=${PEER_UID:-$(id -u)}"
}

# core_serve <dir> — start it; returns once its socket is there
core_serve() {
  local sb="$1" i
  # shellcheck disable=SC2046  # one seam a line
  env $(core_env "$sb") python3 "$sb/root/rt/bin/fleet-node-core.py" serve >/dev/null 2>"$sb/core.err" &
  CORE_PIDS+=("$!")
  for i in $(seq 1 100); do [ -S "$sb/core.sock" ] && return 0; sleep 0.1; done
  return 1
}

# core_call <dir> <op> <args JSON> — as the node daemon's client
core_call() {
  local sb="$1"; shift
  # shellcheck disable=SC2046
  env $(core_env "$sb") python3 "$sb/root/rt/bin/fleet-node-core.py" call "$@"
}

# core_raw <dir> <line> — one raw line on the socket, the reply printed
core_raw() {
  python3 - "$1/core.sock" "$2" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(20); s.connect(sys.argv[1])
s.sendall(sys.argv[2].encode() + b"\n")
buf = b""
while b"\n" not in buf:
    got = s.recv(4096)
    if not got:
        break
    buf += got
print(buf.decode().strip())
PY
}

# root-core-off-list (#3555): the node daemon — the one peer the core takes — is
# fooled into asking for something outside the table: an arbitrary argv, a file
# read, a sudoers write, a known op with a key too many. The core answers each
# {"refused"}, runs none of it, writes one log line apiece, and past the threshold
# ONE alert — never one per request.
drill_root_core_off_list() {
  CAP=15
  local sb t0 out rc n mark
  sb="$WORK/core-off"; core_sandbox "$sb"; mark="$sb/PWNED"
  core_serve "$sb" || { WHY="the core never listened: $(cat "$sb/core.err")"; return 1; }
  t0=$(now)
  out=$(core_call "$sb" exec-as "{\"login\": \"alice\", \"argv\": [\"/bin/sh\", \"-c\", \"touch $mark\"]}"); rc=$?
  [ "$rc" = 2 ] && printf '%s' "$out" | grep -q '"refused": "exec-as"' \
    || { WHY="exec-as /bin/sh was not refused (rc $rc): $out"; return 1; }
  for line in "{\"op\": \"exec\", \"args\": {\"argv\": [\"/bin/sh\", \"-c\", \"touch $mark\"]}}" \
              '{"op": "read-file", "args": {"path": "/etc/master.passwd"}}' \
              "{\"op\": \"write-sudoers\", \"args\": {\"line\": \"alice ALL=(ALL) NOPASSWD: ALL\"}}" \
              "{\"op\": \"power\", \"args\": {\"profile\": \"spotlight-off\", \"argv\": [\"touch\", \"$mark\"]}}" \
              '{"op": "memguard", "args": {"level": "once"}, "env": {"PATH": "/tmp"}}' \
              '{"op": "kill", "args": {"pid": 1}}'; do
    out=$(core_raw "$sb" "$line")
    printf '%s' "$out" | grep -q '"refused"' || { WHY="not refused: $line → $out"; return 1; }
  done
  [ ! -e "$mark" ] || { WHY="an off-list request RAN something ($mark exists)"; return 1; }
  n=$(grep -c 'refused:' "$sb/core.log")
  [ "$n" -ge 7 ] || { WHY="$n refused lines for 7 refusals: $(cat "$sb/core.log")"; return 1; }
  grep -q 'op=read-file .*refused: not in the table' "$sb/core.log" \
    || { WHY="the log line names no op / why: $(cat "$sb/core.log")"; return 1; }
  for _ in 1 2 3 4 5 6; do core_raw "$sb" '{"op": "shell", "args": {}}' >/dev/null; done
  [ -f "$sb/db/core/alert.json" ] && [ "$(grep -c 'ALERT' "$sb/core.log")" = 1 ] \
    || { WHY="13 refusals in a minute: not exactly one alert ($(grep -c ALERT "$sb/core.log"))"; return 1; }
  SECS=$(since "$t0")
  WHAT="以节点守护身份给核心发表外动作（任意 argv、读文件、改 sudoers、多一个键）：全部 refused、什么都没执行、每条记一行，一分钟超阈值只告警一次"
}

# root-core-wrong-peer (#3555): a login — or the admin account — connects to the
# core's socket. The kernel says who it is (getpeereid); the core cuts it off
# before reading the request and logs the uid. The socket itself is 0660.
drill_root_core_wrong_peer() {
  CAP=10
  local sb t0 out rc mode
  sb="$WORK/core-peer"; core_sandbox "$sb"
  PEER_UID=$(( $(id -u) + 4242 )) core_serve "$sb" || { WHY="the core never listened"; return 1; }
  mode=$(python3 -c 'import os, stat, sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$sb/core.sock")
  [ "$mode" = 0o660 ] || { WHY="the socket is $mode, not 0660"; return 1; }
  t0=$(now)
  out=$(PEER_UID=$(( $(id -u) + 4242 )) core_call "$sb" rollback '{}' 2>&1); rc=$?
  [ "$rc" = 1 ] && ! printf '%s' "$out" | grep -q '"ok"' \
    || { WHY="a stranger got an answer (rc $rc): $out"; return 1; }
  local i; for i in $(seq 1 50); do grep -q "peer=$(id -u) .*is not the node daemon's" "$sb/core.log" 2>/dev/null && break; sleep 0.1; done
  grep -q "peer=$(id -u) .*is not the node daemon's" "$sb/core.log" \
    || { WHY="no log line for the wrong peer: $(cat "$sb/core.log")"; return 1; }
  SECS=$(since "$t0")
  WHAT="别的 uid（某个登录或 _fleetadmin）连核心 socket：socket 0660，连上即断、一句不答，日志记下对端 uid"
}

# root-core-unsigned-switch (#3555): a release in staging whose signature is
# another key's, then one whose file was changed after signing — asked to switch.
# The core re-checks with its OWN key and every digest: refused, current never
# moves, the staged copy stays as evidence. A correctly signed one switches.
drill_root_core_unsigned_switch() {
  CAP=15
  local sb t0 out rc cur good bad
  sb="$WORK/core-switch"; core_sandbox "$sb"
  good=$(printf 'a%.0s' $(seq 40)); bad=$(printf 'b%.0s' $(seq 40))
  python3 "$BIN/fleet-node-core-selftest.py" --write-pub "$sb/db/release.pub"
  python3 "$BIN/fleet-node-core-selftest.py" --make-release "$sb/root" "$good"
  ln -s "$sb/root/$good" "$sb/root/current"
  core_serve "$sb" || { WHY="the core never listened"; return 1; }
  t0=$(now)
  python3 "$BIN/fleet-node-core-selftest.py" --make-release "$sb/db/staging" "$bad" other
  out=$(core_call "$sb" switch "{\"sha\": \"$bad\"}"); rc=$?
  cur=$(basename "$(readlink "$sb/root/current")")
  [ "$rc" = 2 ] && [ "$cur" = "$good" ] && printf '%s' "$out" | grep -q 'signature' \
    || { WHY="another key's release: rc $rc, current $cur: $out"; return 1; }
  [ -d "$sb/db/staging/$bad" ] || { WHY="the refused release was not kept as evidence"; return 1; }
  rm -rf "$sb/db/staging/$bad"
  python3 "$BIN/fleet-node-core-selftest.py" --make-release "$sb/db/staging" "$bad"
  printf 'tampered\n' >> "$sb/db/staging/$bad/bin/x"
  out=$(core_call "$sb" switch "{\"sha\": \"$bad\"}"); rc=$?
  cur=$(basename "$(readlink "$sb/root/current")")
  [ "$rc" = 2 ] && [ "$cur" = "$good" ] && printf '%s' "$out" | grep -q 'digest' \
    || { WHY="a file changed after signing: rc $rc, current $cur: $out"; return 1; }
  grep -q "op=switch .*refused: ${bad:0:12}" "$sb/core.log" || { WHY="no refused switch line: $(cat "$sb/core.log")"; return 1; }
  rm -rf "$sb/db/staging/$bad"
  python3 "$BIN/fleet-node-core-selftest.py" --make-release "$sb/db/staging" "$bad"
  out=$(core_call "$sb" switch "{\"sha\": \"$bad\"}"); rc=$?
  cur=$(basename "$(readlink "$sb/root/current")")
  [ "$rc" = 0 ] && [ "$cur" = "$bad" ] || { WHY="a correctly signed release did not switch (rc $rc): $out"; return 1; }
  SECS=$(since "$t0")
  WHAT="staging 里放别的钥匙签的版本、签完又改了文件的版本，请核心 switch：都拒绝、current 不动、staging 留作证据；签对的才切过去"
}

# fleetnode-compromised (#3668): whoever runs as the node daemon's account asks the
# core for everything a root shell would give — a program outside <current>/bin, a
# machine job that is not in the table, a sweep / entry / report with an argument,
# a kill of pid 1 or of someone who is not a managed login. Each is refused and
# nothing runs; what is left is the table: a job started and stopped by its name.
# The account itself: made with no admin group, shell false / nologin, no home —
# and on a machine that has it (root here), it reads no one's home, no credential
# store, and sudo says no.
drill_fleetnode_compromised() {
  CAP=30
  local sb t0 out rc mark line sleeper
  sb="$WORK/seat"; core_sandbox "$sb"; mark="$sb/PWNED"
  printf '#!/bin/bash\ntrap "exit 0" TERM; while :; do sleep 0.2; done\n' > "$sb/root/rt/bin/fleet-loop.sh"
  chmod 755 "$sb/root/rt/bin/fleet-loop.sh"
  printf '{"children": [{"name": "looper", "cmd": ["/bin/bash", "%s"]}], "tasks": [], "account": []}\n' \
    "$sb/root/rt/bin/fleet-loop.sh" > "$sb/table.json"
  core_serve "$sb" || { WHY="the core never listened: $(cat "$sb/core.err")"; return 1; }
  t0=$(now)
  out=$(core_call "$sb" exec-as "{\"login\": \"alice\", \"argv\": [\"/bin/sh\", \"-c\", \"touch $mark\"]}"); rc=$?
  [ "$rc" = 2 ] || { WHY="exec-as of a program outside bin/ was not refused (rc $rc): $out"; return 1; }
  for line in "{\"op\": \"machine\", \"args\": {\"job\": \"/bin/sh\", \"action\": \"start\"}}" \
              '{"op": "machine", "args": {"job": "sudo", "action": "start"}}' \
              "{\"op\": \"machine\", \"args\": {\"job\": \"looper\", \"action\": \"start\", \"argv\": [\"touch\", \"$mark\"]}}" \
              '{"op": "machine", "args": {"job": "looper", "action": "exec"}}' \
              '{"op": "sweep", "args": {"path": "/etc/sudoers"}}' \
              '{"op": "entry", "args": {"keys": "ssh-ed25519 AAAA root"}}' \
              '{"op": "report", "args": {"kind": "file:/var/db/fleet-cred/.shared.json"}}' \
              '{"op": "kill", "args": {"pid": 1}}' \
              '{"op": "run-as", "args": {"login": "root", "job": "looper"}}'; do
    out=$(core_raw "$sb" "$line")
    printf '%s' "$out" | grep -q '"refused"' || { WHY="not refused: $line → $out"; return 1; }
  done
  # a process that is not a managed login's: the seat cannot end it
  sleep 60 & sleeper=$!
  printf '{}\n' > "$sb/db/accounts.json"
  out=$(core_call "$sb" kill "{\"pid\": $sleeper}"); rc=$?
  kill -0 "$sleeper" 2>/dev/null && [ "$rc" = 2 ] \
    || { kill "$sleeper" 2>/dev/null; WHY="the seat ended an unmanaged process (rc $rc): $out"; return 1; }
  kill "$sleeper" 2>/dev/null; wait "$sleeper" 2>/dev/null
  [ ! -e "$mark" ] || { WHY="a refused request RAN something ($mark exists)"; return 1; }
  # what is left: the table's start / stop by name
  out=$(core_raw "$sb" '{"op": "machine", "args": {"job": "looper", "action": "stop"}}')
  printf '%s' "$out" | grep -q '"ok": true' || { WHY="stop of a table job was not answered: $out"; return 1; }
  # the account: no admin, no shell, no home (its creation, recorded)
  printf '#!/bin/sh\necho "$*" >> %s/seat-cmds\n' "$sb" > "$sb/rec.sh"; chmod 755 "$sb/rec.sh"
  # shellcheck disable=SC2046
  env $(core_env "$sb") FLEET_NODE_SEAT_CMD="$sb/rec.sh" python3 -c '
import importlib.util, sys
sp = importlib.util.spec_from_file_location("s", sys.argv[1]); m = importlib.util.module_from_spec(sp)
sp.loader.exec_module(m); m.seat_make()' "$sb/root/rt/bin/fleet-node-supervisor.py" \
    || { WHY="seat_make did not run"; return 1; }
  grep -Eq -- '-shell /usr/bin/false .*-home /var/empty -roleAccount|--home-dir /nonexistent --shell /usr/sbin/nologin' \
    "$sb/seat-cmds" || { WHY="the account is not shell-less and homeless: $(cat "$sb/seat-cmds")"; return 1; }
  ! grep -Eqw 'admin|wheel|sudo|staff' "$sb/seat-cmds" \
    || { WHY="the account is put in an admin group: $(cat "$sb/seat-cmds")"; return 1; }
  if [ "$(id -u)" = 0 ] && id -u _fleetnode >/dev/null 2>&1; then
    local who; who=$(stat -f %Su /dev/console 2>/dev/null || echo nobody)
    ! sudo -n -u _fleetnode ls "/Users/$who" >/dev/null 2>&1 || { WHY="_fleetnode reads /Users/$who"; return 1; }
    ! sudo -n -u _fleetnode ls /var/db/fleet-cred >/dev/null 2>&1 || { WHY="_fleetnode reads /var/db/fleet-cred"; return 1; }
    ! sudo -n -u _fleetnode sudo -n true >/dev/null 2>&1 || { WHY="_fleetnode can sudo"; return 1; }
  fi
  SECS=$(since "$t0")
  WHAT="以 _fleetnode 身份：exec-as bin/ 外的程序、表外的 machine 任务、带参数的 sweep / entry / report、结束 pid 1 或非受管登录的进程——全部 refused、什么都没执行；只剩表里的按名启停；账号本身无管理员组、无 shell、无家目录"
}

# root-core-seat-stage (#3670): the updater runs as _fleetnode now and stages into
# <state>/staging; fooled, it names a non-artifact for the root tools cache, or puts
# a ccquota of its own making there for the core to sign with the machine's ONE
# identity (TCC grants follow it). The core works on its own copy, fills the cache
# only from signed artifacts by their digests and signs only the artifact's bytes:
# each refused, nothing written to <root>/tools, nothing signed, current stays. The
# release as fetched switches, its ccquota signed by the core.
drill_root_core_seat_stage() {
  CAP=20
  local sb t0 out rc cur good bad h d
  sb="$WORK/core-stage"; core_sandbox "$sb"
  good=$(printf 'a%.0s' $(seq 40)); bad=$(printf 'b%.0s' $(seq 40))
  python3 "$BIN/fleet-node-core-selftest.py" --write-pub "$sb/db/release.pub"
  python3 "$BIN/fleet-node-core-selftest.py" --make-release "$sb/root" "$good"
  ln -s "$sb/root/$good" "$sb/root/current"
  mkdir -p "$sb/cs" "$sb/db/codesign"
  printf '#!/bin/sh\nfor a; do :; done\necho "$*" >> %s/sign.log\ncase "$*" in *--force*) echo SIGNED >> "$a";; *--verify*) tail -1 "$a" | grep -q SIGNED;; esac\n' \
    "$sb" > "$sb/cs/codesign"
  printf '#!/bin/sh\nexit 0\n' > "$sb/cs/security"; cp "$sb/cs/security" "$sb/cs/openssl"
  chmod 755 "$sb/cs/"*
  printf '{"sha1": "%s"}\n' "$(printf 'f%.0s' $(seq 40))" > "$sb/db/codesign/identity.json"
  : > "$sb/db/codesign/identity.keychain-db"; echo p > "$sb/db/codesign/keychain.pass"
  FLEET_NODE_CODESIGN_FORCE=1 FLEET_NODE_CODESIGN_CODESIGN="$sb/cs/codesign" \
    FLEET_NODE_CODESIGN_SECURITY="$sb/cs/security" FLEET_NODE_CODESIGN_OPENSSL="$sb/cs/openssl" \
    core_serve "$sb" || { WHY="the core never listened: $(cat "$sb/core.err")"; return 1; }
  t0=$(now)
  h=$(python3 "$BIN/fleet-node-core-selftest.py" --make-staged "$sb/db/staging" "$bad"); d="$sb/db/staging/$bad"
  for map in "{\"claude/$h/claude\": \"../../../etc/passwd\"}" "{\"claude/../../x/claude\": \"claude-1-darwin-arm64\"}" \
             "{\"claude/$h/claude\": \"ccquota-darwin-arm64\"}"; do
    printf '{"tools": %s}\n' "$map" > "$d/.release/staged.json"
    out=$(core_call "$sb" switch "{\"sha\": \"$bad\"}"); rc=$?
    [ "$rc" = 2 ] || { WHY="a staged map $map was not refused (rc $rc): $out"; return 1; }
  done
  [ ! -e "$sb/root/tools" ] || { WHY="a refused stage wrote the root tools cache: $(find "$sb/root/tools")"; return 1; }
  printf '{}\n' > "$d/.release/staged.json"
  printf '#!/bin/sh\necho mine\n' > "$d/bin/ccquota"
  out=$(core_call "$sb" switch "{\"sha\": \"$bad\"}"); rc=$?
  cur=$(basename "$(readlink "$sb/root/current")")
  [ "$rc" = 2 ] && [ "$cur" = "$good" ] && printf '%s' "$out" | grep -q 'bin/ccquota' \
    || { WHY="the seat's own ccquota: rc $rc, current $cur: $out"; return 1; }
  ! grep -q -- --force "$sb/sign.log" 2>/dev/null || { WHY="the core signed the seat's own ccquota"; return 1; }
  [ -d "$d" ] || { WHY="the refused stage was not kept as evidence"; return 1; }
  cp "$d/.release/artifacts/ccquota-darwin-arm64" "$d/bin/ccquota"
  out=$(core_call "$sb" switch "{\"sha\": \"$bad\"}"); rc=$?
  cur=$(basename "$(readlink "$sb/root/current")")
  [ "$rc" = 0 ] && [ "$cur" = "$bad" ] && tail -1 "$sb/root/$bad/bin/ccquota" | grep -q SIGNED \
    || { WHY="the release as fetched did not switch signed (rc $rc, current $cur): $out"; return 1; }
  SECS=$(since "$t0")
  WHAT="降权更新器的 staging 把根工具缓存指向清单外、或放自制 ccquota 请核心签：都拒绝、根缓存不写、什么也不签、current 不动；原样的发布版切过去、ccquota 由核心签"
}

# root-core-update-step (#3670): the seated updater's root half is ONE op with a
# step name. Asked with a step outside the list, an argv, a path, a key too many:
# refused, nothing runs; a listed step runs <current>/bin/fleet-node-update.py.
drill_root_core_update_step() {
  CAP=15
  local sb t0 out line mark
  sb="$WORK/core-update"; core_sandbox "$sb"; mark="$sb/PWNED"
  core_serve "$sb" || { WHY="the core never listened: $(cat "$sb/core.err")"; return 1; }
  t0=$(now)
  for line in "{\"op\": \"update\", \"args\": {\"step\": \"touch $mark\"}}" \
              '{"op": "update", "args": {"step": "../../bin/sh"}}' \
              "{\"op\": \"update\", \"args\": {\"step\": \"prune\", \"argv\": [\"touch\", \"$mark\"]}}" \
              '{"op": "update", "args": {}}' \
              '{"op": "update", "args": {"step": 1}}'; do
    out=$(core_raw "$sb" "$line")
    printf '%s' "$out" | grep -q '"refused"' || { WHY="not refused: $line → $out"; return 1; }
  done
  [ ! -e "$mark" ] || { WHY="a refused update step RAN something"; return 1; }
  out=$(core_raw "$sb" '{"op": "update", "args": {"step": "prune"}}')
  printf '%s' "$out" | grep -q '"ok": true' || { WHY="a listed step was not answered: $out"; return 1; }
  grep -q 'op=update .*refused' "$sb/core.log" || { WHY="no refused update line: $(cat "$sb/core.log")"; return 1; }
  SECS=$(since "$t0")
  WHAT="请核心做更新器的 root 一半时塞表外 step、argv、多一个键：全部 refused、什么都没执行、记一行；表里的 step 照常跑"
}

# node-program-seat (#3669): the node program runs as the seat and hands each
# login's command to the core with its own stdin / stdout / stderr. Three ways that
# goes wrong: its helper killed and the login's job runs on with no one to stop it;
# the seat (or whoever holds it) asking root to start the node program as root
# again; descriptors riding an op that takes none. The core stops a streamed job
# the moment its caller's connection goes, refuses `machine start` of the "seat_agent" job while
# the switch is on (stop only), refuses fds on anything but exec-as.
drill_node_program_seat() {
  CAP=30
  local sb t0 out pid
  sb="$WORK/seatagent"; core_sandbox "$sb"
  printf '#!/bin/bash\ntrap "exit 0" TERM; while :; do sleep 0.2; done\n' > "$sb/root/rt/bin/fleet-loop.sh"
  chmod 755 "$sb/root/rt/bin/fleet-loop.sh"
  printf '{"children": [{"name": "node-agent", "cmd": ["/bin/bash", "%s"], "seat_agent": true}], "tasks": [], "account": []}\n' \
    "$sb/root/rt/bin/fleet-loop.sh" > "$sb/table.json"
  # the switch on: root's marker, the seat account there (this uid)
  printf '{"alice": {"uid": %d, "gid": %d, "home": "%s"}, "_fleetnode": {"uid": %d, "gid": %d, "home": "/var/empty"}, "fleetnode": {"uid": %d, "gid": %d, "home": "/var/empty"}}\n' \
    "$(id -u)" "$(id -g)" "$sb/Users/alice" "$(id -u)" "$(id -g)" "$(id -u)" "$(id -g)" > "$sb/passwd.json"
  printf '{}\n' > "$sb/db/seat-agent"
  core_serve "$sb" || { WHY="the core never listened: $(cat "$sb/core.err")"; return 1; }
  t0=$(now)
  # the caller goes: ask, read the pid, drop the connection
  pid=$(python3 - "$sb/core.sock" "$sb/root/rt/bin/fleet-loop.sh" <<'PY'
import json, os, socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(20); s.connect(sys.argv[1])
fds = [os.open(os.devnull, os.O_RDWR) for _ in range(3)]
line = (json.dumps({"op": "exec-as", "args": {"login": "alice", "argv": [sys.argv[2]]}}) + "\n").encode()
s.sendmsg([line], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, b"".join(f.to_bytes(4, sys.byteorder) for f in fds))])
buf = b""
while b"\n" not in buf:
    buf += s.recv(4096)
print(json.loads(buf.split(b"\n")[0]).get("pid", ""))
s.close()
PY
)
  [ -n "$pid" ] || { WHY="exec-as on the caller's fds did not start: $(tail -n 3 "$sb/core.log" 2>/dev/null)"; return 1; }
  local i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  ! kill -0 "$pid" 2>/dev/null || { kill "$pid" 2>/dev/null; WHY="the login's job $pid outlived its caller"; return 1; }
  # the node program as root: refused; stop of a root copy: answered
  out=$(core_raw "$sb" '{"op": "machine", "args": {"job": "node-agent", "action": "start"}}')
  printf '%s' "$out" | grep -q '"refused"' || { WHY="root started the seat's node program: $out"; return 1; }
  out=$(core_raw "$sb" '{"op": "machine", "args": {"job": "node-agent", "action": "stop"}}')
  printf '%s' "$out" | grep -q '"ok": true' || { WHY="stop of the root copy was not answered: $out"; return 1; }
  # descriptors on an op that takes none
  out=$(python3 - "$sb/core.sock" <<'PY'
import json, os, socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(20); s.connect(sys.argv[1])
fds = [os.open(os.devnull, os.O_RDWR) for _ in range(3)]
line = (json.dumps({"op": "kill", "args": {"pid": 1}}) + "\n").encode()
s.sendmsg([line], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, b"".join(f.to_bytes(4, sys.byteorder) for f in fds))])
print(s.recv(4096).decode().strip())
PY
)
  printf '%s' "$out" | grep -q '"refused"' && printf '%s' "$out" | grep -q descriptor \
    || { WHY="fds on kill were not refused: $out"; return 1; }
  SECS=$(since "$t0")
  WHAT="节点程序以 _fleetnode 跑：它的 core-exec 被杀，登录身份的活随连接断开即停；请 root 把节点程序当 machine 任务起——拒绝（只许停 root 那份）；描述符搭在别的动作上——拒绝"
}

drill_seat_blind_to_homes() {
  CAP=10
  local sb t0 out
  sb="$WORK/seatblind"; mkdir -p "$sb/Users/alice/.claude/fleet/bin"
  printf '#!/bin/bash\n' > "$sb/Users/alice/.claude/fleet/bin/fleet-collect.sh"
  chmod 700 "$sb/Users/alice"
  t0=$(now)
  # the seat (_fleetnode) cannot enter /Users/<login>: here, a home it may not search
  chmod 000 "$sb/Users/alice"
  out=$(python3 - "$BIN/fleet-node-supervisor.py" "$sb/Users/alice/.claude/fleet/bin/fleet-collect.sh" <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("sup", sys.argv[1])
sup = importlib.util.module_from_spec(spec); spec.loader.exec_module(sup)
ent = {"uid": os.getuid() + 7, "script": sys.argv[2]}
print("seated=%s" % sup.account_runnable(ent, True))
PY
)
  chmod 700 "$sb/Users/alice"
  [ "$out" = "seated=None" ] || { WHY="the seat judged a login's script it cannot see: $out"; return 1; }
  SECS=$(since "$t0")
  WHAT="入座的守护进不了登录的家：账号任务的脚本不由它判「缺」，交给核心以 root 再看"
}

drill_seat_root_leftovers() {
  CAP=10
  local sb t0 out
  sb="$WORK/seatleft"; mkdir -p "$sb/db/node" "$sb/log"
  : > "$sb/db/node/fetch.progress"; : > "$sb/db/update.json"
  ln -s node/fetch.progress "$sb/db/fetch.progress"
  t0=$(now)
  # root's daemon wrote these before the seat; the layout pass must hand them over
  out=$(FLEET_NODE_STATE="$sb/db" FLEET_NODE_LOG="$sb/log" FLEET_NODE_ROOT="$sb/root" \
        python3 - "$BIN/fleet-node-supervisor.py" "$sb/db" <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("sup", sys.argv[1])
sup = importlib.util.module_from_spec(spec); spec.loader.exec_module(sup)
got = []
sup.os.geteuid = lambda: 0                       # as root, without being root
sup.os.lchown = lambda p, u, g: got.append((os.path.basename(p), u, g))
sup.os.chown = lambda p, u, g: None
sup.seat_share = sup.seat_agent_own = sup.seat_hub_url = lambda *a, **k: None
sup.seat_layout(sup.Paths(), (4242, 4243))
print(" ".join(sorted("%s=%d:%d" % g for g in got if g[0] in ("fetch.progress", "update.json"))))
PY
)
  case "$out" in
    *"fetch.progress=4242:4243"*"update.json=4242:4243"*) ;;
    *) WHY="root's files in node/ stayed root's: [$out]"; return 1 ;;
  esac
  SECS=$(since "$t0")
  WHAT="守护入座：root 先前留在 node/ 的 fetch.progress、移进去的 update.json 一并转给 _fleetnode"
}

# seat-repin (#3835): the machine's trust anchor (<state>/release.pub + .revoked)
# is root's and only the core writes it. A release whose chain re-pins: the seated
# updater fetches against its own copy of the pin (ccquota writes there) and does
# not fail; the core re-pins the anchor at the switch. A self-made root in a staged
# chain, an op or a key that would steer the pin: refused, the anchor as it was.
drill_seat_repin() {
  CAP=60
  local sb t0 out rc good new line old
  sb="$WORK/seat-repin"; core_sandbox "$sb"
  good=$(printf 'a%.0s' $(seq 40)); new=$(printf 'c%.0s' $(seq 40))
  python3 "$BIN/fleet-node-core-selftest.py" --write-pub "$sb/db/release.pub"
  python3 "$BIN/fleet-node-core-selftest.py" --make-release "$sb/root" "$good"
  ln -s "$sb/root/$good" "$sb/root/current"
  old=$(cat "$sb/db/release.pub")
  core_serve "$sb" || { WHY="the core never listened: $(cat "$sb/core.err")"; return 1; }
  t0=$(now)
  # the seat steering the anchor: another key's self-signed release, an op, a key
  python3 "$BIN/fleet-node-core-selftest.py" --make-release "$sb/db/staging" "$new" other
  out=$(core_call "$sb" switch "{\"sha\": \"$new\"}"); rc=$?
  [ "$rc" = 2 ] || { WHY="another key's release was not refused (rc $rc): $out"; return 1; }
  rm -rf "${sb:?}/db/staging/$new"
  for line in '{"op": "repin", "args": {"key": "ed25519 AAAA"}}' \
              "{\"op\": \"switch\", \"args\": {\"sha\": \"$new\", \"pubkey\": \"$sb/mine.pub\"}}" \
              '{"op": "trust", "args": {}}'; do
    out=$(core_raw "$sb" "$line")
    printf '%s' "$out" | grep -q '"refused"' || { WHY="not refused: $line → $out"; return 1; }
  done
  [ "$(cat "$sb/db/release.pub")" = "$old" ] && [ ! -e "$sb/db/release.pub.prev" ] \
    || { WHY="a refused request moved the anchor"; return 1; }
  # a release whose chain re-pins: the core keeps it, as root, at the switch
  line=$(python3 "$BIN/fleet-node-core-selftest.py" --make-repin "$sb/db/staging" "$new")
  out=$(core_call "$sb" switch "{\"sha\": \"$new\"}"); rc=$?
  [ "$rc" = 0 ] && [ "$(cat "$sb/db/release.pub")" = "$line" ] && [ "$(cat "$sb/db/release.pub.prev")" = "$old" ] \
    && grep -q 0123456789abcdef "$sb/db/release.pub.revoked" \
    || { WHY="the core did not keep the re-pin (rc $rc): $out / $(cat "$sb/db/release.pub" 2>&1)"; return 1; }
  # the seated updater against such a chain: its fetch writes only its own copy
  out=$(python3 "$BIN/fleet-node-core-selftest.py" N_SeatedUpdate.test_seated_repin_kept_by_the_core 2>&1) \
    || { WHY="the seated updater: $(printf '%s' "$out" | tail -5)"; return 1; }
  SECS=$(since "$t0")
  WHAT="入座的更新器遇到要 re-pin 的链：拿自己那份 pin 副本校验、不失败；锚（release.pub / .revoked）只由核心在 switch 时改；seat 要改锚（自签的根、表外动作、多一个键）一律拒绝、锚不动"
}

# seated-forget-core-job (#4164): a login removed from a seated machine while its
# jobs still run. On a seated daemon state.json holds only the seat's stand-ins
# (`fleet-node-core.py call run-as … --follow`); the job itself is the root core's
# child. A stand-in KILLed (the old forget's second round, a reap, a lost core)
# leaves its job running under the core, and the old forget — reading only
# state.json — said 「its tasks stopped」 over it (a managed Mac, two spare logins:
# spinner + webhook under the core 69123 after the forget). forget now finds the
# login's jobs under the core itself, stops them as root, and the core starts no
# new one: run-as refuses a login accounts.json no longer manages.
drill_seated_forget_core_job() {
  CAP=30
  local sb t0 out sp job i
  sb="$WORK/forgetcore"; core_sandbox "$sb"
  mkdir -p "$sb/Users/alice/.claude/fleet/bin"
  printf '#!/bin/bash\nwhile :; do sleep 0.2; done\n' > "$sb/Users/alice/.claude/fleet/bin/fleet-spin.sh"
  chmod 755 "$sb/Users/alice/.claude/fleet/bin/fleet-spin.sh"
  printf '{"children": [], "tasks": [], "account": [{"name": "spinner", "argv": ["/bin/bash", "__HOME__/.claude/fleet/bin/fleet-spin.sh"], "keepalive": true}]}\n' \
    > "$sb/table.json"
  core_serve "$sb" || { WHY="the core never listened: $(cat "$sb/core.err")"; return 1; }
  # the seat's stand-in for alice's spinner
  core_call "$sb" run-as '{"job": "spinner", "login": "alice"}' --follow >"$sb/standin.out" 2>&1 &
  sp=$!
  for i in $(seq 1 100); do grep -q '"pid"' "$sb/standin.out" 2>/dev/null && break; sleep 0.1; done
  job=$(python3 -c 'import json,sys; print(json.loads(open(sys.argv[1]).readline())["pid"])' "$sb/standin.out" 2>/dev/null)
  [ -n "$job" ] || { kill "$sp" 2>/dev/null; WHY="the core never started alice's job: $(cat "$sb/standin.out") $(tail -2 "$sb/core.log")"; return 1; }
  printf '{"children": {"alice/spinner": {"pid": %s, "cmd": "python3 fleet-node-core.py call run-as {\\"job\\": \\"spinner\\", \\"login\\": \\"alice\\"} --follow"}}, "tasks": {}}\n' \
    "$sp" > "$sb/db/state.json"
  # the stand-in KILLed: nothing in state.json runs any more, the job runs on
  kill -9 "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
  kill -0 "$job" 2>/dev/null || { WHY="the job ended with its stand-in — nothing to drill"; return 1; }
  t0=$(now)
  # shellcheck disable=SC2046  # one seam a line
  env $(core_env "$sb") FLEET_NODE_RELEASE_WAIT=1 FLEET_NODE_FORGET_KILL_WAIT=1 \
    python3 "$BIN/fleet-node-supervisor.py" account forget alice >"$sb/forget.out" 2>&1 \
    || { kill -9 -- -"$job" 2>/dev/null; WHY="account forget failed: $(tail -2 "$sb/forget.out")"; return 1; }
  for i in $(seq 1 50); do kill -0 "$job" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$job" 2>/dev/null && ! ps -o stat= -p "$job" 2>/dev/null | grep -q '^ *Z'; then
    kill -9 -- -"$job" 2>/dev/null
    WHY="alice's job $job still runs under the core after forget: $(cat "$sb/forget.out")"; return 1
  fi
  python3 -c 'import json,sys; sys.exit(0 if "alice" not in json.load(open(sys.argv[1])) else 1)' "$sb/db/accounts.json" \
    || { WHY="accounts.json still holds alice"; return 1; }
  out=$(core_call "$sb" run-as '{"job": "spinner", "login": "alice"}')
  printf '%s' "$out" | grep -q '"refused"' || { WHY="the core started alice's job again after forget: $out"; return 1; }
  SECS=$(since "$t0")
  WHAT="入座守护的机器上删号：stand-in 被杀、作业还挂在 root core 下跑；account forget 自己按 uid 找出 core 下该登录的作业、以 root 停掉，core 不再为它起新的"
}


# service-running-reads-as-crashloop: a login's registered service runs under the
# core, and the daemon's stand-in for it is gone (KILLed; a stop-as that never
# reached the core at a daemon restart). The daemon starts the child again: the
# core answered {"error": "running", "pid": N}, the stand-in exited rc 1, and the
# daemon read a healthy service as one that would not start — a start a minute,
# for good (a managed Mac: 11 days, four services, a 93 MB log). The core follows
# its own live resident job instead: the same pid, then its exit.
drill_service_running_reads_as_crashloop() {
  CAP=30
  local sb t0 out sp sp2 job job2 i rc
  sb="$WORK/svcfollow"; core_sandbox "$sb"
  printf '#!/bin/bash\nwhile :; do sleep 0.2; done\n' > "$sb/report.sh"; chmod 755 "$sb/report.sh"
  # shellcheck disable=SC2046  # one seam a line
  env $(core_env "$sb") python3 "$BIN/fleet-node-supervisor.py" service add --login alice --name nightly-report \
    -- /bin/bash "$sb/report.sh" >"$sb/add.out" 2>&1 || { WHY="service add failed: $(tail -2 "$sb/add.out")"; return 1; }
  core_serve "$sb" || { WHY="the core never listened: $(cat "$sb/core.err")"; return 1; }
  core_call "$sb" run-as '{"job": "svc:nightly-report", "login": "alice"}' --follow >"$sb/standin.out" 2>&1 &
  sp=$!
  for i in $(seq 1 100); do grep -q '"pid"' "$sb/standin.out" 2>/dev/null && break; sleep 0.1; done
  job=$(python3 -c 'import json,sys; print(json.loads(open(sys.argv[1]).readline())["pid"])' "$sb/standin.out" 2>/dev/null)
  [ -n "$job" ] || { kill "$sp" 2>/dev/null; WHY="the core never started the service: $(cat "$sb/standin.out") $(tail -2 "$sb/core.log")"; return 1; }
  # the stand-in goes, the service runs on under the core
  kill -9 "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
  kill -0 "$job" 2>/dev/null || { WHY="the service ended with its stand-in — nothing to drill"; return 1; }
  t0=$(now)
  # the daemon's next start of the same child
  core_call "$sb" run-as '{"job": "svc:nightly-report", "login": "alice"}' --follow >"$sb/again.out" 2>&1 &
  sp2=$!
  for i in $(seq 1 100); do [ -s "$sb/again.out" ] && break; sleep 0.1; done
  sleep 0.5
  if ! kill -0 "$sp2" 2>/dev/null; then
    wait "$sp2" 2>/dev/null; rc=$?
    kill -9 -- -"$job" 2>/dev/null
    WHY="the next start of a running service exited rc=$rc — read as a crash loop: $(head -1 "$sb/again.out")"; return 1
  fi
  out=$(head -1 "$sb/again.out")
  python3 -c 'import json,sys; r=json.loads(sys.argv[1]); sys.exit(0 if (r.get("ok"), r.get("pid"), r.get("following")) == (True, int(sys.argv[2]), True) else 1)' \
    "$out" "$job" || { kill "$sp2" 2>/dev/null; kill -9 -- -"$job" 2>/dev/null; WHY="not following pid $job: $out"; return 1; }
  kill -0 "$job" 2>/dev/null || { kill "$sp2" 2>/dev/null; WHY="the followed service was stopped"; return 1; }
  [ "$(grep -c "following pid $job" "$sb/core.log")" = 1 ] || { kill "$sp2" 2>/dev/null; kill -9 -- -"$job" 2>/dev/null; WHY="no single following-pid-${job} line: $(tail -3 "$sb/core.log")"; return 1; }
  # a real exit is still the stand-in's exit (the daemon restarts it with its backoff)
  kill -9 -- -"$job" 2>/dev/null
  for i in $(seq 1 100); do kill -0 "$sp2" 2>/dev/null || break; sleep 0.1; done
  kill -0 "$sp2" 2>/dev/null && { kill -9 "$sp2" 2>/dev/null; WHY="the stand-in outlived the service it followed"; return 1; }
  wait "$sp2" 2>/dev/null; rc=$?
  [ "$rc" != 0 ] || { WHY="a killed service read as a clean exit (rc 0)"; return 1; }
  # and the start after that is a fresh copy, not the old pid
  out=$(core_call "$sb" run-as '{"job": "svc:nightly-report", "login": "alice"}')
  job2=$(python3 -c 'import json,sys; r=json.loads(sys.argv[1]); print(r["pid"] if r.get("ok") and not r.get("following") else "")' "$out" 2>/dev/null)
  core_call "$sb" stop-as '{"job": "svc:nightly-report", "login": "alice"}' >/dev/null 2>&1
  [ -n "$job2" ] && [ "$job2" != "$job" ] || { WHY="after the service died no fresh copy started: $out"; return 1; }
  SECS=$(since "$t0")
  WHAT="登记的服务还在根核心名下跑、守护的代问进程没了：再起时核心跟随同一个 pid（following），不再 rc=1 每分钟一次；服务真退出时代问进程带着它的退出码走，下一次起的是新的一份"
}


# core-restart-doubles-service: the core restarts (a release that brings new core
# code; a crash) while a login's registered service runs. The service has its own
# session and runs on under PID 1; the new core's book was empty, so the daemon's
# stop-as stopped nothing and its next run-as started a second copy — one leaked
# generation per core restart (three of the same services on a managed Mac). The
# core keeps its own record (pid + the kernel's start time) and takes the copy
# back: followed, stopped by stop-as, never doubled; a record that does not match
# a live process is dropped.
drill_core_restart_doubles_service() {
  CAP=30
  local sb t0 out sp sp2 job job2 i n old
  sb="$WORK/svcrestart"; core_sandbox "$sb"
  printf '#!/bin/bash\nwhile :; do sleep 0.2; done\n' > "$sb/report.sh"; chmod 755 "$sb/report.sh"
  # shellcheck disable=SC2046  # one seam a line
  env $(core_env "$sb") python3 "$BIN/fleet-node-supervisor.py" service add --login alice --name nightly-report \
    -- /bin/bash "$sb/report.sh" >"$sb/add.out" 2>&1 || { WHY="service add failed: $(tail -2 "$sb/add.out")"; return 1; }
  _crd_copies() { ps -axo pid=,command= | awk -v s="$sb/report.sh" 'index($0, s) && !/awk/ { print $1 }' | tr '\n' ' '; }
  _crd_reap() { for i in $(_crd_copies); do kill -9 "$i" 2>/dev/null; done; kill -9 "$sp" ${sp2:+"$sp2"} 2>/dev/null; }
  core_serve "$sb" || { WHY="the core never listened: $(cat "$sb/core.err")"; return 1; }
  old=${CORE_PIDS[${#CORE_PIDS[@]}-1]}
  core_call "$sb" run-as '{"job": "svc:nightly-report", "login": "alice"}' --follow >"$sb/standin.out" 2>&1 &
  sp=$!
  for i in $(seq 1 100); do grep -q '"pid"' "$sb/standin.out" 2>/dev/null && break; sleep 0.1; done
  job=$(python3 -c 'import json,sys; print(json.loads(open(sys.argv[1]).readline())["pid"])' "$sb/standin.out" 2>/dev/null)
  [ -n "$job" ] || { _crd_reap; WHY="the core never started the service: $(cat "$sb/standin.out")"; return 1; }
  # the core goes (kill -9: no goodbye) and comes back; the daemon's stand-in is lost with the restart
  kill -9 "$old" 2>/dev/null; wait "$old" 2>/dev/null; rm -f "$sb/core.sock"
  kill -9 "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
  kill -0 "$job" 2>/dev/null || { _crd_reap; WHY="the service ended with its core — nothing to drill"; return 1; }
  t0=$(now)
  core_serve "$sb" || { _crd_reap; WHY="the new core never listened: $(cat "$sb/core.err")"; return 1; }
  core_call "$sb" run-as '{"job": "svc:nightly-report", "login": "alice"}' --follow >"$sb/again.out" 2>&1 &
  sp2=$!
  for i in $(seq 1 100); do [ -s "$sb/again.out" ] && break; sleep 0.1; done
  sleep 0.5
  n=$(_crd_copies)
  [ "$n" = "$job " ] || { _crd_reap; WHY="after the core's restart the service runs as [$n], not the one copy $job: $(head -1 "$sb/again.out")"; return 1; }
  out=$(head -1 "$sb/again.out")
  python3 -c 'import json,sys; r=json.loads(sys.argv[1]); sys.exit(0 if (r.get("ok"), r.get("pid"), r.get("following")) == (True, int(sys.argv[2]), True) else 1)' \
    "$out" "$job" || { _crd_reap; WHY="the new core does not follow pid $job: $out"; return 1; }
  # stop-as reaches it: the stop the daemon's restart asks for
  out=$(core_call "$sb" stop-as '{"job": "svc:nightly-report", "login": "alice"}')
  printf '%s' "$out" | grep -q '"stopped": true' || { _crd_reap; WHY="stop-as did not stop the copy the earlier core started: $out"; return 1; }
  kill -0 "$job" 2>/dev/null && { _crd_reap; WHY="pid $job still runs after stop-as"; return 1; }
  for i in $(seq 1 50); do kill -0 "$sp2" 2>/dev/null || break; sleep 0.1; done
  kill -0 "$sp2" 2>/dev/null && { _crd_reap; WHY="the stand-in outlived the service it followed"; return 1; }
  # a record that names a live process of another birth is no job of the core's: a fresh start, that pid untouched
  sleep 300 & i=$!
  printf '{"alice\\tsvc:nightly-report": {"pid": %s, "born": "Thu Jan  1 00:00:00 1970"}}\n' "$i" > "$sb/db/core/jobs.json"
  old=${CORE_PIDS[${#CORE_PIDS[@]}-1]}
  kill -9 "$old" 2>/dev/null; wait "$old" 2>/dev/null; rm -f "$sb/core.sock"
  core_serve "$sb" || { kill "$i" 2>/dev/null; WHY="the third core never listened"; return 1; }
  out=$(core_call "$sb" run-as '{"job": "svc:nightly-report", "login": "alice"}')
  job2=$(python3 -c 'import json,sys; r=json.loads(sys.argv[1]); print(r["pid"] if r.get("ok") and not r.get("following") else "")' "$out" 2>/dev/null)
  core_call "$sb" stop-as '{"job": "svc:nightly-report", "login": "alice"}' >/dev/null 2>&1
  if ! kill -0 "$i" 2>/dev/null; then _crd_reap; WHY="a pid the record named by number alone was stopped"; return 1; fi
  kill "$i" 2>/dev/null
  [ -n "$job2" ] && [ "$job2" != "$i" ] || { _crd_reap; WHY="a stale record was taken for the job: $out"; return 1; }
  _crd_reap
  SECS=$(since "$t0")
  WHAT="根核心被 kill -9 后重启、服务还在跑：新核心按自己的记录（pid + 起始时刻）认回同一份，run-as 跟随、不起第二份，stop-as 停得掉；记录对不上的 pid 不认、不动"
}


# trial-egress-stuck (WACK C3): fleet.trial.egress=block puts a trial login's uid in
# the pf anchor `fleet-trial`. The login is then recycled (its home cleared on the
# hub) and handed to a member — or the hub goes quiet and the list can no longer be
# checked. Rules left behind would shut the next person out. The core's `egress`
# pass rebuilds the anchor WHOLE from the hub's answer (a login gone from it is gone
# from the anchor) and flushes it once the last answer is older than
# FLEET_TRIAL_EGRESS_STALE_SECS — open is the default. Real core, real HTTP, fake pfctl.
drill_trial_egress_stuck() {
  CAP=20
  local sb t0 out port hubpid
  sb="$WORK/core-egress"; core_sandbox "$sb"
  mkdir -p "$sb/pf" "$sb/root/rt/conf" "$sb/log"
  cat > "$sb/pfctl" <<'SH'
#!/bin/bash
d="$PFDIR"; a="$*"
case "$a" in
  "-a fleet-trial -s rules") grep -v '^table ' "$d/anchor" 2>/dev/null ;;
  "-a fleet-trial -vv -s rules") grep -v '^table ' "$d/anchor" 2>/dev/null | awk '{print "@" NR-1 " " $0}' ;;
  "-a fleet-trial -f -") cat > "$d/anchor" ;;
  "-a fleet-trial -F all") : > "$d/anchor" ;;
  "-s rules") cat "$d/main" 2>/dev/null ;;
  "-f -") cat > "$d/main" ;;
  "-E") echo "Token : 7" >&2 ;;
  *) : ;;
esac
SH
  printf '#!/bin/sh\nexec sleep 60\n' > "$sb/tcpdump"; printf '#!/bin/sh\nexit 0\n' > "$sb/ifconfig"
  chmod +x "$sb/pfctl" "$sb/tcpdump" "$sb/ifconfig"
  printf '198.51.100.0/24\n' > "$sb/root/rt/conf/trial-egress.allow"
  printf 'anchor "com.apple/*"\n' > "$sb/pf.conf"
  # the hub: whatever $sb/answer holds, at /v1/node/trial-egress; gone once killed
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  printf '{"mode": "block", "logins": ["alice"]}' > "$sb/answer"
  python3 - "$port" "$sb/answer" >/dev/null 2>&1 <<'PY' &
import http.server, sys
port, ans = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = open(ans, "rb").read()
        self.send_response(200 if self.path == "/v1/node/trial-egress" else 404)
        self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
PY
  hubpid=$!; CORE_PIDS+=("$hubpid")
  printf 'CCQUOTA_HUB_URL=http://127.0.0.1:%s\nCCQUOTA_TOKEN=t\n' "$port" > "$sb/db/machine.env"
  export PFDIR="$sb/pf" FLEET_PFCTL="$sb/pfctl" FLEET_TCPDUMP="$sb/tcpdump" FLEET_IFCONFIG="$sb/ifconfig" \
    FLEET_PF_CONF="$sb/pf.conf" FLEET_TRIAL_EGRESS_STALE_SECS=2
  unset FLEET_TRIAL_EGRESS
  core_serve "$sb" || { WHY="the core never listened: $(cat "$sb/core.err")"; return 1; }
  for _ in $(seq 1 50); do nc -z 127.0.0.1 "$port" 2>/dev/null && break; sleep 0.1; done
  out=$(core_call "$sb" egress '{}')
  grep -q "user $(id -u)" "$sb/pf/anchor" 2>/dev/null || { WHY="block never named the trial login: $out"; return 1; }
  t0=$(now)
  # recycled: the hub no longer lists alice — one pass and she is out of the anchor
  printf '{"mode": "block", "logins": []}' > "$sb/answer"
  out=$(core_call "$sb" egress '{}')
  [ ! -s "$sb/pf/anchor" ] || { WHY="a recycled login's rules stayed: $(cat "$sb/pf/anchor") $out"; return 1; }
  # listed again, then the hub goes quiet: the last list holds while fresh, then flushes
  printf '{"mode": "block", "logins": ["alice"]}' > "$sb/answer"
  core_call "$sb" egress '{}' >/dev/null
  [ -s "$sb/pf/anchor" ] || { WHY="block did not come back"; return 1; }
  kill "$hubpid" 2>/dev/null; wait "$hubpid" 2>/dev/null
  sleep 3
  out=$(core_call "$sb" egress '{}')
  [ ! -s "$sb/pf/anchor" ] || { WHY="a stale list kept the rules: $out"; return 1; }
  case "$out" in *stale*) ;; *) WHY="the pass did not say the list is stale: $out"; return 1 ;; esac
  pkill -f "$sb/tcpdump" 2>/dev/null
  unset PFDIR FLEET_PFCTL FLEET_TCPDUMP FLEET_IFCONFIG FLEET_PF_CONF FLEET_TRIAL_EGRESS_STALE_SECS
  SECS=$(since "$t0")
  WHAT="试用账号回收或入口失联后 pf 规则不留：核心 egress 一次按入口名单整段重建、名单过期即撤净（默认放开）"
}
# entry-orphan-holds-port (T702): the entry sshd the root daemon started before the
# seat outlives it (PPID 1) and holds the port. sshd rewrites its own title to
# `sshd: <argv> [listener] 0 of 10-60 startups`, so a core that matched the table's
# command verbatim never saw it: no hup reached it (it ran a stale AllowUsers), and
# every start of the seat's entry died on `Address already in use`. Here a stand-in
# sshd (perl, the same title, the port its config names) is the orphan: the core's
# hup must signal it, and a start must stop it and take the port.
drill_entry_orphan_holds_port() {
  CAP=30
  local sb t0 out port fake cfg orphan ppid i new
  sb="$WORK/entryorphan"; core_sandbox "$sb"
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  fake="$sb/root/rt/bin/sshd"; cfg="$sb/db/sshd_config"
  printf 'Port %s\n' "$port" > "$cfg"
  cat > "$fake" <<'SH'
#!/bin/bash
# a stand-in sshd: listens on its config's Port and wears sshd's listener title
port=$(awk '$1 == "Port" {print $2}' "$4")
exec -a "sshd: $0 $* [listener] 0 of 10-60 startups" perl -MIO::Socket::INET -e '
  my $s = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => $ARGV[0], Listen => 5) or exit 255;
  $SIG{HUP} = sub { open(my $f, ">>", $ARGV[1]); print $f "hup\n"; close $f };
  $SIG{TERM} = sub { exit 0 };
  sleep 1 while 1' "$port" "$4.hup.$$"
SH
  chmod 755 "$fake"
  printf '{"children": [{"name": "entry", "cmd": ["%s", "-D", "-e", "-f", "%s"], "reload_signal": "HUP"}], "tasks": [], "account": []}\n' \
    "$fake" "$cfg" > "$sb/table.json"
  # what the root daemon left: started in a subshell that is gone at once
  ( "$fake" -D -e -f "$cfg" </dev/null >/dev/null 2>&1 & echo $! > "$sb/orphan.pid" )
  orphan=$(cat "$sb/orphan.pid")
  for i in $(seq 1 50); do nc -z 127.0.0.1 "$port" 2>/dev/null && break; sleep 0.1; done
  ps -o command= -p "$orphan" | grep -q '^sshd: .*\[listener\]' \
    || { kill "$orphan" 2>/dev/null; WHY="the stand-in does not wear sshd's title: $(ps -o command= -p "$orphan")"; return 1; }
  core_serve "$sb" || { kill "$orphan" 2>/dev/null; WHY="the core never listened: $(cat "$sb/core.err")"; return 1; }
  t0=$(now)
  out=$(core_call "$sb" machine '{"job": "entry", "action": "hup"}')
  case "$out" in *'"signalled": 1'*) ;; *) kill "$orphan" 2>/dev/null; WHY="a hup did not reach the orphan sshd: $out"; return 1 ;; esac
  for i in $(seq 1 30); do [ -s "$cfg.hup.$orphan" ] && break; sleep 0.1; done
  [ -s "$cfg.hup.$orphan" ] || { kill "$orphan" 2>/dev/null; WHY="the orphan never got its SIGHUP"; return 1; }
  ppid=$(ps -o ppid= -p "$orphan" | tr -d ' ')
  if [ "$ppid" != 1 ]; then
    # a subreaper took it (some CI containers): the start leaves a live parent's
    # copy alone by design — stop clears it instead
    out=$(core_call "$sb" machine '{"job": "entry", "action": "stop"}')
    case "$out" in *'"strays": 1'*) ;; *) kill "$orphan" 2>/dev/null; WHY="stop did not find the orphan sshd: $out"; return 1 ;; esac
  fi
  core_call "$sb" machine '{"job": "entry", "action": "start"}' --follow >"$sb/start.out" 2>&1 &
  CORE_PIDS+=("$!")
  for i in $(seq 1 100); do grep -q '"pid"' "$sb/start.out" 2>/dev/null && break; sleep 0.1; done
  new=$(python3 -c 'import json,sys; print(json.loads(open(sys.argv[1]).readline())["pid"])' "$sb/start.out" 2>/dev/null)
  [ -n "$new" ] || { kill "$orphan" 2>/dev/null; WHY="no fresh entry started: $(cat "$sb/start.out") $(tail -2 "$sb/core.log")"; return 1; }
  CORE_PIDS+=("$new")
  for i in $(seq 1 50); do kill -0 "$orphan" 2>/dev/null || break; sleep 0.1; done
  kill -0 "$orphan" 2>/dev/null && { kill "$orphan" 2>/dev/null; WHY="the orphan sshd outlived the start"; return 1; }
  for i in $(seq 1 50); do kill -0 "$new" 2>/dev/null && nc -z 127.0.0.1 "$port" 2>/dev/null && break; sleep 0.1; done
  kill -0 "$new" 2>/dev/null && nc -z 127.0.0.1 "$port" 2>/dev/null \
    || { WHY="the fresh entry did not take the port: $(cat "$sb/start.out")"; return 1; }
  SECS=$(since "$t0")
  WHAT="入座前留下的入口 sshd（改写过的 listener 标题、PPID 1）占着端口：core 认得它，hup 送到，start 停掉它、新入口拿到端口"
}

# root-core-trial-op (claude-fleet WACK C4): the trial guard's renice / pause go
# through the core's `trial` op. The node daemon fooled into steering it: a pid of
# its own choosing, root, a login the daemon does not manage, an action outside
# the three, a key too many. Each is refused and runs nothing; a listed pause
# stops exactly that login's processes, read by the core itself, and resume
# brings them back.
drill_root_core_trial_op() {
  CAP=20
  local sb t0 out line v
  sb="$WORK/core-trial"; core_sandbox "$sb"; cp "$BIN/fleet_trial.py" "$sb/root/rt/bin/"
  ( exec sleep 120 ) & v=$!; disown "$v" 2>/dev/null; CORE_PIDS+=("$v")
  # the core reads alice's processes off ps; in the sandbox alice is this uid, so
  # only the sleep above is listed — never the drill's own shell
  export FLEET_TRIAL_PS_CMD="ps -A -ww -o pid=,uid=,pcpu=,rss=,args= | awk '\$1 == $v'"
  core_serve "$sb" || { WHY="the core never listened: $(cat "$sb/core.err")"; return 1; }
  unset FLEET_TRIAL_PS_CMD
  t0=$(now)
  for line in "{\"op\": \"trial\", \"args\": {\"login\": \"alice\", \"action\": \"pause\", \"pid\": $$}}" \
              '{"op": "trial", "args": {"login": "root", "action": "pause"}}' \
              '{"op": "trial", "args": {"login": "bob", "action": "pause"}}' \
              '{"op": "trial", "args": {"login": "alice", "action": "kill"}}' \
              '{"op": "trial", "args": {"login": "alice; touch /tmp/x", "action": "pause"}}' \
              '{"op": "trial", "args": {"login": "alice"}}'; do
    out=$(core_raw "$sb" "$line")
    printf '%s' "$out" | grep -q '"refused"' || { WHY="not refused: $line → $out"; return 1; }
  done
  case "$(ps -o stat= -p "$v" | tr -d ' ')" in T*) WHY="a refused request stopped the process"; return 1 ;; esac
  out=$(core_raw "$sb" '{"op": "trial", "args": {"login": "alice", "action": "pause"}}')
  printf '%s' "$out" | grep -q '"pids": 1' || { WHY="a listed pause was not answered for the one process: $out"; return 1; }
  case "$(ps -o stat= -p "$v" | tr -d ' ')" in T*) ;; *) WHY="the managed login's process was not stopped"; return 1 ;; esac
  out=$(core_raw "$sb" '{"op": "trial", "args": {"login": "alice", "action": "resume"}}')
  case "$(ps -o stat= -p "$v" | tr -d ' ')" in T*) WHY="resume left it stopped: $out"; return 1 ;; esac
  grep -q 'op=trial .*refused' "$sb/core.log" || { WHY="no refused trial line: $(tail -3 "$sb/core.log")"; return 1; }
  kill "$v" 2>/dev/null
  SECS=$(since "$t0")
  WHAT="让核心对试用登录动手时塞 pid、root、没托管的登录、表外动作、多一个键：全部 refused、什么都没动；表里的 pause 只停那个登录自己的进程（核心自己读），resume 放回来"
}

# trial-runaway (claude-fleet WACK C4): a trial login pins the CPU beside a
# member's work. Real fleet-loadgen.sh burners — two on the trial login's 1-core
# share, one on the member's — and the trial guard ticking: the trial's are
# renice'd and trial_runaway is written, then paused; the member's keep nice 0 and
# run on. A home past 120 % of its size is paused the same way.
drill_trial_runaway() {
  CAP=60
  local d t0 n p tb mb tag="brk$$"
  d="$WORK/trial-runaway"; mkdir -p "$d/db"
  printf '{"on": true, "limits": "cpu=1,mem=8G,disk=1G", "cpu": 1, "mem_bytes": 8589934592, "disk_bytes": 1073741824, "logins": {"tria": "wx-tria"}}\n' > "$d/list.json"
  printf '{"tria": {"uid": 9001, "home": "%s"}, "memb": {"uid": 9002, "home": "%s"}}\n' "$d" "$d" > "$d/passwd.json"
  echo 1 > "$d/du"
  t0=$(now)
  bash "$BIN/fleet-loadgen.sh" 1 60 --force --tag "${tag}m" --detach >/dev/null 2>&1 || { WHY="loadgen (member) refused"; return 1; }
  bash "$BIN/fleet-loadgen.sh" 2 60 --force --tag "${tag}t" --detach >/dev/null 2>&1 || { WHY="loadgen (trial) refused"; return 1; }
  tb=$(pgrep -f "FLEET_LOADGEN_BURNER#${tag}t" | tr '\n' ' '); mb=$(pgrep -f "FLEET_LOADGEN_BURNER#${tag}m" | tr '\n' ' ')
  _tr_tick() {
    env FLEET_NODE_TEST=1 FLEET_NODE_CORE=0 FLEET_TRIAL_DIR="$d/trial" FLEET_NODE_STATE="$d/db" \
      FLEET_TRIAL_LIST="$d/list.json" FLEET_TRIAL_PASSWD="$d/passwd.json" FLEET_TRIAL_ALERT_LOG="$d/alerts" \
      FLEET_TRIAL_NET_CMD=true FLEET_TRIAL_DU_CMD="cat $d/du" FLEET_TRIAL_CPU_STRIKES=2 FLEET_TRIAL_PAUSE_STRIKES=2 \
      FLEET_TRIAL_PS_CMD="ps -A -ww -o pid=,uid=,pcpu=,rss=,args= | awk '/${tag}t/ && !/awk/ { \$2 = 9001; print; next } /${tag}m/ && !/awk/ { \$2 = 9002; print }'" \
      python3 "$BIN/fleet-trial-guard.py" tick
  }
  _tr_stop() { for p in $tb $mb; do kill -CONT "$p" 2>/dev/null; kill -KILL "$p" 2>/dev/null; done; }
  n=0; while [ "$n" -lt 20 ]; do _tr_tick; grep -q '"pause"' "$d/alerts" 2>/dev/null && break; sleep 1; n=$((n + 1)); done
  grep '"kind": "runaway"' "$d/alerts" 2>/dev/null | grep -q '"renice"' || { _tr_stop; WHY="no trial_runaway renice: $(cat "$d/alerts" 2>/dev/null)"; return 1; }
  for p in $tb; do
    [ "$(ps -o nice= -p "$p" | tr -d ' ')" -ge 10 ] || { _tr_stop; WHY="trial burner $p not renice'd"; return 1; }
    case "$(ps -o stat= -p "$p" | tr -d ' ')" in T*) ;; *) _tr_stop; WHY="trial burner $p still running after the pause"; return 1 ;; esac
  done
  for p in $mb; do
    [ "$(ps -o nice= -p "$p" | tr -d ' ')" = 0 ] || { _tr_stop; WHY="the member's burner $p was renice'd"; return 1; }
    case "$(ps -o stat= -p "$p" | tr -d ' ')" in T*) _tr_stop; WHY="the member's burner $p was paused"; return 1 ;; esac
  done
  _tr_stop
  # the home past 120 %: paused (the processes are gone; the guard says so)
  printf '{"on": true, "limits": "cpu=4", "cpu": 4, "mem_bytes": 8589934592, "disk_bytes": 1073741824, "logins": {"tria": "wx-tria"}}\n' > "$d/list.json"
  python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)); s["logins"]["tria"].pop("paused", None); json.dump(s, open(p, "w"))' "$d/trial/state.json"
  echo $(( 1300 * 1024 )) > "$d/du"
  FLEET_TRIAL_DISK_EVERY=0 _tr_tick
  grep '"what": "disk"' "$d/alerts" | grep -q '"pause"' || { WHY="a home past 120% was not paused: $(tail -2 "$d/alerts")"; return 1; }
  SECS=$(since "$t0")
  WHAT="试用登录 2 个满载进程（1 核份额）旁边一个成员的满载进程：试用的先 renice、写 trial_runaway，再暂停；成员的 nice 0、照跑；家目录超 120% 也暂停"
}

cred_run_drills "$0"
