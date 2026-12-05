#!/usr/bin/env python3
# bin-inventory: 人工入口 — 机器所有者自己装的每周 LaunchAgent（docs/dev/TOOL-TIDY.md）
"""fleet-tool-tidy.py — weekly tidy of the long-lived automation tools a GUI login
keeps open on one machine (docs/dev/TOOL-TIDY.md).

WHY: a host (mac-a, up four weeks) sat at memory pressure warn and the admission
gate held every new session, scheduled task and CI runner. The sessions held a
few GB; the rest was three tools nobody ever closes: an automation Chrome on a
CDP port with dozens of tabs left open for weeks, a desktop IDE (Electron) up
for days holding most of its size as compressed memory, one session's
playwright-mcp. Nothing watched them — memguard is scoped to the fleet's own
processes on purpose.

What one run does, each only when this login's config names it:

  browsers  for each CDP port listed: write the page list (id · title · url) to
            <backup_dir>/<name>-<port>-<ts>.json FIRST, then close via
            /json/close/<id> only the pages that were already open at the
            previous backup and are still open. A page opened since is never
            touched; the browser is never quit (its login state lives in it);
            at least `keep_min` (1) pages stay. A port whose process is not a
            browser with `profile` in its argv is skipped.
  apps      restart an app (a desktop IDE) that has run ≥ min_age_days AND
            whose process tree holds ≥ min_mb (RSS + compressed): quit
            (`quit` argv, else SIGTERM to its main process), wait for the tree
            to go, start again (`start` argv, else `open -a <bundle> --args`
            + the argv it had), and check the new process's argv is the old one.
  report    processes matching `report.match` (playwright-mcp …) whose tree
            holds ≥ report.min_mb: listed in the log (pid · user · owning agent
            pid · size), NEVER signalled — killing one breaks its session.

Busy ⇒ skip that item and say so in the log line: a weekday in `avoid_weekdays`,
a process matching `busy_procs`, a register task in `busy_tasks` whose status is
running (the node daemon's state.json), or an ESTABLISHED connection on the
tool's own listening port (`ports`; a browser's CDP port is implied). A register
this login cannot read (a seated daemon keeps it in its own 0770 directory) is
never read as «nothing running»: the item's summary says `busy_tasks unjudged`
and only the other three rules held. The app is
judged twice, `recheck_secs` apart, and only inside its `window` (HH:MM-HH:MM).

No config file ⇒ prints one line and exits 0, writing nothing, signalling
nothing. `--dry-run` prints what it would do and writes nothing (no backup, no
log, no close, no restart). Otherwise one summary line per run is appended to
<log>. Usage:

  fleet-tool-tidy.py [run] [--dry-run] [--config F] [--now YYYY-MM-DDTHH:MM]
  fleet-tool-tidy.py plist [--config F]   # print the LaunchAgent to install by hand

Test seams (the selftest's fake process table, never set in production):
FLEET_TOOL_TIDY_PS / _TOP / _LSOF name files read instead of running
ps / top / lsof; FLEET_NODE_STATE is the node daemon's state dir.
"""
import argparse
import datetime as dt
import fcntl
import glob
import json
import os
import pwd
import re
import shlex
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request



def logical_abspath(path):
    """An absolute path WITHOUT resolving links: the script is installed under
    <root>/current → <root>/<sha>/, and a release later removes <sha>/, so the
    LaunchAgent must name the path it was invoked by (through `current`), never
    the versioned directory realpath() would give. A relative path is joined to
    $PWD — the shell's logical cwd — when that is the same directory as the
    physical one; os.getcwd() is already resolved."""
    path = os.path.expanduser(path)
    if os.path.isabs(path):
        return os.path.normpath(path)
    base = os.getcwd()
    pwd = os.environ.get("PWD")
    if pwd and os.path.isabs(pwd):
        try:
            if os.path.samefile(pwd, base):
                base = pwd
        except OSError:
            pass
    return os.path.normpath(os.path.join(base, path))


def invoked_path():
    """This script as it was invoked. Python ≥ 3.9 makes __main__'s __file__
    absolute from the PHYSICAL cwd, so a relative invocation from inside a
    `current` link already lost the link there; sys.argv[0] keeps what was typed."""
    a0 = sys.argv[0] if sys.argv else ""
    try:
        if a0 and os.path.samefile(a0, __file__):
            return logical_abspath(a0)
    except OSError:
        pass
    return logical_abspath(__file__)


ME = invoked_path()
WEEKDAYS = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
AGENT_RE = re.compile(r"(^|/)(claude|codex)( |$)")


def conf_dir():
    return os.environ.get("FLEET_CONF_DIR") or os.path.expanduser("~/.config/claude-fleet")


def default_config():
    return os.path.join(conf_dir(), "tool-tidy.json")


def xp(p):
    return os.path.expanduser(str(p))


# ---- readings ---------------------------------------------------------------

def _seam(var, argv):
    path = os.environ.get(var)
    if path:
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                return f.read()
        except OSError:
            return ""
    try:
        return subprocess.run(argv, capture_output=True, text=True, errors="replace", timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def etime_secs(s):
    """ps etime: [[dd-]hh:]mm:ss → seconds; None when unreadable."""
    days = 0
    if "-" in s:
        d, s = s.split("-", 1)
        if not d.isdigit():
            return None
        days = int(d)
    parts = s.split(":")
    if not all(p.isdigit() for p in parts) or not 2 <= len(parts) <= 3:
        return None
    parts = [int(p) for p in parts]
    while len(parts) < 3:
        parts.insert(0, 0)
    return days * 86400 + parts[0] * 3600 + parts[1] * 60 + parts[2]


def proc_table():
    """{pid: {pid, ppid, uid, age, rss_mb, cmd}} from ONE ps."""
    out = {}
    text = _seam("FLEET_TOOL_TIDY_PS", ["/bin/ps", "-axww", "-o", "pid=,ppid=,uid=,etime=,rss=,command="])
    for line in text.splitlines():
        cols = line.split(None, 5)
        if len(cols) < 6 or not (cols[0].isdigit() and cols[1].isdigit() and cols[2].isdigit() and cols[4].isdigit()):
            continue
        out[int(cols[0])] = dict(pid=int(cols[0]), ppid=int(cols[1]), uid=int(cols[2]),
                                 age=etime_secs(cols[3]), rss_mb=int(cols[4]) / 1024.0, cmd=cols[5])
    return out


def size_mb(v):
    m = re.fullmatch(r"(\d+(?:\.\d+)?)([BKMGTP])\+?-?", v)
    return float(m.group(1)) * (1024 ** ("BKMGTP".index(m.group(2)) - 2)) if m else None


_cmprs = None


def cmprs_table():
    """{pid: compressed MB} from ONE `top -l 1` (ps cannot see it); {} when unread.
    Another login's process may read 0 without root — the report says RSS+cmprs
    as far as this login can see."""
    global _cmprs
    if _cmprs is None:
        _cmprs, started = {}, False
        for line in _seam("FLEET_TOOL_TIDY_TOP", ["/usr/bin/top", "-l", "1", "-stats", "pid,cmprs"]).splitlines():
            cols = line.split()
            if cols == ["PID", "CMPRS"]:
                started = True
                continue
            if started and len(cols) == 2 and cols[0].isdigit():
                n = size_mb(cols[1])
                if n is not None:
                    _cmprs[int(cols[0])] = n
    return _cmprs


def tree(procs, root):
    kids = {}
    for p in procs.values():
        kids.setdefault(p["ppid"], []).append(p["pid"])
    seen, todo = [], [root]
    while todo:
        pid = todo.pop()
        if pid in seen or pid not in procs:
            continue
        seen.append(pid)
        todo.extend(kids.get(pid, []))
    return seen


def tree_mb(procs, pids):
    c = cmprs_table()
    return sum(procs[p]["rss_mb"] + c.get(p, 0.0) for p in pids)


def established_ports(pids):
    """Local ports on which one of `pids` holds an ESTABLISHED TCP connection —
    the tool's own side of a client's connection, readable without root."""
    if not pids:
        return set()
    text = _seam("FLEET_TOOL_TIDY_LSOF", ["/usr/sbin/lsof", "-nP", "-a", "-p", ",".join(map(str, pids)),
                                          "-iTCP", "-sTCP:ESTABLISHED", "-Fpn"])
    ports, cur = set(), None
    for line in text.splitlines():
        if line.startswith("p") and line[1:].isdigit():
            cur = int(line[1:])
        elif line.startswith("n") and cur in pids and "->" in line:
            local = line[1:].split("->", 1)[0]
            port = local.rsplit(":", 1)[-1]
            if port.isdigit():
                ports.add(int(port))
    return ports


def node_state_path():
    return os.path.join(os.environ.get("FLEET_NODE_STATE") or "/var/db/fleet-node", "state.json")


def read_node_state():
    """(state, "") or (None, why it could not be read). On a seated machine
    state.json is a link into a 0770 directory of the daemon's own account, so a
    GUI login gets EACCES — busy_tasks then cannot be judged and the run must
    say so, never read it as «nothing running»."""
    path = node_state_path()
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f), ""
    except OSError as e:
        return None, "%s: %s" % (path, e.strerror or e.__class__.__name__)
    except ValueError:
        return None, "%s: not JSON" % path


def running_tasks(names):
    if not names:
        return []
    st, _ = read_node_state()
    out = []
    for r in (st.get("services") if isinstance(st, dict) else None) or []:
        if isinstance(r, dict) and r.get("name") in names and r.get("status") == "running":
            out.append(str(r.get("name")))
    return out


def unjudged_note(item):
    """One line for the summary when `busy_tasks` is configured but the register
    cannot be read; "" otherwise."""
    if not item.get("busy_tasks"):
        return ""
    _, why = read_node_state()
    if not why:
        return ""
    return "busy_tasks unjudged (%s) — only busy_procs / port connections / avoid_weekdays checked" % why


def gb(mb):
    return "%.1fG" % (mb / 1024.0)


# ---- the busy rule (shared) ---------------------------------------------------

def busy_reason(item, procs, own_pids, ports, now):
    day = WEEKDAYS[now.weekday()]
    if day in [str(d).lower()[:3] for d in item.get("avoid_weekdays") or []]:
        return "avoid_weekdays %s" % day
    for rx in item.get("busy_procs") or []:
        r = re.compile(rx)
        for p in procs.values():
            if p["pid"] not in own_pids and p["pid"] != os.getpid() and r.search(p["cmd"]):
                return "busy_procs pid %d" % p["pid"]
    hit = running_tasks(item.get("busy_tasks") or [])
    if hit:
        return "busy_tasks %s running" % ",".join(hit)
    live = established_ports(own_pids) & set(ports)
    if live:
        return "connection on port %s" % ",".join(map(str, sorted(live)))
    return ""


# ---- browsers ---------------------------------------------------------------

def cdp(port, path, timeout=10):
    with urllib.request.urlopen("http://127.0.0.1:%d%s" % (port, path), timeout=timeout) as r:
        return r.read().decode("utf-8", "replace")


def browser_main(procs, port):
    flag = "--remote-debugging-port=%d" % port
    m = [p for p in procs.values() if flag in p["cmd"].split() and "--type=" not in p["cmd"]]
    return m[0] if len(m) == 1 else (None if not m else "many")


def backup_ids(path):
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return None
    tabs = data.get("tabs") if isinstance(data, dict) else data
    if not isinstance(tabs, list):
        return None
    return {t["id"] for t in tabs if isinstance(t, dict) and isinstance(t.get("id"), str)}


def tidy_browser(b, cfg, procs, now, dry, out):
    name, port = str(b.get("name") or "browser"), int(b["port"])
    tag = "%s:%d" % (name, port)
    main = browser_main(procs, port)
    if main is None:
        return "%s not running" % tag
    if main == "many":
        return "%s skipped: two processes claim the port" % tag
    prof = b.get("profile")
    if prof and prof not in main["cmd"]:
        return "%s skipped: pid %d is not profile %s" % (tag, main["pid"], prof)
    why = busy_reason(b, procs, tree(procs, main["pid"]), [port] + list(b.get("ports") or []), now)
    if why:
        return "%s skipped: %s" % (tag, why)
    try:
        targets = json.loads(cdp(port, "/json/list"))
    except (OSError, ValueError, urllib.error.URLError) as e:
        return "%s skipped: /json/list failed (%s)" % (tag, e)
    pages = [t for t in targets if isinstance(t, dict) and t.get("type") == "page" and isinstance(t.get("id"), str)]
    bdir = xp(cfg.get("backup_dir") or "~/chrome-tab-backups")
    olds = sorted(glob.glob(os.path.join(bdir, "%s-%d-*.json" % (name, port))), key=os.path.getmtime)
    prev = None
    for path in reversed(olds):
        prev = backup_ids(path)
        if prev is not None:
            break
    close = [t for t in pages if prev and t["id"] in prev]
    keep_min = max(1, int(b.get("keep_min", 1)))
    while close and len(pages) - len(close) < keep_min:
        close.pop(0)          # /json/list lists the most recently used first: spare those
    stamp = now.strftime("%Y%m%d-%H%M%S")
    bpath = os.path.join(bdir, "%s-%d-%s.json" % (name, port, stamp))
    if prev is None:
        note = "first backup, nothing closed"
    else:
        note = "close %d of %d (open since last backup)" % (len(close), len(pages))
    if dry:
        for t in close:
            out("  would close %s  %s  %s" % (t["id"], (t.get("title") or "")[:60], t.get("url") or ""))
        return "%s %d pages: would %s; backup → %s" % (tag, len(pages), note, bpath)
    os.makedirs(bdir, exist_ok=True)
    tmp = bpath + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump({"tool": "fleet-tool-tidy", "port": port, "name": name, "at": now.isoformat(timespec="seconds"),
                   "tabs": [{"id": t["id"], "title": t.get("title") or "", "url": t.get("url") or ""} for t in pages]},
                  f, ensure_ascii=False, indent=1)
    os.replace(tmp, bpath)
    closed = failed = 0
    for t in close:
        try:
            cdp(port, "/json/close/" + t["id"])
            closed += 1
        except (OSError, urllib.error.URLError):
            failed += 1
    keep = int(cfg.get("keep_backups", 8))
    olds = sorted(glob.glob(os.path.join(bdir, "%s-%d-*.json" % (name, port))), key=os.path.getmtime)
    for path in olds[:-keep] if keep > 0 else []:
        try:
            os.unlink(path)
        except OSError:
            pass
    res = "%s %d pages: closed %d" % (tag, len(pages), closed)
    if prev is None:
        res += " (first backup)"
    if failed:
        res += ", %d close failed" % failed
    return res + "; backup %s" % os.path.basename(bpath)


# ---- apps -------------------------------------------------------------------

def in_window(win, now):
    if not win:
        return True
    m = re.fullmatch(r"(\d\d):(\d\d)-(\d\d):(\d\d)", str(win))
    if not m:
        return False
    a, z, t = int(m[1]) * 60 + int(m[2]), int(m[3]) * 60 + int(m[4]), now.hour * 60 + now.minute
    return a <= t < z if a <= z else (t >= a or t < z)


def app_main(procs, rx):
    r = re.compile(rx)
    hits = {p["pid"] for p in procs.values() if r.search(p["cmd"])}
    roots = [procs[p] for p in hits if procs[p]["ppid"] not in hits]
    return roots[0] if len(roots) == 1 else (None if not roots else "many")


def bundle_of(cmd):
    m = re.match(r"(.*?\.app)/Contents/MacOS/", cmd)
    return m.group(1) if m else None


def wait(pred, secs):
    end = time.time() + secs
    while True:
        if pred():
            return True
        if time.time() >= end:
            return False
        time.sleep(1)


def tidy_app(a, procs, now, dry, out):
    name = str(a.get("name") or "app")
    main = app_main(procs, a["match"])
    if main is None:
        return "%s not running" % name
    if main == "many":
        return "%s skipped: more than one main process matches" % name
    pids = tree(procs, main["pid"])
    mb = tree_mb(procs, pids)
    age_d = (main["age"] or 0) / 86400.0
    head = "%s pid %d up %.1fd %s" % (name, main["pid"], age_d, gb(mb))
    if age_d < float(a.get("min_age_days", 7)) or mb < float(a.get("min_mb", 6144)):
        return head + ": under the lines, left alone"
    if not in_window(a.get("window"), now):
        return head + ": over the lines, outside window %s — next run" % a.get("window")
    ports = list(a.get("ports") or [])
    why = busy_reason(a, procs, pids, ports, now)
    if not why and not dry:
        time.sleep(float(a.get("recheck_secs", 10)))
        procs = proc_table()
        why = busy_reason(a, procs, tree(procs, main["pid"]), ports, now)
    if why:
        return head + ": skipped: " + why
    old_args = main["cmd"].split()[1:]
    start = a.get("start")
    if not start:
        bundle = bundle_of(main["cmd"])
        if not bundle:
            return head + ": skipped: no `start` and no .app bundle in its argv"
        start = ["/usr/bin/open", "-a", bundle, "--args"] + old_args
    quit_cmd = a.get("quit")
    if dry:
        out("  would quit: %s" % (shlex.join(quit_cmd) if quit_cmd else "SIGTERM %d" % main["pid"]))
        out("  would start: %s" % shlex.join(start))
        return head + ": would restart"
    try:
        if quit_cmd:
            subprocess.run(quit_cmd, timeout=60, capture_output=True)
        else:
            os.kill(main["pid"], signal.SIGTERM)
    except (OSError, subprocess.SubprocessError) as e:
        return head + ": quit failed (%s)" % e
    gone = wait(lambda: not set(pids) & set(proc_table()), float(a.get("quit_wait", 60)))
    if not gone:
        return head + ": still running %ss after quit — not started twice, left as is" % a.get("quit_wait", 60)
    try:
        subprocess.run(start, timeout=60, capture_output=True)
    except (OSError, subprocess.SubprocessError) as e:
        return head + ": quit, but start failed (%s)" % e
    new = {}

    def back():
        m = app_main(proc_table(), a["match"])
        if isinstance(m, dict):
            new["m"] = m
        return bool(new)
    if not wait(back, float(a.get("start_wait", 60))):
        return head + ": quit, but not back after %ss" % a.get("start_wait", 60)
    same = new["m"]["cmd"].split()[1:] == old_args
    return head + ": restarted → pid %d%s" % (new["m"]["pid"], "" if same else " (ARGS DIFFER: %s)" % new["m"]["cmd"])


# ---- report -----------------------------------------------------------------

def user(uid):
    try:
        return pwd.getpwuid(uid).pw_name
    except KeyError:
        return str(uid)


def report(r, procs, out):
    rx = re.compile(r["match"])
    hits = {p["pid"] for p in procs.values() if rx.search(p["cmd"])}
    rows = []
    for pid in sorted(hits):
        if procs[pid]["ppid"] in hits:
            continue
        mb = tree_mb(procs, tree(procs, pid))
        if mb < float(r.get("min_mb", 4096)):
            continue
        agent, up = None, procs[pid]["ppid"]
        while up in procs and up > 1:
            if AGENT_RE.search(procs[up]["cmd"]):
                agent = up
                break
            up = procs[up]["ppid"]
        rows.append("pid %d %s %s session %s" % (pid, user(procs[pid]["uid"]), gb(mb),
                                                 "agent pid %d" % agent if agent else "unknown"))
    for row in rows:
        out("  report: " + row)
    return rows


# ---- the run ----------------------------------------------------------------

def run(args):
    cfg_path = args.config or default_config()
    if not os.path.isfile(cfg_path):
        print("tool-tidy: no config at %s — nothing to do" % cfg_path)
        return 0
    with open(cfg_path, encoding="utf-8") as f:
        cfg = json.load(f)
    now = dt.datetime.strptime(args.now, "%Y-%m-%dT%H:%M") if args.now else dt.datetime.now()
    log = xp(cfg.get("log") or os.path.join(conf_dir(), "logs", "tool-tidy.log"))
    lock = None
    if not args.dry_run:
        os.makedirs(os.path.dirname(log), exist_ok=True)
        lock = open(log + ".lock", "w")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            print("tool-tidy: another run holds %s.lock" % log)
            return 0
    procs = proc_table()
    parts, rc = [], 0
    for item, fn in [(b, lambda b: tidy_browser(b, cfg, procs, now, args.dry_run, print))
                     for b in cfg.get("browsers") or []] + \
                    [(a, lambda a: tidy_app(a, procs, now, args.dry_run, print)) for a in cfg.get("apps") or []]:
        try:
            part = fn(item)
        except Exception as e:  # one tool's failure never stops the others
            part = "%s error: %s" % (item.get("name"), e)
            rc = 1
        note = unjudged_note(item)
        if note:
            print("  " + note)
            part += " · " + note
        parts.append(part)
    if cfg.get("report"):
        rows = report(cfg["report"], procs, print)
        parts.append("report: " + ("; ".join(rows) if rows else "none over %s MB" % cfg["report"].get("min_mb", 4096)))
    line = "%s tool-tidy%s %s" % (now.isoformat(timespec="seconds"), " [dry-run]" if args.dry_run else "",
                                  " | ".join(parts) or "nothing configured")
    print(line)
    if not args.dry_run:
        with open(log, "a", encoding="utf-8") as f:
            f.write(line + "\n")
        try:
            with open(log, encoding="utf-8") as f:
                lines = f.readlines()
            if len(lines) > 500:
                with open(log + ".tmp", "w", encoding="utf-8") as f:
                    f.writelines(lines[-500:])
                os.replace(log + ".tmp", log)
        except OSError:
            pass
    return rc


PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>local.tool-tidy</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/python3</string>
    <string>{script}</string>
    <string>run</string>{cfg}
  </array>
  <key>StartCalendarInterval</key>
  <dict><key>Weekday</key><integer>0</integer><key>Hour</key><integer>4</integer><key>Minute</key><integer>30</integer></dict>
  <key>StandardOutPath</key><string>{home}/Library/Logs/tool-tidy.out</string>
  <key>StandardErrorPath</key><string>{home}/Library/Logs/tool-tidy.out</string>
</dict>
</plist>
"""


def main(argv):
    ap = argparse.ArgumentParser(prog="fleet-tool-tidy.py", description=__doc__.split("\n")[0])
    ap.add_argument("cmd", nargs="?", default="run", choices=["run", "plist"])
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--config")
    ap.add_argument("--now", help=argparse.SUPPRESS)
    args = ap.parse_args(argv)
    if args.cmd == "plist":
        # the path this script was invoked by (e.g. through a `current` link) —
        # never realpath'd: the versioned directory behind it goes at a release
        cfg = "\n    <string>--config</string>\n    <string>%s</string>" % logical_abspath(args.config) if args.config else ""
        sys.stdout.write(PLIST.format(script=ME, cfg=cfg, home=os.path.expanduser("~")))
        return 0
    return run(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
