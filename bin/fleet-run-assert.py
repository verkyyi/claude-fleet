#!/usr/bin/env python3
"""fleet-run-assert.py — the worker assertion of a session started OUTSIDE any
fleet session, in this computer's client fleet (issue #2136).

A fleet session's launcher hands it a credential of its own (FLEET_WORKER_CRED)
and `fleet-mcp.py --cred assert` signs from that. A shell outside any session
has none: `fleet run claude|codex` (bin/fleet-run.sh) and a person's own
`claude` / `codex` typed at a managed login's shell (bin/fleet-pool-run.sh) ask
here, and hand the answer to `fleet-session-cred.sh mint` as FLEET_WORKER_ASSERT
— what the central route borrows the session's hub pass with.

    python3 -I fleet-run-assert.py [--conf DIR] [--as NAME] [--worker WORKER_ID]
        → stdout, one line: fwa1.<claims>.<signature>, good for five minutes
          (the hub reads it once, at the pass's issue)
        exit 0 · 1 no key to sign with — one sentence on stderr, «NAME: …»
        (NAME: the caller's own, default `fleet run`) · 2 usage

  --conf DIR   the fleet conf dir (default $FLEET_CONF_DIR, else
               ${XDG_CONFIG_HOME:-~/.config}/claude-fleet)
  --worker WORKER_ID
               `<fleet uuid>/<fleet id>`, both UUIDs: the assertion names THAT
               worker in place of a new one in the client fleet — a shell that
               reopens one of this login's own fleet sessions (`codex fork <id>`,
               bin/fleet-pool-origin.py) is a new opening of that session's
               worker, so the hub finds what it recorded under it (Codex
               continuation affinity is kept per worker). The key is the same;
               the hub takes it only for a fleet registered to this node
               (404 otherwise) and fixes the person from the node, as for the
               session's own assertion. Anything else is exit 2.

The key is the sha256 of this computer's node token: node.env, read here and
never exported (#1491). On a login whose credentials are separated
(credsep.json, issue #1971) node.env is the role account's store, not this
login's to read — the proxy that holds the token hands over its hash alone
(`fleet-cred-proxy.sh node-hash` beside this file, 15 s at most; fleet-mcp.py's
node_token_hash asks the same way). A readable node.env never asks the proxy.
Without --worker the assertion names the computer's client fleet,
uuid5(NAMESPACE_URL, "fleet-client:" + hash) — the hub's fleetid.ClientFleetID
— and a fleet id made here.

Neither the token nor its hash leaves this process; the assertion goes to
stdout only. A caller keeps it in a shell variable and gives it to mint through
the environment — never an argv, a file or a log (共同约定 3).
"""
import base64, hashlib, hmac, json, os, re, socket, subprocess, sys, time, uuid

UUID = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
conf, who, worker = "", "fleet run", None
args = sys.argv[1:]
while args:
    opt = args.pop(0)
    if opt == "--conf" and args:
        conf = args.pop(0)
    elif opt == "--as" and args:
        who = args.pop(0)
    elif opt == "--worker" and args and re.fullmatch(UUID + "/" + UUID, args[0]):
        worker = args.pop(0)
    else:
        sys.stderr.write("usage: fleet-run-assert.py [--conf DIR] [--as NAME] [--worker <fleet uuid>/<fleet id>]\n")
        sys.exit(2)
if not conf:
    conf = os.environ.get("FLEET_CONF_DIR") or os.path.join(
        os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.environ.get("HOME", ""), ".config"), "claude-fleet")
# the scripts beside this file, as the caller's own $BIN names them (a link is not followed)
bindir = os.path.dirname(os.path.abspath(sys.argv[0]))

ne = {}
try:
    for line in open(os.path.join(conf, "node.env")):
        line = line.strip()
        if line.startswith("export "):
            line = line[7:]
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            ne[k.strip()] = v.strip().strip('"').strip("'")
except OSError:
    pass
tok = ne.get("CCQUOTA_TOKEN", "")
h = hashlib.sha256(tok.encode()).hexdigest() if tok else ""
if not h and os.path.exists(os.path.join(conf, "credsep.json")):
    # separated (issue #1971): node.env is in the role account's store, not this
    # login's to read — the proxy that holds the token hands over its hash alone
    # (fleet-mcp.py node_token_hash asks the same way)
    try:
        r = subprocess.run(["bash", os.path.join(bindir, "fleet-cred-proxy.sh"), "node-hash"],
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           text=True, timeout=15)
        h = r.stdout.strip() if r.returncode == 0 else ""
    except (OSError, subprocess.SubprocessError):
        h = ""
    if not re.fullmatch(r"[0-9a-f]{64}", h):
        sys.exit(who + ": this login's credentials are separated and its credential proxy did not hand over"
                 " the node token's hash — is this computer a node, and its proxy up? (fleet cred-proxy doctor)")
if not h:
    sys.exit(who + ": this computer has no node token (node.env) — run `fleet login` (or `fleet node join`) first")
if worker:
    fleet, fid = worker.split("/")
else:
    fleet, fid = str(uuid.uuid5(uuid.NAMESPACE_URL, "fleet-client:" + h)), str(uuid.uuid4())
now = int(time.time())
b64 = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=").decode()
body = {"v": 1, "worker_id": fleet + "/" + fid, "fleet_uuid": fleet, "fid": fid, "key": "",
        "repo": "", "issue": "", "origin": "", "node": socket.gethostname().split(".", 1)[0],
        "iat": now, "exp": now + 300}
head = "fwa1." + b64(json.dumps(body, sort_keys=True, separators=(",", ":")).encode())
print(head + "." + b64(hmac.new(h.encode(), head.encode(), hashlib.sha256).digest()))
