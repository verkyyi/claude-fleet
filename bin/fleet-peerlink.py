#!/usr/bin/env python3
"""fleet-peerlink.py — the home machine's standing connections to the other
machines (issue #3002, EPIC #2999 C5; 共同约定 7).

The ONE owner of every machine-to-machine ssh master on this login: only it
builds, checks and closes them. Yesterday's three ways a standing connection went
bad (#2987) are each ruled out by construction and drilled in docs/dev/BREAK-IT.md:

  - the wrong login: every link is named (machine, login), opened with `-l <login>`,
    and checked with `id -un` on the master before it counts — a master that
    answers as anyone else (a stray one on the path included) is closed and rebuilt
    (`peerlink-wrong-login`);
  - a control file deleted under a live master: the file lives in
    $FLEET_CONF_DIR/peerlink/ (0700, never $TMPDIR), and every beat checks
    「file there · master alive · `ssh -O check` answers」 — any one off and the
    master is killed and rebuilt (`peerlink-sock-deleted`) — except a check that only
    did not answer while the master lives and its file is there: that is a strike
    (a loaded machine answers late), and only FLEET_PEERLINK_CHECK_STRIKES (3) in a
    row, each given FLEET_PEERLINK_CHECK_SECS (3 s), rebuild (`peerlink-check-slow`);
    the channel probe likewise (FLEET_PEERLINK_PROBE_STRIKES · _PROBE_WAIT,
    `peerlink-probe-slow`), and `sock` hands out a link the keeper holds up whose
    master lives even when its own check is late (`peerlink-sock-slow-check`);
  - two keepers: `run` holds an flock on peerlink/.lock and re-checks every beat
    that the file it holds IS the path's — a second one exits at once, and one that
    lost its file to another quits (`peerlink-two-keepers`).

Certificates (#1626): a master is opened with the five-minute certificate
`fleet-peer-cert.sh <machine> view` hands out; it is checked only at the
handshake, so the master — and every channel opened on it later — outlives it
(`peerlink-cert-expiry`). A hub that is down opens no NEW link and never falls back
to a standing key; the links already up go on (`peerlink-hub-down`).

    run                       the keeper (KeepAlive: launchd/com.claude-fleet.peerlink,
                              or the node supervisor's account table on a managed machine)
    sock <machine> <login>    the control socket of a HEALTHY link (rc 0), else rc 1 —
                              C4 gets a socket only through this, never by a path it builds
    pane <machine> <login> <view>   the pane program of a view's window onto that machine
                              (C4): rides the link, waits for it while it is down, and
                              lands each (re)connect on the window's @peer_want / @peer_cur;
                              its channel closes while the view has no client
                              (FLEET_PEER_IDLE_SECS, 15) and reopens when one is back
    status [--check|--json]   the doctor's `peerlink` row (rc 0 ok · 1 WARN · 2 no row)
    exec <machine> [--login <l>] [--tty] -- <words…>
                              one command on <machine> over its healthy link (issue #3538:
                              fleet-open hands a page to the thin client's HOME this way);
                              stdout/stderr/rc are the command's; rc 3 = no link up.
                              --tty: with a terminal and this process's stdin, for a
                              program a person sits in (`fleet open` into a direct
                              session: bin/fleet-direct-attach.sh)
    put <machine> [--login <l>] <local file>
                              copy one file to <machine> over its healthy link (its bytes on
                              the channel's stdin) into a fresh 0700 directory there and print
                              the path it landed at (fleet-show hands a file to the thin
                              client's HOME this way); the caller removes the directory;
                              rc 3 = no link up
    fwd <machine> <login> <rport> [--secs N]
                              add `-L 127.0.0.1:P:127.0.0.1:<rport>` to that link's master and
                              print P (issue #3538: a page on <machine>'s loopback, reached
                              from here without a tailnet); cancelled after N s
                              (FLEET_OPEN_PAGE_SECS, 1800) or with the master; rc 3 = no link

When it looks (issue #4359, EPIC #4354 共同约定 4): every FLEET_PEERLINK_TICK (2 s)
while something is going on — its first FLEET_PEERLINK_ACTIVE_SECS (60 s), a thin view
attached, a link connecting or rebuilt, a request — and otherwise once every
FLEET_PEERLINK_IDLE_TICK (300 s): every link checked, the hub asked for your logins, a
down link retried. A request needs no beat: `sock` · `exec` · `fwd` · `pane` touch
peerlink/.wake, which the keeper (a stat a second, no fork) answers at once — the
links checked, a down one rebuilt now — and stays quick for the active window. A master
that dies or a control file that goes is still seen within a second (no fork either).
The links stay up as before (#3482): only the looking slows. state.json's `beat` says
which; the keeper re-stamps its ts every few seconds, so a quiet keeper is not "gone".

What to connect, every beat — FLEET_PEERLINK_MODE, the
environment else fleet.conf's line (issue #3482):

  all (the default)   one link per OTHER login of the same person: the hub's
                      /v1/node/peers (bin/fleet-peer-list.sh, asked every
                      FLEET_PEERLINK_PEERS_SECS, 60 s; its last answer kept in
                      peerlink/peers.json for a hub that is down) plus every
                      (machine, login) the session table shows your sessions on —
                      the machine off the session row, the login off the hub's
                      account table (person_login: the answer's `accounts`, the
                      ONE source of "your login there"; none or two ⇒ no link).
                      Held whether or not a view is attached, never closed for
                      want of use; a link that drops is rebuilt with backoff. Only
                      one the hub answers is no longer yours (and no session of
                      yours is there) closes — 「关闭：已不是你的登录」.
  demand              #3002's rule: only while this machine has a thin view with a
                      client attached — a row of $FLEET_CONF_DIR/remote-views/ whose
                      kind is `thin` and whose attach pid lives (C1) — one link per
                      (machine, login) the hub's session table (global/remote_<sess>)
                      shows your sessions on; a link no longer wanted closes
                      FLEET_PEERLINK_LINGER (600 s) after it last was.

Either way this machine's own login is excepted and a lost machine is not asked.

Where to connect (issue #3482): a machine's name resolves only on a tailnet, and a
machine outside it (a cluster machine with only its entry port) was never reached.
So a link dials the routes the hub lists for that login: FLEET_REMOTE_SSH's word for
the machine when there is one, else the tailnet name (only when this machine is on a
tailnet), a LAN address on this machine's own network, the entry port the hub
reached (`entry`), any other direct route — the next one after each failure, the
backoff doubling only once the list wrapped. No routes known (no hub): the bare name,
as before. The certificate is the same five-minute one; its HostKeyAlias makes the
host key check the hub's word whatever address is dialled.

state.json (peerlink/): {v, pid, ts, me, views, hub_down, links[{machine, login, host,
route, sock, pid, phase up|connecting|verifying|down, since, last_check, rtt_ms, fails,
err, bad_since, want_ts, strikes, probe_strikes, cause, err_ts, down_since, up_since, route_kind, streak,
next_try, check_ms, relay_err}], events[{ts, machine, login, what}], mode, peers_err} — C1's
top line, the doctor and C10 read it.

The ledger (task FQAR): logs/peerlink.ndjson, one JSON line per transition — {ts, machine,
login, route tailnet|lan|entry|peer-relay|hub-relay, event up|down|retry|probe, cause
ok|auth|hostkey|http4xx|http5xx|dns|timeout|network|check|unknown, detail, gap_s, rtt_ms};
the hub ingests this exact shape. Failures by class: a refusal (4xx · auth · a host key)
waits FLEET_PEERLINK_REFUSED_BACKOFF (60 s) doubling to _MAX (600 s) and a request does
not hurry it; anything else 1 → BACKOFF_MAX, a request hurrying it to WAKE_MIN (5 s) after
the last try. FLEET_PEERLINK_RELAY_AFTER (3) failures in a row add the hub's relay as one
more route (`hub-relay`, FLEET_PEERLINK_RELAY_FALLBACK=0: never); an `entry` door that
refuses the login (auth — it admits only the logins whose home it is) is shut for the
link while the hub can relay: never dialled again, the relay at once, no refusal's
backoff (BREAK-IT peerlink-entry-refused-not-home); a host key mismatch
asks the hub afresh once (FLEET_PEER_CERT_FRESH=1: re-pinned); a link down
FLEET_PEERLINK_ALERT_SECS (120 s; a refusal _ALERT_REFUSED_SECS, 60 s) leaves one notice;
every up link is probed end to end (`-O check` + `true`) at least every
FLEET_PEERLINK_E2E_SECS (60 s), the quiet beat included.

Seams: FLEET_PEERLINK_SSH (else FLEET_REMOTE_SSH_CMD, else ssh) · FLEET_PEERLINK_CERT_CMD
(else `bash fleet-peer-cert.sh`) · FLEET_PEERLINK_PEERS_CMD (else `bash fleet-peer-list.sh`) ·
FLEET_PEERLINK_HOME (this machine's label) · FLEET_PEERLINK=0 keeps `run` idle.
"""
import errno
import fcntl
import json
import os
import pwd
import re
import shlex
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

BIN = os.path.dirname(os.path.abspath(__file__))
US = "\x1f"


def env(k, d=""):
    v = os.environ.get(k)
    return d if v is None or v == "" else v


def fenv(k, d):
    try:
        return float(env(k, str(d)))
    except ValueError:
        return float(d)


CONF = env("FLEET_CONF_DIR", os.path.join(os.path.expanduser("~"), ".config", "claude-fleet"))
D = os.path.join(CONF, "peerlink")
STATE = os.path.join(D, "state.json")
PEERS = os.path.join(D, "peers.json")
LOCK = os.path.join(D, ".lock")
WAKE = os.path.join(D, ".wake")
RUNS = os.path.join(D, "runs")
VIEWS = os.path.join(CONF, "remote-views")
# fleet-lib.sh's FLEET_C, spelled the same way
FLEET_C = env("FLEET_C", os.path.join(env("TMPDIR", "/tmp/claude-fleet-%d" % os.getuid()), ".claude-dash"))
GLOBAL = os.path.join(FLEET_C, "global")

TICK = fenv("FLEET_PEERLINK_TICK", 2)
LINGER = fenv("FLEET_PEERLINK_LINGER", 600)
PROBE = fenv("FLEET_PEERLINK_PROBE_SECS", 30)
CONNECT = fenv("FLEET_PEERLINK_CONNECT_SECS", 15)
BACKOFF_MAX = fenv("FLEET_PEERLINK_BACKOFF_MAX", 30)
STALE = fenv("FLEET_PEERLINK_STALE", 30)          # state older than this: the keeper is not running
BAD_WARN = fenv("FLEET_PEERLINK_BAD_WARN", 60)    # a link failing its check this long: WARN
PEERS_SECS = fenv("FLEET_PEERLINK_PEERS_SECS", 60)  # how often the hub is asked for your logins
IDLE_TICK = max(TICK, fenv("FLEET_PEERLINK_IDLE_TICK", 300))  # the quiet beat (#4359)
ACTIVE_SECS = fenv("FLEET_PEERLINK_ACTIVE_SECS", 60)  # how long a request / event keeps the 2 s beat
# an up link's `ssh -O check`: how long it may take, and how many in a row may fail
# while the master lives and its file is there before the link is torn down — one
# check that a loaded machine answers late is not a dead master (BREAK-IT
# peerlink-check-slow: a home machine at load 15 rebuilt a healthy link 3 times in an hour)
CHECK_SECS = max(0.5, fenv("FLEET_PEERLINK_CHECK_SECS", 3))
CHECK_STRIKES = max(1, int(fenv("FLEET_PEERLINK_CHECK_STRIKES", 3)))
# the channel probe the same way (BREAK-IT peerlink-probe-slow): how long a probe may
# take, and how many in a row may fail while the master lives before a rebuild. Its
# own knob: it is a different signal on a different cadence (every PROBE_SECS, up to
# PROBE_WAIT each) — a definite refusal of new channels may want a shorter fuse than
# a slow `-O check`, without touching that one
PROBE_WAIT = max(0.5, fenv("FLEET_PEERLINK_PROBE_WAIT", 10))
PROBE_STRIKES = max(1, int(fenv("FLEET_PEERLINK_PROBE_STRIKES", 3)))
MAX_EVENTS = 50
# issue FQAR — retry by error class, the relay fallback, the alert, the ledger:
# a refusal (HTTP 4xx, auth, a host key the hub does not vouch for) is not retried
# every beat — it waits REFUSED_BACKOFF, doubling to REFUSED_BACKOFF_MAX; a request
# (`.wake`) brings a down link's next try forward only to WAKE_MIN after its last
# (a pane waiting on 「正在连…」 wakes the keeper every second — FQAR saw 260,496
# failures on one link); after RELAY_AFTER failures in a row the hub's relay is
# one more route (RELAY_FALLBACK=0: never); ALERT_SECS (ALERT_REFUSED_SECS for a
# refusal) down ⇒ one notice; E2E_SECS: an up link's `-O check` + `true` at least
# this often even on the quiet beat, booked as `probe` in logs/peerlink.ndjson
REFUSED_BACKOFF = max(1.0, fenv("FLEET_PEERLINK_REFUSED_BACKOFF", 60))
REFUSED_BACKOFF_MAX = max(REFUSED_BACKOFF, fenv("FLEET_PEERLINK_REFUSED_BACKOFF_MAX", 600))
WAKE_MIN = max(0.0, fenv("FLEET_PEERLINK_WAKE_MIN", 5))
RELAY_AFTER = max(1, int(fenv("FLEET_PEERLINK_RELAY_AFTER", 3)))
ALERT_SECS = fenv("FLEET_PEERLINK_ALERT_SECS", 120)
ALERT_REFUSED_SECS = fenv("FLEET_PEERLINK_ALERT_REFUSED_SECS", 60)
E2E_SECS = max(5.0, fenv("FLEET_PEERLINK_E2E_SECS", 60))
LEDGER_MAX = int(fenv("FLEET_PEERLINK_LEDGER_MAX", 5 * 1024 * 1024))
REFUSED = ("http4xx", "auth", "hostkey")
CAUSES = ("ok", "auth", "hostkey", "http4xx", "http5xx", "dns", "timeout", "network", "check", "unknown")


def say(msg):
    """One line of the keeper's own log (launchd / systemd stderr), timestamped."""
    sys.stderr.write("%s fleet-peerlink: %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%S%z"), msg))
    sys.stderr.flush()


_CAUSE_RX = [
    ("hostkey", re.compile(r"host key verification failed|remote host identification has changed|"
                           r"host key for .* has changed|no matching host key|主机钥匙", re.I)),
    ("auth", re.compile(r"permission denied|authentication fail|too many authentication|"
                        r"节点令牌|\b401\b|certificate expired|not authori[sz]ed", re.I)),
    ("http4xx", re.compile(r"(?:HTTP|refused the connection:|（)\s*4\d\d\b|\b4\d\d (?:upgrade|forbidden|not found|"
                           r"too many|gone|conflict)|upgrade required|\bforbidden\b|TOO_MANY|NOT_OWNER", re.I)),
    ("http5xx", re.compile(r"(?:HTTP|refused the connection:|（)\s*5\d\d\b|\b50[234]\b|bad gateway|"
                           r"service unavailable|gateway time", re.I)),
    ("dns", re.compile(r"could not resolve|nodename nor servname|name or service not known|"
                       r"temporary failure in name resolution|no address associated|name resolution", re.I)),
    ("timeout", re.compile(r"timed out|timeout|no master after|did not answer|没回应|没有回应", re.I)),
    ("network", re.compile(r"connection refused|no route to host|network is unreachable|connection reset|"
                           r"closed by remote host|connection closed|broken pipe|kex_exchange|curl exit|"
                           r"入口不在|could not be reached|host is down|新通道开不了", re.I)),
    # 登录不符 (a stray master answering as another login): the keeper's own check —
    # closed and rebuilt at once, never a refusal's backoff (peerlink-wrong-login)
    ("check", re.compile(r"-O check|控制文件|主进程|换了主人|登录不符", re.I)),
]


def classify(why):
    """An error line (or a whole ssh .err) → the short class the ledger, the
    retry and the alert go by (FQAR): the first rule that matches, in order —
    a host key or a refusal outranks the network noise ssh prints after it."""
    t = why or ""
    if not t.strip():
        return "unknown"
    for cause, rx in _CAUSE_RX:
        if rx.search(t):
            return cause
    return "unknown"


CAUSE_WORDS = {"ok": "正常", "auth": "认证被拒", "hostkey": "主机钥匙对不上", "http4xx": "入口拒绝（4xx）",
               "http5xx": "入口出错（5xx）", "dns": "域名解析不了", "timeout": "超时", "network": "网络不通",
               "check": "连接检查失败", "unknown": "原因不明"}


def logs_dir():
    """$FLEET_CONF_DIR/logs — where every fleet log of this login lives."""
    return os.path.join(CONF, "logs")


def ledger_path():
    return env("FLEET_PEERLINK_LEDGER", os.path.join(logs_dir(), "peerlink.ndjson"))


def _redact(text):
    try:
        if BIN not in sys.path:
            sys.path.insert(0, BIN)
        import fleet_clientlog
        return fleet_clientlog.redact(text)
    except Exception:  # noqa: BLE001 — a log line, never a crash
        return text


def ledger_write(rec):
    """One JSON line onto logs/peerlink.ndjson (FQAR; the hub ingests this exact
    schema — ts · machine · login · route · event · cause · detail · gap_s · rtt_ms);
    past LEDGER_MAX it moves to .1. Never the keeper's failure."""
    p = ledger_path()
    try:
        os.makedirs(os.path.dirname(p), mode=0o700, exist_ok=True)
        try:
            if os.path.getsize(p) >= LEDGER_MAX:
                os.replace(p, p + ".1")
        except OSError:
            pass
        line = json.dumps(rec, ensure_ascii=False, sort_keys=False) + "\n"
        fd = os.open(p, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        try:
            os.write(fd, line.encode("utf-8", "replace"))
        finally:
            os.close(fd)
    except Exception:  # noqa: BLE001
        pass


def notice_cmd():
    c = env("FLEET_PEERLINK_NOTICE_CMD")
    return shlex.split(c) if c else [sys.executable, os.path.join(BIN, "fleet_notice.py")]


def notice(args):
    """fleet_notice.py <args> off the beat (a thread): the one message book."""
    def go():
        try:
            subprocess.run(notice_cmd() + args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=20)
        except (OSError, subprocess.TimeoutExpired):
            pass
    t = threading.Thread(target=go, daemon=True)
    t.start()
    return t


def me_login():
    return pwd.getpwuid(os.getuid()).pw_name


def ssh_cmd():
    return shlex.split(env("FLEET_PEERLINK_SSH", env("FLEET_REMOTE_SSH_CMD", "ssh")))


def cert_cmd():
    c = env("FLEET_PEERLINK_CERT_CMD")
    return shlex.split(c) if c else ["bash", os.path.join(BIN, "fleet-peer-cert.sh")]


def aliases():
    """FLEET_NODE_ALIASES `mac-b.local=mac-b mac-a.local=mac-a`: hostname → label."""
    out = {}
    for w in env("FLEET_NODE_ALIASES").split():
        h, _, a = w.partition("=")
        if h and a:
            out[h.lower()] = a
    return out


def home_label():
    h = env("FLEET_PEERLINK_HOME")
    if h:
        return h
    h = socket.gethostname().split(".")[0].lower()
    return aliases().get(h, h)


def ssh_host(machine):
    """FLEET_REMOTE_SSH `mac-a=mac-a-lan mac-b=mac-b.local`, else the label itself (the route)."""
    return ssh_host_set(machine) or machine


def ssh_host_set(machine):
    """FLEET_REMOTE_SSH's word for machine, "" when it says nothing."""
    for w in env("FLEET_REMOTE_SSH").split():
        n, _, h = w.partition("=")
        if n == machine and h:
            return h
    return ""


def conf_val(key):
    """The environment, else fleet.conf's last `KEY=value` line (the
    reading — the keeper is a daemon and sources no shell file)."""
    v = os.environ.get(key)
    if v is not None:
        return v
    try:
        with open(os.path.join(CONF, "fleet.conf"), encoding="utf-8", errors="replace") as f:
            lines = f.read().splitlines()
    except OSError:
        return None
    found = None
    for line in lines:
        m = re.match(r"\s*(?:export\s+)?%s\s*=\s*['\"]?([^'\"#\s]*)" % key, line)
        if m:
            found = m.group(1)
    return found


def mode():
    """FLEET_PEERLINK_MODE: `all` (the default — every login of yours, held) or
    `demand` (#3002: only while a thin view is attached, closed after the linger)."""
    return "demand" if (conf_val("FLEET_PEERLINK_MODE") or "").strip().lower() == "demand" else "all"


def label(hostname):
    """A hub hostname as this machine names it — the session table's rule
    (fleet-hub-sessions.sh): FLEET_NODE_ALIASES, else the first label."""
    h = (hostname or "").lower()
    short = h.split(".")[0]
    a = aliases()
    return a.get(h) or a.get(short) or short


# --- the routes (issue #3482) -----------------------------------------------------------
_FC = []


def connect_mod():
    """bin/fleet-connect.py as a module — the client's own reading of a route
    (is_tailnet · is_lan · is_entry · lan_reachable · has_tailnet); None when it
    cannot load, and every route is then tried in the hub's order."""
    if not _FC:
        mod = None
        try:
            import importlib.util
            spec = importlib.util.spec_from_file_location("fleet_connect", os.path.join(BIN, "fleet-connect.py"))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        except Exception:  # noqa: BLE001 — a route order, never a crash
            mod = None
        _FC.append(mod)
    return _FC[0]


def route_candidates(machine, routes):
    """[(host, port, label)] to dial, best first: FLEET_REMOTE_SSH's word; else the
    hub's routes — tailnet (only with a tailnet here), a LAN on this network, the
    entry port, any other direct line (never the relay: ssh cannot ride it); else
    the bare name (no hub, nothing known — the old way)."""
    return [c[:3] for c in route_candidates_k(machine, routes)]


_LAN_NETS = ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "fc00::/7", "fe80::/10")


def _private(host):
    """An address on a home / office network (RFC 1918, ULA, link-local) — not
    ipaddress's is_private, which also counts the documentation ranges."""
    import ipaddress
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        return host.endswith(".local") or host.endswith(".lan")
    return any(ip.version == ipaddress.ip_network(n).version and ip in ipaddress.ip_network(n) for n in _LAN_NETS)


def route_candidates_k(machine, routes):
    """route_candidates with each route's class as a 4th field — the ledger's
    `route` (FQAR): tailnet · lan · entry · peer-relay (· hub-relay, added by the
    keeper's fallback). A bare name or FLEET_REMOTE_SSH's word is the tailnet's
    (a machine's name resolves only there); another direct line is lan when its
    address is private, else entry."""
    h = ssh_host_set(machine)
    if h:
        return [(h, 0, h, "lan" if _private(h) else "tailnet")]
    # T1243: an entry with jump is a door, not this pod's sshd. The door
    # accepts device keys, not our peer certificate. Reach the pod over the
    # hub's owner-scoped peer relay; SSH still authenticates and checks its key.
    if any(isinstance(r, dict) and r.get("jump") for r in routes or []):
        return [(machine, 0, "peer-relay", "peer-relay")]
    rows = [r for r in routes or [] if isinstance(r, dict) and safe(str(r.get("host") or "").strip("[]").replace(":", "."))
            and r.get("kind", "direct") == "direct"]
    fc = connect_mod()
    tail, lan, entry, other = [], [], [], []
    for r in rows:
        try:
            port = int(r.get("port") or 0)
        except (TypeError, ValueError):
            port = 0
        host = str(r["host"]).strip("[]")
        lab = "%s %s%s" % (r.get("name") or "?", r["host"], ":%d" % port if port else "")
        if fc is None:
            other.append((host, port, lab, "lan" if _private(host) else "entry"))
        elif fc.is_tailnet(r):
            if fc.has_tailnet():
                tail.append((host, port, lab, "tailnet"))
        elif fc.is_lan(r):
            if fc.lan_reachable(r):
                lan.append((host, port, lab, "lan"))
        elif fc.is_entry(r):
            entry.append((host, port, lab, "entry"))
        else:
            other.append((host, port, lab, "lan" if _private(host) else "entry"))
    out = tail + lan + entry + other
    return out or [(machine, 0, machine, "tailnet")]


def sock_path(machine, login):
    return os.path.join(D, "%s@%s.sock" % (machine, login))


def safe(s):
    return bool(s) and all(c.isalnum() or c in "._-" for c in s)


def read_json(p, d):
    try:
        with open(p, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return d


def write_json(p, obj):
    tmp = "%s.%d.tmp" % (p, os.getpid())
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, indent=1, sort_keys=True)
    os.replace(tmp, p)


def pid_alive(pid):
    if not pid:
        return False
    try:
        os.kill(int(pid), 0)
    except OSError as e:
        return e.errno == errno.EPERM
    return True


# --- what to connect ---------------------------------------------------------------
def live_thin_views():
    """The ids of thin views (C1) with a client attached: kind `thin`, attach pid alive."""
    out = []
    try:
        names = sorted(os.listdir(VIEWS))
    except OSError:
        return out
    for n in names:
        p = os.path.join(VIEWS, n)
        if not os.path.isfile(p):
            continue
        try:
            with open(p, encoding="utf-8", errors="replace") as f:
                cols = f.readline().rstrip("\n").split("\t")
        except OSError:
            continue
        # a 看台 a home machine opened HERE for its own client (`<id>-via-<home>`,
        # C4) is that home's link, not a client of ours: it wants no links of its own
        if len(cols) < 5 or cols[2] != "thin" or "-via-" in n:
            continue
        try:
            pid = int(cols[4])
        except ValueError:
            continue
        if pid_alive(pid):
            out.append(n)
    return out


def accounts_doc():
    """The hub's last answer as kept on disk (peerlink/peers.json, written by the
    keeper on every answer of /v1/node/peers): {"ts", "peers", "accounts"}; {} when
    never answered. A hub that is down leaves the last good copy in place, so a
    reader goes by it (its age is `ts`, said by `status`) — never by a guess."""
    d = read_json(PEERS, {})
    return d if isinstance(d, dict) else {}


def person_login(machine, doc=None, home=None):
    """THE answer to "this person's login on `machine`" for every peer / view road
    (the 看台's peer windows, far_where, wanted_targets, go_far, open_shell): the
    hub's account table — person → (machine, login) — as /v1/node/peers' `accounts`
    carries it (accounts_doc). Exactly one login of the person there ⇒ it; zero or
    two-plus ⇒ "" (the caller refuses: never a guess, never this home's own login).
    `home` (default: `machine` is this machine's label): this login itself is not
    an answer there — a row on the home that is not this login's is another one.
    Session rows' os_user (global/fleet_logins) are NOT read for this
    (BREAK-IT peer-login-not-from-accounts)."""
    d = accounts_doc() if doc is None else doc
    rows = d.get("accounts")
    if not isinstance(rows, list):
        # compat-1v: 下一批删 — a hub older than `accounts`: its per-person peer
        # list (other machines only), still the hub's word, never a session row
        rows = d.get("peers")
    if home is None:
        home = machine == home_label()
    want = label(machine)     # the session table's own rule, either spelling
    found = {a.get("login") for a in (rows if isinstance(rows, list) else [])
             if isinstance(a, dict) and safe(a.get("login") or "") and label(a.get("hostname") or "") == want}
    if home:
        found.discard(me_login())
    return found.pop() if len(found) == 1 else ""


def wanted_targets():
    """{(machine, login)} the hub's session table shows your sessions on — every
    fleet's global/remote_<sess> — minus this login's own rows (`local` 1, or this
    login on this machine) and lost machines. Each row's login is person_login
    (the hub's account table); a machine with no answer there is left out, never
    guessed (BREAK-IT peer-login-not-from-accounts)."""
    me, mine = home_label(), me_login()
    doc = accounts_doc()
    out = set()
    try:
        names = os.listdir(GLOBAL)
    except OSError:
        return out
    for n in sorted(names):
        if not n.startswith("remote_") or n.endswith(".tmp"):
            continue
        here = me
        try:
            lines = open(os.path.join(GLOBAL, n), encoding="utf-8", errors="replace").read().splitlines()
        except OSError:
            continue
        for line in lines:
            p = line.split(US)
            if p[0] == "#me" and len(p) > 1 and p[1]:
                here = p[1]
        for line in lines:
            p = line.split(US)
            if not p[0].startswith("wid:") or len(p) < 3:
                continue
            node, av = p[1], p[2]
            if av == "lost" or not safe(node) or (len(p) > 10 and p[10] == "1"):
                continue
            login = person_login(node, doc, home=node in (here, me))
            if not safe(login):
                continue
            if node in (here, me) and login == mine:
                continue
            out.add((node, login))
    return out


def peers_cmd():
    c = env("FLEET_PEERLINK_PEERS_CMD")
    return shlex.split(c) if c else ["bash", os.path.join(BIN, "fleet-peer-list.sh")]


def fetch_peers():
    """(answer | None, err): the hub's answer — {"peers": [...], "accounts": [...]}
    (`accounts` absent from a hub older than it) on rc 0, None + "" with no hub
    here (rc 3), None + why when it is down or refused."""
    try:
        r = subprocess.run(peers_cmd(), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=20)
    except (OSError, subprocess.TimeoutExpired) as e:
        return None, "入口不在：%s" % e
    if r.returncode == 3:
        return None, ""
    if r.returncode != 0:
        why = (r.stderr.decode("utf-8", "replace").strip().splitlines() or ["the hub did not answer"])[-1]
        return None, "入口不在或拒绝：%s" % why.replace("fleet-peer-list: ", "")
    try:
        d = json.loads(r.stdout.decode("utf-8", "replace"))
        peers = d.get("peers")
        if not isinstance(peers, list):
            raise ValueError("no peers")
        accts = d.get("accounts")
    except (ValueError, AttributeError) as e:
        return None, "入口的回答读不懂：%s" % e
    out = {"peers": [p for p in peers if isinstance(p, dict)]}
    if isinstance(accts, list):
        out["accounts"] = [a for a in accts if isinstance(a, dict)]
    return out, ""


def peer_map(peers):
    """{(machine label, login): its entry} — your logins elsewhere, this one excepted."""
    me, mine = home_label(), me_login()
    out = {}
    for p in peers or []:
        m, lg = label(p.get("hostname") or ""), p.get("login") or ""
        if not (safe(m) and safe(lg)) or (m == me and lg == mine):
            continue
        out[(m, lg)] = p
    return out


# --- ssh -----------------------------------------------------------------------------
def ssh_run(args, timeout=5, capture=False):
    try:
        r = subprocess.run(ssh_cmd() + args, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
                           stderr=subprocess.PIPE, timeout=timeout)
        return r.returncode, (r.stdout or b"").decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        return 124, "", "timed out"
    except OSError as e:
        return 127, "", str(e)


# OpenSSH's multiplexing protocol (PROTOCOL.mux, version 4): the three messages
# `ssh -O check` exchanges with a master over its control socket.
MUX_HELLO, MUX_ALIVE_CHECK, MUX_ALIVE, MUX_VER = 0x00000001, 0x10000004, 0x80000005, 4


def mux_alive(path, timeout):
    """`ssh -O check` without the ssh: the same question, asked of the master's
    control socket by this process (hello both ways, MUX_C_ALIVE_CHECK →
    MUX_S_ALIVE and the master's pid). → the pid; 0 = it did not answer within
    <timeout> (what a timed-out `ssh -O check` says); None = anything else — no
    listener, a refusal, a reply this does not understand — and the caller asks
    ssh itself, so every verdict but «alive» and «late» is still OpenSSH's."""
    end = time.time() + timeout
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    except OSError:
        return None

    def read(n):
        buf = b""
        while len(buf) < n:
            left = end - time.time()
            if left <= 0:
                raise socket.timeout()
            s.settimeout(left)
            chunk = s.recv(n - len(buf))
            if not chunk:
                raise ValueError("closed")
            buf += chunk
        return buf

    def packet():
        n = struct.unpack(">I", read(4))[0]
        if not 8 <= n <= 4096:
            raise ValueError("frame")
        return read(n)

    try:
        s.settimeout(max(0.05, timeout))
        s.connect(path)
        s.sendall(struct.pack(">III", 8, MUX_HELLO, MUX_VER))
        if struct.unpack(">II", packet()[:8]) != (MUX_HELLO, MUX_VER):
            return None
        s.sendall(struct.pack(">III", 8, MUX_ALIVE_CHECK, 0))
        kind, rid, pid = struct.unpack(">III", packet()[:12])
        return pid if kind == MUX_ALIVE and rid == 0 and pid > 0 else None
    except socket.timeout:
        return 0
    except (OSError, ValueError, struct.error):
        return None
    finally:
        try:
            s.close()
        except OSError:
            pass


def mux_native():
    """Ask the master directly? Only OpenSSH's own client is known to speak this:
    a configured ssh (FLEET_PEERLINK_SSH / FLEET_REMOTE_SSH_CMD — a wrapper, a
    test's stand-in) is asked the old way. FLEET_PEERLINK_MUX_NATIVE=0: never."""
    return env("FLEET_PEERLINK_MUX_NATIVE", "1") != "0" and ssh_cmd() == ["ssh"]


def master_check_rc(sock, host):
    """`ssh -O check` → (rc, master pid or 0, stderr); rc 124 = it did not answer
    within CHECK_SECS, -1 = no control file. The keeper asks this of every up link
    on every beat (2 s with a view attached: 30 ssh a minute per healthy link), so
    the question goes to the control socket without a process (mux_alive) when ssh
    is OpenSSH's own; only «alive» and «did not answer in time» are taken from
    that — anything else is asked of ssh, as before."""
    if not os.path.exists(sock):
        return -1, 0, ""
    if mux_native():
        pid = mux_alive(sock, CHECK_SECS)
        if pid:
            return 0, pid, "Master running (pid=%d)" % pid
        if pid == 0:
            return 124, 0, "timed out"
    rc, _, err = ssh_run(["-S", sock, "-O", "check", host], timeout=CHECK_SECS)
    pid = 0
    if "pid=" in err:
        try:
            pid = int(err.split("pid=", 1)[1].split(")", 1)[0])
        except ValueError:
            pid = 0
    return rc, pid, err


def master_check(sock, host):
    """`ssh -O check` → (ok, master pid or 0)."""
    rc, pid, _ = master_check_rc(sock, host)
    return rc == 0, pid


def peer_opts(machine, fresh=False):
    """(opts, err): the certificate's ssh options without its `-l` (the link says
    which login), [] when no hub is here (rc 3), err on a hub that said no / is down.
    fresh (FQAR): skip fleet-peer-cert.sh's cache — the hub is asked again, so the
    host keys it vouches for NOW (a pod rebuilt with a new key) are re-pinned."""
    e = dict(os.environ)
    if fresh:
        e["FLEET_PEER_CERT_FRESH"] = "1"
    try:
        r = subprocess.run(cert_cmd() + [machine, "view"], stdin=subprocess.DEVNULL, env=e,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=15)
    except (OSError, subprocess.TimeoutExpired) as e:
        return None, "入口不在：%s" % e
    if r.returncode == 3:
        return [], ""
    if r.returncode != 0:
        why = (r.stderr.decode("utf-8", "replace").strip().splitlines() or ["the hub did not answer"])[-1]
        return None, "入口不在或拒绝：%s" % why.replace("fleet-peer-cert: ", "")
    opts, skip = [], False
    for o in r.stdout.decode("utf-8", "replace").splitlines():
        o = o.strip()
        if not o:
            continue
        if skip:
            skip = False
            continue
        if o == "-l":
            skip = True
            continue
        opts.append(o)
    return opts, ""


def kill_pid(pid):
    if not pid_alive(pid):
        return
    try:
        os.kill(int(pid), signal.SIGTERM)
    except OSError:
        return
    for _ in range(20):
        try:
            if os.waitpid(int(pid), os.WNOHANG)[0]:
                return
        except ChildProcessError:
            if not pid_alive(pid):
                return
        time.sleep(0.05)
    try:
        os.kill(int(pid), signal.SIGKILL)
        os.waitpid(int(pid), os.WNOHANG)
    except (OSError, ChildProcessError):
        pass


def unlink(p):
    try:
        os.unlink(p)
    except OSError:
        pass


# --- the keeper ------------------------------------------------------------------------
class Link:
    def __init__(self, machine, login, prev=None):
        prev = prev or {}
        self.machine, self.login = machine, login
        # a link a keeper before us left up keeps the address it dialled
        self.host = prev.get("host") or ssh_host(machine)
        self.port = int(prev.get("port") or 0)
        self.route = prev.get("route") or self.host
        self.routes = []            # the hub's routes for this login (issue #3482)
        self.route_i = 0
        self.sock = sock_path(machine, login)
        self.pid = 0
        self.proc = None            # our own master, when we started it
        self.phase = "down"
        self.since = 0.0
        self.last_check = 0.0
        self.rtt_ms = prev.get("rtt_ms")
        self.fails = int(prev.get("fails") or 0)
        self.err = prev.get("err") or ""
        self.bad_since = prev.get("bad_since") or 0.0
        self.want_ts = float(prev.get("want_ts") or 0)
        self.next_try = 0.0
        self.backoff = 0.0
        self.verify = None          # (Popen, started)
        self.probe = None           # ([rc, ms] once done, started)
        self.last_probe = 0.0
        self.rebuild_why = ""
        self.last_loss = 0.0
        self.strikes = 0            # `-O check`s failed in a row while the master lived
        self.probe_strikes = 0      # channel probes failed in a row while the master lived
        # FQAR: the class of the last error, when, and since when the link is down
        self.cause = prev.get("cause") or ("ok" if not self.err else classify(self.err))
        self.err_ts = float(prev.get("err_ts") or 0)
        self.down_since = 0.0       # the first failure since it was last up (the alert's clock)
        self.up_since = 0.0
        self.streak = 0             # attempts failed in a row (the relay fallback's count)
        self.round_soft = False     # a failure in this route round that was not a refusal
        self.refused_backoff = 0.0
        self.last_try = 0.0
        self.kind = prev.get("route_kind") or ""
        self.fresh_cert = False     # the next certificate asked afresh (host keys re-pinned)
        self.repinned = False       # tried once this outage
        self.hub_relay = False      # the hub can relay (a node credential: the cert came from it)
        self.mark_ts = 0.0          # the ledger's last up / down for this link (gap_s)
        self.mark = ""              # "up" | "down"
        self.alerted = ""           # the notice tag raised for this outage
        self.check_ms = None
        self.ledger_probe = 0.0
        self.relay_err = ""
        self.new_routes = False
        # entry doors that refused this login (auth): a machine's entry port admits
        # only the logins whose home it is (MANAGED-NODE §16) — shut for this link's
        # life, or until the hub's routes change
        self.closed = set()

    def name(self):
        return "%s@%s" % (self.machine, self.login)

    def alive(self):
        # our own master is our child: a dead one is a zombie kill(0) still finds
        if self.proc is not None:
            return self.proc.poll() is None
        return pid_alive(self.pid)

    def dump(self):
        return {"machine": self.machine, "login": self.login, "host": self.host, "route": self.route, "port": self.port,
                "sock": self.sock, "pid": self.pid, "phase": self.phase, "since": self.since,
                "last_check": self.last_check, "rtt_ms": self.rtt_ms, "fails": self.fails,
                "err": self.err, "bad_since": self.bad_since, "want_ts": self.want_ts,
                "strikes": self.strikes, "probe_strikes": self.probe_strikes,
                "cause": self.cause, "err_ts": self.err_ts, "down_since": self.down_since,
                "up_since": self.up_since, "route_kind": self.kind, "streak": self.streak,
                "next_try": round(self.next_try, 3), "check_ms": self.check_ms, "relay_err": self.relay_err,
                "closed": sorted("%s:%s" % hp for hp in self.closed)}


class Keeper:
    def __init__(self):
        self.links = {}
        self.events = []
        self.hub_down = ""
        self.lock_fd = None
        self.views = []
        self.mode = "all"
        self.peers = None           # the hub's last answer (a list), None when never had
        self.peers_ok = False       # the LAST ask answered (so a link absent from it is not yours)
        self.peers_err = ""
        self.peers_at = 0.0
        self.peers_job = None       # ([result], started) while an ask runs
        self.active_until = time.time() + ACTIVE_SECS   # the 2 s beat until then (#4359)
        self.wake_seen = wake_mtime()
        self.beat_secs = TICK
        self.saved_at = 0.0
        cached = read_json(PEERS, {})
        if isinstance(cached.get("peers"), list):
            self.peers = cached["peers"]
        prev = read_json(STATE, {})
        self.events = list(prev.get("events") or [])[-MAX_EVENTS:]
        self.prev = {(l.get("machine"), l.get("login")): l for l in prev.get("links") or []
                     if isinstance(l, dict)}

    # the lock: one keeper, and one that lost its file quits
    def lock(self):
        os.makedirs(D, mode=0o700, exist_ok=True)
        os.chmod(D, 0o700)
        fd = os.open(LOCK, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            holder = ""
            try:
                holder = os.pread(fd, 32, 0).decode("ascii", "replace").strip()
            except OSError:
                pass
            os.close(fd)
            return holder or "?"
        os.ftruncate(fd, 0)
        os.pwrite(fd, ("%d\n" % os.getpid()).encode(), 0)
        if self.lock_fd is not None:
            os.close(self.lock_fd)
        self.lock_fd = fd
        return ""

    def still_mine(self):
        try:
            return os.fstat(self.lock_fd).st_ino == os.stat(LOCK).st_ino
        except OSError:
            return False

    def event(self, l, what):
        self.active_until = max(self.active_until, time.time() + ACTIVE_SECS)
        self.events.append({"ts": round(time.time(), 3), "machine": l.machine, "login": l.login, "what": what})
        self.events = self.events[-MAX_EVENTS:]
        say("%s %s" % (l.name(), what))

    def ledger(self, l, event, cause, detail, now, rtt=None):
        """One line of logs/peerlink.ndjson (FQAR). gap_s: seconds since this
        link's previous up / down (null for its first)."""
        gap = round(now - l.mark_ts, 3) if l.mark_ts else None
        if event in ("up", "down"):
            l.mark_ts, l.mark = now, event
        ledger_write({"ts": round(now, 3), "machine": l.machine, "login": l.login,
                      "route": l.kind or "tailnet", "event": event,
                      "cause": cause if cause in CAUSES else "unknown",
                      "detail": _redact(" ".join(str(detail or "").split()))[:300],
                      "gap_s": gap, "rtt_ms": rtt})

    def went_down(self, l, why, cause, now):
        """The up → down edge (or the first failure of a link never up): booked
        once; the attempts after it are `retry`."""
        if not l.down_since:
            l.down_since = now
        if l.mark != "down":
            self.ledger(l, "down", cause, why, now)
            l.up_since = 0.0
        else:
            self.ledger(l, "retry", cause, why, now)

    def relay_ok(self, l, c):
        return (l.hub_relay and env("FLEET_PEERLINK_RELAY_FALLBACK", "1") != "0"
                and not any(x[3] in ("peer-relay", "hub-relay") for x in c))

    def cands(self, l):
        """The routes this link dials: the hub's, plus (FQAR) the hub's relay once
        RELAY_AFTER attempts in a row failed — when the hub can relay at all. An
        entry door that refused this login (l.closed) is left out and the relay
        offered at once in its place — only when the hub can relay; else every
        route as before."""
        c = route_candidates_k(l.machine, l.routes)
        if not self.relay_ok(l, c):
            return c
        if l.closed:
            return [x for x in c if (x[0], x[1]) not in l.closed] + [(l.machine, 0, "hub-relay", "hub-relay")]
        if l.streak >= RELAY_AFTER:
            c = c + [(l.machine, 0, "hub-relay", "hub-relay")]
        return c

    def fail(self, l, why, now, detail=""):
        """One attempt failed. By its class (FQAR): a host key the hub may since
        vouch for anew is asked again once, at once; the next route at once; once
        every route was tried, a round that only met refusals (4xx · auth · host
        key) waits REFUSED_BACKOFF doubling to REFUSED_BACKOFF_MAX — a refusal does
        not change in two seconds — any other the 1 → BACKOFF_MAX doubling."""
        cause = classify(detail or why)
        l.fails += 1
        if l.kind == "hub-relay" and l.err:
            # the fallback failed too: the link's own error (the doctor's, the
            # alert's) stays the direct route's; the relay's is beside it
            l.relay_err = why
        else:
            l.err, l.cause = why, cause
        l.err_ts = now
        if not l.bad_since:
            l.bad_since = now
        l.phase = "down"
        l.streak += 1
        self.went_down(l, why, cause, now)
        shut = False
        if cause == "auth" and l.kind == "entry" and (l.host, l.port) not in l.closed \
                and self.relay_ok(l, route_candidates_k(l.machine, l.routes)):
            # the door does not take this login (its home is elsewhere): never
            # knocked on again for this link, and no refusal's backoff — the
            # relay takes its place in this very round
            l.closed.add((l.host, l.port))
            shut = True
            self.event(l, "门不收这个登录（%s:%s 认证被拒）：这条连接不再走它，改走入口中转" % (l.host, l.port or 22))
        if cause == "hostkey" and not l.repinned:
            l.repinned = l.fresh_cert = True
            l.next_try = now
            self.event(l, "主机钥匙对不上：向入口重新要这台的钥匙再试")
            return
        if l.new_routes:
            # the hub listed new ways in while this attempt ran: try them now
            l.new_routes, l.round_soft = False, False
            l.route_i, l.backoff, l.next_try = 0, 0.0, now
            return
        if cause not in REFUSED:
            l.round_soft = True
        if not shut:
            l.route_i += 1      # a shut route left the list: the next one slid into its place
        if l.route_i < len(self.cands(l)):
            l.next_try = now
            return
        l.route_i = 0
        soft, l.round_soft = l.round_soft, False
        if soft:
            l.refused_backoff = 0.0
            l.backoff = min(BACKOFF_MAX, max(1.0, l.backoff * 2 if l.backoff else 1.0))
            l.next_try = now + l.backoff
        else:
            l.refused_backoff = min(REFUSED_BACKOFF_MAX, l.refused_backoff * 2 if l.refused_backoff else REFUSED_BACKOFF)
            l.next_try = now + l.refused_backoff

    def hub_fail(self, l, why, now):
        """The hub gave no certificate: no route would do better. A refusal waits
        REFUSED_BACKOFF doubling; a hub that is down or erring is asked again
        after TICK doubling to BACKOFF_MAX — a request still asks at once (WAKE_MIN)."""
        cause = classify(why)
        l.fails += 1
        l.err, l.cause, l.err_ts = why, cause, now
        l.bad_since = l.bad_since or now
        l.phase = "down"
        l.streak += 1
        self.went_down(l, why, cause, now)
        if cause in REFUSED:
            l.refused_backoff = min(REFUSED_BACKOFF_MAX, l.refused_backoff * 2 if l.refused_backoff else REFUSED_BACKOFF)
            l.next_try = now + l.refused_backoff
        else:
            l.backoff = min(BACKOFF_MAX, max(TICK, l.backoff * 2 if l.backoff else TICK))
            l.next_try = now + l.backoff

    def alert(self, l, now):
        """FQAR: a wanted link down ALERT_SECS (ALERT_REFUSED_SECS for a refusal)
        raises one notice naming the cause; it coming back greys it to 「已恢复」."""
        if l.phase == "up":
            if l.alerted:
                notice(["amend", l.alerted, "info", "到 %s（%s）的连接已恢复" % (l.machine, l.login)])
                l.alerted = ""
            return
        if l.alerted or not l.down_since:
            return
        limit = ALERT_REFUSED_SECS if l.cause in REFUSED else ALERT_SECS
        if now - l.down_since < limit:
            return
        l.alerted = "peerlink:%s@%s:%d" % (l.machine, l.login, int(l.down_since))
        text = "到 %s（%s）的连接断了 %s · %s：%s" % (
            l.machine, l.login, ago(now - l.down_since), CAUSE_WORDS.get(l.cause, l.cause),
            _redact(" ".join((l.err or "").split()))[:120])
        notice(["notify", "error" if l.cause in REFUSED else "warn", text,
                "--next", "fleet-peerlink.py status 看详情；在那台机器上的会话暂时进不去",
                "--source", "peerlink", "--kind", "alert", "--tag", l.alerted, "--no-draw"])
        self.event(l, "提醒：" + text)

    def drop(self, l, why, now, exit_master=True):
        """Kill the master, clear the path, rebuild on the next beat."""
        if exit_master and os.path.exists(l.sock):
            ssh_run(["-S", l.sock, "-O", "exit", l.host], timeout=3)
        if l.proc is not None:
            kill_pid(l.proc.pid)
            l.proc = None
        if l.pid:
            kill_pid(l.pid)
        for p in (l.verify,):
            if p:
                try:
                    p[0].kill()
                    p[0].wait(timeout=1)
                except (OSError, subprocess.TimeoutExpired):
                    pass
        l.verify = l.probe = None
        unlink(l.sock)
        l.pid = 0
        l.phase = "down"
        l.strikes = l.probe_strikes = 0
        if why:
            self.event(l, why)

    def probe_good(self, l, ms):
        """A channel probe answered: its round trip booked, a strike streak cleared;
        once a minute (E2E_SECS) a `probe` line in the ledger (FQAR)."""
        l.rtt_ms = ms
        now = time.time()
        if now - l.ledger_probe >= E2E_SECS - 1:
            l.ledger_probe = now
            self.ledger(l, "probe", "ok", "check %s · true %dms" % (
                "%dms" % l.check_ms if isinstance(l.check_ms, int) else "—", ms), now, rtt=ms)
        if l.probe_strikes:
            self.event(l, "新通道恢复（之前 %d 次不通）" % l.probe_strikes)
            l.probe_strikes = 0

    def start(self, l, now):
        l.rebuild_why = l.rebuild_why or ("rebuilt" if l.since else "built")
        # a master already on the path (one we lost track of, or a stray): it is
        # adopted only after it says who it is logged in as
        ok, pid = master_check(l.sock, l.host)
        if ok:
            l.pid, l.proc, l.since, l.phase = pid, None, now, "connecting"
            if l.rebuild_why == "built":
                l.rebuild_why = "adopted"
            return
        unlink(l.sock)
        l.last_try = now
        opts, why = peer_opts(l.machine, fresh=l.fresh_cert)
        l.fresh_cert = False
        if opts is None:
            # a hub that is down is asked again soon (TICK doubling to BACKOFF_MAX,
            # and a request asks at once); a refusal waits minutes (FQAR)
            self.hub_down = why
            self.hub_fail(l, why, now)
            return
        self.hub_down = ""
        l.hub_relay = bool(opts)
        cands = self.cands(l)
        l.host, l.port, l.route, l.kind = cands[l.route_i % len(cands)]
        if l.kind in ("peer-relay", "hub-relay"):
            proxy = [sys.executable, os.path.abspath(__file__), "peer-proxy", l.machine]
            opts += ["-o", "ProxyCommand=" + " ".join(shlex.quote(a) for a in proxy)]
        argv = ssh_cmd() + opts + (["-p", str(l.port)] if l.port else []) + ["-M", "-N", "-o", "ControlPersist=no", "-o", "ServerAliveInterval=2",
                                   "-o", "ServerAliveCountMax=3", "-o", "BatchMode=yes",
                                   "-o", "ConnectTimeout=%d" % max(1, int(CONNECT)),
                                   "-S", l.sock, "-l", l.login, l.host]
        try:
            errf = open(l.sock[:-5] + ".err", "w")
            # its own session: a keeper stopped by launchd / systemd (an install switch
            # restarts it) does not take its masters' process group with it — under
            # `all` they outlive it and the next keeper adopts them (issue #3482)
            l.proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=errf,
                                      start_new_session=True)
            errf.close()
        except OSError as e:
            self.fail(l, "ssh did not start: %s" % e, now)
            return
        l.pid, l.since, l.phase = l.proc.pid, now, "connecting"

    def err_lines(self, l):
        try:
            return [x for x in open(l.sock[:-5] + ".err", encoding="utf-8", errors="replace").read().splitlines() if x.strip()]
        except OSError:
            return []

    def last_err(self, l):
        """The line that says why: the one the class comes from (a ProxyCommand's
        «426» before ssh's «Connection closed»), else ssh's last."""
        lines = self.err_lines(l)
        if not lines:
            return ""
        whole = classify("\n".join(lines[-20:]))
        for x in lines[-20:]:
            if classify(x) == whole:
                return x
        return lines[-1]

    def step(self, l, now):
        if l.phase == "down":
            if now >= l.next_try:
                self.start(l, now)
            return
        if l.phase == "connecting":
            if l.proc is not None and l.proc.poll() is not None:
                why = self.last_err(l) or "ssh exited %s" % l.proc.returncode
                l.proc = None
                self.drop(l, "", now, exit_master=False)
                self.fail(l, why, now)
                return
            ok, pid = master_check(l.sock, l.host)
            if ok:
                if pid and l.pid and pid != l.pid and l.proc is not None:
                    pass   # an ssh wrapper's child: trust what the master says
                l.pid = pid or l.pid
                cmd = ssh_cmd() + ["-S", l.sock, "-o", "ControlMaster=no", "-l", l.login, l.host, "id", "-un"]
                try:
                    l.verify = (subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                                 stderr=subprocess.DEVNULL), now)
                    l.phase = "verifying"
                except OSError as e:
                    self.drop(l, "", now)
                    self.fail(l, "id -un did not start: %s" % e, now)
                return
            if now - l.since > CONNECT:
                self.drop(l, "", now)
                self.fail(l, self.last_err(l) or "no master after %ds" % CONNECT, now)
            return
        if l.phase == "verifying":
            p, t0 = l.verify
            if p.poll() is None:
                if now - t0 > 10:
                    self.drop(l, "", now)
                    self.fail(l, "id -un did not answer", now)
                return
            got = (p.stdout.read() or b"").decode("utf-8", "replace").strip()
            l.verify = None
            if p.returncode != 0 or got != l.login:
                why = "登录不符：连上的是 %s，要的是 %s" % (got or "?", l.login)
                self.drop(l, why, now)
                self.fail(l, why, now)
                return
            l.phase, l.since, l.last_check = "up", now, now
            l.err, l.bad_since = "", 0.0
            self.event(l, l.rebuild_why or "built")
            self.ledger(l, "up", "ok", "%s via %s" % (l.rebuild_why or "built", l.route), now)
            l.rebuild_why = ""
            l.last_probe = 0.0
            l.cause, l.streak, l.round_soft, l.refused_backoff = "ok", 0, False, 0.0
            l.repinned, l.down_since, l.up_since, l.ledger_probe = False, 0.0, now, now
            l.relay_err = ""
            if l.kind == "hub-relay":
                l.route_i = 0       # the next rebuild tries the direct routes first again
            return
        # up: file there · master alive · -O check answers · a channel opens
        why = ""
        if not os.path.exists(l.sock):
            why = "控制文件没了"
        elif l.pid and not l.alive():
            why = "主进程没了"
        else:
            t_check = time.time()
            rc, pid, err = master_check_rc(l.sock, l.host)
            if rc == 0:
                l.check_ms = int((time.time() - t_check) * 1000)
            if rc != 0:
                if not os.path.exists(l.sock):
                    why = "控制文件没了"
                elif l.pid and not l.alive():
                    why = "主进程没了"
                elif l.pid and l.strikes + 1 < CHECK_STRIKES:
                    # the master lives and its file is there: a check that did not
                    # answer (a loaded machine) is a strike, not a teardown — the
                    # phase stays up, fails / err untouched; the event keeps the 2 s beat
                    l.strikes += 1
                    self.event(l, "检查没回应（%s，第 %d/%d 次；主进程还在，先不重建）" % (
                        "超时 %gs" % CHECK_SECS if rc == 124 else
                        "rc %s：%s" % (rc, (err.strip().splitlines() or ["?"])[-1][:80]),
                        l.strikes, CHECK_STRIKES))
                    return
                else:
                    why = "ssh -O check 不通" + ("（连续 %d 次）" % (l.strikes + 1) if l.strikes else "")
            elif pid and l.pid and pid != l.pid:
                why = "控制文件换了主人（pid %s，不是 %s）" % (pid, l.pid)
            elif l.strikes:
                self.event(l, "检查恢复（之前 %d 次没回应）" % l.strikes)
                l.strikes = 0
        if l.probe and not why:
            res, t0 = l.probe
            base = detail = ""
            if res:
                l.probe = None
                if res[0] == 0:
                    self.probe_good(l, res[1])
                elif res[0] == 124:     # ssh_run's own PROBE_WAIT ran out
                    base = "新通道没回应"
                else:
                    base, detail = "新通道开不了", "exit %s" % res[0]
            elif now - t0 > PROBE_WAIT:
                l.probe = None
                base = "新通道没回应"
            if base:
                if l.pid and l.alive() and l.probe_strikes + 1 < PROBE_STRIKES:
                    # the master lives: one new channel that failed or answered late
                    # (a loaded machine) is a strike — phase up, fails / err untouched;
                    # the next probe goes at once (the event keeps the 2 s beat)
                    l.probe_strikes += 1
                    self.event(l, "%s（%s第 %d/%d 次；主进程还在，先不重建）" % (
                        base, detail + "，" if detail else "", l.probe_strikes, PROBE_STRIKES))
                    l.last_probe = now - PROBE
                else:
                    k = l.probe_strikes + 1
                    bits = [b for b in (detail, "连续 %d 次" % k if k > 1 else "") if b]
                    why = base + ("（%s）" % "，".join(bits) if bits else "")
        if why:
            # the first loss is rebuilt at once; a link that keeps falling over
            # within a minute of coming up backs off 1 → 30 s
            again = now - l.since <= 60 and now - l.last_loss <= 60
            self.drop(l, "重建：" + why, now)
            l.fails += 1
            l.err, l.cause, l.err_ts = why, classify(why), now
            self.went_down(l, why, l.cause, now)
            l.bad_since = l.bad_since or now
            l.last_loss = now
            l.backoff = min(BACKOFF_MAX, max(1.0, l.backoff * 2 if l.backoff else 1.0)) if again else 0.0
            l.next_try = now + l.backoff
            l.rebuild_why = "rebuilt (%s)" % why
            if l.next_try <= now:
                self.start(l, now)
            return
        l.last_check = now
        if not l.probe and now - l.last_probe >= min(PROBE, E2E_SECS):
            # a channel opened on the master, timed: the round trip, and the proof
            # a new channel still opens (the certificate is long gone by now)
            res = []
            cmd = ["-S", l.sock, "-o", "ControlMaster=no", "-l", l.login, l.host, "true"]

            def probe(res=res, cmd=cmd):
                t = time.time()
                rc = ssh_run(cmd, timeout=PROBE_WAIT)[0]
                res.extend((rc, int((time.time() - t) * 1000)))
            threading.Thread(target=probe, daemon=True).start()
            l.probe, l.last_probe = (res, now), now

    def adopt_leftovers(self):
        """Control files left by a keeper that died: verified like any start."""
        try:
            names = os.listdir(D)
        except OSError:
            return
        for n in names:
            if not n.endswith(".sock") or "@" not in n:
                continue
            m, _, lg = n[:-5].rpartition("@")
            if not (safe(m) and safe(lg)) or (m, lg) in self.links:
                continue
            l = Link(m, lg, self.prev.get((m, lg)))
            if not l.want_ts:
                l.want_ts = time.time()
            self.links[(m, lg)] = l

    def save(self, now):
        links = [self.links[k].dump() for k in sorted(self.links)]
        write_json(STATE, {"v": 1, "pid": os.getpid(), "ts": round(now, 3), "me": home_label(),
                           "login": me_login(), "views": self.views, "hub_down": self.hub_down,
                           "mode": self.mode, "peers_err": self.peers_err, "beat": self.beat_secs,
                           "links": links, "events": self.events})
        self.saved_at = time.time()

    def refresh_peers(self, now):
        """Ask the hub for your logins every PEERS_SECS, off the beat (a thread):
        an answer replaces the list (and peers.json), a hub that is down keeps the
        last one, no hub here keeps nothing and closes nothing."""
        if self.peers_job:
            res, t0 = self.peers_job
            if not res:
                return
            self.peers_job = None
            ans, err = res[0]
            self.peers_err = err
            self.peers_ok = ans is not None
            if ans is not None:
                self.peers = ans["peers"]
                # the one copy person_login reads (the account table's rows): a
                # new account is in it on the next ask, no restart of anything
                try:
                    write_json(PEERS, dict(ans, ts=round(now, 3)))
                except OSError:
                    pass
            elif not err:
                self.peers = None       # no hub here (rc 3): nothing to go by
            return
        if self.peers_at and now - self.peers_at < (PEERS_SECS if now < self.active_until else max(PEERS_SECS, IDLE_TICK)):
            return
        self.peers_at = now
        res = []
        threading.Thread(target=lambda: res.append(fetch_peers()), daemon=True).start()
        self.peers_job = (res, now)

    def beat(self, now):
        self.views = live_thin_views()
        if self.views:
            self.active_until = max(self.active_until, now + ACTIVE_SECS)
        self.mode = mode()
        self.refresh_peers(now)
        peers = peer_map(self.peers)
        if self.mode == "all":
            want = set(peers) | wanted_targets()
        else:
            want = wanted_targets() if self.views else set()
        for k in want:
            if k not in self.links:
                self.links[k] = Link(k[0], k[1], self.prev.get(k))
            self.links[k].want_ts = now
        for k, l in self.links.items():
            routes = (peers.get(k) or {}).get("routes") or []
            if routes != l.routes:
                l.closed = set()    # the doors may be others now
                # new ways in: a down link tries them on this beat, not after the
                # backoff the old ones built up (issue #3968)
                if l.phase == "down" and l.next_try > now:
                    l.route_i, l.backoff, l.next_try = 0, 0.0, now
                elif l.phase != "up":
                    l.new_routes = True     # mid-attempt: its failure tries them at once
            l.routes = routes
        for k in list(self.links):
            l = self.links[k]
            if k not in want:
                # all: held until the hub says the login is no longer yours;
                # demand: closed FLEET_PEERLINK_LINGER after it was last wanted
                why = ""
                if self.mode == "all":
                    if self.peers_ok:
                        why = "关闭：已不是你的登录"
                elif now - l.want_ts > LINGER:
                    why = "关闭：没人要了"
                if why:
                    if l.phase != "down" or os.path.exists(l.sock):
                        self.drop(l, why, now)
                    self.ledger(l, "down", "ok", why, now)
                    if l.alerted:
                        notice(["amend", l.alerted, "info", "到 %s（%s）的连接已关闭（%s）" % (l.machine, l.login, why)])
                    del self.links[k]
                    continue
            self.step(l, now)
            self.alert(l, now)
        if not any(l.phase == "down" and l.err.startswith("入口") for l in self.links.values()):
            self.hub_down = ""

    def close_all(self):
        """The keeper is going. `demand`: every link closes. `all` (issue #3482): an
        up master stays for the next keeper, which adopts it after `id -un` —
        a restart must not cost every link a rebuild; one not up yet closes."""
        now = time.time()
        for l in self.links.values():
            if l.phase == "up" and self.mode == "all":
                self.event(l, "交给下一个管理者")
                l.proc = None
                continue
            if l.phase != "down":
                self.drop(l, "关闭：管理者退出", now)
                self.ledger(l, "down", "ok", "关闭：管理者退出", now)
        self.save(now)

    def on_wake(self, now):
        """A request (#4359): look now, and a down link is tried now — except
        (FQAR) a refusal waits its backoff out, and any other down link is tried
        no sooner than WAKE_MIN after its last try (a pane waiting on 「正在连…」
        wakes the keeper every second)."""
        self.active_until = max(self.active_until, now + ACTIVE_SECS)
        for l in self.links.values():
            if l.phase == "down" and l.cause not in REFUSED:
                l.next_try = min(l.next_try, max(now, l.last_try + WAKE_MIN))

    def woken(self):
        m = wake_mtime()
        if m and m != self.wake_seen:
            self.wake_seen = m
            return True
        return False

    def heartbeat(self):
        os.makedirs(RUNS, exist_ok=True)
        p = os.path.join(RUNS, str(os.getpid()))
        with open(p, "w") as f:
            f.write("%d\n" % os.getpid())

    def run(self):
        holder = self.lock()
        if holder:
            say("another keeper holds %s (pid %s) — exiting" % (LOCK, holder))
            return 3
        stop = []
        signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
        signal.signal(signal.SIGINT, lambda *_: stop.append(1))
        self.adopt_leftovers()
        try:
            while not stop:
                now = time.time()
                if not self.still_mine():
                    holder = self.lock()
                    if holder:
                        say("%s now belongs to pid %s — this keeper quits" % (LOCK, holder))
                        return 0      # its masters are the new keeper's to adopt
                self.heartbeat()
                if self.woken():
                    self.on_wake(now)
                if env("FLEET_PEERLINK", "1") != "0":
                    self.beat(now)
                active = time.time() < self.active_until
                busy = any(l.phase in ("connecting", "verifying") or
                           (active and l.phase == "down" and l.next_try - now < TICK)
                           for l in self.links.values())
                self.beat_secs = 0.2 if busy else TICK if active else IDLE_TICK
                self.save(now)
                end = time.time() + self.beat_secs
                # FQAR: every up link is probed end to end at least every E2E_SECS,
                # the quiet beat included — the wait ends when the first is due, but
                # never sooner than TICK (a probe a strike held back is no spin)
                due = [l.last_probe + E2E_SECS for l in self.links.values() if l.phase == "up" and not l.probe]
                if due:
                    end = min(end, max(min(due), time.time() + TICK))
                # the quiet beat polls once a second, never forking
                step = 0.1 if active or busy else 1.0
                while not stop and time.time() < end:
                    time.sleep(step)
                    # the cheap half of the check between beats: a vanished file or
                    # master is acted on at once, not at the next beat
                    if any(l.phase == "up" and (not os.path.exists(l.sock) or not l.alive())
                           for l in self.links.values()):
                        break
                    # the hub's answer is in: act on new routes now, not a beat later
                    # (an unchanged answer is only booked — #4359: no beat for it)
                    if self.peers_job and self.peers_job[0]:
                        before = json.dumps(self.peers, sort_keys=True)
                        self.refresh_peers(time.time())
                        if json.dumps(self.peers, sort_keys=True) != before:
                            break
                    # a channel probe answered (#4359): a failed one is acted on now,
                    # a good one only booked
                    done = [l for l in self.links.values() if l.probe and l.probe[0]]
                    if any(l.probe[0][0] != 0 for l in done):
                        break
                    for l in done:
                        ms, l.probe = l.probe[0][1], None
                        self.probe_good(l, ms)
                    # a request (#4359)
                    if wake_mtime() != self.wake_seen:
                        break
                    # quiet, the state's ts still says "running" (STALE)
                    if time.time() - self.saved_at >= max(1.0, STALE / 3):
                        self.save(time.time())
        finally:
            unlink(os.path.join(RUNS, str(os.getpid())))
        self.close_all()
        return 0


def wake():
    """Tell the keeper someone wants a link now (issue #4359): touch peerlink/.wake.
    It answers within a second, checks the links and rebuilds a down one at once."""
    try:
        fd = os.open(WAKE, os.O_WRONLY | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0), 0o600)
        try:
            os.utime(fd if os.utime in os.supports_fd else WAKE, None)
        finally:
            os.close(fd)
    except OSError:
        pass


def wake_mtime():
    try:
        return os.stat(WAKE).st_mtime_ns
    except OSError:
        return 0


# --- readers -----------------------------------------------------------------------------
def healthy_sock(machine, login):
    """The socket of an up link, judged the keeper's way (BREAK-IT
    peerlink-sock-slow-check): an `-O check` that answers is the proof; one that does
    not is tried once more, and still nothing is NOT "no link" while the file is
    there, the master state.json names lives, the keeper is running and holds the
    link up — tearing down is the keeper's strikes' call, not this reader's. Hard
    evidence is "" at once: file gone, master gone, file owned by another pid, or a
    keeper that stopped (its state is no word)."""
    st = read_json(STATE, {})
    fresh = time.time() - float(st.get("ts") or 0) <= STALE
    for l in st.get("links") or []:
        if l.get("machine") == machine and l.get("login") == login and l.get("phase") == "up":
            s = l.get("sock") or ""
            host = l.get("host") or ssh_host(machine)
            try:
                want = int(l.get("pid") or 0)
            except (TypeError, ValueError):
                want = 0
            for _ in range(2):
                if not s or not os.path.exists(s):
                    return ""
                rc, pid, _ = master_check_rc(s, host)
                if rc == 0:
                    return "" if pid and want and pid != want else s
                if rc == -1 or not os.path.exists(s) or (want and not pid_alive(want)):
                    return ""
            if fresh and want and pid_alive(want) and int(l.get("strikes") or 0) < CHECK_STRIKES:
                return s
            return ""
    return ""


def link_host(machine, login):
    """The address the link dialled (a channel on its master names the same one —
    the bare name may not resolve here, issue #3482), else ssh_host(machine)."""
    for l in read_json(STATE, {}).get("links") or []:
        if l.get("machine") == machine and l.get("login") == login and l.get("host"):
            return l["host"]
    return ssh_host(machine)


def cmd_sock(args):
    if len(args) != 2 or not (safe(args[0]) and safe(args[1])):
        sys.stderr.write("usage: fleet-peerlink.py sock <machine> <login>\n")
        return 2
    wake()
    s = healthy_sock(args[0], args[1])
    if not s:
        return 1
    print(s)
    return 0


def up_sock(machine, login):
    """The link's control socket while state.json says it is up and its file is
    there — no `-O check` (C4's switch path: the channel it opens IS the check, and
    a failed one falls back to the window's own wait). "" otherwise."""
    for l in read_json(STATE, {}).get("links") or []:
        if l.get("machine") == machine and l.get("login") == login and l.get("phase") == "up":
            s = l.get("sock") or ""
            if s and os.path.exists(s):
                return s
    return ""


def remote_bin():
    return env("FLEET_REMOTE_BIN", ".claude/fleet/bin")


def via_view(view):
    """The id of the 看台 this machine keeps on the far one for `view` (共同约定 1)."""
    return "%s-via-%s" % (view, home_label())


def pane_opt(name, value=None):
    """Read (value None) or set ("" unsets) an option of this pane's own window."""
    pane = env("TMUX_PANE")
    if not pane or not env("TMUX"):
        return ""
    if value is None:
        try:
            return subprocess.run(["tmux", "display-message", "-p", "-t", pane, "#{%s}" % name],
                                  capture_output=True, text=True, timeout=3).stdout.strip()
        except (OSError, subprocess.TimeoutExpired):
            return ""
    args = ["set-option", "-w", "-t", pane] + (["-u", name] if value == "" else [name, value])
    try:
        subprocess.run(["tmux"] + args, capture_output=True, timeout=3)
    except (OSError, subprocess.TimeoutExpired):
        pass
    return value


def view_watched(view):
    """Is a person looking at the 看台 `view` here? True while a PERSON's client is on
    its session (`<fleet>@view-<view>`, or the uniquely-suffixed `-x<pid>` one an
    attach made when the name was taken, #1907) — the rule's clients
    (bin/fleet_clients.py: no control-mode or resident client counts), False while it
    is there with none (a kept 看台, issue #2763), None when that is not known (no
    tmux, no such session): never paused on no word."""
    if not env("TMUX"):
        return None
    try:
        r = subprocess.run(["tmux", "list-sessions", "-F", "#{session_name}"],
                           capture_output=True, text=True, timeout=3)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if r.returncode != 0:
        return None
    mine = set()
    for name in r.stdout.splitlines():
        _, at, v = name.rpartition("@view-")
        if at and (v == view or v.startswith(view + "-x")):
            mine.add(name)
    if not mine:
        return None
    if BIN not in sys.path:
        sys.path.insert(0, BIN)
    try:
        import fleet_clients
    except ImportError:
        return None
    rows = fleet_clients.person_clients(["tmux"], "#{client_session}", timeout=3)
    if rows is None:
        return None
    return any(row.strip() in mine for row in rows)


# A peer window of a 看台 nobody is looking at stops streaming (BREAK-IT
# peer-window-idle-floods-link): every peer window of every 看台 — the kept ones
# included — rides the ONE standing link to that machine, so the far screens of the
# windows nobody watches queued ahead of the watched window's keystroke echo on one
# TCP stream (live: 2.7–5.4 s an echo at ~190 ms RTT, worse with each kept 看台).
# Unwatched this long ⇒ the channel is closed; a client back ⇒ it reconnects at once,
# landing where it was (@peer_cur). 0 = never pause.
PEER_IDLE = max(0.0, fenv("FLEET_PEER_IDLE_SECS", 15))
PEER_POLL = max(0.2, fenv("FLEET_PEER_POLL_SECS", 1))


def pane_ride(argv, view):
    """Run the pane's channel; close it once its 看台 has had no client for
    PEER_IDLE. (rc, paused)."""
    proc = subprocess.Popen(argv)
    away = None
    while True:
        try:
            return proc.wait(timeout=PEER_POLL), False
        except subprocess.TimeoutExpired:
            pass
        if not PEER_IDLE:
            continue
        if view_watched(view) is False:
            away = away or time.time()
            if time.time() - away >= PEER_IDLE:
                break
        else:
            away = None
    proc.terminate()
    try:
        proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
    return proc.returncode, True


def cmd_pane(args):
    """C4's pane program: the view onto <machine> as <login>, riding the link.
    Each (re)connect lands on what the window asks for: `@peer_want` (a go that
    found the link down), else `@peer_cur` (what it showed), else the far 看台's
    own cur= (`--resume`). While its 看台 has no client (kept, issue #2763) the
    channel is closed after PEER_IDLE and opened again when one comes back."""
    if len(args) != 3 or not all(safe(a) for a in args):
        sys.stderr.write("usage: fleet-peerlink.py pane <machine> <login> <view>\n")
        return 2
    machine, login, view = args
    wake()
    base = "bash %s/fleet-remote-view.sh attach --thin --view %s" % (remote_bin(), shlex.quote(via_view(view)))
    said, pause = False, 0.5
    while True:
        s = healthy_sock(machine, login)
        if not s:
            wake()      # waiting on it: the keeper rebuilds it now, not at its quiet beat
            if not said:
                sys.stdout.write("\r\n正在连 %s（%s）…\r\n" % (machine, login))
                sys.stdout.flush()
                said = True
            time.sleep(1)
            continue
        said = False
        want = pane_opt("@peer_want")
        land = want or pane_opt("@peer_cur")
        tgt = land[4:] if land.startswith("wid:") else ""
        remote = base + (" --want %s" % shlex.quote(tgt) if tgt else " --resume")
        if want:
            pane_opt("@peer_cur", want)
            pane_opt("@peer_want", "")
        t0 = time.time()
        rc, paused = pane_ride(ssh_cmd() + ["-S", s, "-o", "ControlMaster=no", "-tt", "-l", login,
                                            link_host(machine, login), remote], view)
        if paused:
            sys.stdout.write("\033[H\033[2J\r\n没人在看这个看台：到 %s 的画面已暂停，回来时自动接上。\r\n" % machine)
            sys.stdout.flush()
            while view_watched(view) is False:
                time.sleep(PEER_POLL)
            pause = 0.5
            continue
        if rc == 0:
            return 0
        sys.stdout.write("\r\n到 %s 的连接断了，等它回来…\r\n" % machine)
        sys.stdout.flush()
        # a far end that keeps refusing at once (no fleet there) is not asked every second
        pause = 0.5 if time.time() - t0 > 30 else min(pause * 2, 15.0)
        time.sleep(pause)


def keepers():
    n = 0
    try:
        for p in os.listdir(RUNS):
            f = os.path.join(RUNS, p)
            if p.isdigit() and pid_alive(int(p)) and time.time() - os.path.getmtime(f) < max(10, 3 * TICK):
                n += 1
    except OSError:
        pass
    return n


def ago(secs):
    secs = max(0, int(secs))
    if secs < 60:
        return "%ds" % secs
    if secs < 3600:
        return "%dm" % (secs // 60)
    return "%dh" % (secs // 3600)


def judge():
    """(rc, line, state): 0 ok · 1 WARN · 2 no state (no row)."""
    if not os.path.exists(STATE):
        return 2, "", {}
    st = read_json(STATE, {})
    now = time.time()
    links = st.get("links") or []
    warns, parts = [], []
    if now - float(st.get("ts") or 0) > STALE:
        warns.append("管理者没在跑（state.json %s 没更新）" % ago(now - float(st.get("ts") or 0)))
    k = keepers()
    if k > 1:
        warns.append("锁外发现第二个 run 进程（%d 个在跑）" % k)
    # each other end: 已连上 · 重连中 · 连不上（why） — the last one WARNs (issue #3482)
    for l in links:
        name = "%s@%s" % (l.get("machine"), l.get("login"))
        if l.get("phase") == "up":
            rtt = l.get("rtt_ms")
            parts.append("%s 已连上 · 路线 %s · %s · 往返 %s · 失败 %d" % (
                name, l.get("route") or l.get("host"), ago(now - float(l.get("since") or now)),
                "%dms" % rtt if isinstance(rtt, int) else "—", int(l.get("fails") or 0)))
            continue
        err = l.get("err") or l.get("phase")
        bad = float(l.get("bad_since") or 0)
        if (err or "").startswith("登录不符"):
            warns.append("%s 登录不符" % name)
        elif (err or "").startswith("入口"):
            warns.append("%s 开不了新连接：%s" % (name, err))
        elif bad and now - bad > BAD_WARN:
            warns.append("%s 连不上已 %s：%s" % (name, ago(now - bad), err))
        else:
            parts.append("%s 重连中（%s）· 失败 %d" % (name, err, int(l.get("fails") or 0)))
            continue
        parts.append("%s 连不上：%s · 失败 %d%s" % (name, err, int(l.get("fails") or 0),
                                                 " · 中转也不通：%s" % l["relay_err"][:80] if l.get("relay_err") else ""))
    md = st.get("mode") or "demand"
    if links:
        head = "%d 条常开连接（%s）" % (len(links), "全连" if md == "all" else "按需")
    elif md == "all":
        head = "没有常开连接（全连：没有你在别的机器上的登录）"
    else:
        head = "没有常开连接（无看台）" if not st.get("views") else "没有常开连接"
    if st.get("peers_err"):
        ts = accounts_doc().get("ts")
        age = " · %s 前的" % ago(time.time() - ts) if isinstance(ts, (int, float)) else ""
        head += "；对端名单用上次的（%s%s）" % (st.get("peers_err"), age)
    line = head + ("：" + " ; ".join(parts) if parts else "")
    if warns:
        return 1, "；".join(warns) + " — " + line, st
    return 0, line, st


def cmd_status(args):
    rc, line, st = judge()
    if "--json" in args:
        print(json.dumps({"rc": rc, "line": line, "state": st}, ensure_ascii=False))
        return rc
    if rc == 2:
        if "--check" not in args:
            print("peerlink: never ran on this login")
        return 2
    print(line)
    if "--check" not in args:
        for e in (st.get("events") or [])[-10:]:
            print("  %s %s@%s %s" % (time.strftime("%H:%M:%S", time.localtime(e.get("ts") or 0)),
                                     e.get("machine"), e.get("login"), e.get("what")))
    return rc


def link_for(machine, login=""):
    """(machine, login, sock, host) of the UP link to <machine> — matched as named,
    else by this machine's label rule; <login> picks one, else this login's name,
    else the only one. None when no link is up."""
    links = [l for l in read_json(STATE, {}).get("links") or [] if l.get("phase") == "up"]
    want = (machine or "").lower()
    cands = [l for l in links if (l.get("machine") or "").lower() == want] \
        or [l for l in links if label(l.get("machine") or "") == label(machine)]
    if login:
        cands = [l for l in cands if l.get("login") == login]
    elif len(cands) > 1:
        cands = [l for l in cands if l.get("login") == me_login()] or cands[:1]
    for l in cands:
        s = l.get("sock") or ""
        if s and os.path.exists(s):
            return l["machine"], l["login"], s, l.get("host") or ssh_host(l["machine"])
    return None


def cmd_exec(args):
    login, words = "", []
    if "--" in args:
        i = args.index("--")
        args, words = args[:i], args[i + 1:]
    # --tty: a program a person sits in (bin/fleet-direct-attach.sh), on this
    # terminal — the channel asks for a pty and takes this process's stdin
    tty = "--tty" in args
    args = [a for a in args if a != "--tty"]
    if len(args) == 3 and args[1] == "--login":
        login = args[2]
        args = args[:1]
    if len(args) != 1 or not words or not safe(args[0]) or (login and not safe(login)):
        sys.stderr.write("usage: fleet-peerlink.py exec <machine> [--login <l>] [--tty] -- <words…>\n")
        return 2
    wake()
    hit = link_for(args[0], login)
    if not hit:
        sys.stderr.write("fleet-peerlink: no link up to %s\n" % args[0])
        return 3
    _, l, sock, host = hit
    remote = " ".join(shlex.quote(w) for w in words)
    if tty:
        return subprocess.call(ssh_cmd() + ["-S", sock, "-o", "ControlMaster=no", "-tt", "-l", l, host, remote])
    return subprocess.call(ssh_cmd() + ["-S", sock, "-o", "ControlMaster=no", "-T", "-l", l, host, remote],
                           stdin=subprocess.DEVNULL)


def cmd_put(args):
    login = ""
    if len(args) == 4 and args[1] == "--login":
        login, args = args[2], [args[0], args[3]]
    if len(args) != 2 or not safe(args[0]) or (login and not safe(login)) or not os.path.isfile(args[1]):
        sys.stderr.write("usage: fleet-peerlink.py put <machine> [--login <l>] <local file>\n")
        return 2
    wake()
    hit = link_for(args[0], login)
    if not hit:
        sys.stderr.write("fleet-peerlink: no link up to %s\n" % args[0])
        return 3
    _, l, sock, host = hit
    # the name is kept as it is (the person's downloads show it), but never a path
    name = "".join("_" if c == "/" or ord(c) < 32 or ord(c) == 127 else c for c in os.path.basename(args[1]))
    name = name.lstrip(".") or "file"
    remote = ("umask 077; d=$(mktemp -d \"${TMPDIR:-/tmp}/fleet-peer-put.XXXXXX\") || exit 1; "
              "cat > \"$d\"/%s || { rm -rf \"$d\"; exit 1; }; printf '%%s\\n' \"$d\"/%s"
              % (shlex.quote(name), shlex.quote(name)))
    with open(args[1], "rb") as f:
        return subprocess.call(ssh_cmd() + ["-S", sock, "-o", "ControlMaster=no", "-T", "-l", l, host, remote],
                               stdin=f)


def free_port():
    so = socket.socket()
    try:
        so.bind(("127.0.0.1", 0))
        return so.getsockname()[1]
    finally:
        so.close()


def cmd_fwd(args):
    secs = env("FLEET_OPEN_PAGE_SECS", "1800")
    if len(args) == 5 and args[3] == "--secs":
        secs, args = args[4], args[:3]
    if len(args) != 3 or not (safe(args[0]) and safe(args[1])) or not args[2].isdigit() \
            or not 0 < int(args[2]) < 65536 or not secs.isdigit():
        sys.stderr.write("usage: fleet-peerlink.py fwd <machine> <login> <rport> [--secs N]\n")
        return 2
    wake()
    hit = link_for(args[0], args[1])
    if not hit:
        sys.stderr.write("fleet-peerlink: no link up to %s@%s\n" % (args[1], args[0]))
        return 3
    _, l, sock, host = hit
    for _ in range(3):
        lport = free_port()
        spec = "127.0.0.1:%d:127.0.0.1:%s" % (lport, args[2])
        rc, _, err = ssh_run(["-S", sock, "-O", "forward", "-L", spec, "-l", l, host], timeout=5)
        if rc == 0:
            break
    else:
        sys.stderr.write("fleet-peerlink: the master refused the forward (%s)\n" % err.strip()[:160])
        return 1
    # the cancel, detached: a forward never outlives its deadline (the master's end ends it too)
    try:
        subprocess.Popen([sys.executable, os.path.abspath(__file__), "unfwd", sock, host, l, spec, secs],
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         start_new_session=True, cwd="/")
    except OSError:
        pass
    print(lport)
    return 0


def cmd_unfwd(args):
    if len(args) != 5 or not args[4].isdigit():
        return 2
    sock, host, l, spec, secs = args
    time.sleep(int(secs))
    ssh_run(["-S", sock, "-O", "cancel", "-L", spec, "-l", l, host], timeout=5)
    return 0


def peer_proxy(args):
    """SSH ProxyCommand: node credential read in-process, never argv or environment.

    The dedicated endpoint applies peer-cert's ownership rule. The ordinary
    client relay still requires the person's device/session credential.
    """
    if len(args) != 1 or not safe(args[0]):
        return 2
    import urllib.parse
    import fleet_node_http
    pair = fleet_node_http.pair()
    if not pair:
        sys.stderr.write("fleet-peerlink: no node credential for peer relay\n")
        return 1
    hub, token = pair
    fc = connect_mod()
    if fc is None:
        return 1

    def opener(node, url, unused):
        path = "/v1/node/peer-relay"
        full = url.rstrip("/") + path + "?" + urllib.parse.urlencode({"node": node})
        headers = {"Authorization": fleet_node_http.auth("GET", full, token)}
        return fc.open_relay(node, url, "", path=path, headers=headers)

    return fc.proxy(args[0], hub, "", opener=opener)


def main(argv):
    if not argv:
        sys.stderr.write(__doc__)
        return 2
    cmd, args = argv[0], argv[1:]
    if cmd == "peer-proxy":
        return peer_proxy(args)
    if cmd == "run":
        return Keeper().run()
    if cmd == "sock":
        return cmd_sock(args)
    if cmd == "pane":
        return cmd_pane(args)
    if cmd == "status":
        return cmd_status(args)
    if cmd == "exec":
        return cmd_exec(args)
    if cmd == "put":
        return cmd_put(args)
    if cmd == "fwd":
        return cmd_fwd(args)
    if cmd == "unfwd":
        return cmd_unfwd(args)
    sys.stderr.write("fleet-peerlink: unknown command %r\n" % cmd)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
