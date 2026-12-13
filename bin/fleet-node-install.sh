#!/bin/bash
# fleet-node-install.sh — make this Mac a MANAGED machine in one command, and
# repair one by running the same command again (issue #2330, EPIC #2329 C1).
#
#   sudo fleet node install --join <码> [--hub <url>]
#   curl -fsSL <url of this script> | sudo bash -s -- --hub <url> --join <码>
#
# The code comes from the hub's 「机器」 page (「添加机器」, a 托管 code: trusted,
# role managed, one hour — docs/dev/MANAGED-NODE.md §2), which prints the second
# line. Every step looks first and acts only on what is missing; a step that
# fails stops the run, says why and prints the rerun line, and leaves nothing
# half written (each file lands by one rename, a step that cannot finish puts
# back what it replaced). Exit 0 = converged.
#
# Steps, in order (one line each: `✓ <step> …` · `跳过 <step>：…` · `✗ <step>：…`):
#   检查      root · macOS · /usr/bin/python3 (Xcode command line tools) · curl
#   加入      the join code → this MACHINE's node token, kept in
#             <state>/machine.env (root 600) with the hub's address. A rerun
#             whose token the hub still accepts needs no code (C2, §1).
#   发布公钥  the hub's release signing key, pinned once in <state>/release.pub
#             (--release-key <file> pins a given one); the updater checks every
#             release against it (C7)
#   期望状态  GET /v1/node/desired → <state>/expected.json, the first copy of
#             「应有的样子」 (C2, §3); an empty `accounts` is left out (= not stated)
#   ccquota   the hub's build for this platform (/v1/node/dist, SHA-256 checked)
#             into <state>/bin/ccquota — only to fetch the first release; once
#             `current` exists its own bin/ccquota is used
#   运行时    the root runtime <root>/<sha> + `current`, every pinned tool with it:
#             one tick of the machine's updater (bin/fleet-node-update.py, C6) on
#             the release expected.json names, else the hub's stable (--target
#             <sha> overrides). Piped from curl, the updater is taken from the
#             signed release itself.
#   机器钥匙  this machine's own Ed25519 key, <state>/machine.key (root 600), its
#             public half registered with POST /v1/node/key (#3699) — a runtime or a
#             hub older than that ⇒ 跳过
#   角色用户  the credential role account (_fleetcred) — fleet-credsep.py role
#   ssh CA    the hub's SSH user CA at /etc/ssh/fleet_user_ca.pub + the
#             sshd_config.d drop-in, exactly as the admin agent writes them;
#             `sshd -t` and `sshd -T` must agree or both go back (no hub CA ⇒ 跳过)
#   删号通道  root's key on the admin who ran sudo, loopback + a forced command
#             (fleet-login-remove-ssh.sh setup, #2994) — no admin ⇒ 跳过
#   核心      the root core (#3555): FLEET_NODE_CORE=1 on the command installs
#             com.claude-fleet.node-core (fleet-node-core.py install), 0 removes it;
#             neither: an installed one is kept converged, none = no line at all
#             (a seated daemon's core always is — it cannot do without it). It
#             passes only once launchd / systemd holds it AND its socket answers;
#             else the unit it replaced goes back and the run stops (#3810)
#   管理员座位 the admin role account (#3696, C15·b): FLEET_ADMIN_SEAT=1 on the
#             command makes _fleetadmin / fleetadmin, <state>/admin/ (the gate
#             copied under its two names, admin.conf, the hub's account key pinned
#             once from /v1/fleet/account-key — FLEET_ADMIN_KEY_REPIN=1 replaces
#             it) and /etc/sudoers.d/fleet-admin, exactly two lines through
#             visudo -c (fleet_admin_seat.py ensure); 0 takes admin/ and the
#             sudoers file away (the account stays); neither: a seat already
#             set up is kept converged, none = no line at all
#   座位agent the seat's own agent (#3724, C15·b-3), on a machine whose seat is
#             set up (admin/ there, FLEET_ADMIN_SEAT not 0): the role account's
#             node token — asked of the hub with the MACHINE's credential (POST
#             /v1/node/admin-token: only this machine, only the admin role's name
#             CCQUOTA_FLEET_ADMIN_USERS names, one audit line) when none is stored
#             or the hub stopped taking it — kept root:<role> 0640 in
#             <state>/admin/agent.token, and com.claude-fleet.admin-agent /
#             fleet-admin-agent.service (UserName the role) running
#             <root>/agent/ccquota agent (fleet_admin_seat.py agent); no seat = no line
#   旧管理员agent the admin login's own com.ccquota.agent.<admin> (#3725, C15·b-4):
#             once the hub sees the seat's agent connected and the old one's
#             account-ops.json holds nothing, booted out into the attic (`attic
#             restore` puts it back) — fleet-node-supervisor.py admin-handover;
#             not yet ⇒ 跳过 (the daemon's sweep retries); no seat = no line
#   守护      <state>/logins, then the machine daemon's LaunchDaemon
#             (fleet-node-supervisor.py install, from `current` — C3).
#             FLEET_NODE_SEAT=1 on the command (with the core serving) moves it
#             onto its own account in the same step (#3668): `install --seat`
#             makes _fleetnode / fleetnode, the core takes requests from it alone
#             from that moment, the root daemon hands its children over and the
#             seat adopts them — nothing restarts. An account already there
#             keeps the daemon on it; none = root, byte for byte. A seated
#             daemon whose core does not answer is never skipped and never
#             reinstalled: the step fails, nothing replaced (#3810).
#             FLEET_NODE_SEAT_AGENT=1 (on a seated machine) runs the node program
#             as the seat too (#3669: `install --seat --agent` — machine.env,
#             logins/*.env and agent/ become the seat's, its tenant commands go
#             through the core's exec-as); =0 puts it back on root
#             — whose `spotlight` task turns Spotlight off at its start (#3402,
#             docs/dev/MANAGED-NODE.md §19)
#   入口      the entry port (#3070): FLEET_ENTRY=1 [FLEET_ENTRY_PORT=<n>]
#             [FLEET_ENTRY_MACHINE_PORT=<n>: also this machine's own port, T743] on the
#             command writes the switch into machine.env (FLEET_ENTRY=0 takes it
#             out), then `fleet-node-supervisor.py entry ensure` (not on ⇒ 跳过)
#   开号      Linux only (#3210): FLEET_NODE_ACCOUNT_OPS=1 in machine.env — the
#             machine's node program opens and closes its own logins for the hub
#             (fleet-node-linux.py login open|remove); FLEET_NODE_ACCOUNT_OPS=0 on
#             the command takes it out. A Mac writes nothing (its admin opens them).
#   中转      Linux only (#4010): the hub's credential relay, handed down as
#             expected.json's cred_relay_url when the hub has one
#             (CCQUOTA_FLEET_CRED_RELAY_URL); every login `login open` makes gets
#             it as FLEET_CRED_RELAY_URL in root's <lib>/<login>.conf, and a rerun
#             writes it into the logins already here (fleet-node-linux.py route).
#             No relay on the hub ⇒ no line, nothing written.
#
# The last line on Linux names what is still missing (#4010): no login yet ⇒ not
# 「已收敛」 but the next step — the hub opens the first one through this
# machine's node program (FLEET_NODE_ACCOUNT_OPS=1, the default), or, with that
# off, the rerun with --login <账号> --login-join-file <file> (exit 1).
#
# On a managed machine the old roads (`fleet host on`, `fleet node join`) say to
# use this command instead, and still work for one version — but only toward the
# machine's own hub: one machine belongs to one hub and every login on it follows
# (the 2026-12-04 incident). A login joining a DIFFERENT hub is refused
# (fleet-node-join.sh's machine_hub_guard, against <state>/hub-url, written by the
# 加入 step and kept by the daemon); changing hubs is this command with the new
# hub's code, then `account adopt <login>` for each login.
#
# Usage: fleet-node-install.sh [--join <fj_code>] [--hub <url>] [--target <sha>]
#                              [--release-key <file>] [--join-file <file>]
#                              [--login <login> --login-join-file <file>]
#                              [--service systemd|foreground] [--retire-previous=<endpoint id>]…
#
# --retire-previous=<endpoint id> (repeatable): the operator's word that THAT
# live root endpoint the hub holds under this machine's name (its 409
# root_twin — e.g. back on a hub it was on before) is this machine's own
# earlier one. Run once without it: the twins are named (id · enrolled · last
# heard · connected) and left alone. Then name the one that is this machine's
# past: the machine proves it with the key it set aside (machine.key.old-<unix>)
# and the hub retires only the named ones (POST /v1/node/retire-previous: not
# connected, 2 min silent, that key's). A clone or a moved copy holds the same
# name and key, so the key alone never decides (BREAK-IT hub-return-own-twin).
# Env (sandbox seams, docs/dev/BREAK-IT.md `node-install-half`): FLEET_NODE_STATE
#   (/var/db/fleet-node) · FLEET_NODE_ROOT (/Library/Application Support/claude-fleet) ·
#   FLEET_NODE_LOG · FLEET_NODE_DAEMON_DIR · FLEET_NODE_LAUNCHCTL · FLEET_NODE_TEST=1
#   (no root needed) · FLEET_NODE_INSTALL_CURL (curl) · FLEET_NODE_INSTALL_OS /
#   _ARCH (uname) · FLEET_NODE_PYTHON (/usr/bin/python3) · FLEET_NODE_SSH_DIR
#   (/etc/ssh) · FLEET_NODE_SSHD (/usr/sbin/sshd; '' = no check) · FLEET_CREDSEP_ROLE
# Exit: 0 converged · 1 a step failed (the line says which; rerun the same command) · 2 usage
set -uo pipefail
# Everything this makes for others to read — the runtime under <root>, the
# credential proxy's code under /usr/local/lib/claude-fleet — is 0755 / 0644
# whatever umask the caller's sudo handed over: under 077 the runtime came out
# 0700, fleetcred could not read it and the shared proxy exited every second
# (issue #4010, BREAK-IT installer-umask-077). A secret is chmod 600 by name.
umask 022

PROG=fleet-node-install
CODE="" HUB="" TARGET="" RKEY="" CODE_FILE="" LOGIN="" LOGIN_CODE_FILE="" SERVICE="" RETIRE_PREV=""
retire_id() {  # <id> → appended to RETIRE_PREV; usage error on nothing or a flag
  case "$1" in
    ''|-*) echo "$PROG: --retire-previous names an endpoint: --retire-previous=<endpoint id> (the ids 注意 旧身份 lists)" >&2; exit 2 ;;
  esac
  printf '%s' "$1" | grep -Eq '^[A-Za-z0-9_.:-]{1,80}$' \
    || { echo "$PROG: --retire-previous: not an endpoint id" >&2; exit 2; }
  RETIRE_PREV="${RETIRE_PREV:+$RETIRE_PREV }$1"
}
usage() {
  if [ -f "$0" ]; then sed -n '2,/^set -uo pipefail/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
  else echo "usage: fleet-node-install.sh --join <fj_code> --hub <url> [--target <sha>] [--release-key <file>]"; fi
}
while [ $# -gt 0 ]; do
  case "$1" in
    --join) CODE="${2:-}"; shift ;;
    --join=*) CODE="${1#--join=}" ;;
    --join-file) CODE_FILE="${2:-}"; shift ;;
    --login) LOGIN="${2:-}"; shift ;;
    --login-join-file) LOGIN_CODE_FILE="${2:-}"; shift ;;
    --service) SERVICE="${2:-}"; shift ;;
    --hub) HUB="${2:-}"; shift ;;
    --hub=*) HUB="${1#--hub=}" ;;
    --target) TARGET="${2:-}"; shift ;;
    --release-key) RKEY="${2:-}"; shift ;;
    --retire-previous) retire_id "${2:-}"; shift ;;
    --retire-previous=*) retire_id "${1#--retire-previous=}" ;;
    -h|--help) usage; exit 0 ;;
    *) echo "$PROG: unknown argument $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done
if [ -n "$CODE_FILE" ]; then
  [ -r "$CODE_FILE" ] || { echo "$PROG: cannot read join-code file" >&2; exit 2; }
  CODE=$(cat "$CODE_FILE")
fi
case "$SERVICE" in ''|systemd|foreground) ;; *) echo "$PROG: --service systemd|foreground" >&2; exit 2 ;; esac
[ -z "$SERVICE" ] || export FLEET_NODE_SERVICE="$SERVICE"
if [ -n "$CODE" ] && ! printf '%s' "$CODE" | grep -Eq '^fj_[a-z2-7]{26}$'; then
  echo "$PROG: --join does not look like a join code (fj_ + 26 characters)" >&2; exit 2
fi
case "$TARGET" in ''|[0-9a-f]*) ;; *) echo "$PROG: --target: a commit sha" >&2; exit 2 ;; esac
if [ -n "$RKEY" ] && [ ! -r "$RKEY" ]; then echo "$PROG: --release-key $RKEY is not readable" >&2; exit 2; fi

here=""
[ -f "$0" ] && here="$(cd "$(dirname "$0")" && pwd -P)"
STATE="${FLEET_NODE_STATE:-/var/db/fleet-node}"
OS="${FLEET_NODE_INSTALL_OS:-$(uname -s | tr '[:upper:]' '[:lower:]')}"
DEFAULT_ROOT='/Library/Application Support/claude-fleet'
[ "$OS" != linux ] || DEFAULT_ROOT=/opt/claude-fleet
ROOT="${FLEET_NODE_ROOT:-$DEFAULT_ROOT}"
CUR="$ROOT/current"
ENVF="$STATE/machine.env"
MKEY="$STATE/machine.key"   # the machine's signing key (#3699), beside machine.env
SEAT=_fleetnode; [ "$OS" = linux ] && SEAT=fleetnode
SEAT="${FLEET_NODE_SEAT_NAME:-$SEAT}"
# is the daemon's own account there (#3668)? A sandbox asks its passwd.json, the
# supervisor's seam (seat_ident), never this machine's accounts
seat_there() {
  if [ "${FLEET_NODE_TEST:-}" = 1 ] && [ -n "${FLEET_NODE_PASSWD:-}" ]; then
    "$PY" -c 'import json,sys; sys.exit(0 if sys.argv[2] in (json.load(open(sys.argv[1])) or {}) else 1)' \
      "$FLEET_NODE_PASSWD" "$SEAT" 2>/dev/null
  else id -u "$SEAT" >/dev/null 2>&1; fi
}
# machine.env is the seat's while the node program runs as it (#3669)
seat_env_own() { [ -f "$STATE/seat-agent" ] && [ ! -L "$STATE/seat-agent" ] && seat_there && chown "$SEAT" "$ENVF" 2>/dev/null; return 0; }
PUB="$STATE/release.pub"
EXP="$STATE/expected.json"
CURL="${FLEET_NODE_INSTALL_CURL:-curl}"
PY="${FLEET_NODE_PYTHON:-/usr/bin/python3}"
SSHDIR="${FLEET_NODE_SSH_DIR:-/etc/ssh}"
SSHD="${FLEET_NODE_SSHD-/usr/sbin/sshd}"
DEFAULT_ROLE=_fleetcred
[ "$OS" != linux ] || DEFAULT_ROLE=fleetcred
ROLE="${FLEET_CREDSEP_ROLE:-$DEFAULT_ROLE}"
OS="${FLEET_NODE_INSTALL_OS:-$(uname -s | tr '[:upper:]' '[:lower:]')}"
ARCH="${FLEET_NODE_INSTALL_ARCH:-$(uname -m)}"
case "$ARCH" in x86_64|amd64) ARCH=amd64 ;; arm64|aarch64) ARCH=arm64 ;; esac
# every child (the updater, the daemon's install) sees the same paths
export FLEET_NODE_STATE="$STATE" FLEET_NODE_ROOT="$ROOT" FLEET_NODE_RUNTIME="$CUR"

# the line a failure ends with: the same command, the code elided (共同约定 8)
RERUN="sudo fleet node install --join <码>${HUB:+ --hub $HUB}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fleet-node-install.XXXXXX")" || { echo "$PROG: no temp dir" >&2; exit 1; }
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

ok()   { printf '✓ %s %s\n' "$1" "$2"; }
skip() { printf '跳过 %s：%s\n' "$1" "$2"; }
fail() { printf '✗ %s：%s\n  重跑：%s\n' "$1" "$2" "$RERUN"; exit 1; }

# put <src> <dst> <mode> — <dst> by one rename, never half written
put() {
  local tmp="$2.tmp-install.$$"
  cp "$1" "$tmp" 2>/dev/null && chmod "$3" "$tmp" && mv -f "$tmp" "$2" && return 0
  rm -f "$tmp"; return 1
}

# req <GET|POST> <path> <out> [body file] [token] → prints the HTTP code (000 = no answer)
req() {
  local a=(-sS --max-time 60 -o "$3" -w '%{http_code}') h='' code
  [ "$1" = POST ] && a+=(-X POST -H 'Content-Type: application/json' --data-binary "@$4")
  if [ -n "${5:-}" ]; then
    # the machine's signature once the hub took its key (#3710: machine.key.ok,
    # written below and by the node program); a hub that no longer holds it
    # answers 401, and the token is asked once more
    [ -s "${MKEY:-}.ok" ] && [ -f "${CUR:-}/bin/fleet_node_sig.py" ] \
      && h=$("$PY" -I "$CUR/bin/fleet_node_sig.py" auth "$MKEY" "$1" "$HUB$2" 2>/dev/null)
    if [ -n "$h" ]; then
      code=$("$CURL" "${a[@]}" -H "Authorization: $h" "$HUB$2" 2>/dev/null || true)
      [ "$code" != 401 ] && { printf '%s' "$code"; return 0; }
    fi
    a+=(-H "Authorization: Bearer $5")
  fi
  "$CURL" "${a[@]}" "$HUB$2" 2>/dev/null || true
}

envval() { [ -r "$ENVF" ] && sed -n "s/^$1=//p" "$ENVF" | head -n 1; }

# A person's own pod (render.py --user-pod --login, issue #3757): this runs AS
# its login, never root — nothing here is root's to do there: no useradd, no
# credential role user (the pod routes central), no sshd config (sshd is the
# pod's other container), no root core or admin seat.
POD=""
[ "${FLEET_NODE_PROFILE:-}" = user-pod ] && [ -n "${FLEET_POD_LOGIN:-}" ] && POD=1

# ---------------------------------------------------------------- 检查 ----------
if [ -n "$POD" ]; then
  [ "$(id -u)" = "${FLEET_POD_UID:-}" ] && [ "$(id -u)" != 0 ] \
    || fail 检查 "a person's pod installs as its login ${FLEET_POD_LOGIN}（uid ${FLEET_POD_UID:-?}），not uid $(id -u)"
elif [ "$(id -u)" != 0 ] && [ "${FLEET_NODE_TEST:-}" != 1 ]; then
  fail 检查 "要以 root 运行（它写 /Library、/var/db 和 /etc/ssh）：sudo fleet node install --join <码>"
fi
case "$OS" in darwin|linux) ;; *) fail 检查 "unsupported platform: $OS" ;; esac
if [ "$OS" = linux ]; then
  export FLEET_NODE_SERVICE="${FLEET_NODE_SERVICE:-systemd}"
  deps="python3 curl useradd groupadd ssh-keygen"; [ -z "$POD" ] || deps="python3 curl"
  for dep in $deps; do
    command -v "$dep" >/dev/null 2>&1 || fail 检查 "missing $dep: install the Linux prerequisites in docs/dev/MANAGED-LINUX.md"
  done
  if [ "${FLEET_NODE_SERVICE:-systemd}" != foreground ]; then
    command -v systemctl >/dev/null 2>&1 || fail 检查 "Linux needs systemd; use --service foreground inside a container"
  fi
fi
"$PY" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1 \
  || fail 检查 "$PY 不能用 — 先装 Xcode 命令行工具：xcode-select --install"
command -v "$CURL" >/dev/null 2>&1 || fail 检查 "没有 curl"
[ -n "$HUB" ] || HUB="$(envval CCQUOTA_HUB_URL)"
HUB="${HUB%/}"
case "$HUB" in
  http://*|https://*) ;;
  '') fail 检查 "不知道入口地址：加 --hub <url>（入口「添加机器」给的那一行里有）" ;;
  *) fail 检查 "--hub 要是 http(s) 地址：$HUB" ;;
esac
RERUN="sudo fleet node install --join <码> --hub $HUB"
# a pod's state dir is the kubelet's (root, the login's group): it is not ours to chmod
mkdir -p "$STATE" && { [ -n "$POD" ] || chmod 755 "$STATE"; } || fail 检查 "建不了 $STATE"
ok 检查 "$([ -n "$POD" ] && echo "${FLEET_POD_LOGIN}（一个人的 pod，不是 root）" || echo root) · $OS $ARCH · $("$PY" -c 'import platform; print("python " + platform.python_version())')"

# ---------------------------------------------------------------- 加入 ----------
TOKEN="$(envval CCQUOTA_TOKEN)"
joined=""
in_container() {
  [ "${FLEET_NODE_UPDATE_OWNER:-hub}" = image ] || [ "${FLEET_NODE_UPDATE_OWNER:-hub}" = sidecar ] \
    || [ "${FLEET_NODE_SERVICE:-}" = foreground ]
}
SELF=""
if [ -n "$TOKEN" ] && [ "$(envval CCQUOTA_HUB_URL)" = "$HUB" ]; then
  SELF=$(req GET /v1/node/self "$WORK/self" "" "$TOKEN")
  # A container that already holds its identity waits out a hub that does not
  # answer (no answer, 5xx, 429) instead of exiting: an exit is a restart, and a
  # node full of pods restarting at once re-read their runtimes off the disk the
  # hub was slow on — the 2026-12-03 cold boot fed itself that way (#5813). Only
  # the hub's own word (401 / 403 / 404) or FLEET_NODE_JOIN_WAIT seconds end it.
  if in_container; then
    waited=0 nap=5 cap="${FLEET_NODE_JOIN_WAIT:-900}"
    while case "$SELF" in 200|401|403|404) false ;; *) true ;; esac && [ "$waited" -lt "$cap" ]; do
      [ "$waited" = 0 ] && printf '… 加入：入口暂时没有答（%s），等它回来（最多 %s 秒），不重启\n' "${SELF:-000}" "$cap"
      s=$((nap + RANDOM % nap))
      sleep "$s"
      waited=$((waited + s))
      [ "$nap" -lt 60 ] && nap=$((nap * 2))
      SELF=$(req GET /v1/node/self "$WORK/self" "" "$TOKEN")
    done
  fi
fi
if [ "$SELF" = 200 ]; then
  skip 加入 "这台机器已加入 ${HUB}（入口仍认 $ENVF 里的令牌）"
else
  # a container (image-owned, or a self-updating one on its volume — #3212) is
  # never re-enrolled behind its operator's back
  if in_container && [ -n "$TOKEN" ]; then
    fail 加入 "persisted machine identity could not be verified; retry connectivity or repair enrollment explicitly (never re-enroll a pod automatically)"
  fi
  if [ -z "$CODE" ]; then
    if [ -n "$TOKEN" ]; then fail 加入 "入口不再认 $ENVF 里的令牌 — 在入口「机器」页点「添加机器」拿一个新码，加 --join <码> 重跑"
    else fail 加入 "要一个加入码：在入口「机器」页点「添加机器」，加 --join <码> 重跑"; fi
  fi
  # The whole state directory first (a hub switch): the join replaces
  # machine.env, hub-url, expected.json and the seat's token with the new
  # hub's — no other copy of the old ones exists, and going back to the old
  # hub then needs a new code there. The tar HOLDS SECRETS (machine.key, every
  # login's token in logins/*.env): root 0600 in a 0700 directory beside the
  # state, never anywhere else, the newest FLEET_NODE_BACKUP_KEEP (2) kept. A
  # tar that fails leaves no .tmp behind; a full disk says so.
  # A container never switches hubs (a held identity is refused just above),
  # so a join there has no old identity to keep: its state holds its own
  # container.lock at most, and the state's parent is the image's, which the
  # pod's login cannot write — backing up would end every new person's pod
  # at ✗ 加入 (BREAK-IT `pod-join-backup-unwritable`).
  if ! in_container && [ -d "$STATE" ] && [ -n "$(ls -A "$STATE" 2>/dev/null)" ]; then
    BK="${FLEET_NODE_BACKUP_DIR:-$(dirname "$STATE")/fleet-node-backups}"
    bk=$("$PY" -I - "$STATE" "$BK" "${FLEET_NODE_BACKUP_KEEP:-2}" 2>"$WORK/bk.err" <<'PYBK'
import errno, os, sys, tarfile, time
src, dst, keep = sys.argv[1], sys.argv[2], max(1, int(sys.argv[3]))
os.makedirs(dst, mode=0o700, exist_ok=True)
os.chmod(dst, 0o700)
out = os.path.join(dst, "fleet-node-%s.tar.gz" % time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()))
tmp = out + ".tmp"
def keep_it(ti):  # files, directories and links only — no socket, no fifo
    return ti if (ti.isfile() or ti.isdir() or ti.issym() or ti.islnk()) else None
try:
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as f, tarfile.open(fileobj=f, mode="w:gz") as tf:
        tf.add(src, arcname=os.path.basename(src.rstrip("/")) or "state", filter=keep_it)
        tf.close()
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, out)
except Exception as e:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    full = isinstance(e, OSError) and e.errno in (errno.ENOSPC, errno.EDQUOT)
    sys.stderr.write(("磁盘满了（%s 所在的盘）——腾出空间再重跑" % dst) if full else ("%s" % e))
    sys.exit(1)
old = sorted(n for n in os.listdir(dst) if n.startswith("fleet-node-") and n.endswith(".tar.gz"))
for n in old[:-keep]:
    os.unlink(os.path.join(dst, n))
for n in os.listdir(dst):  # a .tmp an earlier run was killed in
    if n.startswith("fleet-node-") and n.endswith(".tar.gz.tmp") and os.path.join(dst, n) != tmp:
        os.unlink(os.path.join(dst, n))
print(out)
PYBK
) || fail 加入 "备份不了 ${STATE}：$(tail -n 1 "$WORK/bk.err" 2>/dev/null)（还没加入任何东西）"
    ok 备份 "$STATE → ${bk}（含机器钥匙和各登录令牌，root 600；换回原来的入口时从这里还原 machine.env / hub-url / expected.json）"
  fi
  host="$(scutil --get LocalHostName 2>/dev/null || hostname -s 2>/dev/null || hostname)"
  "$PY" -c 'import json,sys; json.dump({"code": sys.argv[1], "hostname": sys.argv[2], "os_user": "root"}, open(sys.argv[3], "w"))' \
    "$CODE" "$host" "$WORK/join.req" || fail 加入 "写不了请求"
  code=$(req POST /v1/node/join "$WORK/join" "$WORK/join.req")
  rm -f "$WORK/join.req"
  case "$code" in
    200) ;;
    401) fail 加入 "入口不认这个加入码（错了、过期了，或已用过）— 回入口「机器」页再点一次「添加机器」" ;;
    000) fail 加入 "连不上 $HUB" ;;
    *) fail 加入 "入口答 HTTP ${code}：$(head -c 200 "$WORK/join" 2>/dev/null)" ;;
  esac
  TOKEN="$("$PY" -c 'import json,sys; print(json.load(open(sys.argv[1])).get("token") or "")' "$WORK/join" 2>/dev/null)"
  epid="$("$PY" -c 'import json,sys; print(json.load(open(sys.argv[1])).get("endpoint_id") or "")' "$WORK/join" 2>/dev/null)"
  rm -f "$WORK/join"
  [ -n "$TOKEN" ] || fail 加入 "入口的回答里没有令牌"
  # machine.env: the two lines this step owns, every other line kept
  { [ -r "$ENVF" ] && grep -Ev '^(CCQUOTA_HUB_URL|CCQUOTA_TOKEN)=' "$ENVF"
    printf 'CCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=%s\n' "$HUB" "$TOKEN"; } > "$WORK/machine.env"
  put "$WORK/machine.env" "$ENVF" 600 || { rm -f "$WORK/machine.env"; fail 加入 "写不了 ${ENVF}（入口那边已登记 ${epid:-这台}，重跑需要新码）"; }
  seat_env_own
  rm -f "$WORK/machine.env"
  joined=1
  ok 加入 "${epid:-?} · 可信与角色记在入口发的身份上（令牌在 ${ENVF}，root 600）"
fi
# <state>/hub-url — the hub's address alone, 0644 (one machine, one hub): a
# login's `fleet node join` reads it to refuse another hub (fleet-node-join.sh's
# machine_hub_guard); the daemon keeps it equal to machine.env (tend_hub_url)
if [ -n "$HUB" ] && [ "$(cat "$STATE/hub-url" 2>/dev/null)" != "$HUB" ]; then
  printf '%s\n' "$HUB" > "$WORK/hub-url" && put "$WORK/hub-url" "$STATE/hub-url" 644 \
    || printf '! 加入：写不了 %s（不挡这一步；守护下一轮补上）\n' "$STATE/hub-url"
  rm -f "$WORK/hub-url"
fi

# ---------------------------------------------------------------- 发布公钥 ------
if [ -n "$RKEY" ]; then
  grep -Eq '^ed25519 [A-Za-z0-9+/=]{40,}$' "$RKEY" || fail 发布公钥 "$RKEY 不是一把 ed25519 发布公钥"
  if cmp -s "$RKEY" "$PUB"; then skip 发布公钥 "已钉住 $PUB"
  else put "$RKEY" "$PUB" 644 || fail 发布公钥 "写不了 $PUB"; ok 发布公钥 "钉住 $RKEY → $PUB"; fi
elif [ -s "$PUB" ]; then
  skip 发布公钥 "已钉住 ${PUB}（换钥匙：--release-key <文件>）"
else
  code=$(req GET /v1/fleet/release/key "$WORK/key")
  case "$code" in
    200) ;;
    404) fail 发布公钥 "入口没有发布签名（入口未配 CCQUOTA_FLEET_RELEASE_KEY）" ;;
    000) fail 发布公钥 "连不上 $HUB" ;;
    *) fail 发布公钥 "入口答 HTTP $code" ;;
  esac
  tr -d '\r' < "$WORK/key" | sed -n '1p' > "$WORK/key.1"
  grep -Eq '^ed25519 [A-Za-z0-9+/=]{40,}$' "$WORK/key.1" || fail 发布公钥 "入口给的不是一把 ed25519 公钥"
  put "$WORK/key.1" "$PUB" 644 || fail 发布公钥 "写不了 $PUB"
  ok 发布公钥 "钉住 $(cut -c1-24 "$PUB")… → $PUB"
fi

# ---------------------------------------------------------------- 期望状态 ------
code=$(req GET /v1/node/desired "$WORK/desired" "" "$TOKEN")
case "$code" in
  200)
    "$PY" - "$WORK/desired" "$WORK/expected.json" <<'PY' || fail 期望状态 "入口给的期望状态读不懂"
import json, sys
d = json.load(open(sys.argv[1]))
if not isinstance(d, dict):
    raise SystemExit(1)
# an empty list states nothing: written, it would pause every account (C3)
if not d.get("accounts"):
    d.pop("accounts", None)
with open(sys.argv[2], "w") as f:
    json.dump(d, f, indent=1, sort_keys=True)
    f.write("\n")
PY
    if cmp -s "$WORK/expected.json" "$EXP"; then
      skip 期望状态 "$EXP 与入口一致（版本 $("$PY" -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version", 0))' "$EXP")）"
    else
      put "$WORK/expected.json" "$EXP" 644 || fail 期望状态 "写不了 $EXP"
      ok 期望状态 "$("$PY" -c 'import json,sys; d=json.load(open(sys.argv[1])); print("版本 %s · 发布版 %s · 账号 %s" % (d.get("version", 0), (d.get("release") or "随 stable")[:12], ", ".join(d.get("accounts") or []) or "未定"))' "$EXP") → $EXP"
    fi ;;
  404) skip 期望状态 "入口还没有期望状态（旧入口）" ;;
  401|403) fail 期望状态 "入口不认这台机器的令牌（HTTP ${code}）" ;;
  000) fail 期望状态 "连不上 $HUB" ;;
  *) fail 期望状态 "入口答 HTTP $code" ;;
esac

# ---------------------------------------------------------------- ccquota -------
CCQ="$STATE/bin/ccquota"
if [ -x "$CUR/bin/ccquota" ]; then
  CCQ="$CUR/bin/ccquota"
  skip ccquota "用运行时里的 $CCQ"
elif [ -x "$CCQ" ]; then
  skip ccquota "已有 $CCQ"
else
  code=$("$CURL" -sS --max-time 300 -D "$WORK/dist.h" -o "$WORK/ccquota" -w '%{http_code}' \
    -H "Authorization: Bearer $TOKEN" "$HUB/v1/node/dist/$OS-$ARCH" 2>/dev/null) || code=000
  [ "$code" = 200 ] || fail ccquota "入口没给 ccquota-$OS-${ARCH}（HTTP ${code}）"
  want="$(tr -d '\r' < "$WORK/dist.h" | sed -n 's/^[Xx]-[Cc]cquota-[Ss]ha256: *//p' | head -n 1)"
  got="$("$PY" -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$WORK/ccquota")"
  [ -n "$want" ] && [ "$want" = "$got" ] || fail ccquota "下载的 ccquota 校验和不对（要 ${want:-?}，得 ${got}）"
  mkdir -p "$STATE/bin" && chmod 755 "$STATE/bin" || fail ccquota "建不了 $STATE/bin"
  put "$WORK/ccquota" "$CCQ" 755 || fail ccquota "写不了 $CCQ"
  ok ccquota "ccquota-$OS-${ARCH}（sha256 ${got:0:12}…）→ $CCQ"
fi

# ---------------------------------------------------------------- 运行时 --------
cur_sha() { basename "$(readlink "$CUR" 2>/dev/null)"; }
staged() { [ -L "$CUR" ] && [ -f "$CUR/.release/staged.json" ] && [ -f "$CUR/bin/fleet-node-supervisor.py" ]; }
if [ "${FLEET_NODE_UPDATE_OWNER:-hub}" = image ]; then
  staged || fail 运行时 "the image must contain a complete pinned runtime at $CUR"
  [ -z "$TARGET" ] || [ "$(cur_sha)" = "$TARGET" ] || fail 运行时 "change the image to select another runtime"
  skip 运行时 "image-owned runtime $(cur_sha); Kubernetes owns upgrades"
elif [ "${FLEET_NODE_UPDATE_OWNER:-hub}" = sidecar ]; then
  # a person's pod whose runtime is its updater sidecar's: read-only here; the
  # sidecar follows stable (its target, never expected.json's)
  staged || fail 运行时 "the updater sidecar has not staged a runtime at $CUR yet"
  skip 运行时 "sidecar-owned runtime $(cur_sha | cut -c1-12)（the pod's updater sidecar follows stable）"
elif staged && [ -z "$TARGET" ]; then
  skip 运行时 "current = $(cur_sha | cut -c1-12)（之后由守护的更新器跟发布版走）"
else
  upd=""
  if [ -n "$here" ] && [ -f "$here/fleet-node-update.py" ] && [ -f "$here/fleet-node-supervisor.py" ]; then
    upd="$here/fleet-node-update.py"
  elif staged; then
    upd="$CUR/bin/fleet-node-update.py"
  else
    # piped from curl: the updater comes out of the signed release itself
    "$CCQ" release fetch --hub "$HUB" --pubkey "$PUB" "${TARGET:-stable}" "$WORK/tree" >"$WORK/fetch.out" 2>&1 \
      || fail 运行时 "取不到发布版：$(tail -n 1 "$WORK/fetch.out")"
    upd="$WORK/tree/bin/fleet-node-update.py"
    [ -f "$upd" ] || fail 运行时 "发布版里没有 bin/fleet-node-update.py（stable 早于整机更新器）"
  fi
  # the installer's tick never waits out an earlier failure's backoff, and its
  # fetch has no overall deadline — only 30 s without a byte cuts it, and a
  # rerun resumes from the bytes it has (issue #2701). Its progress (each
  # artifact's size, done, rate, eta) prints here every few seconds.
  rm -f "$STATE/fetch.progress"
  env FLEET_NODE_CCQUOTA="$CCQ" FLEET_NODE_UPDATE_RETRY=0 FLEET_NODE_FETCH_TIMEOUT=0 \
    ${TARGET:+"FLEET_NODE_UPDATE_TARGET=$TARGET"} \
    "$PY" -I "$upd" tick >"$WORK/tick.out" 2>&1 &
  tick_pid=$! seen=0
  while :; do
    alive=0; kill -0 "$tick_pid" 2>/dev/null && alive=1
    n="$( { wc -l <"$STATE/fetch.progress"; } 2>/dev/null | tr -d ' ')"
    if [ -n "$n" ] && [ "$n" -gt "$seen" ]; then
      # every new artifact line; of the running one's ticker, only the latest
      awk -v from="$seen" -v to="$n" 'NR <= from || NR > to {next} {sub(/^ +/, "")}
        / eta /{t = $0; next} {if (t != "") print "  运行时 · " t; t = ""; print "  运行时 · " $0}
        END{if (t != "") print "  运行时 · " t}' "$STATE/fetch.progress"
      seen="$n"
    fi
    [ "$alive" = 1 ] || break
    sleep 1
  done
  wait "$tick_pid" 2>/dev/null
  # a switch ends at phase `switched` (the daemon verifies it next); anything else says result + reason
  res="$("$PY" -c 'import json,sys; d=json.load(open(sys.argv[1])); print("%s\t%s" % ("switched" if d.get("phase") == "switched" else d.get("result", ""), d.get("reason", "")))' "$STATE/update.json" 2>/dev/null)"
  case "${res%%	*}" in
    switched|committed) ok 运行时 "current = $(cur_sha | cut -c1-12) · $("$PY" -c 'import json,sys; d=json.load(open(sys.argv[1])); print(" · ".join("%s %s" % (t, d.get(t, "?")) for t in ("claude", "codex", "tmux")))' "$CUR/.release/staged.json" 2>/dev/null)（守护起来后由它验证）" ;;
    current) ok 运行时 "current = $(cur_sha | cut -c1-12)（已是这一版）" ;;
    *) fail 运行时 "更新器：${res:-$(tail -n 1 "$WORK/tick.out")}" ;;
  esac
  staged || fail 运行时 "更新器跑完了，$CUR 却不是一个装齐的发布版"
fi

# ---------------------------------------------------------------- 机器钥匙 ------
# This machine's own Ed25519 key (#3699): <state>/machine.key (root 600 — the
# seat's while the node program runs as it), its public half registered with the
# hub, so a request can be signed (FleetSig) instead of showing machine.env's
# token. The token still works beside it until the machine says bearer_off.
SIG="$CUR/bin/fleet_node_sig.py"
if [ ! -f "$SIG" ]; then
  skip 机器钥匙 "运行时 $(cur_sha | cut -c1-12) 还不会签名（早于 #3699）"
else
  if [ ! -s "$MKEY" ]; then
    "$PY" -I "$SIG" keygen "$MKEY" >/dev/null 2>"$WORK/sig.err" || fail 机器钥匙 "生成不了 ${MKEY}：$(tail -n 1 "$WORK/sig.err")"
  fi
  chmod 600 "$MKEY" 2>/dev/null
  [ -f "$STATE/seat-agent" ] && [ ! -L "$STATE/seat-agent" ] && seat_there && chown "$SEAT" "$MKEY" 2>/dev/null
  # <key>.ok = "<keyid> <hub>": the hub took it, so a request may be signed
  # (#3710 — the node program's nodesig.Ensure writes the same)
  mark_ok() {
    printf '%s %s\n' "$kid" "$HUB" > "$MKEY.ok" && chmod 600 "$MKEY.ok" 2>/dev/null
    [ -f "$STATE/seat-agent" ] && [ ! -L "$STATE/seat-agent" ] && seat_there && chown "$SEAT" "$MKEY.ok" 2>/dev/null
    return 0
  }
  kid="$("$PY" -I "$SIG" keyid "$MKEY" 2>"$WORK/sig.err")" || fail 机器钥匙 "读不了 ${MKEY}：$(tail -n 1 "$WORK/sig.err")"
  code=$(req GET /v1/node/key "$WORK/key.cur" "" "$TOKEN")
  case "$code" in
    200)
      if grep -q "\"$kid\"" "$WORK/key.cur"; then
        mark_ok
        skip 机器钥匙 "已登记 ${kid}（${MKEY}）"
      else
        "$PY" -I "$SIG" register-body "$MKEY" >"$WORK/key.req" 2>"$WORK/sig.err" || fail 机器钥匙 "$(tail -n 1 "$WORK/sig.err")"
        code=$(req POST /v1/node/key "$WORK/key.reg" "$WORK/key.req" "$TOKEN")
        rm -f "$WORK/key.req"
        # The hub holds this key for ANOTHER endpoint — this machine's own
        # from an earlier join (a key id is unique across the hub): a 409 whose
        # code is key_taken (an older hub: no code, its words). Only then the
        # node program's road (nodesig.Ensure): the old key set aside as
        # machine.key.old-<unix>, a new one made and registered, once — and if
        # that is refused too, the old key goes back where it was. Any other
        # refusal keeps the key and fails the step.
        if [ "$code" = 409 ] && { grep -q '"code" *: *"key_taken"' "$WORK/key.reg" 2>/dev/null \
             || { ! grep -q '"code"' "$WORK/key.reg" 2>/dev/null && grep -q 'registered to another endpoint' "$WORK/key.reg" 2>/dev/null; }; }; then
          oldkey="$MKEY.old-$(date +%s)"
          mv "$MKEY" "$oldkey" || fail 机器钥匙 "挪不开 ${MKEY}"
          { [ ! -e "$MKEY.ok" ] || mv "$MKEY.ok" "$oldkey.ok"; } \
            || { mv "$oldkey" "$MKEY" 2>/dev/null; fail 机器钥匙 "挪不开 ${MKEY}.ok（钥匙已放回 ${MKEY}）"; }
          # put back: the old key AND its .ok (the hub it was confirmed with)
          putback() {
            rm -f "$MKEY" "$MKEY.ok"; mv "$oldkey" "$MKEY" 2>/dev/null
            [ ! -e "$oldkey.ok" ] || mv "$oldkey.ok" "$MKEY.ok" 2>/dev/null
          }
          "$PY" -I "$SIG" keygen "$MKEY" >/dev/null 2>"$WORK/sig.err" || { putback; fail 机器钥匙 "生成不了 ${MKEY}：$(tail -n 1 "$WORK/sig.err")（旧钥匙已放回）"; }
          chmod 600 "$MKEY" 2>/dev/null
          [ -f "$STATE/seat-agent" ] && [ ! -L "$STATE/seat-agent" ] && seat_there && chown "$SEAT" "$MKEY" 2>/dev/null
          kid="$("$PY" -I "$SIG" keyid "$MKEY" 2>"$WORK/sig.err")" || { putback; fail 机器钥匙 "读不了 ${MKEY}：$(tail -n 1 "$WORK/sig.err")（旧钥匙已放回）"; }
          "$PY" -I "$SIG" register-body "$MKEY" >"$WORK/key.req" 2>"$WORK/sig.err" || { putback; fail 机器钥匙 "$(tail -n 1 "$WORK/sig.err")（旧钥匙已放回）"; }
          code=$(req POST /v1/node/key "$WORK/key.reg" "$WORK/key.req" "$TOKEN")
          rm -f "$WORK/key.req"
          if [ "$code" != 200 ]; then
            putback
            fail 机器钥匙 "换了新钥匙入口仍答 HTTP ${code}：$(head -c 200 "$WORK/key.reg" 2>/dev/null)（旧钥匙已放回 ${MKEY}）"
          fi
          rm -f "$oldkey.ok"   # the old key's word was for its own hub; this hub took the new one
          # a set-aside key is a private key: the newest 2 kept, older ones gone
          # (the glob is in name order — old-<unix> — so oldest first)
          n=0
          for k in "$MKEY".old-*; do case "$k" in *.ok) ;; *) [ -e "$k" ] && n=$((n + 1)) ;; esac; done
          for k in "$MKEY".old-*; do
            [ "$n" -gt 2 ] || break
            case "$k" in *.ok) continue ;; esac
            [ -e "$k" ] || continue
            rm -f "$k" "$k.ok"; n=$((n - 1))
          done
          printf '  机器钥匙：入口把旧钥匙记在本机以前的身份上（409 key_taken），旧的挪到 %s，换一把新的\n' "$oldkey"
        fi
        [ "$code" = 200 ] || fail 机器钥匙 "入口答 HTTP ${code}：$(head -c 200 "$WORK/key.reg" 2>/dev/null)"
        mark_ok
        ok 机器钥匙 "$kid 登记到入口（私钥 ${MKEY}，不离开这台）"
      fi ;;
    404) skip 机器钥匙 "入口还不认机器钥匙（早于 #3699）" ;;
    000) fail 机器钥匙 "连不上 $HUB" ;;
    *) fail 机器钥匙 "入口答 HTTP ${code}：$(head -c 200 "$WORK/key.cur" 2>/dev/null)" ;;
  esac
fi

# ---------------------------------------------------------------- 角色用户 ------
if [ -n "$POD" ]; then
  skip 角色用户 "一个人的 pod：凭据走集群凭据代理，没有 $ROLE"
elif id -u "$ROLE" >/dev/null 2>&1; then
  skip 角色用户 "$ROLE 已在（uid $(id -u "$ROLE")）"
else
  [ -f "$CUR/bin/fleet-credsep.py" ] || fail 角色用户 "运行时里没有 bin/fleet-credsep.py"
  out="$("$PY" -I "$CUR/bin/fleet-credsep.py" role 2>&1)" || fail 角色用户 "$(printf '%s' "$out" | tail -n 1)"
  id -u "$ROLE" >/dev/null 2>&1 || fail 角色用户 "建完仍找不到 $ROLE"
  ok 角色用户 "${ROLE}（uid $(id -u "$ROLE")）"
fi

# ---------------------------------------------------------------- ssh CA --------
KEYP="$SSHDIR/fleet_user_ca.pub"
CONFP="$SSHDIR/sshd_config.d/100-fleet-user-ca.conf"
code=pod; [ -n "$POD" ] || code=$(req GET /v1/fleet/ssh-ca.pub "$WORK/ca")
case "$code" in
  pod)
    # a person's pod (claude-fleet#4149): its sshd (the other container) takes
    # the door's key on the pod's address, and on 127.0.0.1 — where the agent
    # splices a relay — also a certificate of this CA, read from the node disk
    # it mounts read-only. No CA ⇒ the door alone, as before: never a failure.
    PCA="$STATE/ssh/fleet_user_ca.pub"
    pc=$(req GET /v1/fleet/ssh-ca.pub "$WORK/ca")
    if [ "$pc" != 200 ]; then
      skip "ssh CA" "一个人的 pod：入口答 HTTP ${pc}，中转进不来，只走门"
    elif ! tr -d '\r' < "$WORK/ca" | sed -n '1p' > "$WORK/ca.1" \
        || ! grep -Eq '^(ssh-|ecdsa-|sk-)[A-Za-z0-9@.-]+ [A-Za-z0-9+/=]+' "$WORK/ca.1"; then
      skip "ssh CA" "一个人的 pod：入口给的不是一把 ssh 公钥，中转进不来，只走门"
    elif cmp -s "$WORK/ca.1" "$PCA"; then
      skip "ssh CA" "一个人的 pod：中转已信入口的 CA（${PCA}）"
    elif mkdir -p "$STATE/ssh" && put "$WORK/ca.1" "$PCA" 644; then
      ok "ssh CA" "一个人的 pod：${PCA}（门照旧；中转经 127.0.0.1 认入口的证书）"
    else
      skip "ssh CA" "一个人的 pod：写不了 ${PCA}，中转进不来，只走门"
    fi ;;
  200)
    tr -d '\r' < "$WORK/ca" | sed -n '1p' > "$WORK/ca.1"
    grep -Eq '^(ssh-|ecdsa-|sk-)[A-Za-z0-9@.-]+ [A-Za-z0-9+/=]+' "$WORK/ca.1" || fail "ssh CA" "入口给的不是一把 ssh 公钥"
    # the admin agent's drop-in, byte for byte (agent/node_sshca.go sshCAConf)
    printf '# Managed by ccquota (claude-fleet#1412): trust the fleet hub'"'"'s SSH user CA.\n# Existing keys are untouched; this only ADDS certificate logins.\nTrustedUserCAKeys %s\n' "$KEYP" > "$WORK/ca.conf"
    if cmp -s "$WORK/ca.1" "$KEYP" && cmp -s "$WORK/ca.conf" "$CONFP"; then
      skip "ssh CA" "sshd 已信入口的 CA（${KEYP}）"
    else
      mkdir -p "$SSHDIR/sshd_config.d" || fail "ssh CA" "建不了 $SSHDIR/sshd_config.d"
      for f in "$KEYP" "$CONFP"; do [ -e "$f" ] && cp -p "$f" "$WORK/back.$(basename "$f")"; done
      # back to how it was: what was there returns, what was not goes
      undo() {
        local f; for f in "$KEYP" "$CONFP"; do
          if [ -e "$WORK/back.$(basename "$f")" ]; then mv -f "$WORK/back.$(basename "$f")" "$f"; else rm -f "$f"; fi
        done
      }
      put "$WORK/ca.1" "$KEYP" 644 && put "$WORK/ca.conf" "$CONFP" 644 || { undo; fail "ssh CA" "写不了 $SSHDIR"; }
      if [ -n "$SSHD" ]; then
        if ! out="$("$SSHD" -t 2>&1)"; then undo; fail "ssh CA" "sshd -t 不过，已退回：$(printf '%s' "$out" | head -n 1)"; fi
        eff="$("$SSHD" -T 2>/dev/null | awk 'tolower($1) == "trustedusercakeys" { print $2; exit }')"
        if [ "$eff" != "$KEYP" ]; then
          undo
          fail "ssh CA" "sshd 用的 TrustedUserCAKeys 是「${eff:-无}」不是 ${KEYP}（sshd_config 没 Include sshd_config.d，或别处先设了），已退回"
        fi
      fi
      ok "ssh CA" "$KEYP + ${CONFP}（下一次 ssh 连接生效，sshd 不重启）"
    fi ;;
  404) skip "ssh CA" "入口不签 ssh 证书" ;;
  000) fail "ssh CA" "连不上 $HUB" ;;
  *) fail "ssh CA" "入口答 HTTP $code" ;;
esac

# Linux sshd keeps its startup configuration until reloaded. ACK starts sshd
# after this installer; a native machine already has a running system service.
if [ "$code" = 200 ] && [ "$OS" = linux ] && [ "${FLEET_NODE_SERVICE:-systemd}" = systemd ]; then
  for ssh_unit in ssh.service sshd.service; do
    if "${FLEET_NODE_SYSTEMCTL:-systemctl}" is-active --quiet "$ssh_unit"; then
      "${FLEET_NODE_SYSTEMCTL:-systemctl}" reload "$ssh_unit" || fail "ssh CA" "could not reload $ssh_unit"
      break
    fi
  done
fi

# ---------------------------------------------------------------- 删号通道 ------
# The node program has no Full Disk Access, so macOS will not let it delete a
# login (#2973); the delete rides a local ssh session to the admin who ran this
# (issue #2994). Its key is set up here and again by every remove; one that
# cannot be set up now is no stop — the remove says why when it runs.
RMSSH="$CUR/bin/fleet-login-remove-ssh.sh"
ADM="${SUDO_USER:-}"
if [ "$OS" != darwin ]; then
  skip 删号通道 "Linux does not use the macOS deletion channel"
elif [ ! -f "$RMSSH" ]; then
  skip 删号通道 "这一版没有 $RMSSH"
elif [ -z "$ADM" ] || [ "$ADM" = root ] || ! id -Gn "$ADM" 2>/dev/null | tr ' ' '\n' | grep -qx admin; then
  skip 删号通道 "不是从管理员账号 sudo 跑的，删号时再设"
elif out="$(bash "$RMSSH" setup --admin "$ADM" 2>&1)"; then
  ok 删号通道 "$(printf '%s' "$out" | tail -n 1)；还要：系统设置 › 共享 › 远程登录 › ⓘ 打开「允许远程用户完全磁盘访问」"
else
  skip 删号通道 "$(printf '%s' "$out" | tail -n 1)"
fi

# A first Linux tenant is enrolled separately from the machine identity.
if [ -n "$LOGIN" ]; then
  [ "$OS" = linux ] || fail 账号 "--login is the Linux bootstrap; macOS uses its existing account opener"
  "$PY" -I "$CUR/bin/fleet-node-linux.py" login open "$LOGIN" --no-start --hub "$HUB" ${FLEET_NODE_UID:+--uid "$FLEET_NODE_UID"} \
    ${LOGIN_CODE_FILE:+--join-file "$LOGIN_CODE_FILE"} || fail 账号 "Linux tenant preparation failed"
fi

# ---------------------------------------------------------------- 核心 ----------
# The root core (issue #3555, EPIC #3500 C13): the one root program with a fixed
# action table the daemon asks instead of doing it as root. FLEET_NODE_CORE=1 on
# this command installs it (before the daemon, so the daemon finds it), 0 takes it
# out (every caller back on its old road); otherwise an installed one is kept
# converged and a machine without one prints nothing — byte for byte as before.
CORE="$CUR/bin/fleet-node-core.py"
cst=2; [ -z "$POD" ] && [ -f "$CORE" ] && { "$PY" -I "$CORE" status --check >/dev/null 2>&1; cst=$?; }
case "${FLEET_NODE_CORE:-}" in
  0) if [ "$cst" != 2 ]; then
       out="$("$PY" -I "$CORE" uninstall 2>&1)" || fail 核心 "$(printf '%s' "$out" | tail -n 1)"
       ok 核心 "卸了（各处走老路）"
     else skip 核心 "没装"; fi ;;
  # a seated daemon (#3668) cannot do without the core: its core is always converged (#3810)
  *) if [ "${FLEET_NODE_CORE:-}" = 1 ] || [ "$cst" != 2 ] || { [ -z "$POD" ] && seat_there; }; then
       [ -f "$CORE" ] || fail 核心 "这个版本没有 fleet-node-core.py — 先让运行时跟上发布版"
       if "$PY" -I "$CORE" install --check >/dev/null 2>&1; then
         skip 核心 "com.claude-fleet.node-core 已装好、在答"
       else
         out="$("$PY" -I "$CORE" install 2>&1)" || fail 核心 "$(printf '%s' "$out" | tail -n 1)"
         ok 核心 "$(printf '%s' "$out" | tail -n 1)"
       fi
     fi ;;
esac

# ---------------------------------------------------------------- 管理员座位 ----
# The admin role account (issue #3696, EPIC #3500 C15·b): the two sudo-able gate
# copies, its sudoers file and the hub's account key. Opt in with FLEET_ADMIN_SEAT=1;
# a machine never set up prints nothing, byte for byte.
ASEAT="$CUR/bin/fleet_admin_seat.py"
case "${POD:+pod}${FLEET_ADMIN_SEAT:-}" in
  pod*) ;;
  0) if [ -d "$STATE/admin" ]; then
       out="$("$PY" -I "$ASEAT" remove 2>&1)" || fail 管理员座位 "$(printf '%s' "$out" | tail -n 1)"
       ok 管理员座位 "撤了（admin/ 与 sudoers 文件拿掉，账号留着）"
     else skip 管理员座位 "没设"; fi ;;
  *) if [ "${FLEET_ADMIN_SEAT:-}" = 1 ] || [ -d "$STATE/admin" ]; then
       [ -f "$ASEAT" ] || fail 管理员座位 "这个版本没有 fleet_admin_seat.py — 先让运行时跟上发布版"
       if out="$("$PY" -I "$ASEAT" ensure --hub "$HUB" --check 2>&1)"; then
         skip 管理员座位 "$(printf '%s' "$out" | tail -n 1)"
       else
         out="$("$PY" -I "$ASEAT" ensure --hub "$HUB" 2>&1)"; arc=$?
         case "$arc" in
           0) ok 管理员座位 "$(printf '%s' "$out" | tail -n 1)" ;;
           3) skip 管理员座位 "$(printf '%s' "$out" | tail -n 1)" ;;
           *) fail 管理员座位 "$(printf '%s' "$out" | tail -n 1)" ;;
         esac
       fi
     fi ;;
esac

# ---------------------------------------------------------------- 座位agent -----
# The seat's own agent (issue #3724, C15·b-3): its token is the machine's to ask for
# (req signs with machine.key, else shows machine.env's token) and fleet_admin_seat.py
# keeps it root:<role> 0640 beside the gate; the unit runs the role's ccquota agent.
if [ "${FLEET_ADMIN_SEAT:-}" != 0 ] && [ -d "$STATE/admin" ] && [ -f "$ASEAT" ] && grep -q '^def agent_ensure' "$ASEAT"; then
  out="$("$PY" -I "$ASEAT" agent --hub "$HUB" --check 2>&1)"; arc=$?
  case "$arc" in
    0|3) skip 座位agent "$(printf '%s' "$out" | tail -n 1)" ;;
    1) out="$("$PY" -I "$ASEAT" agent --hub "$HUB" 2>&1)" && ok 座位agent "$(printf '%s' "$out" | tail -n 1)" \
         || fail 座位agent "$(printf '%s' "$out" | tail -n 1)" ;;
    4) arole="$("$PY" -I "$ASEAT" role)"
       "$PY" -c 'import json,sys; json.dump({"login": sys.argv[1]}, open(sys.argv[2], "w"))' "$arole" "$WORK/atok.req"
       code=$(req POST /v1/node/admin-token "$WORK/atok" "$WORK/atok.req" "$TOKEN")
       case "$code" in
         200) ;;
         404) rm -f "$WORK/atok"; skip 座位agent "入口还不发管理员座位的令牌（早于 #3724）" ;;
         000) rm -f "$WORK/atok"; fail 座位agent "连不上 $HUB" ;;
         *) why="$(head -c 300 "$WORK/atok" 2>/dev/null)"; rm -f "$WORK/atok"
            fail 座位agent "入口答 HTTP ${code}：${why}（入口的 CCQUOTA_FLEET_ADMIN_USERS 要有 ${arole}）" ;;
       esac
       if [ "$code" = 200 ]; then
         out="$("$PY" -c 'import json,sys; print(json.load(open(sys.argv[1]))["token"])' "$WORK/atok" 2>/dev/null \
                | "$PY" -I "$ASEAT" agent --hub "$HUB" --token-stdin 2>&1)"; arc=$?
         rm -f "$WORK/atok"
         [ "$arc" = 0 ] && ok 座位agent "$(printf '%s' "$out" | tail -n 1)（令牌：入口给 ${arole} 新发的）" \
           || fail 座位agent "$(printf '%s' "$out" | tail -n 1)"
       fi ;;
    *) fail 座位agent "$(printf '%s' "$out" | tail -n 1)" ;;
  esac
fi

# ---------------------------------------------------------------- 旧管理员agent --
# The admin login's own com.ccquota.agent.<admin> into the attic once the seat's
# agent is connected and the old one holds no op (issue #3725, C15·b-4). Not yet ⇒
# 跳过: the daemon's sweep looks again every 5 minutes while one waits.
if [ "${FLEET_ADMIN_SEAT:-}" != 0 ] && [ -d "$STATE/admin" ] \
   && grep -q '^def admin_handover_cli' "$CUR/bin/fleet-node-supervisor.py" 2>/dev/null; then
  out="$("$PY" -I "$CUR/bin/fleet-node-supervisor.py" admin-handover 2>&1)"; arc=$?
  case "$arc" in
    0) if printf '%s' "$out" | grep -q '^handed over'; then ok 旧管理员agent "$(printf '%s' "$out" | grep '^handed over' | tail -n 1)"
       else skip 旧管理员agent "$(printf '%s' "$out" | tail -n 1)"; fi ;;
    *) skip 旧管理员agent "$(printf '%s' "$out" | tail -n 1)（守护的清扫会再看）" ;;
  esac
fi

# ---------------------------------------------------------------- 守护 ----------
# a seated machine's logins/ is root:seat 0750 (the seat lists its names, #3668)
if seat_there; then mkdir -p "$STATE/logins"; else mkdir -p "$STATE/logins" && chmod 700 "$STATE/logins"; fi \
  || fail 守护 "建不了 $STATE/logins"
SUP="$CUR/bin/fleet-node-supervisor.py"
# the node program onto the seat (=1) or back to root (=0), #3669
agentflag=""
case "${FLEET_NODE_SEAT_AGENT:-}" in
  1) [ -f "$STATE/seat-agent" ] || agentflag=--agent ;;
  0) [ -f "$STATE/seat-agent" ] && agentflag=--no-agent ;;
esac
if [ -n "$agentflag" ] && seat_there; then
  out="$("$PY" -I "$SUP" install --seat "$agentflag" 2>&1)" || fail 守护 "$(printf '%s' "$out" | tail -n 1)"
  ok 守护 "$(printf '%s' "$out" | tail -n 1)"
elif [ "${FLEET_NODE_SEAT:-}" = 1 ] && ! seat_there; then
  # the daemon's own account (#3668): made and moved onto in ONE step — the core
  # takes requests from it alone the moment it exists
  out="$("$PY" -I "$SUP" install --seat 2>&1)" || fail 守护 "$(printf '%s' "$out" | tail -n 1)"
  ok 守护 "$(printf '%s' "$out" | tail -n 1)（守护以 ${SEAT} 跑，要 root 的事经核心）"
elif "$PY" -I "$SUP" install --check >/dev/null 2>&1; then
  skip 守护 "com.claude-fleet.node 已装好、在跑$(seat_there && echo "（以 ${SEAT}）")"
else
  out="$("$PY" -I "$SUP" install 2>&1)" || fail 守护 "$(printf '%s' "$out" | tail -n 1)"
  ok 守护 "$(printf '%s' "$out" | tail -n 1)"
fi

# ---------------------------------------------------------------- 入口 ----------
# The entry port (issue #3070, EPIC #3067 C3): FLEET_ENTRY=1 [FLEET_ENTRY_PORT=<n>]
# on this command writes the switch into machine.env (launchd hands the daemon no
# environment), FLEET_ENTRY=0 takes it out; otherwise machine.env's own word
# stands. On: one converge pass now (host key, keys files, config through sshd -t)
# — the listener is the daemon's child, up once a login has its home here.
ewant="" eport="${FLEET_ENTRY_PORT:-}" emport="${FLEET_ENTRY_MACHINE_PORT:-}"
case "${FLEET_ENTRY:-}" in
  1) ewant=on ;;
  0) ewant=off ;;
  *) grep -q '^FLEET_ENTRY=1$' "$ENVF" 2>/dev/null && ewant=keep ;;
esac
case "$eport" in ''|[0-9]*) ;; *) fail 入口 "FLEET_ENTRY_PORT=$eport 不是端口号" ;; esac
# FLEET_ENTRY_MACHINE_PORT=<n> (T743): the entry also listens on this machine's
# own port (the router's per-machine forward); =0 takes it out; unset keeps
case "$emport" in ''|[0-9]*) ;; *) fail 入口 "FLEET_ENTRY_MACHINE_PORT=$emport 不是端口号" ;; esac
if [ -z "$ewant" ]; then
  skip 入口 "没开（要开：FLEET_ENTRY=1 ${RERUN}）"
else
  { [ -r "$ENVF" ] && grep -Ev '^(FLEET_ENTRY|FLEET_ENTRY_PORT|FLEET_ENTRY_MACHINE_PORT)=' "$ENVF"
    if [ "$ewant" = on ]; then echo FLEET_ENTRY=1; [ -z "$eport" ] || echo "FLEET_ENTRY_PORT=$eport"
    elif [ "$ewant" = keep ]; then grep -E '^(FLEET_ENTRY|FLEET_ENTRY_PORT)=' "$ENVF"; fi
    if [ "$ewant" != off ]; then
      case "$emport" in
        '') grep -E '^FLEET_ENTRY_MACHINE_PORT=' "$ENVF" 2>/dev/null ;;
        0) ;;
        *) echo "FLEET_ENTRY_MACHINE_PORT=$emport" ;;
      esac
    fi; } > "$WORK/machine.env"
  echanged=""
  cmp -s "$WORK/machine.env" "$ENVF" || { put "$WORK/machine.env" "$ENVF" 600 || fail 入口 "写不了 $ENVF"; seat_env_own; echanged=1; }
  rm -f "$WORK/machine.env"
  if [ "$ewant" = off ]; then
    if [ -n "$echanged" ]; then ok 入口 "关了（machine.env 去掉 FLEET_ENTRY；守护停掉入口 sshd）"
    else skip 入口 "没开"; fi
  else
    eout="$("$PY" -I "$SUP" entry ensure 2>&1)"; erc=$?
    eline="$("$PY" -I "$SUP" entry status 2>/dev/null)"
    [ "$erc" = 0 ] || fail 入口 "${eline:-$(printf '%s' "$eout" | tail -n 1)}"
    if [ -n "$echanged" ]; then ok 入口 "开了 · ${eline#entry  }"
    else skip 入口 "已开 · ${eline#entry  }"; fi
  fi
fi

# ---------------------------------------------------------------- 开号 ----------
# A Linux managed machine has no admin login: its root node program opens the
# hub's logins itself (issue #3210, EPIC #3208 C2) — on by default, the switch in
# machine.env (the daemon reloads the node program when it changes).
if [ "$OS" = linux ]; then
  awant=1
  [ "${FLEET_NODE_ACCOUNT_OPS:-}" = 0 ] && awant=0
  { [ -r "$ENVF" ] && grep -Ev '^FLEET_NODE_ACCOUNT_OPS=' "$ENVF"
    [ "$awant" = 1 ] && echo FLEET_NODE_ACCOUNT_OPS=1; } > "$WORK/machine.env"
  if cmp -s "$WORK/machine.env" "$ENVF"; then
    rm -f "$WORK/machine.env"
    if [ "$awant" = 1 ]; then skip 开号 "已开（入口给这台指派的人，由这台的节点程序开号 / 删号）"
    else skip 开号 "没开"; fi
  else
    put "$WORK/machine.env" "$ENVF" 600 || fail 开号 "写不了 $ENVF"
    seat_env_own
    rm -f "$WORK/machine.env"
    if [ "$awant" = 1 ]; then ok 开号 "开了（machine.env FLEET_NODE_ACCOUNT_OPS=1）"
    else ok 开号 "关了（machine.env 去掉 FLEET_NODE_ACCOUNT_OPS）"; fi
  fi
fi

# ---------------------------------------------------------------- 中转 ----------
# The hub's credential relay (#4010): expected.json's cred_relay_url, which
# `login open` writes into each new login's route settings by itself; here only
# the logins already on this machine are brought up to it (a relay the hub got
# after they were opened). No relay on the hub ⇒ no line at all.
if [ "$OS" = linux ] && [ -z "$POD" ]; then
  relay="$("$PY" -c 'import json,sys; v=json.load(open(sys.argv[1])).get("cred_relay_url") or ""; print(v if isinstance(v, str) else "")' "$EXP" 2>/dev/null)"
  if [ -n "$relay" ]; then
    if ! ls "$STATE"/logins/*.env >/dev/null 2>&1; then
      skip 中转 "入口的中转 ${relay} — 开号时写进每个账号"
    elif ! grep -q "'route'" "$CUR/bin/fleet-node-linux.py" 2>/dev/null; then
      skip 中转 "运行时 $(cur_sha | cut -c1-12) 还不会改已有账号的中转（早于 #4010）"
    else
      out="$("$PY" -I "$CUR/bin/fleet-node-linux.py" route --hub "$HUB" 2>&1)" || fail 中转 "$(printf '%s' "$out" | tail -n 1)"
      case "$out" in
        *"rewritten: -"*) skip 中转 "入口的中转 ${relay}，每个账号都已是它" ;;
        *) ok 中转 "入口的中转 ${relay} → $(printf '%s' "$out" | sed -n 's/.*rewritten: //p' | tail -n 1)" ;;
      esac
    fi
  fi
fi

if [ -n "$LOGIN" ] && [ "${FLEET_NODE_SERVICE:-systemd}" != foreground ]; then
  "$PY" -I "$CUR/bin/fleet-node-linux.py" bootstrap --login "$LOGIN" || fail 账号 "tenant bootstrap failed; rerun to resume"
fi

# A Linux machine with no login runs nobody's session (#4010): never 「已收敛」.
# The node program is up with none (the supervisor no longer waits for one while
# FLEET_NODE_ACCOUNT_OPS=1), so the hub's first create reaches it; with account
# ops off nothing ever would — the rerun that opens one is the only way.
if [ "$OS" = linux ] && [ -z "$POD" ] && [ "${FLEET_NODE_SERVICE:-systemd}" != foreground ] \
   && ! ls "$STATE"/logins/*.env >/dev/null 2>&1; then
  me="$(hostname -s 2>/dev/null || hostname)"
  if grep -q '^FLEET_NODE_ACCOUNT_OPS=1$' "$ENVF" 2>/dev/null; then
    echo "已加入，还没有账号：这台（${me}）的节点程序在等入口派第一个号。下一步在入口做——"
    echo "  控制台「使用者」→ 生成邀请命令（设置「新使用者在哪些服务节点上开登录名」写 ${me}），或"
    echo "  fleet hub accounts assign <身份 id> --host ${me}"
    echo "  开号在这台上由节点程序自己做；账号开出来之前，这台不跑任何会话。"
    exit 0
  fi
  RERUN="sudo fleet node install --hub $HUB --login <账号> --login-join-file <第二张加入码的文件>"
  fail 账号 "这台还没有账号，而且不自己开号（FLEET_NODE_ACCOUNT_OPS=0）：在入口再拿一张加入码存进一个文件，带 --login 重跑"
fi

# ---------------------------------------------------------------- 登录跟着换 ----
# One machine, one hub: every login the machine keeps a node token for — a
# managed one (logins/<login>.env) or a separated one (its credential store's
# node.env) — names machine.env's hub. One whose hub is another (a hub switch:
# this run's join, or an earlier run that stopped half way) is rejoined on the
# machine's hub by `account follow-hub` (the machine vouches for its own login,
# LoginTokenNodePath; else its device key), which also moves the hub address in
# logins/<login>.env, the store's node.env and the login's fleet.conf. No
# browser. Asked on EVERY run — compared, not remembered — so a rerun finishes
# what a failed one left; a login already on the hub prints nothing.
if [ -z "$POD" ] && [ -f "$CUR/bin/fleet-node-supervisor.py" ] \
   && grep -q 'def account_follow_hub' "$CUR/bin/fleet-node-supervisor.py" 2>/dev/null; then
  fargs=""
  for rid in $RETIRE_PREV; do fargs="${fargs:+$fargs }--retire-previous=$rid"; done
  # shellcheck disable=SC2086  # fargs: checked ids, one word each
  "$PY" -I "$CUR/bin/fleet-node-supervisor.py" account follow-hub $fargs >"$WORK/follow" 2>"$WORK/follow.err"
  frc=$?
  failed="" twins=""
  while read -r tag l st; do
    if [ "$tag" = "retired-previous:" ]; then
      # REPORT-3 F1, the operator's --retire-previous: this machine's own
      # earlier root endpoint on this hub, proved by the key it set aside
      # shellcheck disable=SC2086  # st = <enrolled> <last heard>
      set -- $st
      ok 旧身份 "入口撤掉了本机以前的 root endpoint ${l}（入册 ${1:-?}，最后心跳 ${2:-从未}；本机换下的旧钥匙证明是同一台）"
      continue
    fi
    if [ "$tag" = "root-twin:" ]; then
      # shellcheck disable=SC2086  # st = <enrolled> <last heard> <connected>
      set -- $st
      twins="${twins}  ${l}：入册 ${1:-?} · 最后心跳 ${2:-从未} · $([ "${3:-}" = yes ] && echo 此刻连着 || echo 没连着)
"
      continue
    fi
    [ "$tag" = "follow-hub:" ] || continue
    if [ "$st" = ok ]; then
      ok 登录 "$l 跟到 ${HUB}"
    else
      failed="$failed $l"
      why="$(grep -F "rejoin $l:" "$WORK/follow.err" 2>/dev/null | tail -n 1 | cut -c1-400)"
      printf '✗ 登录 %s：%s\n' "$l" "${why:-$(tail -n 1 "$WORK/follow.err" 2>/dev/null | cut -c1-400)}"
    fi
  done < "$WORK/follow"
  prev="$(grep -F "earlier endpoint was not retired:" "$WORK/follow.err" 2>/dev/null | tail -n 1 | sed 's/.*not retired: //' | cut -c1-400)"
  if [ -n "$prev" ]; then
    printf '注意 旧身份：入口上同名另有活的 root endpoint，没有撤掉（%s）— 在入口 /nodes 撤掉不是这台的那个，再重跑\n' "$prev"
  elif [ -n "$twins" ] && [ -n "$failed" ]; then
    printf '注意 旧身份：入口上同名还有别的活的 root endpoint，担保门因此拒绝（409 root_twin）：\n%s  确认哪一个是本机以前的身份（比如换回以前的入口：入册是本机当年加入的时候、心跳停在本机离开的时候），就点名它重跑：加 --retire-previous=<它的 id>；不是本机的（克隆、别的机器用了这个名字）在入口 /nodes 撤掉\n' "$twins"
  fi
  rm -f "$WORK/follow" "$WORK/follow.err"
  if [ -n "$failed" ] || [ "$frc" != 0 ]; then
    RERUN="sudo fleet node install --hub ${HUB}（或逐个：sudo $CUR/bin/fleet-node-supervisor.py account adopt <登录> --rejoin）"
    # Only the run that JOINED fails here (the person at the terminal switched
    # hubs and must see it). Any other run — a container's start (--service
    # foreground runs this on every boot, check=True), a rerun, the daemon's
    # repair — says it and goes on: the logins start with the tokens they hold
    # and the next run tries again; failing would leave a container restarting
    # with no login running.
    if [ -n "$joined" ] && [ "${FLEET_NODE_SERVICE:-}" != foreground ]; then
      fail 登录 "机器已在 ${HUB}，这些登录的令牌还是别的入口的：${failed:- ?}"
    fi
    printf '注意 登录：机器在 %s，这些登录的令牌还是别的入口的：%s — 下次运行再试（%s）\n' "$HUB" "${failed:- ?}" "$RERUN"
    behind="${failed:- ?}"
  fi
fi

if [ -n "$joined" ]; then
  echo "已收敛：这台是托管机器。账号由守护接管：sudo $CUR/bin/fleet-node-supervisor.py account adopt <账号>"
elif [ -n "${behind:-}" ]; then
  echo "已收敛（登录还没跟上入口：${behind}，下次运行再试）"
else
  echo "已收敛"
fi
exit 0
