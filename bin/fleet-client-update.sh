#!/bin/bash
# fleet-client-update.sh — the client keeps up with its hub by itself
# (claude-fleet#1722, EPIC #1718 C4).
#
#   fleet-client-update.sh start    what `fleet` (and fleet-thin.py between two
#                                   connections) runs before it opens the client
#   fleet-client-update.sh stage    fetch the hub's client into a version dir (background)
#   fleet-client-update.sh tick     `fleet update`'s beat: check (hourly) and stage
#   fleet-client-update.sh poll     the connected 看台's ask (fleet-thin.py, every
#                                   FLEET_THIN_POLL_SECS — issue #4916): check now
#                                   (no hourly stamp), stage in the foreground;
#                                   exit 10 when a newer client is staged
#   fleet-client-update.sh doctor [--root <home>]   the doctor's `client` row:
#                                   `PASS|WARN|INFO<TAB><text>` on stdout
#
# An installed client (the one line, `curl <hub>/install | sh`) lives in one
# directory, ~/.claude/fleet (#1804; ~/.local/share/claude-fleet before) — the
# install HOME — and the installer records which client it is in
# <home>/.client-version (version = the hub's client digest, compat, the hub
# commit) when it 接s a hub. A home without that file — a checkout (承载), a
# 不接 install, an install that predates this — is never touched: `start`
# is a no-op there, byte for byte the old start.
#
# VERSIONS (issue #1781, EPIC #1776 C5): every client the hub hands over is
# staged whole into <home>.versions/<version>/ and <home> becomes a SYMLINK to
# the one in use, so a switch is one rename(2) of that link — new and old swap
# as a whole, never file by file. A home that is still a plain directory is
# adopted on its first switch (moved to <home>.versions/<its version>/).
# <home>.versions/.next names the staged one, .prev the one before the last
# switch (kept, with the current one; older ones are pruned). Roll back by hand:
# `ln -sfn <home>.versions/<prev> <home>`. A home that is still a plain dir is
# adopted by the next `start` or `tick`, together with a pre-#1781 <home>.prev
# (issue #1829).
# A file the person put in <home>, or a fleet file they edited and the new
# version no longer ships, goes along into the new version (issue #4827:
# <home>/installed.list names what the fleet put there, path TAB sha256 —
# fleet_versions_carry); a fleet file the new version ships is the new
# version's. Only the current version and the one before are kept (+ a staged
# one), and a staging dir a crashed run left is cleared (tidy).
#
# `start`, at most once per FLEET_CLIENT_CHECK_SECS (3600; the stamp is in
# ~/.cache/claude-fleet/client/), asks the hub two things, each with a short
# timeout — a hub out of reach never holds the start up:
#
#   GET /version  client_version / client_compat / min_client_compat:
#     same version          → nothing
#     behind, compat ok     → `stage` in the background; the NEXT start switches
#                             to it — the thin client's own between two
#                             connections, which then execs the new version
#     compat below the min  → stage + switch NOW, before opening: 已更新到 …;
#                             a failure says why in one line and opens as is
#   GET /v1/fleet/client-settings  the team's client defaults → written to
#     ~/.config/claude-fleet/hub-defaults.conf, which every reader sources
#     FIRST (the fleet library's conf load): hub-defaults < fleet.conf < … — so a
#     key this computer set always wins, and a line here only fills a gap. Each
#     line is `[ -n "${KEY+x}" ] || KEY='value'`: an exported value wins too.
#     Keys and values are re-checked here (the hub's whitelist is the rule);
#     anything secret-shaped or unquotable is dropped. Never written by hand.
#
# STABLE (issue #1805, EPIC #1813 C3): the version every computer follows is
# refs/tags/stable — the same one a 承载 machine's install-sync follows — so
# moving stable is the whole release; the hub is not redeployed for a client to
# move. A hub's /version names stable's commit as client_version (and its
# /install installs stable's files through the hub — and ONLY the hub: one that
# does not answer is «stay on this version», never GitHub behind it, issue
# #2773); a hub that predates it names its image's digest, as before. No hub
# (不接 — .client-version with an empty hub=): GitHub's API names stable
# (FLEET_STABLE_API) and `stage` runs stable's own installer from the raw host
# AT that commit (FLEET_STABLE_RAW). Same staging, same switch, same
# rollback either way. A home with no .client-version is never touched.
# What happened last is ~/.cache/claude-fleet/shell/update.state ({phase, from,
# to, commit, why, at} — the doctor's row reads it).
#
# FLEET_CLIENT_AUTO_UPDATE=0 (fleet.conf, or a team default) turns the version
# half off; the settings half still runs.
#
# Exit (start): 0 open as is · 3 the files were switched — run `fleet` again.
# Exit (tick): 0. Exit (poll): 10 a newer client is staged — the loop switches
# to it once the person is idle (start) · 0 nothing to switch to.
# Env: FLEET_CLIENT_ROOT (the home; default this script's ../, or the home a
# <home>.versions/<v>/ belongs to) · FLEET_CLIENT_CHECK_SECS ·
# FLEET_CLIENT_TIMEOUT (seconds per request, 3) · FLEET_CLIENT_STATE (the stamp
# / log / note dir) · FLEET_CLIENT_UPDATE_STATE (the state file).
set -uo pipefail

# The client protocol level this client speaks — fleetclient.Compat in the hub
# (TestClientCompatPromise reads this line). Used when .client-version has none.
FLEET_CLIENT_COMPAT=1

SELF="$0"; [ -L "$SELF" ] && SELF=$(readlink "$SELF")   # run through a link: the real file
BIN="$(cd "$(dirname "$SELF")" && pwd -P)"
ROOT="${FLEET_CLIENT_ROOT:-$(cd "$BIN/.." && pwd -P)}"
# run from inside a version dir (bin/fleet resolves its own path physically):
# the home is the one <home>.versions/ belongs to
case "$ROOT" in *.versions/*) [ -n "${FLEET_CLIENT_ROOT:-}" ] || ROOT=${ROOT%.versions/*} ;; esac
VERS="$ROOT.versions"
# the one whole-version switch (fleet_versions_*); a copy of this script alone
# (no client beside it) still answers start/doctor — it just cannot switch
# shellcheck source=fleet-versions-lib.sh
[ -f "$BIN/fleet-versions-lib.sh" ] && . "$BIN/fleet-versions-lib.sh"
CONF_DIR="${FLEET_CONF_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-fleet}"
# GitHub's stable, ONLY for a client with no hub (issue #1805): with a hub every
# read below goes to the hub alone (issue #2773)
RAW="${FLEET_STABLE_RAW:-https://raw.githubusercontent.com/verkyyi/claude-fleet}"; RAW=${RAW%/}  # dist-ok: 不接 only
API="${FLEET_STABLE_API:-https://api.github.com/repos/verkyyi/claude-fleet/commits/stable}"  # dist-ok: 不接 only
STATE="${FLEET_CLIENT_STATE:-${XDG_CACHE_HOME:-$HOME/.cache}/claude-fleet/client}"
TMO="${FLEET_CLIENT_TIMEOUT:-3}"
case "$TMO" in ''|*[!0-9]*) TMO=3 ;; esac

note() { printf 'fleet: %s\n' "$*" >&2; }
# the person's language for the lines below (fleet_ui_t, the one string table);
# a copy of this script with no table beside it still says them, in Chinese
# shellcheck source=fleet-ui-lang.sh
[ -f "$BIN/fleet-ui-lang.sh" ] && . "$BIN/fleet-ui-lang.sh"
if ! command -v fleet_ui_t >/dev/null 2>&1; then
  fleet_ui_t() {
    case "$1" in
      client_update_refused_fmt) printf '新版 %s 没通过发布签名校验，没装，继续用现在这版（%s）' "${2:-}" "${3:-}" ;;
      client_update_unreachable_fmt) printf '取不到新版 %s 的签名发布，没装，继续用现在这版（%s）' "${2:-}" "${3:-}" ;;
      *) printf '%s' "$1" ;;
    esac
  }
fi

# mark_get <file> <key> — one `key=value` line of a .client-version
mark_get() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }

# load_conf — the client's settings, in the client's order: the team's
# defaults, then shell.conf, then fleet.conf's [common] + [client]
load_conf() {
  local _fsv
  # shellcheck source=/dev/null
  [ -f "$CONF_DIR/hub-defaults.conf" ] && . "$CONF_DIR/hub-defaults.conf"
  # shellcheck source=/dev/null
  [ -f "$CONF_DIR/shell.conf" ] && . "$CONF_DIR/shell.conf"
  if [ -f "$CONF_DIR/fleet.conf" ]; then
    _fsv=${FLEET_SHELL-}; FLEET_SHELL=1
    # shellcheck source=/dev/null
    . "$CONF_DIR/fleet.conf"
    FLEET_SHELL=$_fsv
  fi
  return 0
}

# hub_url — the address `fleet connect` would use: FLEET_HUB_URL /
# CCQUOTA_HUB_URL, else hub.json's old "url"; empty = no hub
hub_url() {
  local u="${FLEET_HUB_URL:-${CCQUOTA_HUB_URL:-}}"
  if [ -z "$u" ] && [ -f "$CONF_DIR/hub.json" ]; then
    u=$(python3 -c 'import json, sys
try:
    print(str(json.load(open(sys.argv[1])).get("url") or "").strip())
except Exception:
    pass' "$CONF_DIR/hub.json" 2>/dev/null)
  fi
  printf '%s' "${u%/}"
}

# stable_sha — the commit GitHub's stable names (40 hex), or rc 1 (one release
# line, issue #4671: a Mac follows stable too)
stable_sha() {
  local s
  s=$(curl -fsS --max-time "$TMO" -H 'Accept: application/vnd.github.sha' "$API" 2>/dev/null | tr -d ' \r\n' | cut -c1-40)
  case "$s" in *[!0-9a-f]*|'') return 1 ;; esac
  [ "${#s}" -eq 40 ] || return 1
  printf '%s' "$s"
}
# short <version> — a commit as 7 hex; anything else as it is
short() { case "$1" in *[!0-9a-f]*|'') printf '%s' "$1" ;; *) [ "${#1}" -eq 40 ] && printf '%.7s' "$1" || printf '%s' "$1" ;; esac; }

# ver_fields <json-file> — `client_version<TAB>client_compat<TAB>min_client_compat<TAB>commit`
# (one release line, issue #4671: an older hub's client_version_macos is ignored)
ver_fields() {
  python3 -c 'import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
def s(k):
    v = d.get(k)
    return "" if v is None else str(v)
print("\t".join([s("client_version"), s("client_compat"), s("min_client_compat"), s("commit")]))' "$1" 2>/dev/null
}

# write_defaults <json-file> — the team's defaults → hub-defaults.conf (atomic).
# Re-checks every key and value; a dropped one is named on stderr.
write_defaults() {
  mkdir -p "$CONF_DIR" 2>/dev/null || return 1
  python3 - "$1" "$CONF_DIR/hub-defaults.conf" "$HUB" <<'PY'
import json, os, re, sys
src, dst, hub = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    d = json.load(open(src))
    settings = d.get("settings") or {}
    if not isinstance(settings, dict):
        raise ValueError
except Exception:
    sys.exit(1)
key_ok = re.compile(r"^FLEET_[A-Z0-9_]{1,64}$")
deny = re.compile(r"(TOKEN|SECRET|PASSWORD|_KEY$|^FLEET_HUB_URL$|^FLEET_ROLE$|^FLEET_HOST$|^FLEET_CONF_DIR$|^FLEET_SHELL$)")
val_ok = re.compile(r"^[A-Za-z0-9 ._:=,@/+%-]{0,200}$")
secret = re.compile(r"(?:^|[^A-Za-z0-9])(?:sk-|ghp_|gho_|ghs_|ghu_|github_pat_|xox[abprs]-|glpat-)|AKIA[0-9A-Z]{16}|[A-Za-z0-9+/_=-]{32,}")
lines = []
for k in sorted(settings):
    v = settings[k]
    if not isinstance(v, str) or not key_ok.match(k) or deny.search(k) or not val_ok.match(v) or secret.search(v):
        sys.stderr.write("fleet: 入口下发的 %s 不合规，没写\n" % k)
        continue
    lines.append("[ -n \"${%s+x}\" ] || %s='%s'\n" % (k, k, v))
body = ("# hub-defaults.conf — the team's client defaults from %s (claude-fleet#1722).\n"
        "# Written by fleet-client-update.sh on a start's check; never edit it. Read\n"
        "# FIRST, so a key this computer sets (fleet.conf, the environment) wins.\n" % hub) + "".join(lines)
try:
    if open(dst).read() == body:
        sys.exit(0)
except OSError:
    pass
tmp = dst + ".tmp"
with open(tmp, "w") as f:
    f.write(body)
os.chmod(tmp, 0o644)
os.replace(tmp, dst)
PY
}

# vkey <version> — a version as a directory name
vkey() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-80; }
# cur_key — the version dir <home> points at; empty while <home> is a plain dir
cur_key() { [ -L "$ROOT" ] && basename "$(readlink "$ROOT")"; }
# next_key — the staged client's dir name, when one is complete; empty otherwise
next_key() {
  local k=''
  { read -r k < "$VERS/.next"; } 2>/dev/null
  [ -n "$k" ] && [ -f "$VERS/$k/.staged" ] && [ -f "$VERS/$k/bin/fleet" ] && printf '%s' "$k"
}
# shell_cache — the client's cache dir (the old client's name for it; its logs and
# update.state stay there)
shell_cache() { printf '%s' "${FLEET_SHELL_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/claude-fleet/shell}"; }
# ustate — where update.state lives
ustate() { printf '%s' "${FLEET_CLIENT_UPDATE_STATE:-$(shell_cache)/update.state}"; }
# set_state <phase> <from> <to> [why] — update.state, atomically
set_state() {
  local f c
  f=$(ustate)
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  if [ -f "$VERS/$3/.client-version" ]; then c=$(mark_get "$VERS/$3/.client-version" commit)
  else c=$(mark_get "$ROOT/.client-version" commit); fi
  python3 - "$f" "$1" "$2" "$3" "$c" "${4:-}" <<'PY' 2>/dev/null || :
import json, os, sys, time
f, phase, frm, to, commit, why = sys.argv[1:7]
d = {"phase": phase, "from": frm, "to": to, "commit": commit, "why": why, "at": int(time.time())}
with open(f + ".tmp", "w") as o:
    json.dump(d, o, ensure_ascii=False)
    o.write("\n")
os.replace(f + ".tmp", f)
PY
}
# state_get <field> — one field of update.state
state_get() {
  python3 -c 'import json, sys
try:
    print(json.load(open(sys.argv[1])).get(sys.argv[2]) or "")
except Exception:
    pass' "$(ustate)" "$1" 2>/dev/null
}
ulog() { mkdir -p "$STATE" 2>/dev/null && printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$*" >> "$STATE/update.log"; }

# adopt_home [<key>] — a plain-dir <home> moved to <home>.versions/<its
# version>/ and <home> made the link to it (never onto <key>, the one about to
# be switched to). Sets ADOPTED. rc 1: nothing changed.
adopt_home() {
  local own
  { [ -e "$ROOT" ] && [ ! -L "$ROOT" ]; } || return 0
  own=$(vkey "$(mark_get "$ROOT/.client-version" version)")
  [ -n "$own" ] || own=adopted
  { [ "$own" != "${1:-}" ] && [ ! -e "$VERS/$own" ]; } || own="$own-$(date +%s)"
  mkdir -p "$VERS" && mv "$ROOT" "$VERS/$own" || return 1
  if ! ln -s "$VERS/$own" "$ROOT"; then mv "$VERS/$own" "$ROOT"; return 1; fi
  ADOPTED=$own
}
# point <key> — <home> → <home>.versions/<key>, in ONE rename(2) of a link made
# beside it (a plain-dir home is adopted first). rc 1: nothing changed. The
# switch is fleet_versions_point — the one the install line and a 承载
# machine's install-sync use too (bin/fleet-versions-lib.sh).
point() {
  local k="$1"
  [ -d "$VERS/$k" ] || return 1
  command -v fleet_versions_point >/dev/null 2>&1 || return 1
  adopt_home "$k" || return 1
  fleet_versions_point "$ROOT" "$VERS/$k"
}
# adopt — the version dirs put in place on a home that has none yet (issue
# #1829): #1781 adopted a plain-dir home only on its first switch, so a home a
# pre-#1781 client had swapped whole (`mv <home> <home>.prev`, the new one in
# its place) stayed a plain dir, and that <home>.prev was a rollback nobody
# knew of. Now: <home> becomes <home>.versions/<its version>/ + the link, and a
# legacy <home>.prev becomes the version .prev names. A checkout (承载) or a
# home without .client-version is never touched.
adopt() {
  local k
  [ -f "$ROOT/.client-version" ] || return 0
  { [ -e "$ROOT/.git" ] || [ -f "$ROOT/bin/fleet-up.sh" ]; } && return 0
  if [ ! -L "$ROOT" ]; then
    ADOPTED=''
    adopt_home || { ulog "adopt: $ROOT could not be moved into $VERS"; return 1; }
    ulog "adopt: $ROOT → $VERS/$ADOPTED"
  fi
  if [ -d "$ROOT.prev" ] && [ ! -L "$ROOT.prev" ] && [ -f "$ROOT.prev/.client-version" ] && [ ! -s "$VERS/.prev" ]; then
    k=$(vkey "$(mark_get "$ROOT.prev/.client-version" version)")
    if [ -n "$k" ] && [ "$k" != "$(cur_key)" ] && [ ! -e "$VERS/$k" ] && mv "$ROOT.prev" "$VERS/$k"; then
      printf '%s\n' "$k" > "$VERS/.prev"
      ulog "adopt: $ROOT.prev → $VERS/$k (.prev)"
    fi
  fi
  return 0
}
# prune — every version dir but the current one, .prev's and .next's
prune() {
  local prev='' next=''
  { read -r next < "$VERS/.next"; } 2>/dev/null
  { read -r prev < "$VERS/.prev"; } 2>/dev/null
  command -v fleet_versions_prune >/dev/null 2>&1 || return 0
  fleet_versions_prune "$ROOT" "$(cur_key)" "$prev" "$next"
}

# tidy — what an update leaves behind goes (issue #4827): every version dir but
# the current one, .prev's and .next's, and a staging dir a crashed stage or
# install line left (older than 15 minutes, no stager holding the lock)
tidy() {
  local d
  [ -d "$VERS" ] || return 0
  prune
  [ -d "$VERS/.lock" ] && [ -z "$(find "$VERS/.lock" -maxdepth 0 -mmin +15 2>/dev/null)" ] && return 0
  for d in "$VERS"/.staging "$VERS"/.staging-install.*; do
    [ -d "$d" ] && [ -n "$(find "$d" -maxdepth 0 -mmin +15 2>/dev/null)" ] && rm -rf "$d"
  done
  return 0
}
# rel_pin — the release key this client checks the hub's versions against:
# $CONF_DIR/release.pub, pinned by the install line. None yet: the hub's, taken
# ONCE, as a login install takes it (fleet-release-lib.sh fleet_rel_pubkey) —
# from then on only it (or a key it vouches for) counts. rc 1: no key, the hub
# keeps no releases (or gave nothing that reads as a key).
rel_pin() {
  local pk="$CONF_DIR/release.pub" f="$VERS/.lock/release.pub"
  [ -s "$pk" ] && return 0
  curl -fsS --max-time "$TMO" "$HUB/v1/fleet/release/key" -o "$f" 2>/dev/null || return 1
  head -n 1 "$f" | grep -Eq '^ed25519 [A-Za-z0-9+/=_-]{8,}$' || return 1
  mkdir -p "$CONF_DIR" 2>/dev/null
  head -n 1 "$f" > "$pk.tmp.$$" && chmod 0644 "$pk.tmp.$$" && mv -f "$pk.tmp.$$" "$pk" \
    || { rm -f "$pk.tmp.$$"; return 1; }
  ulog "pinned the hub's release key ($pk)"
}
# keep_release <verified tree> <version dir> — the verified tree's signed
# manifest (.release/) and every bin/ or conf/ file of it the version does not
# install, kept at <version dir>/.release-tree: fc_served (fleet-client-lib.sh)
# takes a served file from there, held to that manifest, with no download. A
# dot-dir at the top, so a switch never carries it (fleet_versions_carry); it
# goes with its version.
keep_release() {
  python3 -c 'import os, shutil, sys
src, ver = sys.argv[1], sys.argv[2]
dst = os.path.join(ver, ".release-tree")
shutil.rmtree(dst, ignore_errors=True)
os.rename(src, dst)
for top in os.listdir(dst):
    if top not in ("bin", "conf", ".release"):
        p = os.path.join(dst, top)
        if os.path.isdir(p) and not os.path.islink(p):
            shutil.rmtree(p)
        else:
            os.remove(p)
for sub in ("bin", "conf"):
    for d, _, names in os.walk(os.path.join(dst, sub)):
        for n in names:
            p = os.path.join(d, n)
            if os.path.islink(p) or os.path.lexists(os.path.join(ver, os.path.relpath(p, dst))):
                os.remove(p)' "$1" "$2" 2>/dev/null && return 0
  rm -rf "$2/.release-tree"; return 1
}
# refuse <version> <why> — a new version that is not installed: ONE line (in the
# person's language); the why in update.state — the doctor's row, and the next
# start's line instead of 「后台取」. The version in use is untouched.
refuse_line() {   # <version> <why> — that one line
  case "$2" in
    *"no answer from"*|*"HTTP "[0-9]*) fleet_ui_t client_update_unreachable_fmt "$(short "$1")" "$2" ;;
    *) fleet_ui_t client_update_refused_fmt "$(short "$1")" "$2" ;;
  esac
}
refuse() {
  note "$(refuse_line "$1" "$2")"
  ulog "refused $1: $2"
  set_state failed "$(cur_key)" "$1" "$2"
}
# stage — the hub's client into <home>.versions/<version>, the way a person
# would get it, aimed at a staging dir (no PATH line, no tmux step, no run),
# then renamed into place. Done = <dir>/.staged and .next naming it. A lock
# keeps two stagers from staging twice.
#
# SIGNED (the trust is this installed client's, never the download's): with a
# hub and a pinned release key (rel_pin), the new version is the hub's signed
# release of that commit, taken by THIS client's own bin/fleet-release-fetch.py
# — the manifest's signature against the pinned key (or a key it vouches for),
# then tree.tar.gz and every file in it by the sha256 the manifest names — and
# the installer that runs is the one inside that verified tree, installing from
# it (FLEET_INSTALL_SRC=file://, no download of its own). Anything that does not
# verify, or a hub that names no release for it, is refused (refuse) and the
# version in use stays. No key and the hub keeps no releases: the hub's own
# /install, as before (trust = TLS to the hub). No hub: stable's installer from
# GitHub's raw host at the commit GitHub's API names (trust = TLS to GitHub).
stage() {
  local lock="$VERS/.lock" tmp inst rc k sha="${1:-}" src want='' rel out c
  if [ -z "$HUB" ]; then
    case "$sha" in ''|*[!0-9a-f]*) sha=$(stable_sha) || { note "问不到 GitHub 上 stable 指向哪个提交"; return 1; } ;; esac
  fi
  mkdir -p "$VERS" 2>/dev/null || { note "写不了 $VERS"; return 1; }
  if ! mkdir "$lock" 2>/dev/null; then
    # a lock older than 15 minutes is a crashed stage's
    if [ -n "$(find "$lock" -maxdepth 0 -mmin +15 2>/dev/null)" ]; then
      rm -rf "$lock"; mkdir "$lock" 2>/dev/null || return 1
    else
      return 0
    fi
  fi
  inst="$lock/install.sh"; tmp="$VERS/.staging"
  rm -rf "$tmp" "$ROOT.next"
  if [ -n "$HUB" ] && rel_pin; then
    # the signed road (SIGNED above): the release of the commit the hub named
    want=${sha:-${HV:-}}
    if ! printf '%s' "$want" | grep -Eq '^[0-9a-f]{40}$'; then
      refuse "${want:-?}" "the hub names no signed release for it"; rm -rf "$lock"; return 1
    fi
    if [ ! -f "$BIN/fleet-release-fetch.py" ] || [ ! -f "$BIN/fleet-release-verify.py" ]; then
      refuse "$want" "this client has no bin/fleet-release-fetch.py to check it with — run the install line once"
      rm -rf "$lock"; return 1
    fi
    rel="$lock/release"
    if ! out=$(python3 "$BIN/fleet-release-fetch.py" --hub "$HUB" --pubkey "$CONF_DIR/release.pub" \
                 --timeout 60 "$want" "$rel" 2>&1 </dev/null) || [ ! -f "$rel/.release/manifest.json" ]; then
      refuse "$want" "$(printf '%s\n' "$out" | sed '/^[[:space:]]*$/d' | tail -n 1 | cut -c1-160)"
      rm -rf "$lock"; return 1
    fi
    ulog "verified $want: $(printf '%s\n' "$out" | grep '^fleet-release: ' | tail -n 1)"
    inst="$rel/bin/fleet-install.sh"
    if [ ! -f "$inst" ] || [ "$(head -c 2 "$inst")" != '#!' ]; then
      refuse "$want" "the signed release carries no bin/fleet-install.sh"; rm -rf "$lock"; return 1
    fi
    # the verified tree's own installer, installing from that tree and nothing
    # else (FLEET_INSTALL_HUB=0: no download, no hub step) — .client-version is
    # written below, naming the hub
    FLEET_INSTALL_SRC="file://${rel// /%20}" FLEET_INSTALL_VERSION="$want" FLEET_INSTALL_HUB=0 \
      FLEET_INSTALL_HOME="$tmp" FLEET_INSTALL_BIN="$tmp/bin" \
      FLEET_INSTALL_ASK=0 FLEET_INSTALL_HOST=0 FLEET_INSTALL_NO_NODE=1 \
      FLEET_INSTALL_NO_RUN=1 FLEET_INSTALL_NO_DEPS=1 FLEET_INSTALL_RC=/dev/null \
      FLEET_CONF_DIR="$CONF_DIR" sh "$inst" >"$lock/out" 2>&1
    rc=$?
    if [ "$rc" = 0 ] && [ -f "$tmp/bin/fleet" ]; then
      # its protocol level is the one its own updater declares (the hub's Compat
      # is held to that line, TestClientCompatPromise)
      c=$(sed -n 's/^FLEET_CLIENT_COMPAT=\([0-9][0-9]*\)$/\1/p' "$tmp/bin/fleet-client-update.sh" 2>/dev/null | head -n 1)
      printf 'version=%s\ncompat=%s\ncommit=%.7s\nhub=%s\nat=%s\n' "$want" "${c:-$FLEET_CLIENT_COMPAT}" "$want" "$HUB" "$(date +%s)" \
        > "$tmp/.client-version"
      keep_release "$rel" "$tmp" || ulog "keep_release: the verified tree of $want not kept"
    fi
  else
    # the installer: the hub's (stable's own, through it) or stable's on GitHub
    if [ -n "$HUB" ]; then src="$HUB/install"; else src="$RAW/$sha/bin/fleet-install.sh"; fi
    if ! curl -fsSL --max-time 30 "$src" -o "$inst" 2>"$lock/err"; then
      note "取不到 ${src}（$(tr -d '\n' <"$lock/err" | cut -c1-80)）"; rm -rf "$lock"; return 1
    fi
    [ "$(head -c 2 "$inst")" = '#!' ] || { note "$src 返回的不是安装脚本"; rm -rf "$lock"; return 1; }
    # never asks (a stage runs in the background), never 承载, never a node: it
    # only fills a staging dir with the part everyone has
    if [ -n "$HUB" ]; then
      FLEET_HUB_URL="$HUB" FLEET_INSTALL_HUB=1 FLEET_INSTALL_HOME="$tmp" FLEET_INSTALL_BIN="$tmp/bin" \
        FLEET_INSTALL_ASK=0 FLEET_INSTALL_HOST=0 FLEET_INSTALL_NO_NODE=1 \
        FLEET_INSTALL_NO_RUN=1 FLEET_INSTALL_NO_DEPS=1 FLEET_INSTALL_RC=/dev/null \
        FLEET_CONF_DIR="$CONF_DIR" sh "$inst" >"$lock/out" 2>&1
    else
      FLEET_INSTALL_SRC="$RAW/$sha" FLEET_INSTALL_VERSION="$sha" FLEET_INSTALL_HUB=0 \
        FLEET_INSTALL_HOME="$tmp" FLEET_INSTALL_BIN="$tmp/bin" \
        FLEET_INSTALL_ASK=0 FLEET_INSTALL_HOST=0 FLEET_INSTALL_NO_NODE=1 \
        FLEET_INSTALL_NO_RUN=1 FLEET_INSTALL_NO_DEPS=1 FLEET_INSTALL_RC=/dev/null \
        FLEET_CONF_DIR="$CONF_DIR" sh "$inst" >"$lock/out" 2>&1
    fi
    rc=$?
  fi
  if [ "$rc" -ne 0 ] || [ ! -f "$tmp/bin/fleet" ] || ! sh -n "$tmp/bin/fleet" 2>/dev/null; then
    note "安装脚本失败（exit ${rc}）：$(grep -v '^ *$' "$lock/out" | tail -n 1 | cut -c1-100)"
    rm -rf "$tmp" "$lock"; return 1
  fi
  k=$(vkey "$(mark_get "$tmp/.client-version" version)")
  [ -n "$k" ] || k="staged-$(date +%s)"
  : > "$tmp/.staged"
  if [ "$k" != "$(cur_key)" ]; then
    rm -rf "${VERS:?}/$k"
    mv "$tmp" "$VERS/$k" || { rm -rf "$tmp" "$lock"; return 1; }
    printf '%s\n' "$k" > "$VERS/.next"
  else
    rm -rf "$tmp"                 # the one in use already
  fi
  rm -rf "$lock"
  return 0
}
# legacy_next — a client an older update script staged at <home>.next becomes
# a staged version
legacy_next() {
  local k
  [ -f "$ROOT.next/.staged" ] && [ -f "$ROOT.next/bin/fleet" ] || return 0
  k=$(vkey "$(mark_get "$ROOT.next/.client-version" version)")
  [ -n "$k" ] || k="staged-$(date +%s)"
  mkdir -p "$VERS" && rm -rf "${VERS:?}/$k" && mv "$ROOT.next" "$VERS/$k" && printf '%s\n' "$k" > "$VERS/.next"
}

# switch — the staged client becomes <home> while none of it runs (the start).
# The old one stays as .prev. Prints the new commit (or version).
switch() {
  local k c old
  legacy_next
  k=$(next_key)
  [ -n "$k" ] || return 1
  old=$(cur_key); ADOPTED=''
  # what the person put in the one in use goes along (issue #4827)
  command -v fleet_versions_carry >/dev/null 2>&1 \
    && fleet_versions_carry "$ROOT" "$VERS/$k" | while IFS= read -r rel; do ulog "carry: $rel → $k"; done
  point "$k" || return 1
  [ -n "$old" ] || old=$ADOPTED
  [ -n "$old" ] && printf '%s\n' "$old" > "$VERS/.prev"
  rm -f "$VERS/.next"
  prune
  rm -f "$(ustate)"
  ulog "switch ${old:-?} → $k (start, no client running)"
  c=$(mark_get "$ROOT/.client-version" commit)
  [ -n "$c" ] || c=$(mark_get "$ROOT/.client-version" version)
  mkdir -p "$STATE" 2>/dev/null && printf '已更新到 %s\n' "${c:-新版}" > "$STATE/note"
  printf '%s' "${c:-新版}"
}

# check — the hourly ask: the team's defaults, then the version. Exit 0
# nothing to do · 10 behind, compatible · 11 below the hub's minimum (HV,
# HCOMMIT, HMIN, LC set for the caller).
check() {
  local mark="$ROOT/.client-version" lv hv='' hmin='' secs f now
  HV=''; HCOMMIT=''; HMIN=0; LC=$FLEET_CLIENT_COMPAT
  secs="${FLEET_CLIENT_CHECK_SECS:-3600}"
  case "$secs" in ''|*[!0-9]*) secs=3600 ;; esac
  now=$(date +%s)
  if [ -f "$STATE/checked" ] && [ $(( now - $(cat "$STATE/checked" 2>/dev/null || echo 0) )) -lt "$secs" ]; then
    return 0
  fi
  printf '%s\n' "$now" > "$STATE/checked"
  if [ -n "$HUB" ]; then
    # the team's defaults (a hub that does not serve them: the file stays)
    f="$STATE/client-settings.json"
    if curl -fsS --max-time "$TMO" "$HUB/v1/fleet/client-settings" -o "$f" 2>/dev/null; then
      write_defaults "$f" || :
    fi
    [ "${FLEET_CLIENT_AUTO_UPDATE:-1}" = 0 ] && return 0
    # the version
    f="$STATE/version.json"
    curl -fsS --max-time "$TMO" "$HUB/version" -o "$f" 2>/dev/null || return 0   # out of reach: open as is
    IFS=$'\t' read -r hv _ hmin HCOMMIT <<VER
$(ver_fields "$f")
VER
    # a hub following stable names it as the version (#1805): say its commit
    [ "${#hv}" -eq 40 ] && HCOMMIT=$(short "$hv")
  else
    # no hub: GitHub's stable (#1805); out of reach → open as is
    [ "${FLEET_CLIENT_AUTO_UPDATE:-1}" = 0 ] && return 0
    hv=$(stable_sha) || return 0
    HCOMMIT=$(short "$hv")
  fi
  HV=$hv
  [ -n "$hv" ] || return 0                           # a hub that does not say
  lv=$(mark_get "$mark" version)
  if [ "$lv" = "$hv" ]; then
    rm -rf "$ROOT.next"
    f=$(next_key); [ -n "$f" ] && { rm -rf "${VERS:?}/$f"; rm -f "$VERS/.next"; }
    return 0
  fi
  LC=$(mark_get "$mark" compat); case "$LC" in ''|*[!0-9]*) LC=$FLEET_CLIENT_COMPAT ;; esac
  case "$hmin" in ''|*[!0-9]*) hmin=0 ;; esac
  HMIN=$hmin
  [ "$LC" -lt "$HMIN" ] && return 11
  return 10
}
# stage_bg — `stage` in the background, unless that version is staged already
stage_bg() {
  local k
  k=$(next_key)
  [ -n "$k" ] && [ "$k" = "$(vkey "${HV:-}")" ] && return 0
  ( nohup bash "$SELF" stage "${HV:-}" </dev/null >"$STATE/stage.log" 2>&1 & )   # nohup-ok: a client computer, run from a person's terminal (a console); fleet-detach.py is not on a client
}

cmd_start() {
  local mark="$ROOT/.client-version" new rc
  [ -f "$mark" ] || return 0                          # not an installed client: no update
  load_conf
  HUB=$(hub_url)                                      # empty: GitHub's stable (#1805)
  mkdir -p "$STATE" 2>/dev/null || return 0
  adopt
  tidy
  # 1. a client staged earlier: switch to it now (the version dirs keep the one
  #    in use, so a client still running from it is not written under)
  legacy_next
  if [ "${FLEET_CLIENT_AUTO_UPDATE:-1}" != 0 ] && [ -n "$(next_key)" ]; then
    if new=$(switch); then
      note "已更新到 ${new}（上次启动时在后台取好，这次生效）"
      return 3
    fi
    note "切换到新版客户端失败，照常打开（旧版在 ${ROOT}）"
  fi
  # 2. at most once per FLEET_CLIENT_CHECK_SECS
  check; rc=$?
  case "$rc" in
    11)
      note "这个客户端（协议 ${LC}）入口已不再支持（最低 ${HMIN}），先更新…"
      if stage && new=$(switch); then
        note "已更新到 $new"
        return 3
      fi
      note "更新失败（见上一行），照常打开 — 可再跑一次安装行：curl -fsSL $HUB/install | sh"
      return 0 ;;
    10)
      local from='入口'; [ -n "$HUB" ] || from='stable'
      if [ "$(state_get phase)" = failed ] && [ "$(state_get to)" = "$HV" ] && [ -n "$(state_get why)" ]; then
        note "$(refuse_line "$HV" "$(state_get why)")"   # refused last time: why, not 「后台取」 again
      else
        note "${from}有新版（${HCOMMIT:-$HV}），后台取，下次启动生效"
      fi
      stage_bg
      return 0 ;;
  esac
  return 0
}

# tick — `fleet update`'s beat (fleet-update.sh): the hourly check, and what is
# newer staged in the background; the next start switches to it
cmd_tick() {
  [ -f "$ROOT/.client-version" ] || return 0
  load_conf
  mkdir -p "$STATE" 2>/dev/null || return 0
  HUB=$(hub_url)                                      # empty: GitHub's stable (#1805)
  adopt
  tidy
  check 2>/dev/null
  case "$?" in 10|11) [ "${FLEET_CLIENT_AUTO_UPDATE:-1}" != 0 ] && stage_bg ;; esac
  return 0
}

# poll — the connected 看台's ask (issue #4916): the same check, unthrottled (the
# loop paces it), and the stage in the foreground (the loop runs this in the
# background); 10 = a newer client is staged and start would switch to it
cmd_poll() {
  [ -f "$ROOT/.client-version" ] || return 0
  load_conf
  [ "${FLEET_CLIENT_AUTO_UPDATE:-1}" != 0 ] || return 0
  mkdir -p "$STATE" 2>/dev/null || return 0
  HUB=$(hub_url)                                      # empty: GitHub's stable (#1805)
  adopt
  tidy
  legacy_next
  FLEET_CLIENT_CHECK_SECS=0 check 2>/dev/null
  case "$?" in 10|11) stage "${HV:-}" 2>>"$STATE/stage.log" || : ;; esac
  [ -n "$(next_key)" ] && return 10
  return 0
}

cmd_doctor() {
  local mark lv lc commit hv hmin cert lvl=PASS parts='' f up uph uto uat uwhy
  while [ $# -gt 0 ]; do
    case "$1" in --root) ROOT="$2"; shift 2 ;; *) shift ;; esac
  done
  mark="$ROOT/.client-version"
  if [ ! -f "$mark" ]; then
    # a client is here, it just cannot say which (issue #2145): it follows no
    # update. A checkout (承载) is install-sync's, not the line's: as before.
    if [ -f "$ROOT/bin/fleet-thin.py" ] && [ ! -e "$ROOT/.git" ]; then
      load_conf; HUB=$(hub_url)
      f=" stable "; [ -n "$HUB" ] && f=入口
      printf 'WARN\t没有 .client-version（%s）：不跟%s自动更新 · 修法：重跑安装行 curl -fsSL %s/install | sh\n' \
        "$ROOT" "$f" "${HUB:-<入口>}"
      return 0
    fi
    printf 'INFO\t这台电脑没有安装行装的客户端（%s）\n' "$ROOT"
    return 0
  fi
  load_conf
  lv=$(mark_get "$mark" version); lc=$(mark_get "$mark" compat); commit=$(mark_get "$mark" commit)
  if [ "${#lv}" -eq 40 ]; then parts="版本 $(short "$lv")"; else parts="版本 ${lv:-?}${commit:+ ($commit)}"; fi
  HUB=$(hub_url)
  if [ -z "$HUB" ]; then
    # no hub: GitHub's stable is what it follows (#1805)
    if ! hv=$(stable_sha); then
      parts="$parts · 入口 不接 · stable 问不到（GitHub 不可达）"; [ "$lvl" = PASS ] && lvl=INFO
    elif [ "$hv" = "$lv" ]; then
      parts="$parts · 入口 不接 · 跟 stable 同版"
    else
      parts="$parts · 入口 不接 · stable 有新版 $(short "$hv")（取好后看台空闲时、或下次启动生效）"; [ "$lvl" = PASS ] && lvl=INFO
    fi
  else
    f=$(mktemp "${TMPDIR:-/tmp}/fleet-client-doctor.XXXXXX")
    if curl -fsS --max-time "$TMO" "$HUB/version" -o "$f" 2>/dev/null; then
      IFS=$'\t' read -r hv _ hmin _ <<EOF
$(ver_fields "$f")
EOF
      case "${lc:-}" in ''|*[!0-9]*) lc=$FLEET_CLIENT_COMPAT ;; esac
      case "${hmin:-}" in ''|*[!0-9]*) hmin=0 ;; esac
      if [ -z "${hv:-}" ]; then
        parts="$parts · 入口 ${HUB}（不报客户端版本）"
      elif [ "$hv" = "$lv" ]; then
        parts="$parts · 入口 $HUB 同版"
      elif [ "$lc" -lt "$hmin" ]; then
        parts="$parts · 入口 $HUB 要求更新（$(short "$hv")）"; lvl=WARN
      else
        parts="$parts · 入口 $HUB 有新版 $(short "$hv")（取好后看台空闲时、或下次启动生效）"; [ "$lvl" = PASS ] && lvl=INFO
      fi
    else
      parts="$parts · 入口 $HUB 不可达"; lvl=WARN
    fi
    rm -f "$f"
  fi
  # the last update (issue #1829): when, to what — or why it did not
  f=$(ustate)
  if [ -s "$f" ]; then
    up=$(python3 -c 'import json, sys, time
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
at = time.strftime("%m-%d %H:%M", time.localtime(int(d.get("at") or 0)))
print("\t".join([str(d.get("phase") or ""), str(d.get("commit") or d.get("to") or ""), at, " ".join(str(d.get("why") or "").split())]))' "$f" 2>/dev/null)
    IFS=$'\t' read -r uph uto uat uwhy <<EOF
$up
EOF
    case "${uph:-}" in
      done)   parts="$parts · 上次更新 ${uat} → ${uto}" ;;
      failed) parts="$parts · 上次更新没成功（${uat}）：${uwhy}"; lvl=WARN ;;
    esac
  fi
  cert=''
  [ -f "$ROOT/bin/fleet-login.py" ] && cert=$(python3 "$ROOT/bin/fleet-login.py" check 2>/dev/null | head -n 1)
  case "$cert" in
    valid\ *) cert=${cert#valid }; case "$cert" in ''|*[!0-9]*) cert=0 ;; esac
              parts="$parts · 证书 还有 $(( cert / 3600 ))h" ;;
    expired*) parts="$parts · 证书 过期（下次 fleet 自动续）" ;;
    *)        parts="$parts · 证书 没有（fleet login）" ;;
  esac
  printf '%s\t%s\n' "$lvl" "$parts"
}

case "${1:-}" in
  start)  shift; HUB=''; cmd_start "$@"; exit $? ;;
  stage)  shift; load_conf; HUB=$(hub_url); stage "${1:-}"; exit $? ;;
  tick)   shift; HUB=''; cmd_tick; exit $? ;;
  poll)   shift; HUB=''; cmd_poll; exit $? ;;
  doctor) shift; HUB=''; cmd_doctor "$@"; exit 0 ;;
  *) sed -n '4,10p' "$SELF" | sed 's/^# //' >&2; exit 2 ;;
esac
