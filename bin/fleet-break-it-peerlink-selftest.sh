#!/bin/bash
# fleet-break-it-peerlink-selftest.sh — docs/dev/BREAK-IT.md rows peerlink-* (issue
# #3002, EPIC #2999 C5): the home machine's standing connections to the other
# machines, broken the five ways a standing connection goes bad, and coming back
# on their own. Its own file, like the node drills whose runner it sources
# (BREAK_CRED_LIB=1); bin/fleet-break-it-selftest.sh's lockstep lint reads the
# drill_* names here too.
#
#   peerlink-wrong-login   bin/fleet-peerlink.py (start → `id -un` on the master):
#                          a master logged in as another login sits on the link's path
#   peerlink-sock-deleted  bin/fleet-peerlink.py's beat (file · pid · -O check): the
#                          control file is deleted while its master lives
#   peerlink-check-slow    bin/fleet-peerlink.py's beat (the -O check strikes): one
#                          `ssh -O check` times out on a loaded machine while the master
#                          lives and its file is there — not a teardown; only
#                          FLEET_PEERLINK_CHECK_STRIKES checks in a row rebuild
#   peerlink-probe-slow    bin/fleet-peerlink.py's beat (the channel probe strikes): one
#                          probe channel fails / does not answer while the master lives —
#                          not a teardown; only FLEET_PEERLINK_PROBE_STRIKES in a row rebuild
#   peerlink-sock-slow-check bin/fleet-peerlink.py sock (healthy_sock): its `-O check`
#                          times out while the master lives and the keeper holds it up —
#                          still the socket; a vanished file is still no socket at once
#   peerlink-two-keepers   bin/fleet-peerlink.py run (flock + the held file IS the path):
#                          a second keeper, then one started after the lock file went
#   peerlink-cert-expiry   bin/fleet-peerlink.py + fleet-peer-cert.sh's five-minute
#                          certificate: two certificate lives pass under a live link
#   peerlink-hub-down      bin/fleet-peerlink.py start: the hub is down — the links up
#                          stay, a new one is not opened and says why
#   peerlink-name-unresolved bin/fleet-peerlink.py's routes (issue #3482): the other
#                          machine's name resolves nowhere here (off the tailnet) —
#                          the link rides the hub's route (the entry port) instead
#   peerlink-reaped        bin/fleet-peerlink.py's default `all` mode (issue #3482): the
#                          last view goes and the linger passes — the link stays
#   peerlink-hostkey-unknown bin/fleet-peer-cert.sh (issue #3050): the other machine's
#                          host key is in no known_hosts this login has — a REAL
#                          BatchMode ssh to a REAL sshd (`sshd -i` as a ProxyCommand)
#   peerlink-dials-client  tokenledger/hub/api/fleet_peer_list.go handleNodePeers (T608,
#                          #4886): the hub lists a login typed client (a person's
#                          terminal) — the keeper dials it every beat and fails
#   peerlink-refused-hammer bin/fleet-peerlink.py fail()/on_wake (task FQAR): every
#                          master is refused (the hub's 426) while a 看台 waits and asks
#                          every second — not redialled each time; a notice names it
#   peerlink-entry-refused-not-home bin/fleet-peerlink.py fail()/cands(): the far
#                          machine's entry door refuses a login whose home is elsewhere
#                          (auth) — that route closes for the link, the hub's relay at once
#   peerlink-pod-rekeyed   bin/fleet-peerlink.py + fleet-peer-cert.sh FLEET_PEER_CERT_FRESH
#                          (task FQAR): a pod rebuilt with a new host key — re-pinned once
#   peer-window-ssh-killed bin/fleet-peerlink.py pane (C4, issue #2751): the ssh under a
#                          看台's window onto another machine dies with its link
#   peer-window-left-behind bin/fleet-remote-view.sh rv_peer_sweep (C4): a 看台 reaped
#                          while its windows onto other machines still run
#   peer-window-idle-floods-link bin/fleet-peerlink.py pane (pane_ride): a kept 看台
#                          nobody looks at keeps its window onto a machine streaming a
#                          flooding session on the ONE link — the watched 看台's
#                          keystroke echo waits behind it (pr_link: one slow FIFO link)
#   peer-window-other-login bin/fleet-peerlink.py person_login (the hub's account
#                          table): your login on the far machine is not the home's
#                          (and starts with a digit) — its window and link dial THAT
#                          login, never the home's as a guess
#   peer-login-not-from-accounts bin/fleet-peerlink.py person_login + fleet_view.far_where:
#                          the hub's session row names another os_user for the machine
#                          than the person's account there, and no live node of it is
#                          on the peer list — the window and the link follow the
#                          account table, never the session row
#
# No network and no sshd: bin/fleet-peerlink-fake-ssh.py plays ssh (a master is a
# process serving its -S socket), a shell script plays fleet-peer-cert.sh (its
# certificate an epoch the fake master checks at the handshake only). The
# peer-window-* drills build three machines on isolated tmux sockets
# (bin/fleet-view-peer-rig.sh) on the same fake ssh.
# shellcheck disable=SC2034,SC2154  # CAP / SECS / WHY / WHAT are read by the sourced runner; PR_* come from the sourced rig
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=fleet-break-it-cred-selftest.sh
BREAK_CRED_LIB=1 . "$BIN/fleet-break-it-cred-selftest.sh"

US=$'\x1f'
PL="$BIN/fleet-peerlink.py"
# pl_box <name> <machine:login>… — a sandbox home machine `home` (login: this
# one) with a thin view attached and your sessions on each named machine; the
# exports point fleet-peerlink.py at it. The certificate lives PL_CERT_SECS (300).
pl_box() {
  local n="$1" t m l i=0 sp; shift
  B="$WORK/$n"; mkdir -p "$B/conf/remote-views" "$B/t/.claude-dash/global" "$B/fs/login" "$B/fs/down"
  sleep 600 & sp=$!; disown "$sp" 2>/dev/null; printf '%s\n' "$sp" >> "$WORK/cred-pids"
  printf '/dev/ttys0\tfleet@view-a\tthin\t%s\t%s\tcur= route=lan\n' "$(date +%s)" "$sp" > "$B/conf/remote-views/a"
  : > "$B/t/.claude-dash/global/fleet_logins"
  printf '#me%shome\n' "$US" > "$B/t/.claude-dash/global/remote_fleet"
  for t in "$@"; do pl_row "$t"; done
  pl_accounts "$@"
  cat > "$B/cert.sh" <<EOF
#!/bin/bash
[ -f "$B/hubdown" ] && { echo 'fleet-peer-cert: the hub could not be reached (https://hub.example)' >&2; exit 1; }
echo "\$1" >> "$B/cert.asked"
python3 -c 'import sys, time; print(time.time() + float(sys.argv[1]))' "\${PL_CERT_SECS:-300}" > "$B/cert-\$1"
printf '%s\n' -i "$B/key" -o "CertificateFile=$B/cert-\$1" -o IdentitiesOnly=yes -l hubsays
EOF
  chmod +x "$B/cert.sh"
  # the hub's /v1/node/peers: $B/peers.json, none ⇒ no hub here (rc 3)
  printf '#!/bin/bash\n[ -f "%s/peers.json" ] || exit 3\ncat "%s/peers.json"\n' "$B" "$B" > "$B/peers.sh"; chmod +x "$B/peers.sh"
  export FLEET_CONF_DIR="$B/conf" TMPDIR="$B/t" FAKESSH_DIR="$B/fs" FLEET_PEERLINK_HOME=home \
    FLEET_PEERLINK_SSH="python3 $BIN/fleet-peerlink-fake-ssh.py" FLEET_PEERLINK_CERT_CMD="$B/cert.sh" \
    FLEET_PEERLINK_PEERS_CMD="$B/peers.sh"
  unset FLEET_C
}
# acct_add <peers.json> <machine> <login> — the person's account there, added to the
# hub's last answer as kept on disk (a session shows up only where an account is)
acct_add() {
  mkdir -p "${1%/*}"; chmod 700 "${1%/*}"
  python3 - "$@" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    d = {"ts": 0, "peers": []}
acc = d.setdefault("accounts", [])
a = {"hostname": sys.argv[2], "login": sys.argv[3]}
if a not in acc:
    acc.append(a)
json.dump(d, open(sys.argv[1], "w"))
PY
}
# pl_row <machine:login> — one session of yours there (its fleet UUID → that login,
# the session row's os_user: a routing map, never what picks the login)
pl_row() {
  local m="${1%%:*}" l="${1#*:}" u
  u="U$(printf '%s' "$1" | cksum | cut -d' ' -f1)"
  printf '%s\t%s\n' "$u" "$l" >> "$B/t/.claude-dash/global/fleet_logins"
  [ -f "$B/conf/peerlink/peers.json" ] && acct_add "$B/conf/peerlink/peers.json" "$m" "$l"
  printf 'wid:%s/f1%s%s%sonline%s1%so/r%sworking%sclaude%sn%s%s%s0\n' "$u" "$US" "$m" "$US" "$US" "$US" "$US" "$US" "$US" "$US" "$US" "$US" \
    >> "$B/t/.claude-dash/global/remote_fleet"
}
# pl_accounts <machine:login>… — the hub's account table for this person (its last
# answer as kept on disk, peerlink/peers.json `accounts`: what person_login reads),
# this home's own login included; a drill whose hub answers rewrites it
pl_accounts() {
  mkdir -p "$B/conf/peerlink"; chmod 700 "$B/conf/peerlink"
  python3 - "$B/conf/peerlink/peers.json" "$(id -un)" "$@" <<'PY'
import json, sys
acc = [{"hostname": "home", "login": sys.argv[2]}]
for a in sys.argv[3:]:
    m, _, l = a.partition(":")
    if l and {"hostname": m, "login": l} not in acc:
        acc.append({"hostname": m, "login": l})
json.dump({"ts": 0, "peers": [], "accounts": acc}, open(sys.argv[1], "w"))
PY
}
pl_start() { python3 "$PL" run 2>>"$B/run.err" & KP=$!; printf '%s\n' "$KP" >> "$WORK/cred-pids"; }
pl_stop() {
  kill "$KP" 2>/dev/null; wait "$KP" 2>/dev/null
  # the fake masters left behind
  awk '$1 == "master" { print $4 }' "$B/fs/log" 2>/dev/null | while read -r p; do kill "$p" 2>/dev/null; done
}
# pl_link <machine@login> <expr> — a python expression over the link's state dict `l`
pl_link() {
  python3 - "$B/conf/peerlink/state.json" "$1" "$2" <<'PY' 2>/dev/null
import json, sys
s = json.load(open(sys.argv[1]))
for l in s["links"]:
    if "%s@%s" % (l["machine"], l["login"]) == sys.argv[2]:
        v = eval(sys.argv[3])
        print(v if not isinstance(v, bool) else int(v))
        sys.exit(0 if v else 1)
sys.exit(1)
PY
}
pl_up() { pl_link "$1" 'l["phase"] == "up"' >/dev/null; }
pl_pid() { pl_link "$1" 'l["pid"]'; }
pl_ssh() { python3 "$BIN/fleet-peerlink-fake-ssh.py" "$@"; }

drill_peerlink_wrong_login() {
  CAP=6   # a stray on the path: checked, closed, rebuilt as the right login — a beat or two
  local t0 stray sock got
  pl_box wl mac-a:bob
  sock="$B/conf/peerlink/mac-a@bob.sock"; mkdir -p "$B/conf/peerlink"; chmod 700 "$B/conf/peerlink"
  # yesterday's way (#2987): a master on the path logged in as the DEFAULT login
  printf '%s\n' "$(python3 -c 'import time; print(time.time() + 300)')" > "$B/stray-cert"
  pl_ssh -M -N -S "$sock" -l alice -o "CertificateFile=$B/stray-cert" mac-a 2>/dev/null & stray=$!
  printf '%s\n' "$stray" >> "$WORK/cred-pids"
  until_ok 5 test -S "$sock" || { WHY="the stray master never came up"; return 1; }
  [ "$(pl_ssh -S "$sock" mac-a id -un)" = alice ] || { WHY="the stray does not answer as alice"; return 1; }
  t0=$(now); pl_start
  until_ok 8 pl_up mac-a@bob || { WHY="the link never came up: $(tail -3 "$B/run.err" | tr '\n' ' ')"; pl_stop; return 1; }
  SECS=$(since "$t0")
  got=$(pl_ssh -S "$sock" mac-a id -un)
  [ "$got" = bob ] || { WHY="the link answers as [$got], not bob"; pl_stop; return 1; }
  kill -0 "$stray" 2>/dev/null && { WHY="the wrong-login master was left running"; pl_stop; return 1; }
  python3 "$PL" status | grep -q '登录不符' || { WHY="the doctor's reading has no 登录不符 record: $(python3 "$PL" status)"; pl_stop; return 1; }
  # a far end that keeps answering as someone else: never up, the doctor WARNs
  printf 'alice\n' > "$B/fs/login/mac-a"; rm -f "$sock"
  until_ok 6 sh -c 'out=$(python3 "$1" status --check); [ $? = 1 ] && printf %s "$out" | grep -q 登录不符' _ "$PL" \
    || { WHY="a persistent wrong login did not WARN: $(python3 "$PL" status --check)"; pl_stop; return 1; }
  pl_up mac-a@bob && { WHY="a wrong-login master counted as up"; pl_stop; return 1; }
  rm -f "$B/fs/login/mac-a"
  until_ok 8 pl_up mac-a@bob || { WHY="the link did not come back once the login was right"; pl_stop; return 1; }
  pl_stop
  WHAT="路径上有一条用错登录（alice）的主连接：管理者核对 id -un 不符就关掉、按 bob 重建；对方一直答错登录时不算连上、doctor 报 登录不符"
}

drill_peerlink_sock_deleted() {
  CAP=4   # ≤ one 2 s beat to see it + the rebuild
  local t0 old new sock
  pl_box sd mac-a:bob
  sock="$B/conf/peerlink/mac-a@bob.sock"
  pl_start
  until_ok 8 pl_up mac-a@bob || { WHY="the link never came up: $(tail -3 "$B/run.err" | tr '\n' ' ')"; pl_stop; return 1; }
  old=$(pl_pid mac-a@bob)
  rm -f "$sock"; t0=$(now)
  until_ok 6 sh -c 'test -S "$1" && [ "$(python3 "$2" sock mac-a bob)" = "$1" ] && [ "$3" != "$(python3 -c "import json,sys; print([l[\"pid\"] for l in json.load(open(sys.argv[1]))[\"links\"]][0])" "$4")" ]' \
    _ "$sock" "$PL" "$old" "$B/conf/peerlink/state.json" \
    || { WHY="not rebuilt: $(python3 "$PL" status)"; pl_stop; return 1; }
  SECS=$(since "$t0")
  new=$(pl_pid mac-a@bob)
  kill -0 "$old" 2>/dev/null && { WHY="the old master ($old) still runs with its file gone — the very state the drill forbids"; pl_stop; return 1; }
  [ "$(pl_ssh -S "$sock" mac-a id -un)" = bob ] || { WHY="the rebuilt link does not answer"; pl_stop; return 1; }
  python3 "$PL" status | grep -q '重建：控制文件没了' || { WHY="no rebuild record in the reading"; pl_stop; return 1; }
  pl_stop
  WHAT="主连接活着、控制文件被删：一拍内发现，旧主进程被杀（不留「文件没了连接还在」），按同一路径重建（pid $old → ${new}），state.json 记一条 重建：控制文件没了"
}

drill_peerlink_check_slow() {
  CAP=10  # ≤ a 2 s beat to reach the hung check, its 1 s timeout, the next beat answers
  local t0 old n
  # FAKESSH_HANG_SECS: a hung check outlives the keeper's FLEET_PEERLINK_CHECK_SECS
  export FLEET_PEERLINK_CHECK_SECS=1 FAKESSH_HANG_SECS=20
  pl_box cs mac-a:bob
  mkdir -p "$B/fs/checkhang"
  pl_start
  until_ok 8 pl_up mac-a@bob || { WHY="the link never came up: $(tail -3 "$B/run.err" | tr '\n' ' ')"; pl_stop; unset FLEET_PEERLINK_CHECK_SECS FAKESSH_HANG_SECS; return 1; }
  old=$(pl_pid mac-a@bob)
  # yesterday's way (a home machine at load 15 on 15 cores): ONE check does not answer in time
  echo 1 > "$B/fs/checkhang/mac-a"; t0=$(now)
  until_ok 8 grep -q 'mac-a@bob 检查恢复' "$B/run.err" \
    || { WHY="one slow check: no recovery record — $(grep mac-a@bob "$B/run.err" | tail -3 | tr '\n' ' ')"; pl_stop; unset FLEET_PEERLINK_CHECK_SECS FAKESSH_HANG_SECS; return 1; }
  SECS=$(since "$t0")
  grep -q 'mac-a@bob 重建' "$B/run.err" && { WHY="one slow -O check tore the link down: $(grep 'mac-a@bob 重建' "$B/run.err" | tail -1)"; pl_stop; unset FLEET_PEERLINK_CHECK_SECS FAKESSH_HANG_SECS; return 1; }
  [ "$(pl_pid mac-a@bob)" = "$old" ] && pl_up mac-a@bob && kill -0 "$old" 2>/dev/null \
    || { WHY="the master changed across one slow check ($old → $(pl_pid mac-a@bob))"; pl_stop; unset FLEET_PEERLINK_CHECK_SECS FAKESSH_HANG_SECS; return 1; }
  pl_link mac-a@bob 'l.get("strikes") == 0' >/dev/null || { WHY="the strike was not cleared by the good check: $(pl_link mac-a@bob 'l.get("strikes")')"; pl_stop; unset FLEET_PEERLINK_CHECK_SECS FAKESSH_HANG_SECS; return 1; }
  # a master that keeps not answering IS gone: rebuilt after the strikes
  echo '*' > "$B/fs/checkhang/mac-a"
  until_ok 15 grep -q 'mac-a@bob 重建：ssh -O check 不通' "$B/run.err" \
    || { WHY="checks failing in a row never rebuilt: $(grep mac-a@bob "$B/run.err" | tail -3 | tr '\n' ' ')"; pl_stop; unset FLEET_PEERLINK_CHECK_SECS FAKESSH_HANG_SECS; return 1; }
  n=$(grep -c 'mac-a@bob 检查没回应' "$B/run.err")
  [ "$n" -ge 2 ] || { WHY="rebuilt after $n strike records, want the strikes first"; pl_stop; unset FLEET_PEERLINK_CHECK_SECS FAKESSH_HANG_SECS; return 1; }
  rm -f "$B/fs/checkhang/mac-a"
  until_ok 10 sh -c '[ "$(python3 -c "import json,sys; l=json.load(open(sys.argv[1]))[\"links\"][0]; print(l[\"phase\"], l[\"pid\"])" "$1")" != "up $2" ] && python3 -c "import json,sys; sys.exit(json.load(open(sys.argv[1]))[\"links\"][0][\"phase\"] != \"up\")" "$1"' \
    _ "$B/conf/peerlink/state.json" "$old" \
    || { WHY="not back up on a new master: $(python3 "$PL" status)"; pl_stop; unset FLEET_PEERLINK_CHECK_SECS FAKESSH_HANG_SECS; return 1; }
  kill -0 "$old" 2>/dev/null && { WHY="the old master ($old) still runs after the rebuild"; pl_stop; unset FLEET_PEERLINK_CHECK_SECS FAKESSH_HANG_SECS; return 1; }
  pl_stop; unset FLEET_PEERLINK_CHECK_SECS FAKESSH_HANG_SECS
  WHAT="主连接活着、控制文件在，一次 ssh -O check 超时（负载高）：只记一次 检查没回应、不拆；下一拍答上就清零（检查恢复），pid 不变；连续不通才 重建：ssh -O check 不通，新主连接起来、旧的被杀"
}

drill_peerlink_probe_slow() {
  CAP=8   # ≤ one 1 s probe gap to reach the failed probe, the next probe answers
  local t0 old n
  export FLEET_PEERLINK_PROBE_SECS=1
  pl_box ps mac-a:bob
  mkdir -p "$B/fs/probefail"
  pl_start
  until_ok 8 pl_up mac-a@bob || { WHY="the link never came up: $(tail -3 "$B/run.err" | tr '\n' ' ')"; pl_stop; unset FLEET_PEERLINK_PROBE_SECS; return 1; }
  old=$(pl_pid mac-a@bob)
  # a loaded machine: ONE new channel on the master fails
  echo 1 > "$B/fs/probefail/mac-a"; t0=$(now)
  until_ok 8 grep -q 'mac-a@bob 新通道恢复' "$B/run.err" \
    || { WHY="one failed probe: no recovery record — $(grep mac-a@bob "$B/run.err" | tail -3 | tr '\n' ' ')"; pl_stop; unset FLEET_PEERLINK_PROBE_SECS; return 1; }
  SECS=$(since "$t0")
  grep -q 'mac-a@bob 重建' "$B/run.err" && { WHY="one failed probe tore the link down: $(grep 'mac-a@bob 重建' "$B/run.err" | tail -1)"; pl_stop; unset FLEET_PEERLINK_PROBE_SECS; return 1; }
  [ "$(pl_pid mac-a@bob)" = "$old" ] && pl_up mac-a@bob && kill -0 "$old" 2>/dev/null \
    || { WHY="the master changed across one failed probe ($old → $(pl_pid mac-a@bob))"; pl_stop; unset FLEET_PEERLINK_PROBE_SECS; return 1; }
  until_ok 3 pl_link mac-a@bob 'l.get("probe_strikes") == 0' >/dev/null || { WHY="the probe strike was not cleared: $(pl_link mac-a@bob 'l.get("probe_strikes")')"; pl_stop; unset FLEET_PEERLINK_PROBE_SECS; return 1; }
  # new channels that keep failing: the link IS broken — rebuilt after the strikes
  echo '*' > "$B/fs/probefail/mac-a"
  until_ok 15 grep -q 'mac-a@bob 重建：新通道开不了' "$B/run.err" \
    || { WHY="probes failing in a row never rebuilt: $(grep mac-a@bob "$B/run.err" | tail -3 | tr '\n' ' ')"; pl_stop; unset FLEET_PEERLINK_PROBE_SECS; return 1; }
  n=$(grep -c 'mac-a@bob 新通道开不了（exit 1，第' "$B/run.err")
  [ "$n" -ge 2 ] || { WHY="rebuilt after $n strike records, want the strikes first"; pl_stop; unset FLEET_PEERLINK_PROBE_SECS; return 1; }
  rm -f "$B/fs/probefail/mac-a"
  until_ok 10 sh -c 'python3 -c "import json,sys; l=json.load(open(sys.argv[1]))[\"links\"][0]; sys.exit(not (l[\"phase\"] == \"up\" and str(l[\"pid\"]) != sys.argv[2]))" "$1" "$2"' \
    _ "$B/conf/peerlink/state.json" "$old" \
    || { WHY="not back up on a new master: $(python3 "$PL" status)"; pl_stop; unset FLEET_PEERLINK_PROBE_SECS; return 1; }
  kill -0 "$old" 2>/dev/null && { WHY="the old master ($old) still runs after the rebuild"; pl_stop; unset FLEET_PEERLINK_PROBE_SECS; return 1; }
  pl_stop; unset FLEET_PEERLINK_PROBE_SECS
  WHAT="主连接活着，一次新通道探测失败（负载高）：只记一次 新通道开不了（第 1/3 次）、不拆；下一次探测通了就清零（新通道恢复），pid 不变；连续失败才 重建：新通道开不了，新主连接起来、旧的被杀"
}

drill_peerlink_sock_slow_check() {
  CAP=5   # two hung checks (1 s each) and the answer
  local t0 out rc sock
  # the keeper never rebuilds on checks here: this drill is the reader's half
  export FLEET_PEERLINK_CHECK_SECS=1 FLEET_PEERLINK_CHECK_STRIKES=99 FAKESSH_HANG_SECS=20
  pl_box sc mac-a:bob
  sock="$B/conf/peerlink/mac-a@bob.sock"
  mkdir -p "$B/fs/checkhang"
  pl_start
  until_ok 8 pl_up mac-a@bob || { WHY="the link never came up: $(tail -3 "$B/run.err" | tr '\n' ' ')"; pl_stop; unset FLEET_PEERLINK_CHECK_SECS FLEET_PEERLINK_CHECK_STRIKES FAKESSH_HANG_SECS; return 1; }
  # a loaded machine: no -O check answers in time; the master lives, the keeper holds it up
  echo '*' > "$B/fs/checkhang/mac-a"; t0=$(now)
  out=$(python3 "$PL" sock mac-a bob); rc=$?
  SECS=$(since "$t0")
  [ "$rc" = 0 ] && [ "$out" = "$sock" ] \
    || { WHY="sock said no healthy link (rc $rc [$out]) while the master lives and the keeper holds it up"; pl_stop; unset FLEET_PEERLINK_CHECK_SECS FLEET_PEERLINK_CHECK_STRIKES FAKESSH_HANG_SECS; return 1; }
  # hard evidence: the file goes — no socket, at once
  rm -f "$sock"
  python3 "$PL" sock mac-a bob >/dev/null && { WHY="sock answered for a vanished control file"; pl_stop; unset FLEET_PEERLINK_CHECK_SECS FLEET_PEERLINK_CHECK_STRIKES FAKESSH_HANG_SECS; return 1; }
  pl_stop; unset FLEET_PEERLINK_CHECK_SECS FLEET_PEERLINK_CHECK_STRIKES FAKESSH_HANG_SECS
  WHAT="主连接活着、管理者说已连上，sock 的 -O check 一次次超时：再试一次仍不通也照样交出 socket（不报没有健康连接）；控制文件没了立刻答没有"
}

drill_peerlink_two_keepers() {
  CAP=5
  local t0 k1 k2 rc n
  pl_box tk mac-a:bob
  pl_start; k1=$KP
  until_ok 8 pl_up mac-a@bob || { WHY="the link never came up"; pl_stop; return 1; }
  python3 "$PL" run 2>"$B/second.err"; rc=$?
  [ "$rc" = 3 ] && grep -q 'another keeper' "$B/second.err" || { WHY="a second keeper did not refuse (rc $rc)"; pl_stop; return 1; }
  # the lock file deleted under the first: a third starts on a new file — the
  # first sees the file it holds is no longer the path's and quits
  rm -f "$B/conf/peerlink/.lock"
  pl_start; k2=$KP; t0=$(now)
  until_ok 6 sh -c '! kill -0 "$1" 2>/dev/null' _ "$k1" || { WHY="two keepers both alive (pids $k1 $k2; $(ps -o pid=,stat= -p "$k1" -p "$k2" 2>/dev/null | tr '\n' ' '); lock pid $(head -1 "$B/conf/peerlink/.lock" 2>/dev/null); log: $(tail -4 "$B/run.err" | tr '\n' ' '))"; KP=$k1; pl_stop; KP=$k2; pl_stop; return 1; }
  SECS=$(since "$t0")
  kill -0 "$k2" 2>/dev/null || { WHY="the new keeper died too"; pl_stop; return 1; }
  until_ok 6 pl_up mac-a@bob || { WHY="the new keeper did not hold the link"; pl_stop; return 1; }
  n=$(awk '$1 == "master"' "$B/fs/log" | wc -l | tr -d ' ')
  [ "$n" = 1 ] || { WHY="the link was rebuilt ($n masters) instead of adopted"; pl_stop; return 1; }
  sleep 0.5
  python3 "$PL" status --check >/dev/null || { WHY="the doctor still sees two keepers: $(python3 "$PL" status --check)"; pl_stop; return 1; }
  pl_stop
  WHAT="第二个 run 拿不到锁立刻退出（rc 3）；锁文件被删后又起一个：旧的发现自己拿的已不是那个文件，一拍内退出，新的认领原主连接（不重连），只剩一个"
}

drill_peerlink_cert_expiry() {
  CAP=4
  local t0 pid sock
  export PL_CERT_SECS=1
  pl_box ce mac-a:bob
  sock="$B/conf/peerlink/mac-a@bob.sock"
  pl_start
  until_ok 8 pl_up mac-a@bob || { WHY="the link never came up: $(tail -3 "$B/run.err" | tr '\n' ' ')"; pl_stop; unset PL_CERT_SECS; return 1; }
  pid=$(pl_pid mac-a@bob); t0=$(now)
  sleep 2.3   # two certificate lives
  pl_ssh -M -N -S "$B/probe.sock" -o "CertificateFile=$B/cert-mac-a" -l bob mac-a 2>/dev/null \
    && { WHY="the certificate did not expire (a new handshake was let in)"; pl_stop; unset PL_CERT_SECS; return 1; }
  [ "$(python3 "$PL" sock mac-a bob)" = "$sock" ] || { WHY="the link is not healthy after the certificate expired"; pl_stop; unset PL_CERT_SECS; return 1; }
  [ "$(pl_ssh -S "$sock" -o ControlMaster=no mac-a echo still)" = "ran echo still" ] \
    || { WHY="a new channel did not open on the link"; pl_stop; unset PL_CERT_SECS; return 1; }
  SECS=$(python3 -c 'import sys,time; print("%.1f" % (time.time() - float(sys.argv[1]) - 2.3))' "$t0")
  [ "$(pl_pid mac-a@bob)" = "$pid" ] || { WHY="the master was rebuilt across the expiry"; pl_stop; unset PL_CERT_SECS; return 1; }
  pl_stop; unset PL_CERT_SECS
  WHAT="证书 1 秒有效、过了两次：新握手被拒，但常开连接还是同一条（pid ${pid}），其上照样开新通道 —— 证书只在建立时看"
}

drill_peerlink_hub_down() {
  CAP=4
  local t0 pid
  pl_box hd mac-a:bob
  pl_start
  until_ok 8 pl_up mac-a@bob || { WHY="the link never came up"; pl_stop; return 1; }
  pid=$(pl_pid mac-a@bob)
  touch "$B/hubdown"
  pl_row mac-b:bob   # a new machine shows up while the hub is away
  until_ok 6 sh -c 'python3 "$1" status --check | grep -q "mac-b@bob 开不了新连接：入口"' _ "$PL" \
    || { WHY="the doctor does not say why mac-b is not opened: $(python3 "$PL" status --check)"; pl_stop; return 1; }
  python3 "$PL" status --check >/dev/null && { WHY="hub down with a link wanted read OK"; pl_stop; return 1; }
  awk '$1 == "master" && $2 == "mac-b"' "$B/fs/log" | grep -q . && { WHY="a master to mac-b was opened without a certificate (a standing key)"; pl_stop; return 1; }
  pl_up mac-a@bob && [ "$(pl_pid mac-a@bob)" = "$pid" ] || { WHY="the link already up was dropped"; pl_stop; return 1; }
  pl_ssh -S "$B/conf/peerlink/mac-a@bob.sock" mac-a true >/dev/null || { WHY="mac-a's link does not carry a channel"; pl_stop; return 1; }
  rm -f "$B/hubdown"; t0=$(now)
  until_ok 6 pl_up mac-b@bob || { WHY="mac-b was not opened once the hub came back"; pl_stop; return 1; }
  SECS=$(since "$t0")
  python3 "$PL" status --check >/dev/null || { WHY="still WARN after the hub came back: $(python3 "$PL" status --check)"; pl_stop; return 1; }
  pl_stop
  WHAT="入口不在：已有的 mac-a 照用（同一 pid），新来的 mac-b 不开、不退回长期钥匙，doctor 写明 入口不在；入口回来后退避内开好 mac-b"
}

drill_peerlink_name_unresolved() {
  CAP=8   # the name fails, the hub's routes arrive, the next attempt rides the entry port
  local t0 out
  pl_box nu
  mkdir -p "$B/fs/nodns"; : > "$B/fs/nodns/lx0"
  export FLEET_CONNECT_LOCAL_ADDRS=192.168.1.5/24 FLEET_PEERLINK_PEERS_SECS=1 FLEET_PEERLINK_BAD_WARN=1
  # yesterday's way (#3482): your login on lx0 is known, its routes are not — the
  # keeper dials the bare name, which only a tailnet resolves
  printf '{"peers":[{"hostname":"lx0","login":"bob","routes":[]}]}\n' > "$B/peers.json"
  pl_start
  until_ok 8 sh -c 'out=$(python3 "$1" status --check); [ $? = 1 ] && printf %s "$out" | grep -q "lx0@bob 连不上.*Could not resolve hostname lx0"' _ "$PL" \
    || { WHY="a name that does not resolve did not WARN with its reason: $(python3 "$PL" status --check)"; unset FLEET_CONNECT_LOCAL_ADDRS FLEET_PEERLINK_PEERS_SECS FLEET_PEERLINK_BAD_WARN; pl_stop; return 1; }
  # the hub lists its ways in: a tailnet name (no tailnet here) and the entry port
  t0=$(now)
  printf '{"peers":[{"hostname":"lx0","login":"bob","routes":[{"name":"tailnet","host":"lx0.example.ts.net"},{"name":"entry","host":"203.0.113.212","port":22022}]}]}\n' > "$B/peers.json"
  until_ok 10 pl_up lx0@bob || { WHY="the link never came up over the entry port: $(python3 "$PL" status --check)"; unset FLEET_CONNECT_LOCAL_ADDRS FLEET_PEERLINK_PEERS_SECS FLEET_PEERLINK_BAD_WARN; pl_stop; return 1; }
  SECS=$(since "$t0")
  unset FLEET_CONNECT_LOCAL_ADDRS FLEET_PEERLINK_PEERS_SECS FLEET_PEERLINK_BAD_WARN
  grep -q '^master 203.0.113.212 bob [0-9]* 22022$' "$B/fs/log" || { WHY="not dialled at the entry port: $(cat "$B/fs/log")"; pl_stop; return 1; }
  grep -q '^master lx0.example.ts.net ' "$B/fs/log" && { WHY="the tailnet name was dialled with no tailnet here"; pl_stop; return 1; }
  out=$(python3 "$PL" status --check) || { WHY="still WARN once up: $out"; pl_stop; return 1; }
  case "$out" in *"lx0@bob 已连上 · 路线 entry 203.0.113.212:22022"*) ;; *) WHY="the doctor does not name the route: $out"; pl_stop; return 1 ;; esac
  pl_ssh -S "$B/conf/peerlink/lx0@bob.sock" lx0 true >/dev/null || { WHY="the link carries no channel"; pl_stop; return 1; }
  pl_stop
  WHAT="对端机器名在这里解析不了（不在 tailnet）：doctor 报 连不上 + Could not resolve hostname；入口给出路线后，跳过本机没有的 tailnet，下一拍按门（203.0.113.212:22022）连上，doctor 写 已连上 · 路线 entry"
}

drill_peerlink_reaped() {
  CAP=1   # nothing to wait for: the link must simply still be the same one
  local t0 pid
  export FLEET_PEERLINK_LINGER=1
  pl_box rp mac-a:bob
  pl_start
  until_ok 8 pl_up mac-a@bob || { WHY="the link never came up"; unset FLEET_PEERLINK_LINGER; pl_stop; return 1; }
  pid=$(pl_pid mac-a@bob)
  # yesterday's way (#3482): the last thin view goes, and the link closed 「没人要了」
  # FLEET_PEERLINK_LINGER later — the next switch to that machine built it again
  rm -f "$B/conf/remote-views/a"
  sleep 4
  t0=$(now)
  pl_up mac-a@bob || { WHY="the link was closed with no view: $(tail -3 "$B/run.err" | tr '\n' ' ')"; unset FLEET_PEERLINK_LINGER; pl_stop; return 1; }
  [ "$(pl_pid mac-a@bob)" = "$pid" ] || { WHY="the master was rebuilt (pid $pid → $(pl_pid mac-a@bob))"; unset FLEET_PEERLINK_LINGER; pl_stop; return 1; }
  pl_ssh -S "$B/conf/peerlink/mac-a@bob.sock" -O check mac-a 2>/dev/null || { WHY="ssh -O check does not answer"; unset FLEET_PEERLINK_LINGER; pl_stop; return 1; }
  grep -q '没人要了' "$B/run.err" && { WHY="a close for want of use was recorded"; unset FLEET_PEERLINK_LINGER; pl_stop; return 1; }
  SECS=$(since "$t0")
  unset FLEET_PEERLINK_LINGER
  pl_stop
  WHAT="看台全关、过了保留期（1 s）：全连模式下常开连接不回收——同一个主进程、ssh -O check 照通、没有「没人要了」的记录"
}

drill_peerlink_hostkey_unknown() {
  CAP=8   # the hub learns the key → the next try (a doubled backoff after one or two fails) is up
  local oh="$HOME" rc
  hk_body; rc=$?
  export HOME="$oh"; unset FLEET_HUB_CURL FLEET_PEERLINK_SSH
  return "$rc"
}
hk_body() {
  local W0="$WORK" me t0 mode=sshd out o sock
  local -a opts
  me=$(id -un)
  # a short root: ssh's control socket (+ its 17-byte temp suffix) must fit AF_UNIX's 104 bytes
  WORK=$(mktemp -d /tmp/hk.XXXXXX) || { WORK=$W0; WHY="no /tmp dir"; return 1; }
  pl_box hk "mac-a:$me"; cat "$WORK/cred-pids" >> "$W0/cred-pids"; WORK=$W0
  sock="$B/conf/peerlink/mac-a@$me.sock"
  # this login: a hub node whose own known_hosts never heard of mac-a
  export HOME="$B/home"; mkdir -p "$HOME/.ssh"; : > "$B/empty"; : > "$B/hub-keys"
  printf 'CCQUOTA_TOKEN=node-secret\nCCQUOTA_HUB_URL=https://hub.example\n' > "$B/conf/node.env"
  ssh-keygen -q -t ed25519 -N '' -f "$B/host" </dev/null >/dev/null 2>&1 \
    && ssh-keygen -q -t ed25519 -N '' -f "$B/other" </dev/null >/dev/null 2>&1 || { WHY="ssh-keygen failed"; return 1; }
  # the hub: a certificate (not a real one — sshd admits the plain peer key) and
  # whatever host keys it knows for mac-a ($B/hub-keys); ttl 31 s = the cache lasts 1 s
  cat > "$B/curl" <<EOF
#!/bin/bash
python3 -c 'import json, sys; print(json.dumps({"certificate": "ssh-ed25519-cert-v01@openssh.com AAAAfake\n", "login": sys.argv[1], "target": "mac-a", "ttl_sec": 31, "alias": "mac-a", "host_keys": [l.strip() for l in open(sys.argv[2]) if l.strip()]}))' "$me" "$B/hub-keys"
printf '200'
EOF
  chmod +x "$B/curl"
  export FLEET_HUB_CURL="$B/curl"; unset FLEET_PEERLINK_CERT_CMD
  cat > "$B/sshd_config" <<EOF
HostKey $B/host
PidFile $B/sshd.pid
StrictModes no
UsePAM no
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
AuthorizedKeysFile $HOME/.ssh/fleet-peer.pub
EOF
  # mac-a is reached the way a route is: a plain name; the person's known_hosts is $B/empty
  cat > "$B/ssh_config" <<EOF
Host mac-a
  ProxyCommand /usr/sbin/sshd -i -f $B/sshd_config
  GlobalKnownHostsFile /dev/null
  UserKnownHostsFile $B/empty
EOF
  if [ ! -x /usr/sbin/sshd ] || ! command -v ssh >/dev/null 2>&1 || ! /usr/sbin/sshd -t -f "$B/sshd_config" >/dev/null 2>&1; then
    mode=options
  fi
  export FLEET_PEERLINK_SSH="ssh -F $B/ssh_config"
  hostpub() { awk '{ print $1, $2 }' "$1.pub"; }
  # hk_past <login> — the link is up, or its last try failed on something after the host key
  hk_past() {
    pl_up "mac-a@$1" && return 0
    grep -q . "$B/conf/peerlink/mac-a@$1.err" 2>/dev/null && ! grep -q "Host key verification failed" "$B/conf/peerlink/mac-a@$1.err"
  }
  if [ "$mode" = sshd ]; then
    # the break: the hub lists no key — BatchMode turns «unknown host» into a refusal
    pl_start
    until_ok 8 pl_link "mac-a@$me" '"Host key verification failed" in (l.get("err") or "")' >/dev/null \
      || { WHY="the break did not reproduce: $(python3 "$PL" status | tr '\n' ' ')"; pl_stop; return 1; }
    pl_up "mac-a@$me" && { WHY="a link came up to a host nobody vouched for"; pl_stop; return 1; }
    # the fix: the hub knows mac-a's key → written under fleet-mac-a, the next try gets
    # past the host-key check (up where an unprivileged sshd can open a session —
    # macOS's dies on its BSM audit session right after authenticating)
    hostpub "$B/host" > "$B/hub-keys"; t0=$(now)
    until_ok 10 hk_past "$me" || { WHY="still refused with the hub's key: $(python3 "$PL" status | tr '\n' ' ')"; pl_stop; return 1; }
    SECS=$(since "$t0")
    ssh -F "$B/ssh_config" -S "$sock" -O exit mac-a >/dev/null 2>&1
    pl_stop
  fi
  grep -qxF "fleet-mac-a $(hostpub "$B/host")" "$B/conf/peer/known_hosts" 2>/dev/null \
    || { [ "$mode" = sshd ] && { WHY="peer/known_hosts: $(cat "$B/conf/peer/known_hosts" 2>&1)"; return 1; }; }
  # one more ask, by hand: the options say HostKeyAlias + only that file
  hostpub "$B/host" > "$B/hub-keys"; sleep 1.1; t0=$(now)
  out=$(bash "$BIN/fleet-peer-cert.sh" mac-a view 2>&1) || { WHY="fleet-peer-cert: $out"; return 1; }
  opts=(); while IFS= read -r o; do [ -n "$o" ] && opts+=("$o"); done <<EOF_O
$out
EOF_O
  case "$out" in *"HostKeyAlias=fleet-mac-a"*"UserKnownHostsFile=$B/conf/peer/known_hosts"*) ;; *) WHY="options: $out"; return 1 ;; esac
  ssh-keygen -F fleet-mac-a -f "$B/conf/peer/known_hosts" >/dev/null 2>&1 || { WHY="ssh-keygen cannot find fleet-mac-a in peer/known_hosts"; return 1; }
  ssh -F "$B/ssh_config" -G ${opts[@]+"${opts[@]}"} mac-a 2>/dev/null | grep -qi "^hostkeyalias fleet-mac-a$" || { WHY="ssh -G does not take the alias"; return 1; }
  [ "$mode" = sshd ] || SECS=$(since "$t0")
  if [ "$mode" = sshd ]; then
    out=$(ssh -v -F "$B/ssh_config" ${opts[@]+"${opts[@]}"} -o BatchMode=yes mac-a true 2>&1)
    case "$out" in *"is known and matches"*"Authenticated to"*) ;; *) WHY="the hub's key did not match on a real ssh: $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"; return 1 ;; esac
    # a key the hub does NOT list is still refused — the hub's word, not TOFU
    hostpub "$B/other" > "$B/hub-keys"; sleep 1.1
    out=$(bash "$BIN/fleet-peer-cert.sh" mac-a view 2>&1) || { WHY="fleet-peer-cert: $out"; return 1; }
    opts=(); while IFS= read -r o; do [ -n "$o" ] && opts+=("$o"); done <<EOF_O
$out
EOF_O
    out=$(ssh -F "$B/ssh_config" ${opts[@]+"${opts[@]}"} -o BatchMode=yes mac-a true 2>&1) && { WHY="a host key the hub did not list was let in"; return 1; }
    case "$out" in *"Host key verification failed"*) ;; *) WHY="an unlisted key was not refused by the host-key check: $out"; return 1 ;; esac
    grep -q "fleet-mac-a $(hostpub "$B/host")" "$B/conf/peer/known_hosts" && { WHY="the old key stayed beside the new one"; return 1; }
    WHAT="别的机器的 host key 不在任何 known_hosts：入口没给 key 时真 ssh（BatchMode）照旧 Host key verification failed、常开连接不起；入口给了 key → 写进 peer/known_hosts 的 fleet-mac-a，下一次重试过了 host key 这关（真 sshd -i：key 对上、认证通过）；入口没列的 key 仍被拒"
  else
    WHAT="（这里跑不了非特权 sshd，只核对选项）入口给的 host key 写进 peer/known_hosts 的 fleet-mac-a，选项带 HostKeyAlias + UserKnownHostsFile，ssh -G 认这个别名"
  fi
  rm -rf "$B"
}

# --- C4's windows onto the other machines (issue #2751) ------------------------------
# pw_rig <tag> — home + far1 + far2 (bin/fleet-view-peer-rig.sh), the 看台 v1
# attached, far1's window drawn and showing far1/a.
pw_rig() {
  REAL_TMUX=$(command -v tmux) || { WHY="no tmux"; return 1; }
  # a short root: a control socket's path must fit AF_UNIX's 104 bytes (macOS $TMPDIR does not)
  # PW_KEEP: the 看台's keep window (1: reaped at the next prune); PW_LINK: `<bytes/s>
  # <window>` — every channel's screen crosses ONE slow shared link (pr_link)
  PR_TAG="$1$$"; PR_KEEP=${PW_KEEP:-1}; PR_WORK=$(mktemp -d /tmp/pw.XXXXXX) || { WHY="no /tmp dir"; return 1; }
  # shellcheck source=fleet-view-peer-rig.sh
  . "$BIN/fleet-view-peer-rig.sh"
  # shellcheck disable=SC2086  # PW_LINK's two words are pr_link's two arguments
  [ -z "${PW_LINK:-}" ] || pr_link $PW_LINK
  pr_up || { WHY="the rig did not come up"; return 1; }
  printf '%s\n' "$PR_KP" >> "$WORK/cred-pids"
  pr_attach
  until_ok 10 eval '[ -n "$(pr_peer far1)" ]' || { WHY="no window onto far1"; pw_end; return 1; }
  P1=$(pr_peer far1)
  until_ok 10 pr_up_link far1 || { WHY="far1's link never came up: $(tail -2 "$PR_WORK/keeper.err")"; pw_end; return 1; }
  # far1's window has drawn far1 (its 看台 is up) before the first go
  until_ok 10 pw_shows "$P1" SCREEN-far1- || { WHY="far1's window never drew far1"; pw_end; return 1; }
  # a slow box: the far 看台 may still be attaching — go then says peer-wait (rc 3) and the
  # window lands there by itself, which the next wait sees
  pr_go "$PR_U_far1/fid-a" || { [ $? = 3 ] && tail -1 "$PR_WORK/m/home/conf/logs/view-switch.ndjson" | grep -q '"method":"peer-wait"'; } \
    || { WHY="go to far1/a: $(tail -1 "$PR_WORK/m/home/conf/logs/view-switch.ndjson")"; pw_end; return 1; }
  until_ok 10 pw_shows "$P1" SCREEN-far1-a || { WHY="far1's window never drew far1/a"; pw_end; return 1; }
}
pw_end() { pr_down; rm -rf "$PR_WORK"; }
pw_shows() { "$REAL_TMUX" -L "$PR_HS" capture-pane -p -t "$1" 2>/dev/null | grep -Eq "$2"; }

drill_peer_window_ssh_killed() {
  CAP=8   # a keeper beat to rebuild the link + the pane's back-off (0.5 s, doubling)
  local t0 pp mp
  pw_rig sk || return 1
  pp=$(pr_t home display-message -p -t "$P1" '#{pane_pid}')
  mp=$(python3 -c 'import json, sys; print([l["pid"] for l in json.load(open(sys.argv[1]))["links"] if l["machine"] == "far1"][0])' "$PR_WORK/m/home/conf/peerlink/state.json")
  # the line goes: the master dies, and so does the session it carried (sshd HUPs it)
  t0=$(now)
  kill "$mp" 2>/dev/null
  for k in $(pgrep -P "$pp"); do pr_tree "$k"; done | xargs kill -HUP 2>/dev/null
  until_ok 5 pw_shows "$P1" '连接断了|正在连' || { WHY="the window does not say the line is down"; pw_end; return 1; }
  until_ok 15 pw_shows "$P1" SCREEN-far1-a || { WHY="not back on far1/a: $(pr_t home capture-pane -p -t "$P1" | tr -s '\n' | tail -2 | tr '\n' ' ')"; pw_end; return 1; }
  SECS=$(since "$t0")
  [ "$(pr_t home display-message -p -t "$P1" '#{pane_pid}')" = "$pp" ] || { WHY="the window was replaced, not recovered"; pw_end; return 1; }
  pr_go "$PR_U_far1/fid-b" && until_ok 5 pw_shows "$P1" SCREEN-far1-b || { WHY="no switch on the rebuilt line"; pw_end; return 1; }
  pw_end
  WHAT="别机窗口下的 ssh 断了（主连接被杀、会话被 HUP）：窗格写「连接断了 / 正在连」，常开连接一拍重建后同一窗格回到原来那个会话（far1/a），之后照样换会话"
}

drill_peer_window_left_behind() {
  CAP=3
  local t0 pids
  pw_rig lb || return 1
  until_ok 10 eval '[ -n "$(pr_peer far2)" ]' || { WHY="no window onto far2"; pw_end; return 1; }
  pids=$(for w in "$P1" "$(pr_peer far2)"; do pr_tree "$(pr_t home display-message -p -t "$w" '#{pane_pid}')"; done)
  # the client goes and the 看台 outlives its keep window (PR_KEEP=1)
  "$REAL_TMUX" -L "$PR_TL" kill-window -t "=$PR_TL:view"
  sleep 2
  t0=$(now)
  pr_in home bash "$BIN/fleet-remote-view.sh" prune >/dev/null 2>&1
  pr_t home has-session -t "=$(pr_view)" 2>/dev/null && { WHY="the 看台 outlived its keep window"; pw_end; return 1; }
  until_ok 3 sh -c 'for p in $1; do kill -0 "$p" 2>/dev/null && exit 1; done; exit 0' _ "$pids" \
    || { WHY="left running: $(for p in $pids; do ps -o pid=,command= -p "$p"; done | tr '\n' ';')"; pw_end; return 1; }
  [ -z "$(pr_peer far1)$(pr_peer far2)" ] || { WHY="its windows onto far1/far2 are still there"; pw_end; return 1; }
  SECS=$(since "$t0")
  pr_t home list-windows -t "=$PR_HS" -F '#{window_name}' | grep -qx l1 || { WHY="the fleet's own windows went too"; pw_end; return 1; }
  pw_end
  WHAT="看台过了保留期被收：它的两个别机窗口一起关，窗格里的 python / ssh / 远端 attach 全部退出，fleet 自己的窗口不动"
}

# pw_echo <window> <marker> — keys typed into a peer window (far1/a's tty echoes
# them) until they are on its screen: the seconds, or 99 when they never come
pw_echo() {
  local t0
  t0=$(now)
  pr_t home send-keys -t "$1" -l "$2"
  until_ok 12 pw_shows "$1" "$2" >/dev/null || { echo 99; return; }
  since "$t0"
}
# pw_peer2 <machine> — the 看台 v2's window onto <machine>
pw_peer2() { pr_t home list-windows -t "=$PR_HS" -F '#{@peer}|#{@peer_view}|#{window_id}' 2>/dev/null | awk -F '|' -v p="$1@$PR_ME" '$1 == p && $2 == "v2" { print $3; exit }'; }
pw_attach2() {
  "$REAL_TMUX" -L "$PR_TL" new-window -d -t "=$PR_TL:" -n view2 \
    "env -u TMUX -u TMUX_PANE $(pr_env home) bash '$BIN/fleet-remote-view.sh' attach --thin --view v2 --want '$PR_W_home_l1' --route lan --token t2 --device e30=; sleep 300"
}
pw_flood() { pw_shows "$1" '[A-Za-z0-9+/]{60}'; }

drill_peer_window_idle_floods_link() {
  CAP=20   # the client leaves → the idle pause → the queued 3 s drain → three echoes
  local t0 e e1 P2 bound=1.5 worst=0
  # every channel's screen crosses ONE link of 32 KB/s, 96 KB queued a channel at most
  # (3 s of backlog behind a flooding window); the 看台 kept 10 min, paused after 1 s
  local PW_KEEP=600 PW_LINK="32768 98304" PR_PEER_IDLE=1
  pw_rig fl || return 1
  # far1/b floods its screen (a session printing fast)
  pr_t far1 respawn-pane -k -t "$PR_W_far1_b" 'while :; do head -c 3000 /dev/urandom | base64; done'
  # a second 看台 v2 (another `fleet` start), its window onto far1 on that flood
  pw_attach2
  until_ok 15 eval '[ -n "$(pw_peer2 far1)" ]' || { WHY="v2 made no window onto far1"; pw_end; return 1; }
  P2=$(pw_peer2 far1)
  pr_in home bash "$BIN/fleet-view-go.sh" v2 "$PR_U_far1/fid-b" >/dev/null 2>&1
  until_ok 15 pw_flood "$P2" || { WHY="v2's window never showed far1/b's flood"; pw_end; return 1; }
  # both watched: the flood's backlog is ahead of v1's echo on the one link (the break)
  e1=$(pw_echo "$P1" ECHOA)
  le "$e1" "$bound" && { WHY="the break did not reproduce: an echo took ${e1}s under the flood"; pw_end; return 1; }
  # v2's client goes (a closed terminal): the 看台 is kept, nobody looks at it
  "$REAL_TMUX" -L "$PR_TL" kill-window -t "=$PR_TL:view2"
  t0=$(now)
  pr_t home has-session -t "=$PR_HS@view-v2" 2>/dev/null || { WHY="v2 was not kept"; pw_end; return 1; }
  # its channel closes after the idle second; what it had already queued still drains
  # (as a TCP send buffer does) — then nothing is ahead of v1's keys
  until_ok 10 pw_shows "$P2" '暂停' || :
  sleep 3.5
  for e in ECHOB ECHOC ECHOD; do
    e=$(pw_echo "$P1" "$e")
    le "$e" "$worst" || worst=$e
  done
  le "$worst" "$bound" || { WHY="v1's echo still waits behind the kept 看台's flood: ${worst}s (watched by both: ${e1}s)"; pw_end; return 1; }
  SECS=$(since "$t0")
  pw_shows "$P2" '暂停' || { WHY="v2's window does not say it is paused"; pw_end; return 1; }
  # v2's client comes back: its window reconnects on far1/b by itself
  pw_attach2
  until_ok 15 eval 'pr_t home capture-pane -p -t "$P2" | grep -Eq "[A-Za-z0-9+/]{60}" && ! pw_shows "$P2" "暂停"' \
    || { WHY="v2's window did not come back on far1/b: $(pr_t home capture-pane -p -t "$P2" | tr -s '\n' | tail -2 | tr '\n' ' ')"; pw_end; return 1; }
  pw_end
  WHAT="两个看台都开着别机窗口、同一条常开连接：另一个看台的窗口在刷屏时本看台回显 ${e1}s；那个看台的客户端走了（保留中）1 s 后它的通道关掉，本看台回显最慢 ${worst}s（≤${bound}s）；客户端回来窗口自己接回 far1/b"
}

# ol_cap <secs> <cmd…> — run it with a wall-clock cap (no `timeout` on every macOS)
ol_cap() { python3 -c 'import subprocess, sys
try:
    sys.exit(subprocess.run(sys.argv[2:], timeout=float(sys.argv[1])).returncode)
except subprocess.TimeoutExpired:
    sys.exit(124)' "$@"; }
drill_peer_window_other_login() {
  CAP=8   # one hub round + the keeper's first beat to open the link
  local t0 s=fleet u=4d4d4d4d-0000-4000-8000-000000000004 far=2alice me got
  me=$(id -un)
  # the person's login on mac-a is not this one's, and starts with a digit (a
  # Mac account name may; live: the pod home's peer window dialled ITS OWN login
  # on the Mac, ~260 refusals in 2 h, while the right link sat up beside it)
  pl_box ol
  mkdir -p "$B/conf/fleets/$s" "$B/home" "$B/bin"
  printf 'FLEET_REPO=acme/app\nFLEET_MAIN=%s/main\n' "$B" > "$B/conf/fleets/$s/conf"
  printf 'CCQUOTA_TOKEN=node-tok\n' > "$B/conf/node.env"
  cat > "$B/sessions.json" <<EOF
{"sessions": [
 {"worker_id": "$u/issue-3", "fleet_id": "$u", "machine_name": "mac-a", "os_user": "${far}", "availability": "online",
  "worker": {"issue": 3, "repo": "acme/app", "state": "working", "agent": "claude", "name": "older", "needs": ""}}],
 "nodes": [{"machine_name": "mac-a", "availability": "online", "sessions": 1}]}
EOF
  cat > "$B/bin/curl" <<SHIM
#!/bin/sh
out=''
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && { out=\$2; shift; }; shift; done
[ -n "\$out" ] && cat '$B/sessions.json' > "\$out"
printf 200
SHIM
  chmod +x "$B/bin/curl"
  # the hub's peers list knows both logins of the person on mac-a … this home's
  # own name there is NOT one of them
  printf '{"peers":[{"hostname":"mac-a","login":"%s","routes":[]}],"accounts":[{"hostname":"home","login":"%s"},{"hostname":"mac-a","login":"%s"}]}\n' \
    "${far}" "${me}" "${far}" > "$B/peers.json"
  # one round of the hub's session table, as the home's loop runs it (node token)
  ( PATH="$B/bin:$PATH" HOME="$B/home" FLEET_SKIP_GLOBAL_CONF=1 CCQUOTA_FLEET=1 CCQUOTA_HUB_URL=http://hub.test \
      ol_cap 30 bash "$BIN/fleet-hub-sessions.sh" --refresh ) >/dev/null 2>"$B/hubs.err" \
    || { WHY="the hub round failed: $(tail -3 "$B/hubs.err" | tr '\n' ' ')"; return 1; }
  grep -q "^wid:$u/issue-3$US" "$B/t/.claude-dash/global/remote_$s" 2>/dev/null \
    || { WHY="the round wrote no row for mac-a: $(cat "$B/t/.claude-dash/global/remote_$s" 2>&1 | tr '\n' ' ')"; return 1; }
  t0=$(now); pl_start
  until_ok 8 pl_up "mac-a@${far}" || { WHY="mac-a@${far} never came up: $(python3 "$PL" status | tr '\n' ' ')"; pl_stop; return 1; }
  SECS=$(since "$t0")
  # the 看台's go to that session: which login does its window dial?
  got=$(ol_cap 10 python3 - "$BIN" "$u/issue-3" "$s" <<'PY'
import importlib.util, sys
sp = importlib.util.spec_from_file_location("fleet_view", sys.argv[1] + "/fleet_view.py")
m = importlib.util.module_from_spec(sp); sys.path.insert(0, sys.argv[1]); sp.loader.exec_module(m)
print("%s@%s" % m.far_where(sys.argv[2], {}, sys.argv[3]))
PY
)
  [ "$got" = "mac-a@${far}" ] || { WHY="the go's window would dial [$got], not mac-a@${far} (the home's own login is a guess)"; pl_stop; return 1; }
  sleep 1
  awk -v l="${me}" '$1 == "master" && $2 == "mac-a" && $3 == l' "$B/fs/log" | grep -q . \
    && { WHY="a master to mac-a was dialled as this home's login ${me}"; pl_stop; return 1; }
  pl_link "mac-a@${me}" 'True' >/dev/null && { WHY="a link mac-a@${me} is held beside mac-a@${far}"; pl_stop; return 1; }
  pl_stop
  WHAT="你在 mac-a 上的登录（${far}，数字开头）和家里的不同：入口的账户表记着 ${far}，看台去那台的窗口、常开连接都按 mac-a@${far}，不拿家里的 ${me} 去猜"
}

drill_peer_login_not_from_accounts() {
  CAP=8   # the keeper's first ask of the hub + one beat to open the link
  local t0 s=fleet u=6f6f6f6f-0000-4000-8000-000000000006 me got
  me=$(id -un)
  # the session table's row for mac-a says os_user fleetu9 (another login's word,
  # or a stale one) — the hub's ACCOUNT TABLE says this person's login on mac-a is
  # 2alice; mac-a's node is not on the live peer list (no heartbeat right now)
  pl_box na
  mkdir -p "$B/conf/fleets/$s" "$B/home" "$B/bin"
  printf 'FLEET_REPO=acme/app\nFLEET_MAIN=%s/main\n' "$B" > "$B/conf/fleets/$s/conf"
  printf 'CCQUOTA_TOKEN=node-tok\n' > "$B/conf/node.env"
  cat > "$B/sessions.json" <<EOF
{"sessions": [
 {"worker_id": "$u/issue-4", "fleet_id": "$u", "machine_name": "mac-a", "os_user": "fleetu9", "availability": "online",
  "worker": {"issue": 4, "repo": "acme/app", "state": "working", "agent": "claude", "name": "older", "needs": ""}}],
 "nodes": [{"machine_name": "mac-a", "availability": "online", "sessions": 1}]}
EOF
  cat > "$B/bin/curl" <<SHIM
#!/bin/sh
out=''
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && { out=\$2; shift; }; shift; done
[ -n "\$out" ] && cat '$B/sessions.json' > "\$out"
printf 200
SHIM
  chmod +x "$B/bin/curl"
  printf '{"hostname":"home","login":"%s","peers":[],"accounts":[{"hostname":"home","login":"%s"},{"hostname":"mac-a","login":"2alice"}]}\n' \
    "$me" "$me" > "$B/peers.json"
  ( PATH="$B/bin:$PATH" HOME="$B/home" FLEET_SKIP_GLOBAL_CONF=1 CCQUOTA_FLEET=1 CCQUOTA_HUB_URL=http://hub.test \
      ol_cap 30 bash "$BIN/fleet-hub-sessions.sh" --refresh ) >/dev/null 2>"$B/hubs.err" \
    || { WHY="the hub round failed: $(tail -3 "$B/hubs.err" | tr '\n' ' ')"; return 1; }
  grep -q "^wid:$u/issue-4$US" "$B/t/.claude-dash/global/remote_$s" 2>/dev/null \
    || { WHY="the round wrote no row for mac-a"; return 1; }
  t0=$(now); pl_start
  until_ok 8 pl_up "mac-a@2alice" \
    || { WHY="mac-a@2alice (the account) never came up: $(python3 "$PL" status | tr '\n' ' ') · $(tail -2 "$B/run.err" | tr '\n' ' ')"; pl_stop; return 1; }
  SECS=$(since "$t0")
  # the 看台's go to that session: which login does its window dial?
  got=$(ol_cap 10 python3 - "$BIN" "$u/issue-4" "$s" <<'PY2'
import importlib.util, sys
sp = importlib.util.spec_from_file_location("fleet_view", sys.argv[1] + "/fleet_view.py")
m = importlib.util.module_from_spec(sp); sys.path.insert(0, sys.argv[1]); sp.loader.exec_module(m)
print("%s@%s" % m.far_where(sys.argv[2], {"machine": "mac-a", "login": "fleetu9"}, sys.argv[3]))
PY2
)
  [ "$got" = "mac-a@2alice" ] || { WHY="the go's window would dial [$got], not mac-a@2alice (the account table's)"; pl_stop; return 1; }
  sleep 1
  awk '$1 == "master" && $2 == "mac-a" && $3 != "2alice"' "$B/fs/log" | grep -q . \
    && { WHY="mac-a was dialled as a session row's login: $(awk '$1 == "master" && $2 == "mac-a"' "$B/fs/log" | tr '\n' ' ')"; pl_stop; return 1; }
  pl_link "mac-a@fleetu9" 'True' >/dev/null && { WHY="a link mac-a@fleetu9 (the session row's os_user) is held"; pl_stop; return 1; }
  pl_stop
  WHAT="会话行说 mac-a 上是 fleetu9、账户表说你在 mac-a 上是 2alice（那台此刻不在对端名单）：看台的窗口、常开连接都按账户表的 mac-a@2alice，会话行的 os_user 不参与选登录"
}

drill_peerlink_dials_client() {
  CAP=8   # the list loses the client, the next beat closes its link
  local t0 out f="$ROOT/tokenledger/hub/api/fleet_peer_list.go"
  # the hub half: handleNodePeers skips an endpoint typed client
  awk '/^func \(s \*Server\) handleNodePeers\(/{on=1} on && /endpointRole\(n\.EndpointID\) == store\.NodeRoleClient/{hit=1} on && /^}/{exit} END{exit !hit}' "$f" \
    || { WHY="handleNodePeers (${f#$ROOT/}) lists a login typed client: the keeper dials a terminal every beat"; return 1; }
  pl_box dc
  mkdir -p "$B/fs/nodns"; : > "$B/fs/nodns/laptop"
  export FLEET_PEERLINK_PEERS_SECS=1 FLEET_PEERLINK_BAD_WARN=1
  # yesterday's way: the hub's list carried the person's laptop (a client) beside mac-b
  printf '{"peers":[{"hostname":"laptop","login":"bob","routes":[]},{"hostname":"mac-b","login":"bob","routes":[]}]}\n' > "$B/peers.json"
  pl_start
  until_ok 8 sh -c 'out=$(python3 "$1" status --check); [ $? = 1 ] && printf %s "$out" | grep -q "laptop@bob 连不上"' _ "$PL" \
    || { WHY="the client on the list did not fail as it does live: $(python3 "$PL" status --check)"; unset FLEET_PEERLINK_PEERS_SECS FLEET_PEERLINK_BAD_WARN; pl_stop; return 1; }
  until_ok 8 pl_up mac-b@bob || { WHY="mac-b never came up"; unset FLEET_PEERLINK_PEERS_SECS FLEET_PEERLINK_BAD_WARN; pl_stop; return 1; }
  # the fixed hub's answer: the client is not on it
  t0=$(now)
  printf '{"peers":[{"hostname":"mac-b","login":"bob","routes":[]}]}\n' > "$B/peers.json"
  until_ok 8 sh -c '! python3 - "$1" <<"PY"
import json, sys
s = json.load(open(sys.argv[1]))
sys.exit(0 if any(l["machine"] == "laptop" for l in s["links"]) else 1)
PY' _ "$B/conf/peerlink/state.json" \
    || { WHY="the laptop's link stayed in state.json once the hub dropped it"; unset FLEET_PEERLINK_PEERS_SECS FLEET_PEERLINK_BAD_WARN; pl_stop; return 1; }
  SECS=$(since "$t0")
  unset FLEET_PEERLINK_PEERS_SECS FLEET_PEERLINK_BAD_WARN
  out=$(python3 "$PL" status --check) || { WHY="still WARN with the client gone: $out"; pl_stop; return 1; }
  pl_up mac-b@bob || { WHY="mac-b's link went with it"; pl_stop; return 1; }
  pl_stop
  # and the hub's Go test, where a toolchain is
  local gohalf="入口一半：此处没有 Go 工具链，由 Go 门跑 TestNodePeersSkipsClient"
  grep -q '^func TestNodePeersSkipsClient(' "$ROOT/tokenledger/hub/api/fleet_peer_list_test.go" 2>/dev/null \
    || { WHY="the hub half's test TestNodePeersSkipsClient is gone"; return 1; }
  go_half '^TestNodePeersSkipsClient$' ./hub/api; case $? in 0) gohalf="入口一半：go test 客户端登录不进对端名单、托管 / 未定型照列" ;; 1) return 1 ;; esac
  WHAT="入口的对端名单列了只是客户端的笔记本：每拍去连、每次连不上、doctor 一直红；修好的入口不列它，下一拍那条连线从 state.json 消失、mac-b 照常已连上；${gohalf}"
}

drill_peerlink_pod_entry() {
  CAP=30
  local t0
  t0=$(now)
  python3 "$BIN/fleet-peerlink-pod-selftest.py" > "$WORK/pod-entry.out" 2>&1 \
    || { WHY="$(cat "$WORK/pod-entry.out")"; return 1; }
  pl_box p   # keep the Unix socket under macOS's 104-byte path limit
  cat > "$B/peers.json" <<'EOF'
{"peers":[{"hostname":"u-abcd","login":"alice","routes":[{"name":"entry","host":"203.0.113.9","port":22022,"jump":"fleet-jump","target":"u-abcd.fleet-workers.svc.cluster.local","target_port":22}]}]}
EOF
  # The old route fails exactly as on the real door. The fixed keeper must
  # establish a master, verify its login, and open a channel over its socket.
  cat > "$B/ssh.py" <<'PY'
import os, sys
args = sys.argv[2:]
if "-M" in args and not any(a.startswith("ProxyCommand=") and " peer-proxy u-abcd" in a for a in args):
    sys.stderr.write("Host key verification failed.\n")
    sys.exit(255)
os.execv(sys.executable, [sys.executable, sys.argv[1]] + args)
PY
  export FLEET_PEERLINK_SSH="python3 $B/ssh.py $BIN/fleet-peerlink-fake-ssh.py"
  mkdir -p "$B/fs/relay" && : > "$B/fs/relay/u-abcd"   # the hub relays to the pod
  pl_start
  until_ok 10 pl_up u-abcd@alice \
    || { WHY="pod link never came up: $(cat "$B/run.err")"; pl_stop; return 1; }
  [ "$(pl_ssh -S "$B/conf/peerlink/u-abcd@alice.sock" u-abcd id -un)" = alice ] \
    || { WHY="pod link did not reach its owner login"; pl_stop; return 1; }
  [ "$(pl_link u-abcd@alice 'l["route"]')" = peer-relay ] \
    || { WHY="doctor still names the door as a direct route"; pl_stop; return 1; }
  pl_stop
  SECS=$(since "$t0")
  WHAT="容器的 jump 路线不再把入口当成容器 sshd；常开连接经节点间中转，保留短期证书、目标密钥与登录"
}

drill_peerlink_refused_hammer() {
  CAP=20
  local t0 n
  t0=$(now)
  pl_box rh mac-q:bob
  cat > "$B/peers.json" <<'EOF'
{"peers":[{"hostname":"mac-q","login":"bob","routes":[{"name":"entry","host":"203.0.113.8","port":22022}]}]}
EOF
  # every master is refused as the hub's 426 refused the relay that day (FQAR)
  cat > "$B/ssh.py" <<'PY2'
import os, sys
args = sys.argv[2:]
if "-M" in args:
    with open(os.environ["FAKESSH_DIR"] + "/tries", "a") as f:
        f.write("x\n")
    sys.stderr.write("fleet connect: hub refused the connection: 426 Upgrade Required\n"
                     "kex_exchange_identification: Connection closed by remote host\n")
    sys.exit(255)
os.execv(sys.executable, [sys.executable, sys.argv[1]] + args)
PY2
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/notices"\n' "$B" > "$B/notice.sh"; chmod +x "$B/notice.sh"
  export FLEET_PEERLINK_SSH="python3 $B/ssh.py $BIN/fleet-peerlink-fake-ssh.py" \
    FLEET_PEERLINK_NOTICE_CMD="$B/notice.sh" FLEET_PEERLINK_ALERT_REFUSED_SECS=3
  pl_start
  # a 看台 window waiting on 「正在连…」 asks every second — here as fast as it can
  for _ in $(seq 1 8); do python3 "$PL" sock mac-q bob >/dev/null 2>&1; sleep 0.2; done
  n=$(wc -l < "$B/fs/tries" 2>/dev/null | tr -d ' ')
  [ "${n:-0}" -ge 1 ] && [ "${n:-0}" -le 3 ] \
    || { WHY="a 426 everywhere was dialled ${n:-0} times under a stream of requests — want once or twice, then minutes"; pl_stop; return 1; }
  [ "$(pl_link mac-q@bob 'l["cause"]')" = http4xx ] \
    || { WHY="state.json names the cause [$(pl_link mac-q@bob 'l["cause"]')], want http4xx"; pl_stop; return 1; }
  until_ok 8 grep -q '^notify error 到 mac-q（bob）的连接断了 .*入口拒绝（4xx）' "$B/notices" \
    || { WHY="no notice naming the refusal: $(cat "$B/notices" 2>/dev/null)"; pl_stop; return 1; }
  grep -q '"event": "down", "cause": "http4xx"' "$B/conf/logs/peerlink.ndjson" \
    || { WHY="the ledger has no down/http4xx line"; pl_stop; return 1; }
  pl_stop
  unset FLEET_PEERLINK_NOTICE_CMD FLEET_PEERLINK_ALERT_REFUSED_SECS
  SECS=$(since "$t0")
  WHAT="入口 426 拒绝时不再每秒重拨（连串请求下只拨 ${n} 次，之后按分钟退避）；state.json 记 http4xx，一分钟内一条提醒，台账记 down"
}

drill_peerlink_entry_refused_not_home() {
  CAP=6   # the reconnect after the control file goes: ≤ one beat to see it + the relay
  local t0 up n1 n2
  pl_box en mac-a:2alice
  # the person's home is this pod; mac-a's entry door admits only the logins whose
  # home IS mac-a (AllowUsers, MANAGED-NODE §16), so both its entry routes refuse
  cat > "$B/peers.json" <<'EOF'
{"peers":[{"hostname":"mac-a","login":"2alice","routes":[{"name":"entry","host":"mac-a.example.net","port":22022},{"name":"entry-2","host":"203.0.113.7","port":22022}]}]}
EOF
  # a keeper that already holds the hub's answer (the live pod did): its first
  # attempt dials the routes, not the bare name
  mkdir -p "$B/conf/peerlink" && chmod 700 "$B/conf/peerlink" && cp "$B/peers.json" "$B/conf/peerlink/peers.json"
  cat > "$B/ssh.py" <<'PY2'
import os, sys
args = sys.argv[2:]
if "-M" in args and not any(a.startswith("ProxyCommand=") and " peer-proxy " in a for a in args):
    with open(os.environ["FAKESSH_DIR"] + "/entry-tries", "a") as f:
        f.write("x\n")
    sys.stderr.write("2alice@203.0.113.7: Permission denied (publickey).\n")
    sys.exit(255)
os.execv(sys.executable, [sys.executable, sys.argv[1]] + args)
PY2
  export FLEET_PEERLINK_SSH="python3 $B/ssh.py $BIN/fleet-peerlink-fake-ssh.py"
  mkdir -p "$B/fs/relay" && : > "$B/fs/relay/mac-a"   # the hub relays to mac-a
  t0=$(now)
  pl_start
  until_ok 10 pl_up mac-a@2alice \
    || { WHY="the link did not come up over the hub's relay within 10 s (the entry door refused: refused backoff before the relay): $(tail -3 "$B/run.err" | tr '\n' ' ')"; pl_stop; return 1; }
  up=$(since "$t0")
  [ "$(pl_link mac-a@2alice 'l["route_kind"]')" = hub-relay ] || { WHY="up, but not over the relay"; pl_stop; return 1; }
  n1=$(wc -l < "$B/fs/entry-tries" | tr -d ' ')
  # the live loss: the control file vanished (cause check) — the reconnect must not
  # knock on the refusing door again
  rm -f "$B/conf/peerlink/mac-a@2alice.sock"; t0=$(now)
  sleep 0.3
  until_ok 10 sh -c 'test -S "$1" && python3 "$2" sock mac-a 2alice >/dev/null' _ "$B/conf/peerlink/mac-a@2alice.sock" "$PL" \
    || { WHY="not back within 10 s after the control file went: $(python3 "$PL" status | tail -5 | tr '\n' ' ')"; pl_stop; return 1; }
  SECS=$(since "$t0")
  n2=$(wc -l < "$B/fs/entry-tries" | tr -d ' ')
  [ "$n2" = "$n1" ] || { WHY="the reconnect dialled the refusing entry door again ($n1 → $n2)"; pl_stop; return 1; }
  [ "$(pl_link mac-a@2alice 'l["route_kind"]')" = hub-relay ] || { WHY="back, but not over the relay"; pl_stop; return 1; }
  pl_stop
  WHAT="家在 pod、mac-a 的门只收以它为家的登录：门拒（auth）记下这条路，当拍改走入口中转，首次 ${up}s 连上；控制文件没了后不再敲门（原来先敲两次门、等 60 s 拒绝退避）（门试 ${n1} 次后不变），${SECS}s 经中转回来"
}

drill_peerlink_pod_rekeyed() {
  CAP=12
  local t0
  t0=$(now)
  pl_box pk u-abcd:alice
  cat > "$B/peers.json" <<'EOF'
{"peers":[{"hostname":"u-abcd","login":"alice","routes":[{"name":"entry","host":"203.0.113.9","port":22022}]}]}
EOF
  # the pod was rebuilt: its new host key matches only once the hub was asked again
  # (fleet-peer-cert.sh with FLEET_PEER_CERT_FRESH=1 re-pins peer/known_hosts)
  sed -i.bak 's|^echo "\$1" >> |[ "${FLEET_PEER_CERT_FRESH:-0}" = 1 ] \&\& : > "'"$B"'/repinned"; echo "$1" >> |' "$B/cert.sh"
  cat > "$B/ssh.py" <<PY2
import os, sys
args = sys.argv[2:]
if "-M" in args and not os.path.exists("$B/repinned"):
    sys.stderr.write("@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\n"
                     "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\n"
                     "Host key verification failed.\n")
    sys.exit(255)
os.execv(sys.executable, [sys.executable, sys.argv[1]] + args)
PY2
  export FLEET_PEERLINK_SSH="python3 $B/ssh.py $BIN/fleet-peerlink-fake-ssh.py"
  pl_start
  until_ok 10 pl_up u-abcd@alice \
    || { WHY="a rebuilt pod's new key was never re-pinned: $(tail -3 "$B/run.err")"; pl_stop; return 1; }
  [ -f "$B/repinned" ] || { WHY="up without asking the hub afresh"; pl_stop; return 1; }
  grep -q '主机钥匙对不上：向入口重新要这台的钥匙再试' "$B/run.err" \
    || { WHY="the keeper's log does not say it re-pinned"; pl_stop; return 1; }
  pl_stop
  SECS=$(since "$t0")
  WHAT="pod 重建换了主机钥匙：Host key verification failed 后向入口重新要证书和钥匙（FLEET_PEER_CERT_FRESH=1），重钉后当拍连上"
}

drill_peerlink_relay_endpoint() {
  CAP=30
  local t0
  t0=$(now)
  grep -q '^func TestPeerRelaySkipsNonRelayEndpoint(' "$ROOT/tokenledger/hub/api/fleet_peer_relay_test.go" \
    || { WHY="the two-endpoint regression test is missing"; return 1; }
  go_half '^TestPeerRelay(SkipsNonRelayEndpoint|OwnerGate|StreamTargetsOwnerLogin)$' ./hub/api
  case $? in 1) return 1 ;; esac
  SECS=$(since "$t0")
  WHAT="同登录的非 relay 登记不挡住可用连接；其他登录仍拒绝（Go 门验证）"
}

cred_run_drills "$0"
