#!/bin/bash
# fleet-thin-orphan-selftest.sh — a thin client whose terminal closed ends, and
# the next start stops the ones that did not (issue #5788). Drives
# bin/fleet-thin.py under a python pty against stand-ins for ssh and the home's
# view (as fleet-thin-selftest.sh does) — never a live fleet, never the
# person's client, every process under $T.
#
#   A  connected, the terminal closes and the SIGHUP never arrives (blocked):
#      the terminal watch ends the loop, its ssh with it; thin.log `orphan`
#   B  between two connections (the reconnect page — the line keeps failing),
#      the terminal closes, no SIGHUP: the loop ends, it does not reconnect on
#   B2 still asking where to connect (the pick blocks; nothing reads the
#      terminal) when it closes, no SIGHUP: the watch ends the loop — before
#      this it waited the pick out (up to 300 s), then reconnected
#   C  a start from an install stops that install's loops with no terminal and
#      no parent (an older version's too) — never one with a terminal, never
#      another install's; thin.log `sweep`
#   D  orphan_thins() on fixed ps rows: the same rules, one row at a time
#      (`?` / `??` no tty, ppid 1 or a reaper, the family through .versions,
#      --run and our own pid left alone)
#
# The 看台 on the home: a client that is gone leaves its view to the home's
# existing rule (rv_prune: row `left=` / mtime + FLEET_VIEW_KEEP_SECS) —
# fleet-remote-view-thin-selftest.sh E pins it; nothing new here.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/fthinorph.XXXXXX")"; T="$(cd "$T" && pwd -P)"
st_tally
cleanup() {
  pkill -9 -f "$T/" 2>/dev/null
  rm -rf "$T"
}
trap cleanup EXIT

ME=$(python3 -c 'import platform; print(platform.node().split(".", 1)[0])')

# --- the stand-ins (fleet-thin-selftest.sh's, cut down) ----------------------
cat > "$T/argv.sh" <<EOF
#!/bin/sh
[ -e "$T/slow" ] && sleep 60
printf '{"argv": ["sh", "$T/ssh.sh", "-o", "X=1", "m1"], "host": 4, "machine": "m1", "login": "u1", "route": {"kind": "direct", "name": "lan"}}\n'
EOF
cat > "$T/ssh.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$T/ssh.log"
for a; do remote=\$a; done
[ -e "$T/down" ] && { echo "ssh: connect to host m1: Connection refused" >&2; exit 255; }
mkdir -p "$T/home/m1"
cd "$T/home/m1" && HOME="$T/home/m1" exec sh -c "\$remote"
EOF
mkdir -p "$T/home/m1/.claude/fleet/bin"
cat > "$T/home/m1/.claude/fleet/bin/fleet-remote-view.sh" <<EOF
#!/bin/bash
token=
while [ \$# -gt 0 ]; do case \$1 in --token) token=\$2; shift ;; esac; shift; done
stty -echo 2>/dev/null
printf '\033]7502;cur;token=%s;m=%s;l=%s;w=u/orch;g=fixture\007' "\$token" "$ME" "\$(id -un)"
printf 'VIEW orch ON m1\r\n'
while IFS= read -r line; do printf 'GOT[%s]\r\n' "\$line"; done
EOF
printf '#!/bin/sh\nexit 0\n' > "$T/update.sh"
chmod +x "$T/argv.sh" "$T/ssh.sh" "$T/update.sh"
mkdir -p "$T/iterm"; echo '{}' > "$T/iterm/fleet.json"

# the harness: fleet-thin.py under a pty, SIGHUP blocked in it (the mask goes
# through exec and Python never unblocks it) — the SIGHUP that never comes
cat > "$T/drive.py" <<'EOF'
import os, pty, re, select, signal, subprocess, sys, time
T, script, mode = sys.argv[1], sys.argv[2], sys.argv[3]
env = dict(os.environ, HOME=T + "/client", XDG_CACHE_HOME=T + "/client/.cache", FLEET_THIN_LOG=T + "/thin.log",
           FLEET_THIN_ARGV_CMD=T + "/argv.sh", FLEET_THIN_BACKOFF="0.3", FLEET_THIN_UP_SECS="1.5",
           FLEET_THIN_UPDATE_CMD=T + "/update.sh", FLEET_CLIENT_XTVERSION="0", FLEET_UI_LANG="zh",
           FLEET_THIN_NET_WATCH="0", FLEET_CLIENT_EVENTS="0", FLEET_THIN_TTY_SECS="0.3",
           FLEET_THIN_HUB_PROBE_CMD="true", FLEET_THIN_LINE_PROBE_CMD="false",
           ITERM_PROFILE="Default", TERM_PROGRAM="iTerm.app", FLEET_ITERM_DIR=T + "/iterm")
for k in ("TMUX", "TMUX_PANE", "FLEET_CLIENT_UPDATED", "LC_TERMINAL", "FLEET_THIN_SWEEP"):
    env.pop(k, None)
if mode != "sweep":
    env["FLEET_THIN_SWEEP"] = "0"
pid, fd = pty.fork()
if pid == 0:
    signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGHUP})
    os.execvpe(sys.executable, [sys.executable, script], env)
open(T + "/thin.pid", "w").write("%d\n" % pid)
buf = b""
def read_until(pat, tmo):
    global buf
    end = time.time() + tmo
    while time.time() < end:
        if re.search(pat, buf):
            return True
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            try:
                d = os.read(fd, 65536)
            except OSError:
                break
            if not d:
                break
            buf += d
    return bool(re.search(pat, buf))
want = {"up": rb"VIEW orch ON m1", "page": rb"\xe9\x87\x8d\xe8\xbf\x9e|reconnect", "sweep": rb"VIEW orch ON m1",
        "pick": None}[mode]
if want is None:
    read_until(rb"$^", 2.0)   # the first pick, asked and not answered yet
elif not read_until(want, 20):
    print("TIMEOUT %r" % buf[-300:])
if mode == "page":
    time.sleep(1.0)   # on the page, waiting out a backoff between two failures
if mode == "sweep":
    time.sleep(float(os.environ.get("SWEEP_HOLD", "5")))
    print("ALIVE %d" % (os.waitpid(pid, os.WNOHANG)[0] == 0))
    os.kill(pid, signal.SIGKILL); os.waitpid(pid, 0)
    sys.exit(0)
kids = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout.split()
open(T + "/kids", "w").write(" ".join(kids))
n0 = sum(1 for _ in open(T + "/ssh.log")) if os.path.exists(T + "/ssh.log") else 0
os.close(fd)        # the terminal closes; the SIGHUP is blocked in the loop
t0 = time.time(); rc = None
while time.time() - t0 < 10:
    done, st = os.waitpid(pid, os.WNOHANG)
    if done == pid:
        rc = os.WEXITSTATUS(st) if os.WIFEXITED(st) else 128 + os.WTERMSIG(st)
        break
    time.sleep(0.05)
print("RC %s SECS %.1f" % (rc, time.time() - t0))
if rc is None:
    os.kill(pid, signal.SIGKILL); os.waitpid(pid, 0)
time.sleep(1.5)
n1 = sum(1 for _ in open(T + "/ssh.log")) if os.path.exists(T + "/ssh.log") else 0
print("SSH_AFTER %d" % (n1 - n0))
EOF

alive() { kill -0 "$1" 2>/dev/null && ! ps -o stat= -p "$1" 2>/dev/null | grep -q Z; }

# ---------------------------------------------------------------------------
# A — connected, the terminal closes, no SIGHUP
# ---------------------------------------------------------------------------
: > "$T/thin.log"; rm -f "$T/down"
res=$(python3 "$T/drive.py" "$T" "$BIN/fleet-thin.py" up 2>&1)
case $res in *TIMEOUT*) st_miss "A: the view never came up: $res" ;; esac
case $res in *"RC 129 "*) st_ok_all "A: connected, terminal closed, SIGHUP blocked → the loop ends (129)" ;;
  *) st_miss "A: the loop outlived its terminal: $res" ;; esac
left=''; for k in $(cat "$T/kids" 2>/dev/null); do alive "$k" && left="$left $k"; done
[ -z "$left" ] && [ -n "$(cat "$T/kids" 2>/dev/null)" ] && st_ok_all "A: its ssh went with it" \
  || st_miss "A: ssh left [$left] (kids: $(cat "$T/kids" 2>/dev/null))"
grep -q "	orphan	.*the terminal is gone (tty-" "$T/thin.log" && st_ok_all "A: thin.log says why (orphan · tty-…)" \
  || st_miss "A: no orphan line: $(tail -3 "$T/thin.log")"

# ---------------------------------------------------------------------------
# B — on the reconnect page, the terminal closes, no SIGHUP: no reconnect on
# ---------------------------------------------------------------------------
: > "$T/thin.log"; : > "$T/ssh.log"; touch "$T/down"
res=$(python3 "$T/drive.py" "$T" "$BIN/fleet-thin.py" page 2>&1)
case $res in *TIMEOUT*) st_miss "B: never on the reconnect page: $res" ;; esac
case $res in *"RC 129 "*) st_ok_all "B: between connections, terminal closed → the loop ends (129)" ;;
  *) st_miss "B: the loop outlived its terminal on the page: $res" ;; esac
case $res in *"SSH_AFTER 0"*|*"SSH_AFTER 1"*) st_ok_all "B: no reconnecting after the terminal went" ;;
  *) st_miss "B: it kept reconnecting: $res" ;; esac
rm -f "$T/down"

# ---------------------------------------------------------------------------
# B2 — blocked in the pick, the terminal closes, no SIGHUP
# ---------------------------------------------------------------------------
: > "$T/thin.log"; : > "$T/ssh.log"; touch "$T/slow"
res=$(python3 "$T/drive.py" "$T" "$BIN/fleet-thin.py" pick 2>&1)
case $res in *"RC 129 "*) st_ok_all "B2: asking where to connect, terminal closed → the loop ends (129)" ;;
  *) st_miss "B2: the loop outlived its terminal while asking where to connect: $res" ;; esac
grep -q "	orphan	" "$T/thin.log" && st_ok_all "B2: thin.log orphan" || st_miss "B2: no orphan line: $(tail -3 "$T/thin.log")"
rm -f "$T/slow"; pkill -f "$T/argv.sh" 2>/dev/null

# ---------------------------------------------------------------------------
# C — the startup sweep, on real processes
# ---------------------------------------------------------------------------
# this install: $T/inst → $T/inst.versions/vNEW (bin → the repo's); an older
# version's loop and another install's are stand-ins that only sleep
mkdir -p "$T/inst.versions/vNEW" "$T/inst.versions/vOLD/bin" "$T/other.versions/v1/bin"
ln -s "$BIN" "$T/inst.versions/vNEW/bin"
[ -d "$BIN/../conf" ] && ln -s "$(cd "$BIN/../conf" && pwd)" "$T/inst.versions/vNEW/conf"
ln -s "$T/inst.versions/vNEW" "$T/inst"
for d in "$T/inst.versions/vOLD/bin" "$T/other.versions/v1/bin"; do
  printf 'import time\ntime.sleep(120)\n' > "$d/fleet-thin.py"
done
cat > "$T/orphan.py" <<'EOF'
import os, sys
# no terminal, no parent: setsid + a double fork, the grandchild reparented
if os.fork() == 0:
    os.setsid()
    p = os.fork()
    if p == 0:
        fd = os.open(os.devnull, os.O_RDWR)
        for i in (0, 1, 2):
            os.dup2(fd, i)
        os.execv(sys.executable, [sys.executable, sys.argv[1], "--view", "x"])
    print(p, flush=True)
    os._exit(0)
os.wait()
EOF
cat > "$T/withtty.py" <<'EOF'
import os, pty, sys, time
# a loop of this install that a terminal still holds (a pty kept open)
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.executable, [sys.executable, sys.argv[1], "--view", "y"])
print(pid, flush=True)
end = time.time() + 60
while time.time() < end:
    try:
        os.read(fd, 1024)
    except OSError:
        time.sleep(0.2)
EOF
OLD=$(python3 "$T/orphan.py" "$T/inst.versions/vOLD/bin/fleet-thin.py")
OTHER=$(python3 "$T/orphan.py" "$T/other.versions/v1/bin/fleet-thin.py")
python3 "$T/withtty.py" "$T/inst.versions/vOLD/bin/fleet-thin.py" > "$T/tty.pid" & HOLD=$!
for _ in $(seq 50); do [ -s "$T/tty.pid" ] && break; sleep 0.1; done
TTYP=$(head -1 "$T/tty.pid")
sleep 0.5
pp=$(ps -o ppid= -p "$OLD" 2>/dev/null | tr -d ' ')
ppc=$(ps -o comm= -p "${pp:-0}" 2>/dev/null)
case "$pp:${ppc##*/}" in
  1:*|*:launchd|*:systemd|*:init|*:tini|*:dumb-init) reaper=1 ;;
  *) reaper=0 ;;
esac
: > "$T/thin.log"
res=$(SWEEP_HOLD=5 python3 "$T/drive.py" "$T" "$T/inst/bin/fleet-thin.py" sweep 2>&1)
case $res in *TIMEOUT*) st_miss "C: the starting loop never came up: $res" ;; esac
if [ "$reaper" = 1 ]; then
  alive "$OLD" && st_miss "C: an older version's loop with no terminal survived the start ($OLD)" \
    || st_ok_all "C: a start stops this install's loop with no terminal (an older version's)"
  grep -q "	sweep	.*pid $OLD" "$T/thin.log" && st_ok_all "C: thin.log says it (sweep · pid)" \
    || st_miss "C: no sweep line: $(cat "$T/thin.log")"
else
  st_ok_all "C: (skipped: an orphan here is reparented to ${ppc:-?} ($pp), not init — the sweep leaves it)"
fi
alive "$OTHER" && st_ok_all "C: another install's loop with no terminal is left alone" \
  || st_miss "C: another install's loop was stopped"
alive "$TTYP" && st_ok_all "C: this install's loop that a terminal holds is left alone" \
  || st_miss "C: a loop with a terminal was stopped ($TTYP)"
case $res in *"ALIVE 1"*) st_ok_all "C: the starting loop runs on" ;; *) st_miss "C: the starter: $res" ;; esac
kill -9 "$OLD" "$OTHER" "$TTYP" "$HOLD" 2>/dev/null

# ---------------------------------------------------------------------------
# D — orphan_thins() on fixed rows
# ---------------------------------------------------------------------------
out=$(python3 - "$BIN/fleet-thin.py" <<'EOF'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("thin", sys.argv[1]); m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
fam = m.install_family("/u/.local/share/claude-fleet/bin/fleet-thin.py")
old = "/u/.local/share/claude-fleet.versions/c61fdbb/bin/fleet-thin.py"
rows = [
    (10, 1, "??", ["python3", old, "--view", "a"]),                     # mac orphan, old version: yes
    (11, 1, "?", ["/usr/bin/python3", old]),                            # linux spelling: yes
    (12, 900, "??", ["python3", old]),                                  # parent alive, not a reaper: no
    (13, 1, "ttys004", ["python3", old]),                               # a terminal: no
    (14, 1, "??", ["python3", "/x/other.versions/v1/bin/fleet-thin.py"]),  # another install: no
    (15, 1, "??", ["python3", old, "--run", "ls"]),                     # a one-shot: no
    (16, 1, "??", ["python3", "/u/bin/other.py"]),                      # not the loop: no
    (17, 800, "??", ["python3", old]),                                  # under systemd --user: yes
    (99, 1, "??", ["python3", old]),                                    # ourselves: no
    (800, 1, "??", ["/usr/lib/systemd/systemd", "--user"]),
    (900, 1, "ttys004", ["-zsh"]),
]
print(sorted(m.orphan_thins(rows, fam, 99)))
EOF
)
st_eq "D: orphan_thins picks exactly the terminal-less, parentless loops of this install" "[10, 11, 17]" "$out"

echo
st_done
