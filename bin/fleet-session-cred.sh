#!/usr/bin/env bash
# fleet-session-cred.sh — a session's credential, through this login's proxy
# (issue #1972, EPIC #1967 C5). A session never holds a subscription credential:
# it holds a SESSION credential and talks to bin/fleet-cred-proxy.py on loopback,
# which puts the real one in on the way out — so an account change is the proxy's
# `rebind`, never a closed window.
#
#   fleet-session-cred.sh on                  exit 0 ⇔ separated (credsep.json: always,
#                                             issue #4675) or FLEET_CRED_PROXY=1 (fleet.conf / env)
#   fleet-session-cred.sh mint --provider claude|codex|deepseek --sid SID
#                              [--account LABEL] [--codex-home DIR] [--continues WORKER_ID]
#        → one line on stdout: <route> TAB <port> TAB <session credential>
#          route direct|relay  the proxy signs an fcp1. bound to LABEL (or, for
#                              Codex, the account DIR is: ~/.codex = default,
#                              <FLEET_CRED_CODEX_HOMES>/<L> = L)
#          (deepseek — task J7BN — is ALWAYS central: a pass for provider
#          deepseek, whatever the machine's trust; no node holds its key)
#          route central       an untrusted machine: an fcp-h2. (else fcp-h1.) pass borrowed from
#                              the hub (POST /v1/fleet/session-cred, the node token
#                              + this session's own worker assertion) — no account
#          exit 3 switched off · 4 nothing to bind (no account on a trusted route:
#          the ambient login, which holds nothing to protect) · 5 central: the hub
#          does not know this session (404, not registered — issue #2914) · 6 the
#          proxy is not answering (not running, its control socket refused — between
#          two lives; T914: the only failure a launch waits out) · 1 failed (an
#          answer: the proxy or the hub said no)
#          --continues <fleet uuid>/<fleet id> (both UUIDs, else exit 2): a session
#          started OUTSIDE any fleet session that reopens one of this login's own
#          (a person's `codex fork <id>` at the shell — bin/fleet-pool-run.sh,
#          bin/fleet-pool-origin.py) is minted as a NEW OPENING OF THAT SESSION'S
#          WORKER, which is where the proxy (codex-routing.json) and the hub
#          (fleet_codex_affinity) keep what a Codex continuation is routed by.
#          direct / relay: the proxy's `mint --worker`; central: the hub pass is
#          borrowed with an assertion for that worker (bin/fleet-run-assert.py
#          --worker), and a hub that will not take it (the fleet is not this
#          node's) is asked again as before. A session with a worker of its own
#          (FLEET_WORKER_CRED) keeps it: the flag is not read. Usage is then filed
#          under that worker; the pass is still this sid's alone — its revoke
#          touches nothing of the session it continues.
#   fleet-session-cred.sh mint --bare --provider codex --sid SID
#        → the same line for an agent started OUTSIDE any session on a person's
#          own pod (bin/fleet-codex-bare.sh): route central, the pass asked of the
#          hub with the node token alone (POST /v1/fleet/session-cred/pod — the hub
#          holds it to the pod, its person and its providers); no FLEET_CRED_PROXY
#          switch to read (the proxy or nothing). exit 7 the hub refused this
#          machine / login (its one sentence on stderr) · 6 the proxy · 1 failed
#   fleet-session-cred.sh revoke --sid SID    at the session's exit: the proxy's
#                              revoke (or the revoked list when it is down), the
#                              hub pass's DELETE, the Codex home marked dead
#   fleet-session-cred.sh rebind --sid SID --account LABEL
#                              the next request of that session runs on LABEL
#
# SEPARATED (credsep.json, issue #2412) a Claude session names no account: mint
# asks for a credential bound to the sid alone and the proxy picks the account
# per request (record `account=proxy`); --account is not passed on, `rebind`
# exits 2 — only root pins an account. A Codex session of the DEFAULT home
# (~/.codex, which holds no credential there) is picked the same way (issue
# #4606: record `account=proxy`); a named home <FLEET_CRED_CODEX_HOMES>/<L>
# keeps L — the person's pin.
#   fleet-session-cred.sh standing [--provider codex]
#        → exit 1 + one line on stdout when EVERY account the proxy may pick is
#          out (at its limit, or its usage limit answered), each with when it
#          comes back; exit 0 silent otherwise — an unread account is never out,
#          and a proxy that cannot say (not separated, older) is exit 0 too
#   fleet-session-cred.sh codex-home --sid SID --real DIR
#        → a credential-free CODEX_HOME for this session: every entry of DIR
#          linked except auth.json (threads, history, skills, trust stay DIR's),
#          `.fleet-real-home` naming DIR. bin/fleet-codex.sh maps it back.
#
# State: $FLEET_CONF_DIR/cred-proxy/sessions/<sid> (route, provider, hub pass id,
# the proxy's name for a hub pass's requests (qsid, a hash — issue #1978),
# the wrapper's pid — never a credential) and …/codex-homes/<sid>/. A credential
# goes to stdout only, never argv, a file, a log or a tmux option (共同约定 4).
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
CONF="${FLEET_CONF_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-fleet}"
STATE="$CONF/cred-proxy"
PROXY="$BIN/fleet-cred-proxy.sh"

die() { printf 'fleet-session-cred: %s\n' "$1" >&2; exit "${2:-1}"; }
# down_rc <the proxy client's rc> → mint's exit: 3 (its control socket would not
# connect — not running, between two lives) is 6, anything else an answer, 1
down_rc() { if [ "${1:-1}" = 3 ]; then echo 6; else echo 1; fi; }

switch() { # 1 / 0 — an explicit environment value outranks the conf (fleet-cred-proxy.sh's rule)
  # A separated login reaches a subscription through the proxy or not at all
  # (issue #4675): no lease ever lands in its home to read, so off is never its word.
  separated && { printf 1; return; }
  [ -n "${FLEET_CRED_PROXY:-}" ] && { printf '%s' "$FLEET_CRED_PROXY"; return; }
  ( set -a
    for f in "$BIN/../fleet.conf" "$CONF/fleet.settings" "$CONF/fleet.conf"; do
      # shellcheck source=/dev/null
      [ -f "$f" ] && . "$f" >/dev/null 2>&1
    done
    printf '%s' "${FLEET_CRED_PROXY:-0}" )
}

# hub_internal → the hub's in-cluster Service a person's pod asks for a pass in
# the public address' place (issue #4175: render.py --hub-internal; the pod's
# fleet.conf names it). The environment wins, as for FLEET_CRED_PROXY; python
# takes it only as http(s)://NAME.NS.svc.cluster.local[:PORT]. Unset = nothing.
hub_internal() {
  [ -n "${FLEET_HUB_INTERNAL_URL:-}" ] && { printf '%s' "$FLEET_HUB_INTERNAL_URL"; return; }
  ( set -a
    for f in "$BIN/../fleet.conf" "$CONF/fleet.settings" "$CONF/fleet.conf"; do
      # shellcheck source=/dev/null
      [ -f "$f" ] && . "$f" >/dev/null 2>&1
    done
    printf '%s' "${FLEET_HUB_INTERNAL_URL:-}" )
}

separated() { [ -f "$CONF/credsep.json" ]; }   # the role account holds the credentials (#1971)

sid_ok() { case "${1:-}" in ''|*[!A-Za-z0-9._-]*|.*) return 1 ;; esac; }
# wid_ok <worker id> — `<fleet uuid>/<fleet id>`, two lowercase UUIDs and nothing else
_UUID_RE='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
wid_ok() { [[ "${1:-}" =~ ^$_UUID_RE/$_UUID_RE$ ]]; }

rec_set() { # <sid> <key> <value>
  local f="$STATE/sessions/$1"
  mkdir -p "$STATE/sessions" && chmod 700 "$STATE" "$STATE/sessions" 2>/dev/null
  { grep -v "^$2=" "$f" 2>/dev/null; printf '%s=%s\n' "$2" "$3"; } > "$f.tmp.$$" && mv "$f.tmp.$$" "$f"
}
rec_get() { sed -n "s/^$2=//p" "$STATE/sessions/$1" 2>/dev/null | tail -n 1; }

codex_label() { # <home> → the proxy's label for it (default | <name>), exit 1 = not one the proxy reads
  local h homes
  h=$(cd "$1" 2>/dev/null && pwd -P) || return 1
  [ "$h" = "$(cd "$HOME/.codex" 2>/dev/null && pwd -P)" ] && { printf default; return 0; }
  # A migrated transcript has its own credential-free history home, but keeps
  # this login's normal pool routing. Never borrow the source login's account.
  if [ -f "$BIN/fleet_move_codex.py" ] && python3 "$BIN/fleet_move_codex.py" account-home --home "$h" >/dev/null 2>&1; then
    printf default; return 0
  fi
  homes=$(cd "${FLEET_CRED_CODEX_HOMES:-$HOME/.codex-accounts}" 2>/dev/null && pwd -P) || return 1
  case "$h" in "$homes"/*/*|"$homes"/) return 1 ;; "$homes"/*) printf '%s' "${h##*/}"; return 0 ;; esac
  return 1
}

# hub_broker → `<broker url>TAB<fcpn1.…>` on a SEPARATED login (issue #1971:
# credsep.json, node.env a symlink into the role account's store this login cannot
# read) — the credential proxy's hub broker puts the node token in on the way out,
# the same road as fleet-lib's _fleet_node_env_val. rc 1 = not separated / no
# answer: the callers then read node.env as before (issue #2392).
hub_broker() {
  local out
  [ ! -r "$CONF/node.env" ] && [ -f "$CONF/credsep.json" ] || return 1
  out=$(bash "$PROXY" node-token 2>/dev/null) || return 1
  case "$out" in http://127.0.0.1:*"	"fcpn1.*) printf '%s\n' "$out" ;; *) return 1 ;; esac
}

# hub_pass <provider> → "<id>\t<cred>": the node token is read INSIDE python from
# node.env (never exported, issue #1491) — or, separated, the broker's short-lived
# fcpn1. pair, only in python's environment; the assertion travels the same way.
# session_worker → "<worker_id>TAB<key>" this session's own fleet credential names
# (FLEET_WORKER_CRED, verified), or nothing: the proxy reports the session's
# usage under the worker_id, so the hub files it under the session's task (issue
# #3376) — and should the machine go central while the session runs, the proxy
# borrows the session's hub pass for that worker_id, named by its key, as this
# script's central mint would (fleet-cred-proxy.py Tenant.adopt).
session_worker() {
  [ -n "${FLEET_WORKER_CRED:-}" ] || return 0
  local j w k=''
  j=$(python3 "$BIN/fleet-mcp.py" --cred check 2>/dev/null) || return 0
  # its worker_id read by the shell (T992: a second interpreter for one field);
  # a shape it does not know is python's
  case "$j" in
    *'"key": "'*) k=${j#*'"key": "'}; k=${k%%'"'*}
       case "$k" in *[!A-Za-z0-9._:-]*) k='' ;; esac ;;
  esac
  case "$j" in
    *'"worker_id": "'*) w=${j#*'"worker_id": "'}; w=${w%%'"'*}
       case "$w" in *[!A-Za-z0-9/._:-]*) ;; *) printf '%s\t%s\n' "$w" "$k"; return 0 ;; esac ;;
  esac
  printf '%s' "$j" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print("%s\t%s" % (d.get("worker_id") or "", d.get("key") or ""))' 2>/dev/null
}

hub_pass() { # <provider> [bare] — bare: the pod's own ask, no session behind it (no assertion)
  local a=''
  if [ "${2:-}" != bare ]; then
    a="${FLEET_WORKER_ASSERT:-}"   # a caller that already holds this session's own
    [ -n "$a" ] || a=$(python3 "$BIN/fleet-mcp.py" --cred assert 2>/dev/null)
    [ -n "$a" ] || die "central route: this session has no worker assertion (FLEET_WORKER_CRED, a hub) — no pass"
  fi
  local br=''; br=$(hub_broker) || br=''
  FSC_DIAL="$(hub_internal)" FSC_BROKER="$br" FLEET_WORKER_ASSERT="$a" FSC_BARE="${2:-}" FSC_PROVIDER="$1" FSC_CONF="$CONF" python3 -I - <<'PY'
import json, os, re, sys, urllib.parse, urllib.request
ne = {}
try:
    for line in open(os.path.join(os.environ["FSC_CONF"], "node.env")):
        line = line.strip()
        if line.startswith("export "):
            line = line[7:]
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            ne[k.strip()] = v.strip().strip('"').strip("'")
except OSError:
    pass
hub = (ne.get("CCQUOTA_HUB_URL") or os.environ.get("FLEET_HUB_URL", "")).rstrip("/")
tok = ne.get("CCQUOTA_TOKEN", "")
dial = os.environ.get("FSC_DIAL", "").strip().rstrip("/")
if hub and re.fullmatch(r"https?://[a-z0-9]([a-z0-9-]*[a-z0-9])?\.[a-z0-9]([a-z0-9-]*[a-z0-9])?"
                        r"\.svc\.cluster\.local(:[0-9]{1,5})?", dial):
    hub = dial   # the hub's in-cluster Service (#4175); node.env still names the hub
if os.environ.get("FSC_BROKER") and "\t" in os.environ["FSC_BROKER"]:
    hub, tok = os.environ["FSC_BROKER"].split("\t", 1)   # separated: the proxy's hub broker
if not hub or not tok:
    sys.exit("fleet-session-cred: central route: no hub / node token (node.env%s)"
             % (" unreadable and the proxy's hub broker did not answer" if os.path.exists(
                 os.path.join(os.environ["FSC_CONF"], "credsep.json")) else ""))
# fcp-h2 (issue #3698): a pass the relay and the cluster proxy verify themselves;
# a hub without the relay key (or an older one) answers fcp-h1
body = json.dumps({"providers": [os.environ["FSC_PROVIDER"]], "kind": "fcp-h2"}).encode()
bare = os.environ.get("FSC_BARE") == "bare"
hdr = {"Authorization": "Bearer " + tok, "Content-Type": "application/json"}
if not bare:
    hdr["X-Fleet-Worker"] = os.environ["FLEET_WORKER_ASSERT"]
req = urllib.request.Request(hub + "/v1/fleet/session-cred" + ("/pod" if bare else ""), data=body,
                             method="POST", headers=hdr)
try:
    with urllib.request.urlopen(req, timeout=15) as r:
        d = json.loads(r.read() or b"{}")
except Exception as e:
    if bare and getattr(e, "code", None) == 403:
        # the hub's one sentence: not a person's own pod, not their login, not
        # their pod, not a provider it runs, the switch off — exit 7
        try:
            why = json.loads(e.read() or b"{}").get("message") or ""
        except Exception:
            why = ""
        sys.stderr.write("fleet-session-cred: %s\n" % (str(why)[:300] or "the hub refused this machine a pass (403)"))
        sys.exit(7)
    if getattr(e, "code", None) == 404:
        # not_found: the hub has no fleet of this node behind the session's worker
        # assertion — the session is not registered there (issue #2914: a warm-pool
        # window asserted its holding session's fleet). Exit 5 tells the launcher.
        sys.stderr.write("fleet-session-cred: central route: the hub does not know this session "
                         "(404 — its fleet is not registered for this node); relaunch it to re-register\n")
        sys.exit(5)
    why = getattr(e, "code", None) or type(e).__name__
    if why == "URLError":
        # no answer at all: say why, and which proxy the request went through
        # (issue #4172: a pod's egress refusing the hub read only "URLError")
        why = "URLError: %s" % str(getattr(e, "reason", "") or "-")[:160]
        px = urllib.request.getproxies().get(hub.split(":", 1)[0])
        if px and not urllib.request.proxy_bypass(urllib.parse.urlsplit(hub).hostname or ""):
            why += " — through the proxy %s (NO_PROXY does not name the hub)" % px
    sys.exit("fleet-session-cred: central route: the hub refused a pass (%s)" % why)
cred, pid = d.get("cred", ""), d.get("id", "")
if cred.split(".", 1)[0] not in ("fcp-h1", "fcp-h2") or cred.count(".") != 2 or not pid or "\t" in pid:
    sys.exit("fleet-session-cred: central route: the hub's answer carries no pass")
print("%s\t%s" % (pid, cred))
PY
}

hub_drop() { # <pass id> — DELETE it, best effort (it expires on its own)
  local br=''; br=$(hub_broker) || br=''
  FSC_DIAL="$(hub_internal)" FSC_BROKER="$br" FSC_ID="$1" FSC_CONF="$CONF" python3 -I - <<'PY' >/dev/null 2>&1
import os, re, urllib.parse, urllib.request
ne = {}
try:
    for line in open(os.path.join(os.environ["FSC_CONF"], "node.env")):
        line = line.strip()
        if line.startswith("export "):
            line = line[7:]
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            ne[k.strip()] = v.strip().strip('"').strip("'")
except OSError:
    pass
hub = (ne.get("CCQUOTA_HUB_URL") or os.environ.get("FLEET_HUB_URL", "")).rstrip("/")
tok = ne.get("CCQUOTA_TOKEN", "")
dial = os.environ.get("FSC_DIAL", "").strip().rstrip("/")
if hub and re.fullmatch(r"https?://[a-z0-9]([a-z0-9-]*[a-z0-9])?\.[a-z0-9]([a-z0-9-]*[a-z0-9])?"
                        r"\.svc\.cluster\.local(:[0-9]{1,5})?", dial):
    hub = dial   # the hub's in-cluster Service (#4175); node.env still names the hub
if os.environ.get("FSC_BROKER") and "\t" in os.environ["FSC_BROKER"]:
    hub, tok = os.environ["FSC_BROKER"].split("\t", 1)   # separated: the proxy's hub broker
if hub and tok:
    req = urllib.request.Request(hub + "/v1/fleet/session-cred/" + urllib.parse.quote(os.environ["FSC_ID"], safe=""),
                                 method="DELETE", headers={"Authorization": "Bearer " + tok})
    urllib.request.urlopen(req, timeout=10).read()
PY
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
provider=claude; sid=''; account=''; chome=''; real=''; bare=0; continues=''
while [ $# -gt 0 ]; do
  case "$1" in
    --bare)       bare=1; shift ;;
    --provider)   provider="${2:-}"; shift 2 ;;
    --sid)        sid="${2:-}"; shift 2 ;;
    --account)    account="${2:-}"; shift 2 ;;
    --codex-home) chome="${2:-}"; shift 2 ;;
    --continues)  continues="${2:-}"; [ -n "$continues" ] || continues=-; shift 2 ;;
    --real)       real="${2:-}"; shift 2 ;;
    *) die "unknown argument $1" 2 ;;
  esac
done

case "$cmd" in
  on) [ "$(switch)" = 1 ] ;;
  mint)
    [ "$bare" = 1 ] || [ "$(switch)" = 1 ] || exit 3
    sid_ok "$sid" || die "mint: --sid NAME ([A-Za-z0-9._-])" 2
    case "$provider" in claude|codex|deepseek) ;; *) die "mint: --provider claude|codex|deepseek" 2 ;; esac
    [ -z "$continues" ] || wid_ok "$continues" || die "mint: --continues <fleet uuid>/<fleet id>" 2
    # a session's own worker (its fleet credential) is never replaced by the one it names
    [ -z "${FLEET_WORKER_CRED:-}" ] || continues=''
    port=$(FLEET_CRED_PROXY=1 bash "$PROXY" ensure 2>/dev/null) && [ -n "$port" ] \
      || die "the credential proxy is not running and would not start (logs/cred-proxy.log)" 6
    route=''
    if [ "$bare" = 1 ]; then
      # no session behind it (bin/fleet-codex-bare.sh): the hub's pod pass, central
      route=central
    elif [ "$provider" = deepseek ]; then
      # DeepSeek (task J7BN, P0) is central only: no machine holds its key, so the
      # session always borrows a hub pass, whatever this machine's trust says
      route=central
    else
    rt=$(bash "$PROXY" route --provider "$provider" --json 2>/dev/null); prc=$?
    case "$rt" in *'"trust": "unknown"'*) rt=$(bash "$PROXY" route --provider "$provider" --refresh --json 2>/dev/null); prc=$? ;; esac
    # the route read by the shell (T992: an interpreter for one field); a shape
    # it does not know is python's, as before
    case "$rt" in *'"route": "'*) route=${rt#*'"route": "'}; route=${route%%'"'*} ;; esac
    case "$route" in direct|relay|central) ;; *)
      route=$(printf '%s' "$rt" | python3 -c 'import json,sys; print(json.load(sys.stdin)["route"])' 2>/dev/null) \
        || die "the proxy did not say which route this machine takes" "$(down_rc "$prc")" ;;
    esac
    fi
    wid=''; wkey=''; [ "$route" = central ] || wid=$(session_worker)   # central: the cluster proxy's to meter
    case "$wid" in *"	"*) wkey=${wid#*	}; wid=${wid%%	*} ;; esac
    case "$wkey" in *[!A-Za-z0-9._:-]*) wkey='' ;; esac
    # --continues: this sid is a new opening of that worker (no key: the origin's own)
    [ "$route" = central ] || [ -z "$continues" ] || { wid=$continues; wkey=''; }
    if [ "$route" = central ]; then
      hrc=1
      if [ "$bare" != 1 ] && [ -n "$continues" ]; then
        # the pass names the worker it continues: an assertion for it, signed here
        # (stdout to a variable, then the environment — never an argv, a file, a
        # log). No key, or a hub that refuses it: asked again as before, below.
        oa=$(python3 -I "$BIN/fleet-run-assert.py" --conf "$CONF" --worker "$continues" 2>/dev/null) || oa=''
        case "$oa" in fwa1.*.*) row=$(FLEET_WORKER_ASSERT=$oa; hub_pass "$provider" 2>/dev/null); hrc=$? ;; esac
        oa=''
      fi
      if [ "$hrc" != 0 ]; then
        if [ "$bare" = 1 ]; then row=$(hub_pass "$provider" bare); else row=$(hub_pass "$provider"); fi; hrc=$?
      fi
      case "$hrc" in 0) ;; 5|7) exit "$hrc" ;; *) exit 1 ;; esac
      rec_set "$sid" hub_id "${row%%	*}"
      cred="${row#*	}"
      # the machine's shared proxy (issue #2217) serves every login on one port:
      # it files this pass under OUR login (our uid, on its control socket) —
      # how a request carrying it is told from another login's
      if grep -q '"shared": true' "$CONF/credsep.json" 2>/dev/null; then
        printf '%s\n' "$cred" | bash "$PROXY" pass >/dev/null 2>&1 \
          || die "the shared credential proxy would not take this session's hub pass"
      fi
      # the name the proxy files this pass's requests under (h-<hash>) — so its
      # quota reading finds this window (issue #1978); a hash, never the pass
      qs=$(printf '%s' "$cred" | python3 -I -c 'import hashlib,sys; print("h-" + hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:10])' 2>/dev/null)
      [ -n "$qs" ] && rec_set "$sid" qsid "$qs"
    elif [ "$provider" = claude ] && separated; then
      # separated (issue #2412): the session names no account — the proxy picks
      # one per request and moves it when it fills; a --account here is not ours
      # to give (and the login has no pick of its own to offer since T550).
      cred=$(bash "$PROXY" mint --provider claude --sid "$sid" ${wid:+--worker "$wid"} ${wkey:+--worker-key "$wkey"} --wrap "${FLEET_SESSION_WRAP:-$PPID}" 2>/dev/null); prc=$?
      account=proxy
      [ -n "$cred" ] || die "the proxy would not mint a session credential" "$(down_rc "$prc")"
      rec_set "$sid" account "$account"
    elif [ "$provider" = codex ] && separated && [ -z "$account" ] \
         && [ "$(codex_label "${chome:-$HOME/.codex}" 2>/dev/null)" = default ]; then
      # separated, the default home holds no credential (issue #4606): the proxy
      # picks the account — skipping one at its limit — and moves the session on
      # a usage-limit 429. A proxy older than #4606 still wants one: default.
      err=$(mktemp "${TMPDIR:-/tmp}/fsc-mint.XXXXXX")
      cred=$(bash "$PROXY" mint --provider codex --sid "$sid" ${wid:+--worker "$wid"} ${wkey:+--worker-key "$wkey"} --wrap "${FLEET_SESSION_WRAP:-$PPID}" 2>"$err"); prc=$?
      if [ -z "$cred" ] && grep -q -- '--account LABEL' "$err"; then
        account=default
        cred=$(bash "$PROXY" mint --account default --sid "$sid" ${wid:+--worker "$wid"} ${wkey:+--worker-key "$wkey"} --wrap "${FLEET_SESSION_WRAP:-$PPID}" 2>/dev/null); prc=$?
      else
        account=proxy
      fi
      rm -f "$err"
      [ -n "$cred" ] || die "the proxy would not mint a session credential" "$(down_rc "$prc")"
      rec_set "$sid" account "$account"
    else
      if [ -z "$account" ] && [ "$provider" = codex ] && [ -n "$chome" ]; then
        account=$(codex_label "$chome") || account=''
      fi
      [ -n "$account" ] || exit 4
      # --wrap: the session's wrapper — while it lives the proxy keeps this
      # credential good past its stamp (issue #1975: no mid-session expiry)
      cred=$(bash "$PROXY" mint --account "$account" --sid "$sid" ${wid:+--worker "$wid"} ${wkey:+--worker-key "$wkey"} --wrap "${FLEET_SESSION_WRAP:-$PPID}" 2>/dev/null); prc=$?
      [ -n "$cred" ] || die "the proxy would not mint a session credential for $account" "$(down_rc "$prc")"
      rec_set "$sid" account "$account"
    fi
    rec_set "$sid" route "$route"
    rec_set "$sid" provider "$provider"
    rec_set "$sid" wrap "${FLEET_SESSION_WRAP:-$PPID}"
    printf '%s\t%s\t%s\n' "$route" "$port" "$cred"
    ;;
  revoke)
    sid_ok "$sid" || die "revoke: --sid NAME" 2
    [ -e "$STATE/sessions/$sid" ] || [ -d "$STATE/codex-homes/$sid" ] || exit 0
    if [ -n "$(rec_get "$sid" account)" ]; then
      bash "$PROXY" revoke --sid "$sid" >/dev/null 2>&1 \
        || { mkdir -p "$STATE" && printf '%s\n' "$sid" >> "$STATE/revoked"; }   # down: the list it reads at start
    fi
    hid=$(rec_get "$sid" hub_id); [ -n "$hid" ] && hub_drop "$hid"
    [ -d "$STATE/codex-homes/$sid" ] && : > "$STATE/codex-homes/$sid/.revoked"
    rm -f "$STATE/sessions/$sid"
    ;;
  rebind)
    sid_ok "$sid" && [ -n "$account" ] || die "rebind: --sid NAME --account LABEL" 2
    [ "$(rec_get "$sid" provider)" = codex ] || ! separated \
      || die "rebind: this login's account is the credential proxy's to pick (separated, issue #2412)" 2
    case "$(rec_get "$sid" route)" in
      direct|relay) ;;
      central) die "rebind: $sid routes central — the cluster picks its account" ;;
      *) die "rebind: no live session $sid" ;;
    esac
    bash "$PROXY" rebind --sid "$sid" --account "$account" >/dev/null || exit 1
    rec_set "$sid" account "$account"
    ;;
  standing)
    case "$provider" in claude|codex) ;; *) die "standing: --provider claude|codex" 2 ;; esac
    rows=$(bash "$PROXY" standing --provider "$provider" 2>/dev/null) || exit 0
    printf '%s' "$rows" | FSC_PROVIDER="$provider" python3 -I -c '
import json, os, sys, time
try:
    rows = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
if not isinstance(rows, list) or not rows or any(r.get("usable") for r in rows):
    sys.exit(0)
def back(r):
    u = r.get("until") or 0
    return "back %s" % time.strftime("%m/%d %H:%M", time.localtime(u)) if u else "back: not said"
print("every %s account is out of quota — %s" % (os.environ["FSC_PROVIDER"].capitalize(),
      " · ".join("%s %s" % (r.get("acct"), back(r)) for r in rows)))
sys.exit(1)'
    ;;
  codex-home)
    sid_ok "$sid" && [ -d "$real" ] || die "codex-home: --sid NAME --real DIR" 2
    real=$(cd "$real" && pwd -P)
    d="$STATE/codex-homes/$sid"
    mkdir -p "$d" && chmod 700 "$STATE" "$STATE/codex-homes" 2>/dev/null
    # what Codex writes at the top of its home must land in the REAL one
    mkdir -p "$real/sessions" "$real/archived_sessions" "$real/log" 2>/dev/null
    [ -e "$real/history.jsonl" ] || : > "$real/history.jsonl" 2>/dev/null
    for e in "$real"/* "$real"/.[!.]*; do
      [ -e "$e" ] || [ -L "$e" ] || continue
      n="${e##*/}"
      case "$n" in auth.json|tmp|app-server-control|.fleet-real-home|.revoked) continue ;; esac
      [ -e "$d/$n" ] || [ -L "$d/$n" ] || ln -s "$e" "$d/$n"
    done
    if [ -L "$d/app-server-control" ]; then
      rm "$d/app-server-control" || exit 1
    fi
    mkdir -p "$d/app-server-control" && chmod 700 "$d/app-server-control" || exit 1
    printf '%s\n' "$real" > "$d/.fleet-real-home"
    # a week-dead session's dir goes (links only: rm never follows them)
    find "$STATE/codex-homes" -mindepth 2 -maxdepth 2 -name .revoked -mtime +7 2>/dev/null \
      | while IFS= read -r f; do rm -rf "${f%/.revoked}"; done
    printf '%s\n' "$d"
    ;;
  -h|--help|'')
    sed -n '2,/^set -uo pipefail/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
    [ -n "$cmd" ]; exit $?
    ;;
  *) die "unknown command $cmd (see --help)" 2 ;;
esac
