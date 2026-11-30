#!/bin/bash
# fleet-panel-clock-selftest.sh — ⌘P's resident panel reads its list when a
# session's state moved, not every two seconds.
#
# bin/fleet-panel-server.py kept the list in hand by running the whole producer
# (bin/tmux-dashboard-rows.sh --rows, ~0.25 s of bash for 56 rows and a dozen
# processes) every FLEET_PANEL_SERVER_REFRESH (2 s) for as long as the person had
# touched their terminal in the last ten minutes: 27 runs a minute and 12 % of a
# core on the busy machine (2026-11-29), whether or not anything had moved. With
# the hub on it now listens — this login's hub-nudge and the hub cache's states,
# looked at in the server's own process, and one `tmux list-windows` of what a row
# shows every REFRESH (not every writer of a state nudges) — and reads on the slow
# clock (FLEET_PANEL_SERVER_SLOW, 8 s) otherwise. Legs, each a real Server.run
# (its socket, select, fork) over a list that counts its reads:
#
#   A. quiet      — nothing moves: the list is read on the slow clock (≤ 3 reads
#                   in 6.5 s at SLOW=4, where the 1 s clock made 6), and the hub's
#                   viewing window (hubsess.view) is renewed all the while — an old
#                   stamp is left alone (the read opens that window, as before)
#   B. a state    — hub-nudge moves (a local state change): a read starts within
#                   0.25 s + its own slack — THE BOUND: never later than the old
#                   clock's FLEET_PANEL_SERVER_REFRESH
#   C. the floor  — a nudge right after a read waits until REFRESH after that read
#                   ended: never more reads than the old clock made
#   D. the hub's  — another machine's row changes STATE in global/remote_<fleet>:
#                   a read starts at once; its #ts line, a machine's last-seen
#                   second, a row's context reading or tokens moving alone do not
#   E. old clock  — no nudge file (the hub is off for this login), or
#                   FLEET_PANEL_SERVER_SLOW=0: every REFRESH, exactly as before —
#                   and no window probe at all
#   G. a local row — this machine's own row in global/remote_<fleet> (field 11):
#                   the list draws it off its tmux window, so its state changing
#                   there — the hub handing a local change back a moment after
#                   the nudge — starts NO read (it made every local change two
#                   reads, ~2 s apart); which window holds it, or that it is
#                   listed at all, still does, and so does another machine's state
#   F. a window   — a window's state changes with NO nudge (the reconciler, the
#                   session gate): the probe sees it and ONE read starts within
#                   REFRESH + slack — the old clock's own bound; the probe asks
#                   tmux for one `list-windows` of the fleet's session, about once
#                   a REFRESH, and a wedged tmux (a probe that never answers) is
#                   given up after 3 s and the list is read anyway
#
# Drives bin/fleet-panel-server.py (Server.signals / heard / view_keep / every /
# probe_*). No tmux server, no network: `tmux` is a PATH stand-in that prints a
# file, the list a stand-in that writes down when it was read.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need python3
W=$(mktemp -d /tmp/fpc.XXXXXX) || exit 2     # short: a unix socket path has ~104 bytes
trap 'rm -rf "$W"' EXIT INT TERM
unset TMUX TMUX_PANE FLEET_VIEW_LANG FLEET_PANEL_SERVER FLEET_PANEL_CTX FLEET_PANEL_SERVER_SLOW \
      FLEET_PANEL_SERVER_REFRESH FLEET_STATUS_G

cat > "$W/drv.py" <<'PY'
import importlib.util, os, sys, time
from pathlib import Path
BIN, D = sys.argv[1:3]
spec = importlib.util.spec_from_file_location("ps", os.path.join(BIN, "fleet-panel-server.py"))
ps = importlib.util.module_from_spec(spec); spec.loader.exec_module(ps)
calls = os.path.join(D, "calls")
class FV:
    """fleet_view, as far as the server's clock asks: an active 看台 whose list
    read writes down when it started and takes 0.1 s."""
    @staticmethod
    def view_fleet(vid): return "fl"
    @staticmethod
    def tm(*a):
        if a and a[0] == "has-session":
            now = int(time.time())
            return 0, "0||%d|%d" % (now, now)
        return 0, ""
    @staticmethod
    def entries(vid, **kw):
        with open(calls, "a") as f:
            f.write("%.3f\n" % time.time())
        time.sleep(0.1)
        return [{"kind": "sess", "text": "ROW"}]
    @staticmethod
    def ui_lang(): return "en"
    @staticmethod
    def caches_export(): return {}
    @staticmethod
    def caches_import(c): pass
    @staticmethod
    def popup_title_set(vid): pass
    @staticmethod
    def dash_global(): return Path(D) / "g"
    @staticmethod
    def hub_stale(): return os.path.exists(os.path.join(D, "lost"))
    @staticmethod
    def tm_base(): return ["tmux"]
sys.exit(ps.Server("fl-clock", None, FV()).run())
PY

cat > "$W/lane.py" <<'PY'
import hashlib, os, subprocess, sys, time
BIN, W, leg = sys.argv[1:4]
D = os.path.join(W, leg)
G, C = os.path.join(D, "g"), os.path.join(D, "conf")
for d in (G, os.path.join(C, "global"), os.path.join(D, "ps")):
    os.makedirs(d)
os.chmod(os.path.join(D, "ps"), 0o700)
NUDGE, REMOTE, VIEW, CALLS = (os.path.join(C, "global", "hub-nudge"), os.path.join(G, "remote_fl"),
                              os.path.join(G, "hubsess.view"), os.path.join(D, "calls"))
WINDOWS, PROBES = os.path.join(D, "windows"), os.path.join(D, "tmux.calls")
# `tmux`, as the window probe meets it: every call on record, `list-windows` the
# file's lines (and nothing, for good, while D/wedged is there)
os.makedirs(os.path.join(D, "bin"))
with open(os.path.join(D, "bin", "tmux"), "w") as f:
    f.write('#!/bin/sh\necho "$*" >> "%s"\n[ -e "%s/wedged" ] && exec sleep 600\n'
            '[ "$1" = list-windows ] && cat "%s"\nexit 0\n' % (PROBES, D, WINDOWS))
os.chmod(os.path.join(D, "bin", "tmux"), 0o755)
def windows(state):
    tmp = WINDOWS + ".new"
    with open(tmp, "w") as f:
        f.write("@1\x1fhome\x1f\n@2\x1fissue-7\x1f%s\n" % state)
    os.replace(tmp, WINDOWS)
def probes():
    try:
        return open(PROBES).read().splitlines()
    except OSError:
        return []
windows("working")
US = "\x1f"
def remote(ts, seen, state, ctx, tok, local=None):
    """The hub cache: #ts, #me, a machine, two rows (31 fields a row) — and, with
    local=(state, window id, needs), a third: one of THIS machine's own (field 11)."""
    def row(wid, st, cx, tk, node="mac-b", loc=None):
        f = [""] * 31
        f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7] = "wid:u/" + wid, node, "online", "7", "acme/app", st, "claude", wid
        f[20], f[21], f[22], f[23], f[24] = str(cx), "ok", str(ts), "Opus 5", "high"
        f[28] = str(tk)
        if loc:
            f[9], f[10], f[11], f[30] = loc[2], "1", loc[1], str(ts)
        return US.join(f)
    rows = [row("issue-7", state, ctx, tok), row("issue-8", "done", 40, 9)]
    if local:
        rows.append(row("scratch-1", local[0], 30, 5, node="mac-a", loc=local))
    text = "\n".join(["#ts" + US + str(ts), "#me" + US + "mac-a",
                      US.join(["#node", "mac-b", "online", "2", str(seen), "hub"])] + rows) + "\n"
    tmp = REMOTE + ".new"
    with open(tmp, "w") as f:
        f.write(text)
    os.replace(tmp, REMOTE)
def reads():
    try:
        return [float(x) for x in open(CALLS).read().split()]
    except OSError:
        return []
def wait_read(n, secs):
    """The moment read number n+1 (or later) is on record, within secs; else None."""
    end = time.time() + secs
    while time.time() < end:
        r = reads()
        if len(r) > n:
            return r[n]
        time.sleep(0.02)
    return None
def settle(since=1.3):
    """Until the last read ended at least `since` seconds ago (past REFRESH's floor),
    and well before the slow clock's next one."""
    while True:
        r = reads()
        age = time.time() - r[-1] if r else 0
        if r and since <= age <= 2.2:
            return len(r)
        time.sleep(0.05)

env = dict(os.environ, FLEET_CONF_DIR=C, FLEET_PANEL_SOCK_DIR=os.path.join(D, "ps"),
           PATH=os.path.join(D, "bin") + os.pathsep + os.environ.get("PATH", ""),
           FLEET_PANEL_SERVER_REFRESH="1", FLEET_PANEL_SERVER_SLOW="4", FLEET_PANEL_SERVER_WORKER_SECS="15",
           HOME=os.path.join(D, "home"))
if leg != "nonudge":
    open(NUDGE, "w").close()
    old = time.time() - 60
    os.utime(NUDGE, (old, old))
if leg == "slow0":
    env["FLEET_PANEL_SERVER_SLOW"] = "0"
remote(1000, 2000, "working", 60, 100, local=("working", "@5", "") if leg == "local" else None)
open(VIEW, "w").close()
p = subprocess.Popen([sys.executable, os.path.join(W, "drv.py"), BIN, D], env=env, stdin=subprocess.DEVNULL)
try:
    assert wait_read(0, 10) is not None, "the server never read its list"
    t0 = reads()[0]
    if leg == "quiet":
        # A: 6.5 s with nothing moving
        time.sleep(max(0.0, t0 + 6.5 - time.time()))
        n = len(reads())
        assert 2 <= n <= 3, "A: %d reads in 6.5 s of quiet at SLOW=4 (the 1 s clock made 6), want 2..3: %r" % (n, reads())
        age = time.time() - os.stat(VIEW).st_mtime
        assert age <= 2.5, "A: the hub's viewing window was not renewed between reads (hubsess.view %.1fs old)" % age
        print("A quiet: %d reads in 6.5 s (slow clock 4 s); hubsess.view %.1fs old" % (n, age))
        # an OLD stamp is the read's to open (it broadcasts): the server leaves it
        old = time.time() - 60
        os.utime(VIEW, (old, old))
        time.sleep(2.5)
        age = time.time() - os.stat(VIEW).st_mtime
        assert age >= 60, "A: the server renewed a view stamp that had lapsed (%.1fs): only a read opens the window" % age
        # B: a local state change
        n = settle()
        t = time.time(); open(NUDGE, "w").close()
        got = wait_read(n, 3)
        assert got is not None, "B: a moved hub-nudge started no read within 3 s"
        lat = got - t
        assert lat <= 0.9, "B: a moved hub-nudge started a read %.2fs later, want ≤ 0.25 s + slack (0.9) — never later than REFRESH (1 s)" % lat
        print("B a state: read started %.2fs after hub-nudge moved (≤ 0.9; the old clock: up to 1 s)" % lat)
        # C: a nudge right after a read waits out REFRESH since that read ENDED
        n = len(reads()); last = reads()[-1]
        time.sleep(max(0.0, last + 0.25 - time.time()))       # the read (0.1 s) is over
        t = time.time(); open(NUDGE, "w").close()
        got = wait_read(n, 3)
        assert got is not None, "C: the second nudge started no read within 3 s"
        gap = got - last
        assert 0.95 <= gap <= 2.0, "C: two reads %.2fs apart after a nudge, want ≥ REFRESH (1 s) since the last read ended and ≤ 2 s" % gap
        print("C the floor: the next read started %.2fs after the last (≥ 1 s: never more reads than the old clock)" % gap)
    elif leg == "remote":
        # D: what moves without a state moving starts nothing…
        n = settle()
        remote(1001, 2001, "working", 59, 101)
        time.sleep(1.2)
        assert len(reads()) == n, "D: the cache's #ts / last-seen / context / tokens alone started a read: %r" % reads()[n:]
        # …a state does (asked well clear of the slow clock's own read)
        n = settle()
        t = time.time(); remote(1002, 2002, "needs", 59, 101)
        got = wait_read(n, 3)
        assert got is not None, "D: a row's state changing in remote_fl started no read within 3 s"
        lat = got - t
        assert lat <= 0.9, "D: a remote state change started a read %.2fs later, want ≤ 0.9" % lat
        # and the hub going lost
        n = settle()
        t = time.time(); open(os.path.join(D, "lost"), "w").close()
        got = wait_read(n, 3)
        assert got is not None and got - t <= 0.9, "D: the hub reading lost started no read in time"
        print("D the hub's: volatile fields alone — no read; a remote state — a read %.2fs later; lost — a read" % lat)
    elif leg == "local":
        # G: this machine's own row in the cache. Its state there is the hub's
        # echo of a change the nudge (B) / the probe (F) already read for…
        n = settle()
        remote(1001, 2001, "working", 60, 100, local=("needs", "@5", "ask"))
        time.sleep(1.2)
        assert len(reads()) == n, "G: a local row's state echoed by the hub started a read: %r" % reads()[n:]
        # …which window holds it, or that it is listed at all, is a read
        n = settle()
        t = time.time(); remote(1002, 2002, "working", 60, 100, local=("needs", "@6", "ask"))
        got = wait_read(n, 3)
        assert got is not None and got - t <= 0.9, "G: a local row moving to another window started no read in time"
        n = settle()
        t = time.time(); remote(1003, 2003, "working", 60, 100)
        got = wait_read(n, 3)
        assert got is not None and got - t <= 0.9, "G: a local row leaving the hub's list started no read in time"
        # and another machine's state is still heard beside one
        n = settle()
        t = time.time(); remote(1004, 2004, "needs", 60, 100, local=("done", "@6", ""))
        got = wait_read(n, 3)
        assert got is not None and got - t <= 0.9, "G: a remote state beside a local row started no read in time"
        print("G a local row: its state echoed by the hub — no read; its window, its leaving, a remote state beside it — a read")
    elif leg == "window":
        # F: a state nobody nudged for — the probe's to see
        time.sleep(max(0.0, t0 + 3.2 - time.time()))
        ps_ = probes()
        assert ps_ and all(c.startswith("list-windows -t =fl -F ") for c in ps_), "F: the probe asked tmux %r" % ps_[:3]
        assert 2 <= len(ps_) <= 6, "F: %d probes in 3.2 s at REFRESH=1, want about one a second: %r" % (len(ps_), ps_)
        n = settle()
        t = time.time(); windows("done")
        got = wait_read(n, 4)
        assert got is not None, "F: a window's state changing with no nudge started no read within 4 s"
        lat = got - t
        assert lat <= 1.9, "F: an un-nudged window change started a read %.2fs later, want ≤ REFRESH (1 s) + 0.9" % lat
        time.sleep(1.6)
        assert len(reads()) == n + 1, "F: one window change made %d reads, want 1: %r" % (len(reads()) - n, reads()[n:])
        # a wedged tmux: the probe is given up, the list is read all the same
        n = settle()
        open(os.path.join(D, "wedged"), "w").close()
        got = wait_read(n, 9)
        assert got is not None, "F: with tmux wedged the list was never read again (the probe held the read)"
        print("F a window: an un-nudged state change — one read %.2fs later (≤ 1.9); a wedged tmux does not hold the read" % lat)
    else:
        # E: the old clock — every REFRESH (1 s; a read takes 0.1 s)
        time.sleep(max(0.0, t0 + 5.6 - time.time()))
        n = len(reads())
        assert 4 <= n <= 6, "E (%s): %d reads in 5.6 s on the old 1 s clock, want 4..6: %r" % (leg, n, reads())
        r = reads()
        gaps = [b - a for a, b in zip(r, r[1:])]
        assert min(gaps) >= 0.95, "E (%s): reads %.2fs apart, want ≥ REFRESH" % (leg, min(gaps))
        assert not probes(), "E (%s): the old clock ran the window probe: %r" % (leg, probes()[:2])
        print("E old clock (%s): %d reads in 5.6 s, every %.2fs" % (leg, n, sum(gaps) / len(gaps)))
finally:
    try:
        os.unlink(os.path.join(D, "ps", hashlib.sha1(b"fl-clock").hexdigest()[:16] + ".sock"))   # the server sees its socket go
    except OSError:
        pass
    try:
        p.wait(timeout=5)
    except subprocess.TimeoutExpired:
        p.kill(); p.wait()
PY

FAIL=0
pids=''
for leg in quiet remote local window nonudge slow0; do
  python3 "$W/lane.py" "$BIN" "$W" "$leg" > "$W/$leg.out" 2>&1 & pids="$pids $leg:$!"
done
for lp in $pids; do
  leg=${lp%%:*}
  if wait "${lp##*:}"; then
    while IFS= read -r line; do st_ok "$line"; done < "$W/$leg.out"
  else
    st_miss "$leg: $(tail -3 "$W/$leg.out" | tr '\n' ' ') $(tail -2 "$W/$leg/conf/logs/panel-server.log" 2>/dev/null | tr '\n' ' ')"
  fi
done
[ "$FAIL" = 0 ] && echo "fleet-panel-clock-selftest: ALL PASS" || echo "fleet-panel-clock-selftest: FAILED"
exit "$FAIL"
