#!/usr/bin/env python3
"""fleet-login.py — `fleet login`: one click in the browser, a 12-hour SSH certificate.

    fleet login [--hub URL] [--invert] [--no-include] [--qr]
    fleet login renew [--hub URL] [--quiet] [--if-under SECS] [--on-use WHY]
    fleet login keep [--hub URL] [--quiet]       a managed login's ops keep-alive
    fleet login status
    fleet login check
    fleet login hub [--hub URL]                  print the hub URL it would use
    fleet login node --out FILE [--hub URL] [--invert]
    fleet login node-pass --out FILE [--hub URL] [--quiet]

`bin/fleet` dispatches `fleet login` here. Logging in (claude-fleet#1412) is the device-code flow against the fleet hub
(tokenledger, CCQUOTA_FLEET=1):

  1. makes ~/.ssh/fleet-cert (ed25519, no passphrase) if it is not there —
     the private key never leaves this computer;
  2. POSTs the public half to <hub>/v1/fleet/login/start; with a screen here
     (claude-fleet#2262: macOS in a GUI login, Linux with $DISPLAY, not over
     ssh; FLEET_LOGIN_BROWSER=1/0 decides outright) it opens the returned
     confirmation page in this computer's browser (`open` / `xdg-open`) —
     otherwise, with --qr, when the browser will not open, or on `q` while
     waiting, it draws the QR code here;
  3. you sign in on that page (WeChat, mail or GitHub) (or scan the QR with a phone) and
     click 「确认签发」; the page then says 已登录，可以回到终端. The wait says
     what it is waiting for every FLEET_LOGIN_NUDGE_SECS (15) and stops after
     FLEET_LOGIN_TIMEOUT_SECS (120) with why — never a silent wait;
  4. polls <hub>/v1/fleet/login/poll and writes
        ~/.ssh/fleet-cert-cert.pub   the certificate (12 hours)
        ~/.ssh/fleet-ssh-config      Host blocks for your machines
     and, once, appends to ~/.ssh/config (after everything already there,
     so your own entries keep winning):
        Match all
        Include ~/.ssh/fleet-ssh-config

~/.ssh/fleet-ssh-config is three parts, and this file is the only one that
writes it: the renewal `Match` (use_section); ONE stanza a machine between
STANZAS_BEGIN / STANZAS_END — `Host fleet-<alias> <alias>` whose ProxyCommand
is `fleet-connect.py --stdio <alias>`, so stock `ssh fleet-<alias>` takes the
route `fleet connect` would, chosen when it connects; and the hub's own text,
one `Host fleet-<alias>-<route>` a route, with every name a stanza answers to
taken off its Host lines (unshadow) — a name bound to ONE address is right on
one network only. The stanzas' text is fleet-connect.py's (stable_stanzas: it
knows the routes, the logins and the host keys); a login or a renewal asks it
for them once the certificate is written (refresh_stanzas — the hub silent,
the stanzas the file already had stay), and fleet-connect.py calls
rewrite_snippet when a route list it fetched names other machines. No routes
door on the hub, or no fleet-connect.py beside this file: the file is as it
always was, the hub's first route under the bare alias.

That scan also REGISTERS this computer as a device (claude-fleet#1470): from
then on `renew` gets the next 12-hour certificate without a scan — it signs a
timestamp with the device key (ssh-keygen -Y sign) and POSTs it to
<hub>/v1/fleet/login/renew; the hub checks the signature against the key it
registered, that the device is not revoked and was used inside the last seven
days, and signs again. `fleet` (no argument) runs this for you before every
connection, so a scan is needed only after seven idle days or a revocation.

A renewal signs the SAME identity the device was registered under, so a hub
whose roster no longer names it (claude-fleet#2112: the 2026-10-04 move from the
old person:<name> ids to gh:<id>) renews happily and then refuses the new
certificate everywhere with 401 「its key id names no one this hub knows」.
So a 200 is checked once — the new certificate signs a `get` on the client
lease (POST /v1/fleet/client) — and that refusal (or 「not signed by this hub」)
is exit 3: scan again, not a renewal. A hub without the lease door, or one out
of reach for the check, leaves the renewal as it was. `--if-under SECS` renews
only when the certificate has less than SECS left (exit 0, nothing asked,
otherwise — and when there is no certificate at all).

A certificate is renewed only when it is about to be USED (claude-fleet#3701):
`--on-use WHY` is `--if-under` at FLEET_RENEW_BELOW_SECS (20% of 12 hours,
8640) and says why — `connect` (`fleet`, fleet-connect.py), `hub` (the client
keeper, just before it reads the hub), `ssh` (the `Match exec` this writes into
~/.ssh/fleet-ssh-config, run by ssh before it reaches a fleet machine). It
prints `left <secs>` (`left none`: no certificate) on stdout once done. Every
renewal it ASKS for is one login.log line with `why=<WHY>`, and its result is
`<conf>/cert-renew.last` (`<epoch> <rc> <why>`) for the doctor's cert row —
nothing renews on a timer — but for one kind of login.

`keep` is that exception (claude-fleet#4594): a login a managed node's daemon
took over (`account adopt`, fleet_managed.py) is the ops service's to maintain,
and nobody may be asked to run `fleet login` for it. Nothing else uses such a
login's certificate, so on-use renewal alone let it run out and, seven idle
days later, the device registration too. Its diskguard tick — an account task
the node daemon runs demoted to the login — calls `keep`, which renews by the
device key when the certificate is under the margin (or missing), or when the
last renewal is older than FLEET_KEEP_DEVICE_SECS (172800, two days: well inside
the hub's seven), with why=keep. On any other login it does nothing (`keep: not
managed`, exit 0). Exit 0 renewed or fresh · 3 the device key cannot renew (an
ops matter — the tick raises one breakage alert; the person is never asked) ·
1 transient (hub out of reach). One line on stdout: `keep: <what>`.

`node` is the scan half of `fleet node join` (claude-fleet#1627): the same key,
start, QR, page and poll, with purpose=node — the page reads 「把 <机器名> 加为
节点」, and the confirmation returns this machine's node pass beside the
certificate. The pass (the hub's NodeJoinResponse JSON, a credential) goes to
FILE (0600) for fleet-node-join.sh --joined; it is never printed.

`node-pass` is 登录即登记 (claude-fleet#2212): no scan. A computer this login
already registered (the scan above) signs a timestamp with its device key and
POSTs it to <hub>/v1/fleet/login/node; the hub answers the device's node pass —
enrolled the first time as an untrusted, coordinate-only node, the same node
with a fresh token after (never a second one). The pass goes to FILE (0600),
for fleet-node-join.sh --joined, never printed. Exit 0 written · 3 this device
must scan (`fleet login`) first · 4 the hub offers no such door (an older hub)
or refuses this name (a machine it trusts already has it) — scan instead with
`fleet node join` · 1 anything else.

`check` prints the certificate's state (valid <seconds left> · expired · none)
and exits 0 only while it is valid. `status` is `ssh-keygen -L` on it.

The hub URL is remembered in ~/.config/claude-fleet/hub.json ({"url": …}, any
other key in it kept — `fleet connect` reads the same file), or set
FLEET_HUB_URL. Those paths are fixed: `fleet connect` (C7) reads them.

Exit: 0 certificate written · 1 refused/expired/denied (renew: the hub could
not be reached, or any other error) · 2 usage/config · 3 (renew only) this
device must scan again — not registered, revoked, or idle too long.
"""
import getpass
import json
import os
import re
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

try:  # the ONE TLS context for the hub: every CA source this computer has (claude-fleet#2878)
    import fleet_tls
    fleet_tls.install()
except ImportError:
    fleet_tls = None
try:  # is this login one the managed node's ops service maintains (claude-fleet#4594)
    import fleet_managed
except ImportError:
    fleet_managed = None
try:  # the client's own record: login.log (claude-fleet#2896, docs/dev/CLIENT-LOGS.md)
    import fleet_clientlog
except ImportError:
    fleet_clientlog = None

HOME = os.path.expanduser("~")
SSH_DIR = os.path.join(HOME, ".ssh")
KEY = os.path.join(SSH_DIR, "fleet-cert")
CERT = KEY + "-cert.pub"
WHO_FILE = KEY + "-who"   # <key id>\t<GitHub login>, from the hub's answer (#2577)
SSH_CONFIG_SNIPPET = os.path.join(SSH_DIR, "fleet-ssh-config")
SSH_CONFIG = os.path.join(SSH_DIR, "config")
# What a use renews below (claude-fleet#3701): 20% of the 12-hour certificate.
RENEW_BELOW_DEFAULT = 8640
HUB_FILE = os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.join(HOME, ".config"), "claude-fleet", "hub.json")


def _inside(path, root):
    path, root = os.path.realpath(path), os.path.realpath(root)
    return path == root or path.startswith(root.rstrip(os.sep) + os.sep)


def conf_dir_env():
    """FLEET_CONF_DIR, unless it was carried into a sandbox (claude-fleet#2262):
    HOME moved off this account's own home while FLEET_CONF_DIR still points
    into the real one — a session's environment under a hand-made sandbox. A
    login there would write the sandbox's hub address into the machine's real
    fleet.conf (2026-10-07: mac-b lost its hub that way). Such a value is dropped
    — for this process and every script it runs — and the sandbox's own
    ~/.config/claude-fleet is used."""
    d = os.environ.get("FLEET_CONF_DIR", "")
    if not d:
        return ""
    real = os.environ.get("FLEET_LOGIN_REAL_HOME", "")   # the BREAK-IT drill's seam, never a setting
    if not real:
        try:
            import pwd
            real = pwd.getpwuid(os.getuid()).pw_dir
        except (ImportError, KeyError):
            return d
    if not _inside(HOME, real) and _inside(d, real) and not _inside(d, HOME):
        os.environ.pop("FLEET_CONF_DIR", None)
        print("fleet login: FLEET_CONF_DIR (%s) belongs to %s, not this HOME — using %s"
              % (d, real, os.path.dirname(HUB_FILE)), file=sys.stderr)
        return ""
    return d


# The machine's ONE config file (issue #1623): the hub address lives there.
MACHINE_CONF = os.path.join(conf_dir_env() or os.path.dirname(HUB_FILE), "fleet.conf")
# A node's machine-to-machine ssh (claude-fleet#1719): the node pass lives in
# node.env; the peer key, the certificates and the machine list under peer/.
CONF_DIR = os.environ.get("FLEET_CONF_DIR") or os.path.dirname(HUB_FILE)
NODE_ENV = os.path.join(CONF_DIR, "node.env")
PEER_DIR = os.path.join(CONF_DIR, "peer")
MACHINES_FILE = os.path.join(PEER_DIR, "machines")
PEER_CERT_SH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fleet-peer-cert.sh")
STANZAS_BEGIN = "# >>> ssh fleet-<machine>: one stanza a machine >>>"
STANZAS_END = "# <<< ssh fleet-<machine> <<<"
STANZAS_NOTE = ("# `ssh fleet-<machine>` (scp, rsync, an editor's remote too) runs fleet-connect.py\n"
                "# --stdio, which takes the route `fleet connect` would — picked when it connects.\n")
RENEW_MATCH_WORDS = "renew --quiet --on-use ssh"
PEER_BEGIN = "# >>> machine-to-machine (claude-fleet#1719) >>>"
PEER_END = "# <<< machine-to-machine <<<"
INCLUDE_BEGIN = "# >>> fleet login (claude-fleet#1412) >>>"
INCLUDE_END = "# <<< fleet login <<<"
RENEW_PATH = "/v1/fleet/login/renew"
RENEW_NAMESPACE = "fleet-renew@claude-fleet"
# 登录即登记 (claude-fleet#2212): the device key buys the node pass.
LOGIN_NODE_PATH = "/v1/fleet/login/node"
LOGIN_NODE_NAMESPACE = "fleet-login-node@claude-fleet"
# A login's start is signed by the key it registers: the hub then lets the
# confirmation move a key that was revoked or registered to someone else.
LOGIN_START_NAMESPACE = "fleet-login-start@claude-fleet"
# Exit code: the hub has no login-node door (or refuses the name) — scan instead.
NO_DOOR = 4
# The renewal's check (claude-fleet#2112): the client lease, as fleet-client-lease.py asks it.
CLIENT_PATH = "/v1/fleet/client"
CLIENT_NAMESPACE = "fleet-client@claude-fleet"
# The hub's words for a certificate it will never accept, however often renewed
# (tokenledger/hub/api/ssh_relay.go verifySSHRelayCert).
RESCAN_REFUSALS = ("names no one this hub knows", "not signed by this hub")
# Exit code: this device has to scan again.
NEEDS_SCAN = 3


def managed_login():
    """A login the managed node's ops service maintains (claude-fleet#4594):
    nothing here may tell its person to run `fleet login`."""
    return bool(fleet_managed and fleet_managed.managed())


def scan_word(what="需要重新扫码"):
    """What to say when the device key cannot renew: 「<what>：fleet login」, or
    on a managed login the ops service's word — never a scan for the person."""
    if managed_login():
        return "设备登记失效，%s" % fleet_managed.OPS_LAPSED
    return "%s：fleet login" % what


def show(*a):
    """What the scan shows the person — the code, the QR, the link, the ✓
    lines — goes to stderr: `fleet --pick` (fleet-shell.sh) captures stdout
    for its one JSON line, and a scan printed there vanished (claude-fleet#2090)."""
    print(*a, file=sys.stderr, flush=True)


def tls_hint(e):
    """' — <why + fix>' when e is a certificate verify failure (claude-fleet#2878), else ''."""
    h = fleet_tls.hint(e) if fleet_tls else ""
    return (" — " + h) if h else ""


DIED = []   # die()'s words, for login.log (claude-fleet#2896)


def die(msg, code=2):
    DIED.append(msg)
    print("fleet login: " + msg, file=sys.stderr)
    sys.exit(code)


def machine_conf_hub():
    """FLEET_HUB_URL from the machine's ONE config file (issue #1623) ('' if none)."""
    url = ""
    try:
        with open(MACHINE_CONF) as f:
            for line in f:
                m = re.match(r"\s*(?:export\s+)?FLEET_HUB_URL=(.*)$", line)
                if m:
                    url = m.group(1).split(" #")[0].strip().strip("\"'")
    except OSError:
        pass
    return url


def hub_url(arg):
    url = arg or os.environ.get("FLEET_HUB_URL", "")
    if not url:
        url = machine_conf_hub()
    if not url:
        url = str(read_hub_file().get("url") or "")   # the old place, read one version
    if not url:
        die("no hub URL: pass --hub https://<入口地址> once (it is remembered)")
    if not url.startswith(("https://", "http://")):
        die("hub URL must start with https://")
    return url.rstrip("/")


def read_hub_file():
    try:
        with open(HUB_FILE) as f:
            d = json.load(f)
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def remember_hub(url):
    """The address goes to fleet.conf's [common] (issue #1623) — written in ONE
    place (FLEET_HOST is left as it is, issue #1806); hub.json is left to its token."""
    if machine_conf_hub() == url:
        return
    tool = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fleet-conf.sh")
    if os.path.exists(tool):
        env = dict(os.environ, FLEET_CONF_DIR=os.path.dirname(MACHINE_CONF))
        r = subprocess.run(["bash", tool, "set-hub", url], env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        if r.returncode == 0:
            return
        print("fleet login: " + (r.stderr.strip() or "fleet-conf.sh set-hub failed")
              + " — remembering it in hub.json", file=sys.stderr)
    d = read_hub_file()  # keep a token (or anything else) already there
    d["url"] = url
    os.makedirs(os.path.dirname(HUB_FILE), exist_ok=True)
    write_file(HUB_FILE, json.dumps(d, indent=2) + "\n", 0o600)


def token_dead(hub, token):
    """True only when the hub answers this viewer token with 401 — an old
    identity's (claude-fleet#2262: a WeCom-era hub.json token that would stand
    in for the certificate and get every `fleet` refused). Unreachable, or any
    other answer, is not proof: the token stays."""
    req = urllib.request.Request(hub.rstrip("/") + "/v1/fleet/home",
                                 headers={"Authorization": "Bearer " + token})
    try:
        urllib.request.urlopen(req, timeout=10).close()
    except urllib.error.HTTPError as e:
        return e.code == 401
    except (urllib.error.URLError, OSError, ValueError):
        pass
    return False


def drop_hub_token():
    """Take the token out of hub.json, every other key kept (the file goes
    when nothing is left). The value is never printed."""
    d = read_hub_file()
    if "token" not in d:
        return False
    del d["token"]
    if d:
        write_file(HUB_FILE, json.dumps(d, indent=2) + "\n", 0o600)
    else:
        try:
            os.remove(HUB_FILE)
        except OSError:
            return False
    return True


def clear_stale_identity(hub):
    """Before a scan: an identity the hub no longer knows must not outlive it
    (claude-fleet#2262). A dead hub.json token is removed; a dead
    FLEET_HUB_TOKEN in the environment is this shell's, so it is only named."""
    tok = str(read_hub_file().get("token") or "")
    if tok and token_dead(hub, tok) and drop_hub_token():
        show("✓ 清掉了本机一个入口已不认的旧令牌（%s 里的 token）" % tilde(HUB_FILE))
    env = os.environ.get("FLEET_HUB_TOKEN", "")
    if env and token_dead(hub, env):
        show("⚠ 环境变量 FLEET_HUB_TOKEN 是入口已不认的旧令牌 — 从 shell 配置里删掉它（这次先不用它）")
        os.environ.pop("FLEET_HUB_TOKEN", None)


def post(url, body, timeout=20, headers=None):
    h = {"Content-Type": "application/json"}
    h.update(headers or {})
    req = urllib.request.Request(url, data=json.dumps(body).encode(), headers=h, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"{}")
        except ValueError:
            return e.code, {}


def device_name():
    """This computer's short hostname — the device record's display name.
    FLEET_DEVICE_NAME names it instead: a sandbox that runs on a machine the
    hub already knows (claude-fleet#2267), so a newcomer's computer is never
    named like one."""
    want = re.sub(r"[^A-Za-z0-9._-]", "", os.environ.get("FLEET_DEVICE_NAME", ""))[:64]
    if want:
        return want
    try:
        return socket.gethostname().split(".")[0][:64]
    except OSError:
        return ""


def ensure_key():
    os.makedirs(SSH_DIR, mode=0o700, exist_ok=True)
    if not os.path.exists(KEY):
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "fleet-login", "-f", KEY],
                       check=True)
    with open(KEY + ".pub") as f:
        return f.read().strip()


def draw_qr(rows, invert):
    """Two QR rows per text line with half blocks, plus a 2-module quiet zone.
    Default draws LIGHT modules as ink — right for a dark terminal; --invert
    for a light one."""
    if not rows:
        return
    n = len(rows[0])
    pad = 2
    grid = [[False] * (n + 2 * pad) for _ in range(pad)]
    for r in rows:
        grid.append([False] * pad + [c == "#" for c in r] + [False] * pad)
    grid += [[False] * (n + 2 * pad) for _ in range(pad)]
    if len(grid) % 2:
        grid.append([False] * (n + 2 * pad))
    for y in range(0, len(grid), 2):
        line = []
        for top, bot in zip(grid[y], grid[y + 1]):
            # ink = a light module (dark terminal) or a dark one (--invert)
            t, b = (top, bot) if invert else (not top, not bot)
            line.append("█" if t and b else "▀" if t else "▄" if b else " ")
        show("  " + "".join(line))


def write_file(path, text, mode):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(text)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def ensure_include():
    try:
        with open(SSH_CONFIG) as f:
            cur = f.read()
    except FileNotFoundError:
        cur = ""
    if INCLUDE_BEGIN in cur:
        return False
    block = "%s\nMatch all\nInclude ~/.ssh/fleet-ssh-config\n%s\n" % (INCLUDE_BEGIN, INCLUDE_END)
    sep = "" if not cur or cur.endswith("\n") else "\n"
    write_file(SSH_CONFIG, cur + sep + ("\n" if cur else "") + block, 0o600)
    return True


def cert_machines(res):
    """[(hostname, alias)] from a CertResponse: its `machines` (claude-fleet#1719),
    else — a hub older than that — each machine's first Host line
    (`Host <alias> fleet-<alias> …`), the alias standing for the hostname."""
    tok = re.compile(r"^[A-Za-z0-9._:][A-Za-z0-9._:-]*$")
    out = []
    for m in res.get("machines") or []:
        h, a = str(m.get("hostname", "")), str(m.get("alias", "") or m.get("hostname", ""))
        if tok.match(h) and tok.match(a):
            out.append((h, a))
    if out or res.get("machines") is not None:
        return out
    for line in (res.get("ssh_config") or "").splitlines():
        w = line.split()
        if len(w) >= 3 and w[0] == "Host" and w[2] == "fleet-" + w[1] and tok.match(w[1]):
            out.append((w[1], w[1]))
    return out


def self_names():
    names = set()
    for n in (socket.gethostname(), os.uname().nodename):
        if n:
            names.add(n.split(".")[0].lower())
    return names


def tilde(path):
    return "~" + path[len(HOME):] if path.startswith(HOME + "/") else path


def peer_section(machines):
    """One Match per OTHER machine (claude-fleet#1719): whatever name ssh is
    given for it — the alias, a route of it (`m4-lan`), the hub's hostname,
    `fleet-<alias>…` — asks fleet-peer-cert.sh for a five-minute certificate
    first (exit 0 = there is one) and offers it. The certificate's file is keyed
    on the hostname, so every name shares one (the script resolves them
    through peer/machines)."""
    me = self_names()
    blocks = []
    for host, alias in machines:
        if host.lower() in me or alias.lower() in me:
            continue
        pats = []
        for n in (alias, host, "fleet-" + alias):
            for p in (n, n + "-*"):
                if p not in pats:
                    pats.append(p)
        blocks.append("Match originalhost %s exec \"'%s' %s view >/dev/null 2>&1\"\n"
                      "  IdentityFile ~/.ssh/fleet-peer\n"
                      "  CertificateFile \"%s\"\n"
                      % (",".join(pats), PEER_CERT_SH, host, tilde(os.path.join(PEER_DIR, host + ".view-cert.pub"))))
    if not blocks:
        return ""
    return ("%s\n# This machine is a hub node: reaching another machine asks the hub for a\n"
            "# five-minute certificate first (fleet-peer-cert.sh), never a standing key.\n%s%s\n"
            % (PEER_BEGIN, "".join(blocks), PEER_END))


def adopt_handwritten():
    """Take over a hand-written `Match … exec "…fleet-peer-cert.sh …"` block in
    ~/.ssh/config (the one mac-b carried before claude-fleet#1719), with the
    comment lines right above it: the generated section now does that job.
    The old file is kept beside it. Returns the backup's path, or ""."""
    try:
        with open(SSH_CONFIG) as f:
            lines = f.read().splitlines(True)
    except OSError:
        return ""
    keep, drop, i, inside = [], False, 0, False
    while i < len(lines):
        ln = lines[i]
        if ln.startswith(INCLUDE_BEGIN):
            inside = True
        if ln.startswith(INCLUDE_END):
            inside = False
        if not inside and re.match(r"\s*Match\s.*\bexec\s.*fleet-peer-cert\.sh", ln):
            while keep and keep[-1].lstrip().startswith("#"):
                keep.pop()
            i += 1
            while i < len(lines) and lines[i].strip() and lines[i][:1] in " \t":
                i += 1
            while i < len(lines) and not lines[i].strip() and (not keep or not keep[-1].strip()):
                i += 1
            drop = True
            continue
        keep.append(ln)
        i += 1
    if not drop:
        return ""
    bak = SSH_CONFIG + ".fleet-bak-" + time.strftime("%Y%m%d%H%M%S")
    write_file(bak, "".join(lines), 0o600)
    write_file(SSH_CONFIG, "".join(keep), 0o600)
    return bak


def snippet_stanzas(text):
    """The stanzas a snippet holds (between STANZAS_BEGIN and STANZAS_END, the
    note aside), exactly as they were handed to compose_snippet; "" for none."""
    a = text.find(STANZAS_BEGIN + "\n")
    b = text.find(STANZAS_END, a + 1) if a >= 0 else -1
    if b < 0:
        return ""
    body = text[a + len(STANZAS_BEGIN) + 1:b]
    return body[len(STANZAS_NOTE):] if body.startswith(STANZAS_NOTE) else body


def snippet_split(text):
    """A snippet as (renewal section, stanzas, the rest): the rest is the hub's
    own text and the machine-to-machine section, as write_cert put them."""
    stanzas = snippet_stanzas(text)
    a = text.find(STANZAS_BEGIN + "\n")
    b = text.find(STANZAS_END, a + 1) if a >= 0 else -1
    if b >= 0:
        text = text[:a] + text[b + len(STANZAS_END):].lstrip("\n")
    lines, head = text.splitlines(True), ""
    for i, ln in enumerate(lines):
        if ln.startswith("Match originalhost ") and RENEW_MATCH_WORDS in ln:
            j = i
            while j > 0 and lines[j - 1].startswith("#"):
                j -= 1
            k = i + 1
            while k < len(lines) and not lines[k].strip():
                k += 1
            head = "".join(lines[j:k])
            text = "".join(lines[:j] + lines[k:])
            break
    return head, stanzas, text


def host_names(text):
    """Every name on the `Host` lines of text."""
    return [w for ln in text.splitlines() if ln.startswith("Host ") for w in ln.split()[1:]]


def unshadow(text, names):
    """text with names taken off its `Host` lines; a block left with no name
    goes whole. The hub binds a machine's bare alias and `fleet-<alias>` to its
    FIRST route; with a stanza answering to those names, the hub's block keeps
    only `fleet-<alias>-<route>` — the route by its own name."""
    names, out, skip = set(names), [], False
    for ln in text.splitlines(True):
        if ln.startswith("Host "):
            words = ln.split()[1:]
            keep = [w for w in words if w not in names]
            skip = not keep
            if skip:
                continue
            if keep != words:
                ln = "Host %s\n" % " ".join(keep)
        elif skip and ln[:1] in " \t" and ln.strip():
            continue
        elif skip:
            skip = False
            if not ln.strip() and out and not out[-1].strip():
                continue
        out.append(ln)
    return "".join(out)


def compose_snippet(machines, stanzas, rest):
    """~/.ssh/fleet-ssh-config: the renewal Match (its host list: machines, and
    every name a stanza answers to), the stanzas, then rest with those names
    unshadowed. No stanzas: the file as it was before there were any."""
    if not stanzas.strip():
        return use_section(machines) + rest
    names = host_names(stanzas)
    have = {a for _, a in machines}
    extra = [(n, n) for n in names if not n.startswith("fleet-") and n not in have]
    return "%s%s\n%s%s%s\n\n%s" % (use_section(list(machines) + extra), STANZAS_BEGIN, STANZAS_NOTE, stanzas,
                                   STANZAS_END, unshadow(rest, names))


def rewrite_snippet(stanzas, machines):
    """The snippet with these stanzas in place of the ones it holds (one
    rename; everything else in it kept) — fleet-connect.py's sync_ssh_config,
    when a route list names other machines than the file. machines:
    [(hostname, alias)] for the renewal Match. True = the file changed."""
    try:
        with open(SSH_CONFIG_SNIPPET) as f:
            cur = f.read()
    except OSError:
        return False
    new = compose_snippet(machines, stanzas, snippet_split(cur)[2])
    if new == cur:
        return False
    try:
        write_file(SSH_CONFIG_SNIPPET, new, 0o644)
    except OSError:
        return False
    return True


def connect_module():
    """fleet-connect.py beside this file, as a module — the running one when it
    is what loaded this file. None when it is not there (or is an older one)."""
    import importlib.util
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fleet-connect.py")
    main = sys.modules.get("__main__")
    mine = os.path.abspath(getattr(main, "__file__", "") or "")
    if mine == path and hasattr(main, "refresh_ssh_config"):
        return main
    if not os.path.exists(path):
        return None
    spec = importlib.util.spec_from_file_location("fleet_connect", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    if not hasattr(mod, "refresh_ssh_config"):
        return None
    if mine == os.path.abspath(__file__) and isinstance(getattr(mod, "_LOGIN", None), list):
        mod._LOGIN[:] = [main]   # its fleet-login.py is this one, not a second copy
    return mod


def refresh_stanzas(hub):
    """A certificate was just written: the stanzas follow the route list it
    reads (fleet-connect.py refresh_ssh_config — the machines, their logins,
    their host keys pinned). Never a login's or a renewal's failure: a hub
    without the routes door, out of reach, or refusing leaves the file as
    write_cert wrote it."""
    if not hub:
        return False
    try:
        fc = connect_module()
        return bool(fc and fc.refresh_ssh_config(hub))
    except (Exception, SystemExit):  # noqa: BLE001 — see the doc
        return False


# What write_cert did beyond the certificate, for the caller to say.
NOTES = []


def write_cert(res, include, hub=""):
    """The certificate and the ssh snippet from a CertResponse; the Include once.
    On a hub node (a node pass in this answer, or node.env already here) the
    snippet also gets the machine-to-machine Match blocks (claude-fleet#1719).
    The stanzas the old snippet held are kept (never a moment with the bare
    alias back on the hub's first route), then brought up to date from hub's
    route list (refresh_stanzas)."""
    write_file(CERT, res["certificate"], 0o644)
    if res.get("name") and res.get("key_id"):
        # who signed in, by GitHub login (claude-fleet#2577): the key id says
        # gh:<numeric ID>, the principals are machine logins. The status bar's
        # badge names the person by this — only while the key id still matches
        # the certificate's, so a hub that does not send it leaves no stale name.
        write_file(WHO_FILE, "%s\t%s\n" % (res["key_id"], res["name"]), 0o644)
    machines = cert_machines(res)
    try:
        with open(SSH_CONFIG_SNIPPET) as f:
            stanzas = snippet_stanzas(f.read())
    except OSError:
        stanzas = ""
    snippet = compose_snippet(machines, stanzas, res["ssh_config"])
    if machines:
        os.makedirs(PEER_DIR, mode=0o700, exist_ok=True)
        write_file(MACHINES_FILE, "".join("%s %s\n" % m for m in machines), 0o644)
    # a computer with only the client reaches no other machine itself: its
    # package carries no fleet-peer-cert.sh (claude-fleet#4826), so no Match
    peer = peer_section(machines) if (res.get("node") or os.path.exists(NODE_ENV)) \
        and os.path.exists(PEER_CERT_SH) else ""
    if peer:
        snippet = snippet.rstrip("\n") + "\n\n" + peer
    write_file(SSH_CONFIG_SNIPPET, snippet, 0o644)
    refresh_stanzas(hub)
    if peer and include:
        # before the Include goes in, so the backup is the file as it was
        bak = adopt_handwritten()
        if bak:
            NOTES.append("✓ ~/.ssh/config 里手写的机器间证书段已由 %s 接管（原文件备份在 %s）" % (tilde(SSH_CONFIG_SNIPPET), tilde(bak)))
    added = include and ensure_include()
    if peer:
        NOTES.append("✓ 到其它机器的 ssh 段已写好（%d 台，每次连接先向入口要 5 分钟证书）" % peer.count("\nMatch "))
    return added


def renew_below():
    """FLEET_RENEW_BELOW_SECS, else 20% of 12 hours — the ONE margin every
    use (connect, the keeper's hub read, ssh) renews below."""
    try:
        v = float(os.environ.get("FLEET_RENEW_BELOW_SECS", ""))
        if v >= 0:
            return v
    except ValueError:
        pass
    return float(RENEW_BELOW_DEFAULT)


def renew_last_path():
    """Where the last on-use renewal's result goes: the login's fleet conf dir."""
    d = conf_dir_env() or os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.join(HOME, ".config"), "claude-fleet")
    return os.path.join(d, "cert-renew.last")


def renew_said_last(rc, why):
    try:
        os.makedirs(os.path.dirname(renew_last_path()), exist_ok=True)
        write_file(renew_last_path(), "%d %d %s\n" % (int(time.time()), rc, why or "-"), 0o644)
    except OSError:
        pass


def use_section(machines):
    """One Match ahead of the hub's Host blocks (claude-fleet#3701): ssh to a
    fleet machine — its alias, a route, `fleet-<alias>…` — first runs
    `renew --on-use ssh`, which renews only under the margin. The exec always
    says no (`exit 1`), so the Match applies nothing: it is there for the
    renewal alone, and its failure never stops the ssh. This machine is not
    listed — as in peer_section, ssh to itself is not a fleet hop."""
    me = self_names()
    pats = ["fleet-*"]
    for host, alias in machines:
        if host.lower() in me or alias.lower() in me:
            continue
        for p in (alias, alias + "-*", host):
            if p and p not in pats:
                pats.append(p)
    me = os.path.abspath(__file__)
    return ("# Renewed when used (claude-fleet#3701): under 20%% of its 12 hours, the\n"
            "# certificate is renewed by the device key before ssh reaches the machine.\n"
            "Match originalhost %s exec \"python3 '%s' %s >/dev/null 2>&1; exit 1\"\n\n"
            % (",".join(pats), me, RENEW_MATCH_WORDS))


def cert_remaining(cert=CERT):
    """Seconds this certificate is still valid for (negative: expired), or
    None when there is no readable certificate. Read through `ssh-keygen -L`
    — the one parser that is on every machine `ssh` is on."""
    if not os.path.exists(cert):
        return None
    try:
        out = subprocess.run(["ssh-keygen", "-L", "-f", cert], capture_output=True, text=True, check=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    m = re.search(r"Valid: from (\S+) to (\S+)", out)
    if not m:
        return float("inf") if "Valid: forever" in out else None
    try:
        until = time.mktime(time.strptime(m.group(2), "%Y-%m-%dT%H:%M:%S"))
    except ValueError:
        return None
    return until - time.time()


def cert_refused(hub):
    """The hub's refusal of the certificate on disk, or "" when it took it (or
    could not say: no lease door, out of reach). One signed `get` on the client
    lease — read-only, the person's lease untouched."""
    ts = int(time.time())
    try:
        sig = subprocess.run(["ssh-keygen", "-Y", "sign", "-f", KEY, "-n", CLIENT_NAMESPACE],
                             input=("fleet-client %d" % ts).encode(), capture_output=True, check=True).stdout.decode()
        with open(CERT) as f:
            cert = f.read().strip()
        code, res = post(hub + CLIENT_PATH, {"action": "get", "cert": cert, "sig": sig, "ts": ts}, timeout=8)
    except (OSError, subprocess.CalledProcessError, urllib.error.URLError, ValueError):
        return ""
    if code != 401:
        return ""
    why = str(res.get("error") or "")
    return why if any(r in why for r in RESCAN_REFUSALS) else ""


def tls_sources():
    """Which CA sources this python verifies the hub with (#2878), for login.log."""
    try:
        return "tls: " + fleet_tls.describe() if fleet_tls else "tls: no fleet_tls"
    except Exception as e:  # a log line, never the login's failure
        return "tls: %s" % e


def llog(event, hub, ms, result, reason):
    """One line in the client's login.log (claude-fleet#2896); never fails."""
    if fleet_clientlog:
        fleet_clientlog.write("login", event, hub, "-", str(int(ms)), result, reason)


def renew(hub, quiet=False, include=True, why=""):
    """Renew by the device key. Returns 0 renewed · NEEDS_SCAN (3) when the hub
    says this device must scan again · 1 for anything else (hub unreachable,
    a refused clock, no key yet). Each call is one line in login.log, `why=`
    first when a use asked for it (claude-fleet#3701: the day's count). The
    snippet's stanzas follow the hub's route list (refresh_stanzas) — but for
    why `connect`: fleet-connect.py is about to read that list itself, and its
    routes_seen does the same from the one answer."""
    t0, said = time.time(), []
    rc = _renew(hub, quiet, include, said, why != "connect")
    llog("renew", hub, (time.time() - t0) * 1000, {0: "ok", NEEDS_SCAN: "scan"}.get(rc, "fail"),
         " | ".join((["why=" + why] if why else []) + said[-2:] + [tls_sources()]))
    if why:
        renew_said_last(rc, why)
    return rc


def _renew(hub, quiet, include, said, refresh=True):
    def say(m):
        said.append(m)
        if not quiet:
            print("fleet login: " + m, file=sys.stderr)
    if not (os.path.exists(KEY) and os.path.exists(KEY + ".pub")):
        say("no device key yet (%s) — scan to sign in" % KEY)
        return NEEDS_SCAN
    with open(KEY + ".pub") as f:
        pub = f.read().strip()
    ts = int(time.time())
    try:
        sig = subprocess.run(["ssh-keygen", "-Y", "sign", "-f", KEY, "-n", RENEW_NAMESPACE],
                             input=("fleet-renew %d" % ts).encode(), capture_output=True, check=True).stdout.decode()
    except (OSError, subprocess.CalledProcessError) as e:
        say("ssh-keygen -Y sign failed: %s" % e)
        return 1
    try:
        code, res = post(hub + RENEW_PATH, {"public_key": pub, "ts": ts, "sig": sig, "device_name": device_name()})
    except (urllib.error.URLError, OSError) as e:
        say("hub unreachable (%s)%s" % (getattr(e, "reason", e), tls_hint(e)))
        return 1
    if code == 200:
        added = write_cert(res, include, hub if refresh else "")
        why = cert_refused(hub)
        if why:
            # renewed, and still refused: the identity it renews is gone (#2112)
            say("续期拿到了证书，但入口不认它（%s）— %s" % (why, scan_word()))
            return NEEDS_SCAN
        say("✓ 证书已续期（%s 前有效，账号 %s）%s" % (res.get("valid_before", "?"), ",".join(res.get("principals", [])),
                                               "；ssh 配置已 Include" if added else ""))
        for n in NOTES:
            if "接管" in n:   # the one-time takeover; the section itself is every renew's
                say(n)
        return 0
    why = res.get("error", "HTTP %d" % code)
    if code == 503 and why == "updating":
        say("入口正在更新，一分钟内回来 — 稍后再试")
        return 1
    if code in (403, 404) or res.get("code") in ("unknown_device", "device_revoked", "device_idle", "no_account"):
        say("%s（%s）" % (scan_word(), why) if managed_login() else "需要重新扫码：%s" % why)
        return NEEDS_SCAN
    say("续期失败（HTTP %d）：%s" % (code, why))
    return 1


def node_pass(hub, out, quiet=False):
    """The device's node pass by its key (claude-fleet#2212), written to out.
    0 written · NEEDS_SCAN · NO_DOOR · 1 anything else."""
    say = (lambda *_: None) if quiet else (lambda m: print("fleet login: " + m, file=sys.stderr))
    if not (os.path.exists(KEY) and os.path.exists(KEY + ".pub")):
        say("no device key yet (%s) — run: fleet login" % KEY)
        return NEEDS_SCAN
    with open(KEY + ".pub") as f:
        pub = f.read().strip()
    ts = int(time.time())
    try:
        sig = subprocess.run(["ssh-keygen", "-Y", "sign", "-f", KEY, "-n", LOGIN_NODE_NAMESPACE],
                             input=("fleet-login-node %d" % ts).encode(), capture_output=True, check=True).stdout.decode()
    except (OSError, subprocess.CalledProcessError) as e:
        say("ssh-keygen -Y sign failed: %s" % e)
        return 1
    # A node already (joined by a scan or a code, before 登录即登记): its own
    # token says so, and the hub ties that node to this device rather than
    # enrolling a second one — read here, sent in the header, never printed.
    hdr = {}
    ne = node_env()
    if ne.get("CCQUOTA_TOKEN") and ne.get("CCQUOTA_HUB_URL", "").rstrip("/") == hub:
        hdr["Authorization"] = "Bearer " + ne["CCQUOTA_TOKEN"]
    try:
        code, res = post(hub + LOGIN_NODE_PATH, {"public_key": pub, "ts": ts, "sig": sig,
                                                 "hostname": device_name(), "os_user": getpass.getuser()}, headers=hdr)
    except (urllib.error.URLError, OSError) as e:
        say("hub unreachable (%s)%s" % (getattr(e, "reason", e), tls_hint(e)))
        return 1
    if code == 200 and res.get("token"):
        # compact, as the hub writes it: fleet-node-join.sh reads it with sed
        write_file(out, json.dumps(res, separators=(",", ":")) + "\n", 0o600)
        return 0
    why = res.get("error", "HTTP %d" % code)
    rc = res.get("code")
    if rc in ("unknown_device", "device_revoked", "device_idle", "no_account"):
        say("需要先登录：%s（fleet login）" % why)
        return NEEDS_SCAN
    if rc == "trusted_name" or code in (404, 405):
        say("入口不发登录通行证（%s）— 改用扫码：fleet node join" % why)
        return NO_DOOR
    say("没拿到节点通行证（HTTP %d）：%s" % (code, why))
    return 1


def node_env():
    """node.env's KEY=value lines ({} when there is none)."""
    out = {}
    try:
        with open(NODE_ENV) as f:
            for line in f:
                line = line.strip()
                if "=" in line and not line.startswith("#"):
                    k, v = line.split("=", 1)
                    out[k.strip()] = v.strip()
    except OSError:
        pass
    return out


def ensure_node(hub):
    """登录即登记 (claude-fleet#2212): after a login, this computer's node pass,
    silently — `fleet node ensure` (no scan, never fails the login)."""
    sh = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fleet-node.sh")
    if not os.path.exists(sh):
        return False
    try:
        r = subprocess.run(["bash", sh, "ensure", "--hub", hub], stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300)
        return r.returncode == 0 and os.path.exists(NODE_ENV)
    except (OSError, subprocess.SubprocessError):
        return False


def node_login_why():
    """Why the last node pass did not bind this login (claude-fleet#2249):
    node-login.why, written by `fleet node ensure`; "" when it did."""
    try:
        with open(os.path.join(CONF_DIR, "node-login.why")) as f:
            return f.read().strip()
    except OSError:
        return ""


def cmd_node_pass(argv):
    hub_arg, out, quiet = "", "", False
    it = iter(argv)
    for a in it:
        if a == "--hub":
            hub_arg = next(it, "")
        elif a.startswith("--hub="):
            hub_arg = a.split("=", 1)[1]
        elif a == "--out":
            out = next(it, "")
        elif a == "--quiet":
            quiet = True
        else:
            die("node-pass: unknown option %s" % a)
    if not out:
        die("node-pass: --out FILE is required")
    return node_pass(hub_url(hub_arg), out, quiet)


def parse_scan_opts(argv, node=False):
    hub_arg, invert, include, out, qr = "", False, True, "", False
    it = iter(argv)
    for a in it:
        if a == "--hub":
            hub_arg = next(it, "")
        elif a.startswith("--hub="):
            hub_arg = a.split("=", 1)[1]
        elif a == "--invert":
            invert = True
        elif a == "--no-include":
            include = False
        elif a == "--qr":
            qr = True
        elif node and a == "--out":
            out = next(it, "")
        else:
            die("unknown option " + a)
    return hub_arg, invert, include, out, qr


INVITE_FILE = os.path.join(CONF_DIR, "invite")


def newcomer():
    """Before the first HOME session, use the short newcomer sign-in wording."""
    return not os.path.exists(os.path.join(CONF_DIR, "home-session.first"))


def pending_invite():
    """The invite an invite command's install carried (claude-fleet#2261):
    FLEET_INVITE, exported by the script <hub>/i/<code> served — kept in
    INVITE_FILE (0600) so a login run again later still sends it — else
    that file. "" for none. Used once: login_done drops it."""
    code = os.environ.get("FLEET_INVITE", "").strip()
    if code:
        try:
            os.makedirs(CONF_DIR, exist_ok=True)
            fd = os.open(INVITE_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                f.write(code + "\n")
        except OSError:
            pass
        return code
    try:
        with open(INVITE_FILE) as f:
            return f.read().strip()
    except OSError:
        return ""


def has_gui():
    """Can this terminal open a browser the person is looking at
    (claude-fleet#2262)? FLEET_LOGIN_BROWSER=1/0 says so outright; otherwise
    an ssh session never can (the browser would open on a screen nobody is at),
    macOS can when the login is a GUI one (`launchctl managername` → Aqua), and
    Linux when there is a display."""
    want = os.environ.get("FLEET_LOGIN_BROWSER", "auto").strip().lower()
    if want in ("1", "yes", "on", "true"):
        return True
    if want in ("0", "no", "off", "false"):
        return False
    if os.environ.get("SSH_CONNECTION") or os.environ.get("SSH_TTY"):
        return False
    if sys.platform == "darwin":
        try:
            r = subprocess.run(["launchctl", "managername"], capture_output=True, text=True, timeout=3)
            return r.returncode != 0 or r.stdout.strip() in ("Aqua", "")
        except (OSError, subprocess.SubprocessError):
            return True
    return bool(os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"))


def open_browser(url):
    """`open` (macOS) / `xdg-open` (Linux) on url; True when the opener ran
    and said yes. Its own chatter never reaches the terminal."""
    for opener in (["open"] if sys.platform == "darwin" else []) + ["xdg-open", "open"]:
        try:
            r = subprocess.run([opener, url], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, timeout=15)
        except (OSError, subprocess.SubprocessError):
            continue
        return r.returncode == 0
    return False


class KeyWatch:
    """While the scan waits, a `q` typed in the terminal switches to the QR
    (claude-fleet#2262). Only on a real terminal: the line discipline goes to
    cbreak for the wait and comes back as it was, whatever happens."""

    def __init__(self):
        self.fd, self.saved = None, None
        try:
            if sys.stdin.isatty():
                import termios
                import tty
                self.fd = sys.stdin.fileno()
                self.saved = termios.tcgetattr(self.fd)
                tty.setcbreak(self.fd)
        except (ImportError, OSError, ValueError):
            self.fd, self.saved = None, None

    def wait(self, secs):
        """Sleep secs, or less when a key comes; True when it was q."""
        if self.fd is None:
            time.sleep(secs)
            return False
        import select
        end = time.time() + secs
        while True:
            left = end - time.time()
            if left <= 0:
                return False
            try:
                ready, _, _ = select.select([self.fd], [], [], left)
            except (OSError, ValueError):
                time.sleep(max(0, left))
                return False
            if ready:
                if os.read(self.fd, 1) in (b"q", b"Q"):
                    return True

    def close(self):
        if self.saved is not None:
            import termios
            try:
                termios.tcsetattr(self.fd, termios.TCSADRAIN, self.saved)
            except (OSError, ValueError):
                pass
            self.saved = None


def env_secs(name, default):
    try:
        return max(1.0, float(os.environ.get(name, "") or default))
    except ValueError:
        return float(default)


def show_qr(st, invert):
    show("\n用手机扫码，登录（微信、邮箱或 GitHub）后点「确认签发」（验证码 %s）：\n" % st["user_code"])
    draw_qr(st.get("qr") or [], invert)
    show("\n  链接：%s" % st["verification_uri"])
    show("  密钥指纹 %s\n" % st.get("key_fingerprint", ""))


def scan(hub, invert, purpose="", qr=False):
    """The device-code flow: start, show the way to confirm, wait for it.
    With a screen here (claude-fleet#2262) the confirmation page opens in this
    computer's own browser — one click on 「确认签发」 and the terminal goes on;
    over ssh, or with --qr, or when the browser will not open, the QR is drawn.
    Every FLEET_LOGIN_NUDGE_SECS (15) without an answer it says what it is
    waiting for; after FLEET_LOGIN_TIMEOUT_SECS (120) it stops with why and
    what to do next — never a silent wait (EPIC #2259 约定 5).
    Returns the hub's answer (a CertResponse; with purpose=node it also
    carries `node`, the node pass — claude-fleet#1627)."""
    pub = ensure_key()
    body = {"public_key": pub, "device_name": device_name()}
    if purpose:
        body.update(purpose=purpose, os_user=getpass.getuser())
    invite = pending_invite()
    if invite:
        body["invite"] = invite
    ts = int(time.time())
    try:
        body["sig"] = subprocess.run(["ssh-keygen", "-Y", "sign", "-f", KEY, "-n", LOGIN_START_NAMESPACE],
                                     input=("fleet-login-start %d" % ts).encode(), capture_output=True,
                                     check=True).stdout.decode()
        body["ts"] = ts
    except (OSError, subprocess.CalledProcessError):
        pass  # tolerant by design: an unsigned start is what an older client sends
    try:
        code, st = post(hub + "/v1/fleet/login/start", body)
    except (urllib.error.URLError, OSError) as e:
        # a newcomer's first contact: one line, not a traceback (claude-fleet#2096)
        h = tls_hint(e)
        die("入口 %s 连不上（%s）%s" % (hub, getattr(e, "reason", e),
                                    h or "— 查网络，或地址对不对：fleet login --hub <入口地址>"), 1)
    if code == 503 and st.get("error") == "updating":
        # the release's 「正在更新」 backend (claude-fleet#2052) answers for the hub
        die("入口正在更新，一分钟内回来 — 稍后再敲一次", 1)
    if code == 404:
        die("this hub does not issue certificates (no CA or no sign-in way configured)", 1)
    if code != 200:
        die("start refused (HTTP %d): %s" % (code, st.get("error", "")), 1)
    if not purpose:
        remember_hub(hub)

    # cbreak from here on: a `q` typed the moment the page opens is a key, not
    # half a line the terminal keeps to itself
    keys = KeyWatch()
    try:
        return wait_confirm(hub, st, invert, qr, keys)
    finally:
        keys.close()


def wait_confirm(hub, st, invert, qr, keys):
    browser = False
    if not qr and has_gui():
        browser = open_browser(st["verification_uri"])
        if browser:
            show("\n已在浏览器里打开授权页（验证码 %s）：在那里点「确认签发」，然后回到这里。"
                 % st["user_code"])
            if newcomer():
                # the phone is the fallback: the 15 s nudge below offers it (#2347)
                show("  没看到？打开 %s\n" % st["verification_uri"])
            else:
                show("  没看到？打开 %s ，或按 q 改用手机扫码\n" % st["verification_uri"])
        else:
            show("\n浏览器打不开，改用二维码：")
    if not browser:
        show_qr(st, invert)

    timeout = env_secs("FLEET_LOGIN_TIMEOUT_SECS", 120)
    nudge = env_secs("FLEET_LOGIN_NUDGE_SECS", 15)
    began = time.time()
    hard = began + st.get("expires_in", 600)    # the code itself dies here
    deadline = min(hard, began + timeout)
    next_nudge = began + nudge
    interval = max(1, int(st.get("interval", 3)))
    while time.time() < deadline:
        if keys.wait(interval) and browser:
            browser = False
            show_qr(st, invert)
            deadline = min(hard, time.time() + timeout)   # a phone takes its own while
            next_nudge = time.time() + nudge
        try:
            code, res = post(hub + "/v1/fleet/login/poll", {"device_code": st["device_code"]})
        except (urllib.error.URLError, OSError):
            code, res = 0, {}   # a blip on a cross-border link: keep waiting
        if code == 200:
            return res
        if code and code != 202 and code < 500:
            # a 5xx is the ingress / hub between two polls, not a «no» (#1901)
            if res.get("code") in ("no_machine_login", "not_invited"):
                # the hub cannot sign for this person yet (claude-fleet#2090), or
                # their sign-in was refused — nobody invited them, or the invite
                # cannot be used (claude-fleet#2261): the reason, and stop
                die("✗ %s" % (res.get("reason") or res.get("error", "")), 1)
            if code == 410:
                die("这个验证码已过期或已用过 — 再运行 fleet login", 1)
            die("not issued (HTTP %d): %s" % (code, res.get("error", "")), 1)
        if time.time() >= next_nudge:
            waited = int(time.time() - began)
            if browser:
                show("  还在等浏览器里授权…（已等 %d 秒；按 q 改用二维码）" % waited)
            else:
                show("  还在等扫码确认…（已等 %d 秒）" % waited)
            next_nudge += nudge
    mins = "%d 分钟" % (timeout // 60) if timeout >= 60 and timeout % 60 == 0 else "%d 秒" % timeout
    if browser:
        die("%s内浏览器里没有完成授权，已停下 — 浏览器可能开在了别的窗口、还没登录，"
            "或网络拦住了那一页。再运行 fleet login；想用手机扫码：fleet login --qr" % mins, 1)
    die("%s内没有完成扫码确认，已停下 — 再运行 fleet login（手机打不开链接时，换电脑浏览器打开同一链接）" % mins, 1)


def cmd_login(argv):
    hub_arg, invert, include, _, qr = parse_scan_opts(argv)
    hub = hub_url(hub_arg)
    clear_stale_identity(hub)
    t0 = time.time()
    try:
        res = scan(hub, invert, qr=qr)
    except SystemExit as e:
        llog("scan", hub, (time.time() - t0) * 1000, "fail %s" % e.code, " | ".join(DIED[-1:] + [tls_sources()]))
        raise
    llog("scan", hub, (time.time() - t0) * 1000, "ok", "valid_before %s · %s" % (res.get("valid_before", "?"), tls_sources()))
    was_node = os.path.exists(NODE_ENV)
    # 登录即登记 (claude-fleet#2212): the same confirmation makes it a node —
    # before the snippet is written, so it carries a node's machine-to-machine
    # blocks the first time. The certificate goes first: it is what says
    # "logged in" to `fleet node ensure`.
    write_file(CERT, res["certificate"], 0o644)
    try:
        os.unlink(INVITE_FILE)  # spent at the sign-in (claude-fleet#2261)
    except OSError:
        pass
    ensure_node(hub)
    added = write_cert(res, include, hub)
    show("✓ 证书已写入 %s（%s 前有效，账号 %s）" % (CERT, res["valid_before"], ",".join(res["principals"])))
    show("✓ ssh 配置 %s%s" % (SSH_CONFIG_SNIPPET, "（已在 ~/.ssh/config 末尾 Include）" if added else ""))
    for n in NOTES:
        show(n)
    show("✓ 这台电脑已登记为设备：之后 fleet 自动续证书，连续 7 天不用才需再扫")
    why = node_login_why()
    if why:
        show("⚠ 这台电脑的登录还没认到你名下（机间连接会被拒）：%s — 详情 %s" % (why, os.path.join(CONF_DIR, "node-join.log")))
    if os.path.exists(NODE_ENV) and not was_node and not newcomer():
        show("✓ 也已随登录登记为节点（不可信 · 只协调；可信只在入口 /nodes 设）")
    hosts = [l.split()[1] for l in res["ssh_config"].splitlines() if l.startswith("Host ")]
    if hosts:
        show("  现在可以：fleet（或 ssh %s）" % hosts[0])
    return 0


def cmd_node(argv):
    """`fleet node join`'s scan (claude-fleet#1627): the certificate is written
    exactly as `fleet login` writes it; the node pass goes to --out."""
    hub_arg, invert, include, out, qr = parse_scan_opts(argv, node=True)
    if not out:
        die("node: --out FILE is required")
    hub = hub_url(hub_arg)
    res = scan(hub, invert, purpose="node", qr=qr)
    node = res.get("node")
    if not isinstance(node, dict) or not node.get("token"):
        # an older hub ignores purpose and answers a plain login (#1627)
        die("the hub signed a certificate but sent no node pass — it predates `fleet node join`"
            " (claude-fleet#1627); redeploy the hub, or use a join code from its /nodes page", 1)
    # compact, as the hub writes it: fleet-node-join.sh reads it with sed
    write_file(out, json.dumps(node, separators=(",", ":")) + "\n", 0o600)
    added = write_cert(res, include, hub)
    show("✓ 证书已写入 %s（%s 前有效，账号 %s）" % (CERT, res["valid_before"], ",".join(res["principals"])))
    show("✓ ssh 配置 %s%s" % (SSH_CONFIG_SNIPPET, "（已在 ~/.ssh/config 末尾 Include）" if added else ""))
    for n in NOTES:
        show(n)
    show("✓ 已登记到入口：%s（%s）" % (node.get("label", "?"), node.get("endpoint_id", "?")))
    return 0


def cmd_hub(argv):
    hub_arg = parse_scan_opts(argv)[0]
    print(hub_url(hub_arg))
    return 0


def cmd_renew(argv):
    hub_arg, quiet, include, under, why = "", False, True, None, ""
    it = iter(argv)
    for a in it:
        if a == "--hub":
            hub_arg = next(it, "")
        elif a.startswith("--hub="):
            hub_arg = a.split("=", 1)[1]
        elif a == "--if-under" or a.startswith("--if-under="):
            v = a.split("=", 1)[1] if "=" in a else next(it, "")
            if not v.isdigit():
                die("--if-under needs a number of seconds")
            under = int(v)
        elif a == "--on-use" or a.startswith("--on-use="):
            why = a.split("=", 1)[1] if "=" in a else next(it, "")
            if not re.match(r"^[a-z][a-z0-9-]{0,31}$", why):
                die("--on-use needs a word: connect · hub · ssh")
        elif a in ("-q", "--quiet"):
            quiet = True
        elif a == "--no-include":
            include = False
        elif a == "--qr":
            qr = True
        else:
            die("unknown option " + a)
    if why and under is None:
        under = renew_below()
    rc = 0
    # a margin call: nothing to do while there is time left, and nothing to
    # renew on a machine signed in another way (no certificate)
    left = cert_remaining() if under is not None else None
    if under is None or (left is not None and left < under):
        rc = renew(hub_url(hub_arg), quiet, include, why)
    if why:
        left = cert_remaining()
        print("left none" if left is None else "left %d" % max(0, left))
    return rc


def keep_every():
    try:
        v = float(os.environ.get("FLEET_KEEP_DEVICE_SECS", ""))
        if v > 0:
            return v
    except ValueError:
        pass
    return 172800.0


def last_renewed():
    """Epoch of the last renewal cert-renew.last says succeeded, or None."""
    try:
        with open(renew_last_path()) as f:
            p = f.read().split()
        return int(p[0]) if len(p) > 1 and p[1] == "0" else None
    except (OSError, ValueError, IndexError):
        return None


def cmd_keep(argv):
    """The ops keep-alive of a managed login's certificate and device (#4594)."""
    hub_arg, quiet = "", False
    it = iter(argv)
    for a in it:
        if a == "--hub":
            hub_arg = next(it, "")
        elif a.startswith("--hub="):
            hub_arg = a.split("=", 1)[1]
        elif a in ("-q", "--quiet"):
            quiet = True
        else:
            die("unknown option " + a)
    if not managed_login():
        print("keep: not managed")
        return 0
    if not (os.path.exists(KEY) and os.path.exists(KEY + ".pub")):
        # never signed in here: nothing the device key can keep (and nothing to ask)
        print("keep: no device key")
        return 0
    left, last = cert_remaining(), last_renewed()
    due = left is None or left < renew_below() or last is None or time.time() - last > keep_every()
    if not due:
        print("keep: fresh (left %d)" % left)
        return 0
    rc = renew(hub_url(hub_arg), quiet, True, "keep")
    print({0: "keep: renewed", NEEDS_SCAN: "keep: ops (the device key cannot renew)"}.get(rc, "keep: failed (rc %d)" % rc))
    return rc


def cmd_status(_argv):
    if not os.path.exists(CERT):
        print("no certificate (%s) — %s" % (CERT, fleet_managed.OPS_WORD if managed_login() else "run: fleet login"))
        return 1
    # 登录即登记 (claude-fleet#2212): a computer logged in before it, with no
    # node.env yet, gets its node pass here — silently, no scan.
    if not os.path.exists(NODE_ENV):
        hub = os.environ.get("FLEET_HUB_URL", "") or machine_conf_hub() or str(read_hub_file().get("url") or "")
        if hub.startswith(("https://", "http://")):
            ensure_node(hub.rstrip("/"))
    out = subprocess.run(["ssh-keygen", "-L", "-f", CERT], capture_output=True, text=True)
    sys.stdout.write(out.stdout or out.stderr)
    return out.returncode


def cmd_check(_argv):
    left = cert_remaining()
    if left is None:
        print("none")
        return 1
    if left <= 0:
        print("expired")
        return 1
    print("valid %d" % left)
    return 0


def main(argv):
    if argv and argv[0] in ("-h", "--help", "help"):
        print(__doc__.strip())
        return 0
    if argv and argv[0] == "status":
        return cmd_status(argv[1:])
    if argv and argv[0] == "check":
        return cmd_check(argv[1:])
    if argv and argv[0] == "renew":
        return cmd_renew(argv[1:])
    if argv and argv[0] == "keep":
        return cmd_keep(argv[1:])
    if argv and argv[0] == "node":
        return cmd_node(argv[1:])
    if argv and argv[0] == "node-pass":
        return cmd_node_pass(argv[1:])
    if argv and argv[0] == "hub":
        return cmd_hub(argv[1:])
    if argv and argv[0] == "login":  # `fleet-login.py login …` reads naturally too
        argv = argv[1:]
    return cmd_login(argv)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
