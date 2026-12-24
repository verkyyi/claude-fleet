#!/bin/bash
# fleet-connect-hostkey-selftest.sh — a new person's first `fleet connect`
# asks no host-key question (issue #2983): the hub lists each machine's sshd
# host keys beside its routes, and bin/fleet-connect.py writes them into
# ~/.ssh/fleet-known-hosts under the HostKeyAlias ssh checks (fleet-<alias>).
#
# Legs: write_known_hosts writes the machine's lines, replaces only its own,
# drops a malformed key and writes nothing when the hub listed none;
# ssh_command points UserKnownHostsFile at the file only then. Then against a
# REAL sshd (run as `sshd -i` from a ProxyCommand — no listening socket),
# with BatchMode so a question fails instead of waiting, judged by ssh's own
# -v words: no listed key → ssh's host-key refusal (what the newcomer was
# asked); the listed key → "is known and matches", no question; a different
# listed key → "HOST IDENTIFICATION HAS CHANGED", refused. The sshd legs skip where
# there is no /usr/sbin/sshd or it will not run unprivileged.
#
# Then stock ssh's stanza (bin/fleet-connect.py stable_stanza — what `fleet
# login` keeps in ~/.ssh/fleet-ssh-config for `ssh fleet-<machine>`): the ONE
# name a machine's own sshd is checked under (a pod behind the door:
# fleet-<alias>-pod, on every road) and the pins written for it; and, against
# the real sshd again, that the stanza's one identity opens both kinds of sshd
# the fleet has — registered keys only with three tries (entry / door / pod),
# and the hub's user CA only (a node's system sshd); last, the whole road with
# nothing swapped: stock ssh → the stanza's own ProxyCommand (--stdio) → TCP →
# the real sshd, authenticated.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fleet-connect-hostkey-selftest.XXXXXX") || exit 2
trap 'rm -rf "${WORK:?}"' EXIT INT TERM HUP
export HOME="$WORK/home"
mkdir -p "$HOME/.ssh"
export FLEET_KNOWN_HOSTS="$WORK/fleet-known-hosts"
unset FLEET_CERT

st_tally

for k in host other user; do ssh-keygen -q -t ed25519 -N '' -C "c-$k" -f "$WORK/$k" || exit 2; done
HOSTPUB=$(cut -d' ' -f1-2 "$WORK/host.pub")
OTHERPUB=$(cut -d' ' -f1-2 "$WORK/other.pub")

# ── 1 — the file and the command, as functions ──────────────────────────────
out=$(python3 - "$BIN/fleet-connect.py" "$HOSTPUB" "$OTHERPUB" <<'EOF'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("fc", sys.argv[1]); fc = importlib.util.module_from_spec(spec); spec.loader.exec_module(fc)
hk, other = sys.argv[2], sys.argv[3]
path = fc.known_hosts_path()
open(path, "w").write("fleet-m9 %s\nfleet-mac-a %s\n" % (other, other))
m = {"hostname": "mini", "alias": "mac-a", "host_keys": [hk, "ssh-ed25519 AAAA\nfleet-m9 x", "nope", 7]}
print(fc.write_known_hosts(m), open(path).read().replace("\n", "|"))
print(fc.write_known_hosts({"hostname": "mac-b"}), fc.write_known_hosts({"alias": "mac-b", "host_keys": []}))
route = {"kind": "direct", "name": "tailnet", "host": "127.0.0.1", "port": 22}
print(" ".join(fc.ssh_command(m, route, "alice", "", known_hosts=True)))
print(" ".join(fc.ssh_command(m, route, "alice", "")))
EOF
)
[ "$(sed -n 1p <<<"$out")" = "True fleet-m9 $OTHERPUB|fleet-mac-a $HOSTPUB|" ] \
  && st_ok_all "write_known_hosts: this machine's lines replaced, another's kept, a bad key dropped" \
  || st_miss "write_known_hosts: $(sed -n 1p <<<"$out")"
[ "$(sed -n 2p <<<"$out")" = "False False" ] && st_ok_all "write_known_hosts: no listed key → nothing written" \
  || st_miss "no keys: $(sed -n 2p <<<"$out")"
[[ "$(sed -n 3p <<<"$out")" == *"HostKeyAlias=fleet-mac-a "*"UserKnownHostsFile=$FLEET_KNOWN_HOSTS ~/.ssh/known_hosts"* ]] \
  && st_ok_all "ssh_command: the fleet's known_hosts first, then the person's own" || st_miss "ssh_command: $(sed -n 3p <<<"$out")"
[[ "$(sed -n 4p <<<"$out")" != *UserKnownHostsFile* ]] && st_ok_all "ssh_command: no keys → ssh's own known_hosts, as before" \
  || st_miss "ssh_command without keys: $(sed -n 4p <<<"$out")"

python3 - "$BIN/fleet-connect.py" "$HOSTPUB" "$OTHERPUB" <<'EOF' && st_ok_all "pod rebuild: refresh cached pins and automatic routes from hub, retain strict trust offline" || st_miss "pod rebuild cache refresh"
import copy, importlib.util, sys, time
from unittest.mock import patch
spec = importlib.util.spec_from_file_location("fc", sys.argv[1])
fc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fc)
new_key, old_key = sys.argv[2:]
hub = "https://hub.example"
old = {"hostname": "pod", "login": "alice", "host_keys": [old_key], "target_host_keys": [old_key], "relay": True,
       "routes": [{"name": "entry", "host": "door.example", "port": 22022, "jump": "fleet-jump", "target": "u-pod1.fleet-workers.svc.cluster.local"}]}
fresh = dict(old, host_keys=[new_key], target_host_keys=[new_key])
route = fc.route_rec(fc.route_rows(old, hub)[0])
cache = {"last": "pod", "machines": {"pod": {"hub": hub, "machine": old, "label": "pod", "login": "alice",
         "at": time.time(), "route": route, "routes": [route]}}}

def measure(rows, *arguments):
    for row in rows:
        row["ms"] = [1]
    return rows

for pin in ("entry", "relay", ""):
    for supplied in (True, False):
        info = {"machines": [fresh]}
        with patch.object(fc, "load_cache", return_value=copy.deepcopy(cache)), patch.object(fc, "save_cache"), \
             patch.object(fc, "pin_for", return_value=pin), patch.object(fc, "fetch_routes", return_value=info) as fetch, \
             patch.object(fc, "measure", side_effect=measure), patch.object(fc, "run_ssh", return_value=0) as run:
            assert fc.connect("pod", hub, "", False, False, False, [], info=info if supplied else None) == 0
            chosen, selected = run.call_args.args[:2]
            assert chosen["host_keys"] == [new_key], (pin, supplied, chosen)
            if selected["name"] == "entry":
                assert selected["target_host_keys"] == [new_key]
            assert fetch.call_count == (0 if supplied else 1)

with patch.object(fc, "load_cache", return_value=copy.deepcopy(cache)), patch.object(fc, "pin_for", return_value="entry"), \
     patch.object(fc, "fetch_routes", side_effect=OSError("offline")), patch.object(fc, "run_ssh", return_value=0) as run:
    fc.connect("pod", hub, "", False, False, False, [])
    chosen, selected = run.call_args.args[:2]
    assert chosen["host_keys"] == [old_key]
    assert selected["target_host_keys"] == [old_key]
EOF

# ── 1b — ssh ended 255 on a direct route: was it the key? (T743) ──────────────
python3 - "$BIN/fleet-connect.py" "$HOSTPUB" "$OTHERPUB" > "$WORK/1b.out" 2>&1 <<'EOF2'
import importlib.util, io, sys
from unittest.mock import patch
spec = importlib.util.spec_from_file_location("fc", sys.argv[1]); fc = importlib.util.module_from_spec(spec); spec.loader.exec_module(fc)
new, old = sys.argv[2], sys.argv[3]
route = {"kind": "direct", "name": "entry", "host": "203.0.113.7", "port": 22022}
def run(scan, hub_keys, rcs):
    m = {"hostname": "mini", "alias": "mac-a", "host_keys": [old]}
    err = io.StringIO()
    with patch.object(fc, "fleet_clientlog", object()), patch.object(fc, "clog"), \
         patch.object(fc, "scan_host_keys", return_value=scan), \
         patch.object(fc, "fetch_routes", return_value={"machines": [dict(m, host_keys=hub_keys)]}), \
         patch.object(fc, "run_logged", side_effect=list(rcs)) as rl, patch.object(sys, "stderr", err):
        rc = fc.run_ssh(m, route, "alice", "https://hub.example", False, [])
    return rc, rl.call_count, err.getvalue(), "".join(l for l in open(fc.known_hosts_path()) if l.startswith("fleet-mac-a "))
# the hub's fresh word names the answering key: rewritten, one retry, a grey line
rc, n, err, kh = run([new], [new], [255, 0])
assert (rc, n) == (0, 2) and "已按 hub 更新" in err and new in kh and old not in kh, (rc, n, err, kh)
# the answering key is nobody fleet knows: stop, words, no retry
rc, n, err, kh = run([new], [old], [255, 0])
assert (rc, n) == (255, 1) and "停下了：203.0.113.7:22022 给出的钥匙不是 fleet 记的 mac-a" in err \
    and fc.key_fp(new) in err and fc.key_fp(old) in err, (rc, n, err)
# the listed key answers: not a key problem, ssh's own 255 stands
rc, n, err, kh = run([old], [old], [255, 0])
assert (rc, n, err) == (255, 1, ""), (rc, n, err)
# nothing answers the scan, or the check is off: left to ssh
rc, n, err, kh = run([], [new], [255, 0])
assert (rc, n, err) == (255, 1, ""), (rc, n, err)
print("ok")
EOF2
[ "$(tail -1 "$WORK/1b.out")" = ok ] \
  && st_ok_all "ssh 255 on a direct route: hub names the new key → rewritten + one retry; nobody's key → stopped with both fingerprints; a listed key / no answer → ssh's own" \
  || st_miss "host-key diagnosis: $(tail -5 "$WORK/1b.out")"

# ── 2 — a real sshd ─────────────────────────────────────────────────────────
SSHD=/usr/sbin/sshd
if [ ! -x "$SSHD" ] || ! command -v ssh >/dev/null 2>&1; then
  echo "skip real sshd legs: no $SSHD / ssh"
else
  cp "$WORK/user.pub" "$WORK/authorized_keys"
  cat > "$WORK/sshd_config" <<EOF
HostKey $WORK/host
PidFile $WORK/pid
StrictModes no
UsePAM no
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
AuthorizedKeysFile $WORK/authorized_keys
EOF
  if ! "$SSHD" -t -f "$WORK/sshd_config" >"$WORK/sshd-t" 2>&1; then
    echo "skip real sshd legs: this sshd will not run unprivileged here: $(head -1 "$WORK/sshd-t")"
  else
    # try <keys…>: fleet connect's own ssh command for mac-a, run for real
    try() {
      python3 - "$BIN/fleet-connect.py" "$WORK" "$(id -un)" "$@" <<'EOF'
import importlib.util, os, subprocess, sys
spec = importlib.util.spec_from_file_location("fc", sys.argv[1]); fc = importlib.util.module_from_spec(spec); spec.loader.exec_module(fc)
w, me, keys = sys.argv[2], sys.argv[3], sys.argv[4:]
m = {"hostname": "selftest-2983", "alias": "selftest-2983", "host_keys": keys}
try:
    os.unlink(fc.known_hosts_path())
except OSError:
    pass
route = {"kind": "direct", "name": "tailnet", "host": "127.0.0.1", "port": 22}
opts = ["BatchMode=yes", "GlobalKnownHostsFile=/dev/null", "IdentitiesOnly=yes", "IdentityFile=" + w + "/user",
        "ProxyCommand=/usr/sbin/sshd -i -f " + w + "/sshd_config"]
# a person's own known_hosts only where the fleet's is not given (no keys)
if not keys:
    opts.append("UserKnownHostsFile=" + w + "/empty")
cmd = fc.ssh_command(m, route, me, "", opts, known_hosts=fc.write_known_hosts(m))
cmd = cmd[:1] + ["-F", "/dev/null", "-v"] + cmd[1:] + ["true"]
p = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30)
e = p.stderr
# ssh's own words: the key matched what it knows; it refused; it would have asked
print("matched" if "is known and matches" in e else "-",
      "refused" if "Host key verification failed" in e else "-",
      "asked" if "authenticity of host" in e else "-",
      "changed" if "HOST IDENTIFICATION HAS CHANGED" in e else "-")
EOF
    }
    r=$(try)
    [ "$r" = "- refused - -" ] && st_ok_all "sshd: no listed key → ssh's host-key refusal (the newcomer's question)" || st_miss "no key: $r"
    r=$(try "$HOSTPUB")
    [ "$r" = "matched - - -" ] && st_ok_all "sshd: the hub's key → matched on the first connection, no question" || st_miss "listed key: $r"
    r=$(try "$OTHERPUB")
    [ "$r" = "- refused - changed" ] && st_ok_all "sshd: a key the hub did not list → still refused" || st_miss "changed key: $r"
    # T743: the sshd shows a certificate signed by the hub's host CA — known with
    # NO key listed (its key could be any), refused for another name / another CA
    ssh-keygen -q -t ed25519 -N '' -C host-ca -f "$WORK/hostca" && ssh-keygen -q -t ed25519 -N '' -C ca2 -f "$WORK/ca2" || exit 2
    ssh-keygen -q -s "$WORK/hostca" -h -I host:selftest -n fleet-selftest-2983 -V -5m:+1d "$WORK/host.pub" 2>/dev/null || exit 2
    awk -v c="HostCertificate $WORK/host-cert.pub" '{print} /^HostKey /{print c}' "$WORK/sshd_config" > "$WORK/sshd_config.cert"
    tryca() {   # tryca <CA .pub> [alias]
      python3 - "$BIN/fleet-connect.py" "$WORK" "$(id -un)" "$(cut -d' ' -f1-2 "$1")" "${2:-selftest-2983}" <<'EOF2'
import importlib.util, os, subprocess, sys
spec = importlib.util.spec_from_file_location("fc", sys.argv[1]); fc = importlib.util.module_from_spec(spec); spec.loader.exec_module(fc)
w, me, ca, alias = sys.argv[2:6]
m = {"hostname": alias, "alias": alias, "host_ca": [ca]}
try:
    os.unlink(fc.known_hosts_path())
except OSError:
    pass
route = {"kind": "direct", "name": "entry", "host": "127.0.0.1", "port": 22}
opts = ["BatchMode=yes", "GlobalKnownHostsFile=/dev/null", "IdentitiesOnly=yes", "IdentityFile=" + w + "/user",
        "ProxyCommand=/usr/sbin/sshd -i -f " + w + "/sshd_config.cert"]
cmd = fc.ssh_command(m, route, me, "", opts, known_hosts=fc.write_known_hosts(m))
cmd = cmd[:1] + ["-F", "/dev/null", "-v"] + cmd[1:] + ["true"]
p = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30)
e = p.stderr
print("ok" if "matches the ED25519-CERT host certificate" in e else "-", "refused" if "Host key verification failed" in e else "-",
      "asked" if "authenticity of host" in e else "-")
EOF2
    }
    r=$(tryca "$WORK/hostca.pub")
    [ "$r" = "ok - -" ] && st_ok_all "sshd: a certificate from the hub's host CA → known with no key listed, no question" || st_miss "host CA: $r"
    r=$(tryca "$WORK/ca2.pub")
    [ "$r" = "- refused -" ] && st_ok_all "sshd: another CA → refused" || st_miss "another CA: $r"
    r=$(tryca "$WORK/hostca.pub" other-machine)
    [ "${r#* }" = "refused -" ] && st_ok_all "sshd: the certificate under another machine's name → refused" || st_miss "another name: $r"
  fi
fi

# ── 3 — stock ssh's stanza: one identity for every sshd of the fleet, and the
#        ONE host-key name a machine is checked under ──────────────────────────
# stable_stanza (what `fleet login` keeps in ~/.ssh/fleet-ssh-config) must open
# a node's system sshd (the certificate) AND an entry / door / pod sshd (the
# device key alone, MaxAuthTries 3) with the same lines.
out=$(FLEET_CERT="$WORK/idkey" python3 - "$BIN/fleet-connect.py" "$HOSTPUB" "$OTHERPUB" <<'EOF3'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("fc", sys.argv[1]); fc = importlib.util.module_from_spec(spec); spec.loader.exec_module(fc)
own, door = sys.argv[2], sys.argv[3]
try:
    os.unlink(fc.known_hosts_path())
except OSError:
    pass
jr = {"name": "entry", "host": "203.0.113.10", "port": 22022, "jump": "fleet-jump",
      "target": "u-aaaa1.fleet-workers.svc.cluster.local", "target_port": 22}
node = {"hostname": "mini", "alias": "mac-a", "host_keys": [own], "routes": [{"name": "lan", "host": "192.0.2.5"}]}
pod = {"hostname": "u-aaaa1", "alias": "pod-a", "host_keys": [door], "target_host_keys": [own], "routes": [jr]}
# a pod's own key keeps its own name on every road; a machine with no jump (or a
# malformed one: the door's per-login road) is checked under fleet-<alias>
print(fc.host_key_alias(node), fc.host_key_alias(pod), fc.host_key_alias(dict(pod, routes=[dict(jr, target="evil.example.com")])),
      fc.host_key_alias(dict(pod, target_host_keys=[])))
fc.pin_host_keys(node); fc.pin_host_keys(pod)
print("|".join(sorted(open(fc.known_hosts_path()).read().splitlines())).replace(own, "OWN").replace(door, "DOOR"))
s = fc.stable_stanza(pod, {"login": "alice"})
print("Host fleet-pod-a pod-a" in s, "HostKeyAlias fleet-pod-a-pod" in s, "IdentitiesOnly yes" in s, "svc.cluster.local" in s,
      fc.stable_stanza({"alias": "bad name", "routes": []}, {}) == "", "  User " in fc.stable_stanza(dict(node, login="x y"), {}),
      fc.match_machines({"machines": [{"hostname": 'a",b c', "alias": "ok"}, {"hostname": "h.example", "alias": "bad name"}]}) == [("ok", "ok")])
EOF3
)
[ "$(sed -n 1p <<<"$out")" = "fleet-mac-a fleet-pod-a-pod fleet-pod-a fleet-pod-a" ] \
  && st_ok_all "host_key_alias: fleet-<alias>; a pod behind the door fleet-<alias>-pod; no well-formed jump → the door's name" \
  || st_miss "host_key_alias: $(sed -n 1p <<<"$out")"
[ "$(sed -n 2p <<<"$out")" = "fleet-mac-a OWN|fleet-pod-a DOOR|fleet-pod-a-pod OWN" ] \
  && st_ok_all "pin_host_keys: the machine's keys, and for a pod the door's under fleet-<pod>, its own under fleet-<pod>-pod" \
  || st_miss "pin_host_keys: $(sed -n 2p <<<"$out")"
[ "$(sed -n 3p <<<"$out")" = "True True True False True False True" ] \
  && st_ok_all "stable_stanza: the pod's own host-key name, no cluster address; a name or login unfit for ssh_config is never written — nor on the renewal Match" \
  || st_miss "stable_stanza: $(sed -n 3p <<<"$out")"

if [ ! -x "$SSHD" ] || ! command -v ssh >/dev/null 2>&1 || ! "$SSHD" -t -f "$WORK/sshd_config" >/dev/null 2>&1; then
  echo "skip the stanza's real sshd legs: no sshd that runs unprivileged here"
else
  ME=$(id -un)
  ssh-keygen -q -t ed25519 -N '' -C device -f "$WORK/idkey" && ssh-keygen -q -t ed25519 -N '' -C user-ca -f "$WORK/userca" || exit 2
  ssh-keygen -q -s "$WORK/userca" -I gh:selftest -n "$ME" -V -5m:+1h "$WORK/idkey.pub" 2>/dev/null || exit 2
  # the entry / door / pod kind: registered keys only, three tries
  { grep -v '^AuthorizedKeysFile' "$WORK/sshd_config"; echo "AuthorizedKeysFile $WORK/idkey.pub"; echo "MaxAuthTries 3"; } > "$WORK/sshd_config.keys"
  sed 's/^MaxAuthTries 3$/MaxAuthTries 1/' "$WORK/sshd_config.keys" > "$WORK/sshd_config.keys1"
  # a node's system sshd: the hub's user CA, no key of this device registered
  { grep -v '^AuthorizedKeysFile' "$WORK/sshd_config"; echo "AuthorizedKeysFile none"; echo "TrustedUserCAKeys $WORK/userca.pub"; } > "$WORK/sshd_config.ca"
  # FLEET_CERT: the stanza then names the key by its path here — ssh reads `~`
  # from the password database, never from $HOME
  FLEET_CERT="$WORK/idkey" python3 - "$BIN/fleet-connect.py" "$ME" "$HOSTPUB" > "$WORK/stanza.conf" <<'EOF4'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("fc", sys.argv[1]); fc = importlib.util.module_from_spec(spec); spec.loader.exec_module(fc)
m = {"hostname": "selftest-stdio", "alias": "selftest-stdio", "login": sys.argv[2], "host_keys": [sys.argv[3]], "routes": [{"name": "lan", "host": "127.0.0.1"}]}
fc.pin_host_keys(m)
sys.stdout.write(fc.stable_stanza(m, {}))
EOF4
  # stanza <sshd_config>: stock ssh on the stanza alone — only the transport
  # (--stdio) and the person's own known_hosts are swapped on the command line.
  # Judged by ssh's own -v words, as above: an unprivileged `sshd -i` cannot
  # always open the session after it (macOS: no audit session), so not by exit.
  stanza() {
    ssh -F "$WORK/stanza.conf" -v -o BatchMode=yes -o GlobalKnownHostsFile=/dev/null -o "UserKnownHostsFile=$FLEET_KNOWN_HOSTS" \
        -o "ProxyCommand=$SSHD -i -f $1" fleet-selftest-stdio true </dev/null >"$WORK/stanza.out" 2>"$WORK/stanza.err"
    echo "in=$(grep -c '^Authenticated to fleet-selftest-stdio .* using "publickey"' "$WORK/stanza.err") offers=$(grep -c 'Offering public key' "$WORK/stanza.err") known=$(grep -c 'is known and matches' "$WORK/stanza.err")"
  }
  r=$(stanza "$WORK/sshd_config.keys")
  [ "$r" = "in=1 offers=2 known=1" ] && grep -q 'Offering public key:.*ED25519-CERT' "$WORK/stanza.err" \
    && st_ok_all "stanza vs a keys-only sshd (entry / door / pod, MaxAuthTries 3): the certificate, then the device key — in on try 2, host key pinned, no question" \
    || st_miss "stanza, keys-only sshd: $r $(grep -i 'offering\|authenticat\|too many\|denied' "$WORK/stanza.err" | tail -5)"
  r=$(stanza "$WORK/sshd_config.ca")
  [ "$r" = "in=1 offers=1 known=1" ] \
    && st_ok_all "stanza vs a certificate-only sshd (a node's system sshd): the same lines, in on the certificate" \
    || st_miss "stanza, CA sshd: $r $(grep -i 'offering\|authenticat\|too many\|denied' "$WORK/stanza.err" | tail -5)"
  r=$(stanza "$WORK/sshd_config.keys1")
  [ "${r%% *}" = "in=0" ] \
    && st_ok_all "control: one try allowed ⇒ refused — the certificate does spend a try, and the entry's three leave room for it" \
    || st_miss "control MaxAuthTries 1: $r"

  # The whole road, nothing swapped: stock ssh reads the stanza, runs ITS
  # ProxyCommand (fleet-connect.py --stdio — no hub here, so the route is the
  # file's own block), and the ssh protocol goes through that carrier to the
  # sshd behind a TCP port (one `sshd -i` a connection).
  python3 - "$WORK" "$SSHD" <<'EOF5' &
import os, socket, subprocess, sys
w, sshd = sys.argv[1], sys.argv[2]
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 0)); s.listen(8)
open(w + "/bridge.tmp", "w").write(str(s.getsockname()[1])); os.rename(w + "/bridge.tmp", w + "/bridge.port")
s.settimeout(60)
try:
    while True:
        c, _ = s.accept()
        subprocess.Popen([sshd, "-i", "-f", w + "/sshd_config.keys"], stdin=c, stdout=c, stderr=subprocess.DEVNULL)
        c.close()
except Exception:
    pass
EOF5
  BRIDGE=$!
  for _ in $(seq 1 50); do [ -s "$WORK/bridge.port" ] && break; sleep 0.1; done
  { cat "$WORK/stanza.conf"; printf '\nHost fleet-selftest-stdio-lan\n  HostName 127.0.0.1\n  Port %s\n' "$(cat "$WORK/bridge.port" 2>/dev/null)"; } > "$HOME/.ssh/fleet-ssh-config"
  env -u FLEET_HUB_URL -u FLEET_HUB_TOKEN FLEET_CERT="$WORK/idkey" FLEET_CONF_DIR="$WORK/conf" XDG_CONFIG_HOME="$WORK/xdg" \
      XDG_CACHE_HOME="$WORK/cache" FLEET_CLIENT_LOG=0 FLEET_CONNECT_PROBES=1 \
      ssh -F "$HOME/.ssh/fleet-ssh-config" -v -o BatchMode=yes -o GlobalKnownHostsFile=/dev/null -o "UserKnownHostsFile=$FLEET_KNOWN_HOSTS" \
      fleet-selftest-stdio true </dev/null >"$WORK/e2e.out" 2>"$WORK/e2e.err"
  kill "$BRIDGE" 2>/dev/null; wait "$BRIDGE" 2>/dev/null
  if grep -q 'Executing proxy command: .*fleet-connect.py --stdio selftest-stdio' "$WORK/e2e.err" \
     && grep -q 'is known and matches' "$WORK/e2e.err" \
     && grep -q '^Authenticated to fleet-selftest-stdio (via proxy) using "publickey"' "$WORK/e2e.err"; then
    st_ok_all "stock ssh end to end: the stanza's own ProxyCommand (--stdio) carries the ssh protocol to a real sshd — host key known, authenticated"
  else st_miss "stock ssh through --stdio: $(grep -i 'proxy command\|known\|authenticat\|fleet connect\|denied\|closed' "$WORK/e2e.err" | tail -6)"; fi
fi

st_done
