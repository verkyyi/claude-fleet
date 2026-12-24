#!/usr/bin/env bash
# fleet-direct-sessions-selftest.sh — the sessions a login runs at its own shell,
# outside any fleet window, on the session list: Claude Code's background sessions,
# a `claude` / `codex` open in someone's terminal. A stand-in `claude` (its
# `agents --json --all`), a stand-in `tmux` (the fleet's panes) and a stand-in
# `ps` (FLEET_PS_COMMAND, behind bin/fleet_ps.py) — no real session is touched.
#
#   A  the collector       background sessions listed by what they are doing; an
#                          interactive one listed only when no fleet session pane
#                          is among its ancestors (the fleet's own windows are
#                          `claude` processes too); a row carries no worker_id, no
#                          identity, no window; the fleet's panes or the process
#                          table unreadable ⇒ no interactive row at all
#   B  a bad `claude`      garbage, an object, nothing, a failure, none on PATH,
#                          one that never answers: no row, rc 0, back within the
#                          bound, its process group gone
#   C  the cache, the     asked once within the TTL — a failure too; --fresh and
#      switch              FLEET_CONTROL_READ_CACHE=0 ask again. OFF unless the login
#                          turned it on (FLEET_DIRECT_SESSIONS=1, the environment or
#                          fleet.conf): not turned on ⇒ no row and nothing asked —
#                          by the reader, on the beat's read (D), by the runner's
#                          record (E), by the attach helper (F: rc 6, said how to
#                          turn it on) — while `fleet ls` still lists what other
#                          machines report (H)
#   D  the census          bin/fleet_control.py `workers`: `direct` on the
#                          heartbeat's read of the login's first fleet only, never
#                          in `workers`, never on an operation's read; a working
#                          one counts in park_metrics.sessions_working; a collector
#                          that raises changes nothing
#   E  codex               bin/fleet-pool-run.sh leaves a record while a pooled
#                          `codex` runs and takes it away at its exit (`claude`
#                          leaves none); a record whose runner is gone is removed
#                          by the reader
#   F  going in            bin/fleet-direct-attach.sh: up → `claude attach <id>`,
#                          ended → `claude --resume <session id>`, both in the
#                          session's directory and through bin/fleet-pool-run.sh;
#                          open in a terminal → said where, rc 4, nothing run; an
#                          unknown id → rc 3; an ended one whose directory is
#                          gone → rc 5
#   G  the hub's list      bin/fleet-hub-sessions.sh --refresh: a `kind: direct`
#                          worker goes to global/direct_rows.json (this login's
#                          only) and is no line of remote_<sess>
#   H  fleet ls/show/open  bin/fleet-session-cli.py: the group 「直连会话」 under the
#                          sessions, `--json` rows marked kind direct; none ⇒ byte
#                          for byte what it was; show; open goes in here or over
#                          the link, refuses a terminal's; every other verb
#                          refuses a direct key before any write
#   I  `fleet` at a shell  shell/fleet-pool.zsh: the function runs this install's
#                          bin/fleet; a `fleet` on PATH wins; ~/.fleet-pool-off and
#                          FLEET_SHELL_POOL=0 leave the word as it was
#   J  the link            bin/fleet-peerlink.py exec --tty parses; no link ⇒ rc 3
#
# Drives: bin/fleet_direct_sessions.py, bin/fleet-direct-attach.sh,
# bin/fleet_control.py, bin/fleet_ps.py, bin/fleet-pool-run.sh, bin/fleet-conf.sh,
# bin/fleet-hub-sessions.sh, bin/fleet-session-cli.py, bin/fleet-peerlink.py,
# shell/fleet-pool.zsh. Exit 0 = pass.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need python3
st_sandbox "${TMPDIR:-/tmp}/directsess.XXXXXX" physical
st_tally count miss
DS="$BIN/fleet_direct_sessions.py"
ATT="$BIN/fleet-direct-attach.sh"
unset TMUX TMUX_PANE FLEET_SESSION FLEET_SHELL FLEET_DIRECT_SESSIONS FLEET_CLAUDE_BIN FLEET_TMUX_BIN \
      FLEET_CRED_SID ANTHROPIC_BASE_URL FLEET_SHELL_POOL FLEET_NODE_ALIASES FLEET_DIRECT_RUNNER
# This login turned its direct sessions on — they are off by default, and the
# suite's runner says 0 (bin/run-selftests.sh). `off <command…>` is a login that
# never said anything.
export FLEET_DIRECT_SESSIONS=1
off() { env -u FLEET_DIRECT_SESSIONS "$@"; }
export HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" DS_T="$WORK" FLEET_TOOL_DIRS="$WORK/no-tools" FLEET_UI_LANG=zh
mkdir -p "$HOME" "$WORK/bin" "$WORK/conf/fleets/fleet-a" "$WORK/conf/fleets/fleet-b" "$WORK/proj" "$WORK/gone"
: > "$WORK/conf/fleets/fleet-a/conf"; : > "$WORK/conf/fleets/fleet-b/conf"
rmdir "$WORK/gone"

# --- the stand-ins ---------------------------------------------------------------------
cat > "$WORK/bin/claude" <<'SH'
#!/bin/bash
echo "$*" >> "$DS_T/claude.calls"
case "$(cat "$DS_T/claude.mode" 2>/dev/null)" in
  ok) cat "$DS_T/agents.json" ;;
  garbage) echo 'not json {' ;;
  object) echo '{"sessions": []}' ;;
  empty) : ;;
  fail) echo boom >&2; exit 1 ;;
  slow) echo $$ > "$DS_T/slow.pid"; sleep 30 ;;
esac
SH
cat > "$WORK/bin/tmux" <<'SH'
#!/bin/bash
echo "$*" >> "$DS_T/tmux.calls"
case "$(cat "$DS_T/tmux.mode" 2>/dev/null)" in
  noserver) echo "no server running on /tmp/tmux-0/$2" >&2; exit 1 ;;
  broken) echo "protocol version mismatch (client 8, server 7)" >&2; exit 1 ;;
esac
[ "$2" = fleet-a ] && cat "$DS_T/panes"
exit 0
SH
# ps as bin/fleet_ps.py asks it: fixed columns, then COMM, then COMMAND
cat > "$WORK/bin/fakeps" <<'PY'
#!/usr/bin/env python3
import os
print("%-90s%-20s%s" % ("PID PPID UID PGID STAT RSS %CPU ELAPSED TIME STARTED TT", "COMM" + "_" * 15, "COMMAND"))
for line in open(os.environ["DS_T"] + "/ps.rows"):
    if line.strip():
        pid, ppid, tty, cmd = line.rstrip("\n").split(" ", 3)
        pre = "%s %s 501 %s S 100 0.0 01:00 0:00.01 Mon Jan  1 00:00:00 2024 %s" % (pid, ppid, pid, tty)
        print("%-90s%-20s%s" % (pre, os.path.basename(cmd.split()[0])[:15], cmd))
PY
chmod +x "$WORK/bin/claude" "$WORK/bin/tmux" "$WORK/bin/fakeps"
export FLEET_PS_COMMAND="$WORK/bin/fakeps"
REALPATH="$PATH"
export PATH="$WORK/bin:/usr/bin:/bin"

# The login's processes: 1000 its ssh shell with a `claude` typed in it (1001);
# 2000 the fleet server, 2100 a session window's pane and its agent (2101, under a
# wrapper 2110), 2200 the home window's pane with a `claude` typed in it (2201).
cat > "$WORK/ps.rows" <<'EOF'
1000 1 ttys001 -zsh
1001 1000 ttys001 claude
2000 1 ?? tmux -L fleet-a new-session
2100 2000 ttys010 bash fleet-session-wrap.sh
2110 2100 ttys010 bash fleet-claude.sh
2101 2110 ttys010 claude --session-id x
2200 2000 ttys011 -zsh
2201 2200 ttys011 claude
EOF
printf '2100\t\tissue-7\n2200\thome\thome\n' > "$WORK/panes"
NOWMS=$(( $(date +%s) * 1000 ))
cat > "$WORK/agents.json" <<EOF
[
 {"kind":"background","id":"ab12cd34","name":"nightly build","sessionId":"00000000-0000-4000-8000-000000000001","cwd":"$WORK/proj","startedAt":$((NOWMS - 60000)),"state":"working","status":"busy","pid":3001},
 {"kind":"background","id":"bb12cd34","name":"waits","sessionId":"00000000-0000-4000-8000-000000000002","cwd":"$WORK/proj","startedAt":$((NOWMS - 70000)),"state":"blocked","status":"idle","pid":3002},
 {"kind":"background","id":"cb12cd34","name":"finished","sessionId":"00000000-0000-4000-8000-000000000003","cwd":"$WORK/proj","startedAt":$((NOWMS - 80000)),"state":"done"},
 {"kind":"background","id":"db12cd34","name":"moved away","sessionId":"00000000-0000-4000-8000-000000000004","cwd":"$WORK/gone","startedAt":$((NOWMS - 90000)),"state":"failed"},
 {"kind":"interactive","name":"at my shell","sessionId":"10000000-0000-4000-8000-000000000001","cwd":"$WORK/proj","startedAt":$((NOWMS - 50000)),"status":"idle","pid":1001},
 {"kind":"interactive","name":"a fleet window","sessionId":"20000000-0000-4000-8000-000000000001","cwd":"$WORK/proj","startedAt":$((NOWMS - 40000)),"status":"busy","pid":2101},
 {"kind":"interactive","name":"in the home shell","sessionId":"30000000-0000-4000-8000-000000000001","cwd":"$WORK/proj","startedAt":$((NOWMS - 30000)),"status":"busy","pid":2201},
 {"kind":"interactive","name":"no pid","sessionId":"40000000-0000-4000-8000-000000000001","cwd":"/"},
 {"kind":"background","id":"bad id!","name":"x","state":"working"},
 {"kind":"other","id":"eeeeeeee"}, "junk", 7
]
EOF
echo ok > "$WORK/claude.mode"
# psdir: a process-snapshot directory nobody has used (bin/fleet_ps.py keeps one for 5 s)
psdir() { printf '%s/ps.%s.%s' "$WORK" "$RANDOM" "$RANDOM"; }
# list [env…]: one uncached read on a fresh process snapshot
list() { env FLEET_PS_CACHE_DIR="$(psdir)" FLEET_CONTROL_READ_CACHE=0 "$@" python3 "$DS" list; }
# list_off: the same, by a login that did not turn them on in its environment
list_off() { env -u FLEET_DIRECT_SESSIONS FLEET_PS_CACHE_DIR="$(psdir)" FLEET_CONTROL_READ_CACHE=0 python3 "$DS" list; }
# q <json> <python expression over rows `r`>
q() { printf '%s' "$1" | python3 -c 'import json,sys
r = json.load(sys.stdin)
by = {x["direct"]["id"]: x for x in r}
print(eval(sys.argv[1]))' "$2"; }

# --- A. the collector ------------------------------------------------------------------
out=$(list); rc=$?
st_eq "A rc" 0 "$rc"
st_eq "A the rows: four background, the shell's and the home shell's — never the fleet window's" \
  "10000000 30000000 ab12cd34 bb12cd34 cb12cd34 db12cd34" "$(q "$out" '" ".join(sorted(by))')"
st_eq "A a turn running is working" "working|background|working" "$(q "$out" '"|".join((by["ab12cd34"]["state"], by["ab12cd34"]["direct"]["type"], by["ab12cd34"]["direct"]["state"]))')"
st_eq "A blocked on its person is not working (it holds nothing), and says blocked" "idle|blocked" "$(q "$out" '"|".join((by["bb12cd34"]["state"], by["bb12cd34"]["direct"]["state"]))')"
st_eq "A ended: done / failed" "done|exited" "$(q "$out" 'by["cb12cd34"]["state"] + "|" + by["db12cd34"]["state"]')"
st_eq "A the shell's: interactive, its terminal, idle" "interactive|ttys001|idle|1001" "$(q "$out" '"|".join(str(x) for x in (by["10000000"]["direct"]["type"], by["10000000"]["direct"]["tty"], by["10000000"]["state"], by["10000000"]["direct"]["pid"]))')"
st_eq "A every row: kind direct, no address, no window, out of the park census" "True" \
  "$(q "$out" 'all(x["kind"] == "direct" and x["park_na"] is True and not ({"worker_id", "identity", "window_id", "key", "lifecycle", "needs"} & set(x)) for x in r)')"
st_eq "A no state the hub reads as asking or blocked" "True" "$(q "$out" 'all(x["state"] in ("working", "idle", "done", "exited", "unknown") for x in r)')"
st_eq "A name · agent · born · cwd" "nightly build|claude|True|$WORK/proj" "$(q "$out" '"|".join(str(x) for x in (by["ab12cd34"]["name"], by["ab12cd34"]["agent"], by["ab12cd34"]["born"] > 1700000000, by["ab12cd34"]["direct"]["cwd"]))')"
st_has "A every fleet of the login was asked for its panes" "$(cat "$WORK/tmux.calls")" "-L fleet-b list-panes"
echo noserver > "$WORK/tmux.mode"
st_eq "A no fleet server up: every interactive one is a person's own" "10000000 20000000 30000000" "$(q "$(list)" '" ".join(sorted(k for k in by if by[k]["direct"]["type"] == "interactive"))')"
echo broken > "$WORK/tmux.mode"
st_eq "A the fleet's panes cannot be asked: no interactive row (never a fleet window twice), the background ones stand" \
  "ab12cd34 bb12cd34 cb12cd34 db12cd34" "$(q "$(list)" '" ".join(sorted(by))')"
rm -f "$WORK/tmux.mode"
st_eq "A no process table: the same" "ab12cd34 bb12cd34 cb12cd34 db12cd34" "$(q "$(list FLEET_PS_COMMAND=/usr/bin/false)" '" ".join(sorted(by))')"
# no tmux on the machine at all: asked of the reader itself — taking the stand-in
# away leaves the host's own in /usr/bin on a machine that has one (a CI runner)
st_eq "A no tmux to ask: a fleet's panes are unknown — and a login with no fleet has none to ask about" "None set()" \
  "$(python3 -c 'import sys
sys.path.insert(0, sys.argv[1])
import fleet_direct_sessions as d
d.find_tool = lambda *a, **k: None
print(d.fleet_panes(["fleet-a"]), d.fleet_panes([]))' "$BIN")"

# thirty finished sessions: the newest ten are carried, every live one is
cp "$WORK/agents.json" "$WORK/agents.keep"
python3 - "$WORK/agents.json" "$NOWMS" <<'PY'
import json, sys
path, now = sys.argv[1], int(sys.argv[2])
rows = json.load(open(path))
rows += [dict(kind="background", id="e%07d" % i, name="old %d" % i, cwd="/", state="done", startedAt=now - 3600000 - i * 1000,
              sessionId="50000000-0000-4000-8000-%012d" % i) for i in range(30)]
json.dump(rows, open(path, "w"))
PY
out=$(list)
st_eq "A of the ended ones only the newest ten ride the heartbeat; every live one does" "10|4|True" \
  "$(q "$out" '"%d|%d|%s" % (len([x for x in r if x["state"] in ("done", "exited")]), len([x for x in r if x["state"] not in ("done", "exited")]), "cb12cd34" in by and "e0000029" not in by)')"
cp "$WORK/agents.keep" "$WORK/agents.json"

# --- B. a bad `claude` -----------------------------------------------------------------
for m in garbage object empty fail; do
  echo "$m" > "$WORK/claude.mode"
  out=$(list); rc=$?
  st_eq "B $m: no row, rc 0" "0|[]" "$rc|$out"
done
out=$(list PATH=/usr/bin:/bin); rc=$?
st_eq "B no claude on this machine: no row, rc 0" "0|[]" "$rc|$out"
echo slow > "$WORK/claude.mode"
t0=$(date +%s); out=$(list); rc=$?; t1=$(date +%s)
st_eq "B one that never answers: no row, rc 0" "0|[]" "$rc|$out"
[ $((t1 - t0)) -le 6 ] && st_ok "B …within the bound ($((t1 - t0)) s)" || st_miss "B bound" "took $((t1 - t0)) s"
CHECKS=$((CHECKS + 1))
sleep 0.3
if kill -0 "$(cat "$WORK/slow.pid")" 2>/dev/null; then st_miss "B the stuck claude was left running"; else st_ok "B …and it was killed"; fi
CHECKS=$((CHECKS + 1))
echo ok > "$WORK/claude.mode"

# --- C. the cache ----------------------------------------------------------------------
calls() { grep -c . "$WORK/claude.calls" 2>/dev/null || true; }
rm -rf "$WORK/conf/control"; : > "$WORK/claude.calls"
c1=$(FLEET_PS_CACHE_DIR="$WORK/psc" python3 "$DS" list); c2=$(FLEET_PS_CACHE_DIR="$WORK/psc" python3 "$DS" list)
st_eq "C two reads, asked once" "1" "$(calls)"
st_eq "C …the same rows" "$c1" "$c2"
st_eq "C …and what was asked" "agents --json --all" "$(cat "$WORK/claude.calls")"
FLEET_PS_CACHE_DIR="$WORK/psc" python3 "$DS" list --fresh >/dev/null
st_eq "C --fresh asks again" "2" "$(calls)"
FLEET_PS_CACHE_DIR="$WORK/psc" FLEET_CONTROL_READ_CACHE=0 python3 "$DS" list >/dev/null
st_eq "C FLEET_CONTROL_READ_CACHE=0 asks again" "3" "$(calls)"
st_eq "C the kept answer is this login's alone (0600)" "-rw-------" "$(ls -l "$WORK/conf/control/read-cache/direct.json" | cut -c1-10)"
rm -rf "$WORK/conf/control"; : > "$WORK/claude.calls"; echo slow > "$WORK/claude.mode"
FLEET_PS_CACHE_DIR="$WORK/psc" python3 "$DS" list >/dev/null
t0=$(date +%s); out=$(FLEET_PS_CACHE_DIR="$WORK/psc" python3 "$DS" list); t1=$(date +%s)
st_eq "C a claude that did not answer is not asked again within the TTL" "1|[]|True" "$(calls)|$out|$([ $((t1 - t0)) -le 1 ] && echo True || echo "$((t1 - t0)) s")"
echo ok > "$WORK/claude.mode"
rm -rf "$WORK/conf/control"; : > "$WORK/claude.calls"
st_eq "C not turned on — the default: no row" "[]" "$(list_off)"
st_eq "C …and 0 in the environment: no row" "[]" "$(list FLEET_DIRECT_SESSIONS=0)"
printf 'FLEET_X=1\nFLEET_DIRECT_SESSIONS=0\n' > "$WORK/conf/fleet.conf"
st_eq "C …and 0 in fleet.conf: no row" "[]" "$(list_off)"
printf 'FLEET_DIRECT_SESSIONS=yes\n' > "$WORK/conf/fleet.conf"
st_eq "C …and a word that is not 1: no row" "[]" "$(list_off)"
st_eq "C …and nothing was asked by any of them" "0" "$(calls)"
printf 'FLEET_X=1\nFLEET_DIRECT_SESSIONS=1\n' > "$WORK/conf/fleet.conf"
st_eq "C turned on in fleet.conf (fleet-conf.sh set-line writes this line): the rows" "6" "$(q "$(list_off)" 'len(r)')"
st_eq "C the environment wins over fleet.conf" "[]" "$(list FLEET_DIRECT_SESSIONS=0)"
printf 'FLEET_DIRECT_SESSIONS=1\nFLEET_DIRECT_SESSIONS=0\n' > "$WORK/conf/fleet.conf"
st_eq "C fleet.conf's last line wins" "[]" "$(list_off)"
printf 'FLEET_DIRECT_SESSIONS=0\nexport FLEET_DIRECT_SESSIONS="1"\n' > "$WORK/conf/fleet.conf"
st_eq "C …either way, exported and quoted too" "6" "$(q "$(list_off)" 'len(r)')"
# the documented way: fleet-conf.sh writes the line the reader reads, and takes it away
printf 'FLEET_HOST=1\n' > "$WORK/conf/fleet.conf"
off bash "$BIN/fleet-conf.sh" set-line FLEET_DIRECT_SESSIONS FLEET_DIRECT_SESSIONS=1 2>"$WORK/err" || st_miss "C fleet-conf.sh set-line failed" "$(cat "$WORK/err")"
st_eq "C fleet-conf.sh set-line FLEET_DIRECT_SESSIONS FLEET_DIRECT_SESSIONS=1 turns it on" "6" "$(q "$(list_off)" 'len(r)')"
off bash "$BIN/fleet-conf.sh" drop-line FLEET_DIRECT_SESSIONS
st_eq "C …and drop-line off again" "[]" "$(list_off)"
rm -f "$WORK/conf/fleet.conf"

# --- D. the census ---------------------------------------------------------------------
out=$(FLEET_PS_CACHE_DIR="$WORK/psd" FLEET_CONTROL_READ_CACHE=0 python3 - "$BIN" "$WORK/conf" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import fleet_control, fleet_direct_sessions as ds
from fleet_park_metrics import summarize

class C(fleet_control.Control):
    def adapter(self, mode, *a, **k):
        return 0, b"", b""
c = C(conf_dir=sys.argv[2])
a, b = ({"name": n, "fleet_id": "00000000-0000-4000-8000-00000000000" + i, "agent": "claude"} for n, i in (("fleet-a", "a"), ("fleet-b", "b")))
beat, op, other = c.workers(a, borrow=True), c.workers(a), c.workers(b, borrow=True)
print("beat", len(beat.get("direct") or []), beat["workers"], beat["park_metrics"]["sessions_working"], beat["park_metrics"]["sessions_idle"])
print("op", "direct" in op, op["park_metrics"]["sessions_working"])
print("other", "direct" in other, other["park_metrics"]["sessions_working"])
# an unknown census stays unknown; a down fleet still carries them
r = ds.census({"state": "running", "workers": [], "park_metrics": None}, sys.argv[2], "fleet-a")
print("unknown", r["park_metrics"], len(r["direct"]))
r = ds.census({"state": "down", "workers": [], "park_metrics": summarize([])}, sys.argv[2], "fleet-a")
print("down", r["park_metrics"]["sessions_working"], len(r["direct"]))
def boom(*a, **k):
    raise RuntimeError("x")
ds.rows = boom
res = {"state": "running", "workers": [], "park_metrics": summarize([])}
print("raise", ds.census(dict(res), sys.argv[2], "fleet-a") == res)
PY
)
st_has "D the beat's read of the first fleet carries them, beside no window; two are working" "$out" "beat 6 [] 2 0"
st_has "D an operation's read carries none" "$out" "op False 0"
st_has "D the login's other fleet carries none" "$out" "other False 0"
st_has "D an unknown census stays unknown" "$out" "unknown None 6"
st_has "D a fleet that is down still carries them" "$out" "down 2 6"
st_has "D a collector that raises changes nothing" "$out" "raise True"
# a tree that carries fleet_control.py without the reader (a sandbox that copies
# modules by name): the import fails there — as it does here, made to — and the
# beat's read is answered, with no direct row
out=$(FLEET_CONTROL_READ_CACHE=0 python3 - "$BIN" "$WORK/conf" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
sys.modules["fleet_direct_sessions"] = None  # `import` raises ImportError
import fleet_control

class C(fleet_control.Control):
    def adapter(self, mode, *a, **k):
        return 0, b"", b""
beat = C(conf_dir=sys.argv[2]).workers({"name": "fleet-a", "fleet_id": "00000000-0000-4000-8000-00000000000a", "agent": "claude"}, borrow=True)
print("bare", beat["state"], "direct" in beat, beat["workers"])
PY
)
st_has "D without the reader beside it, the beat's read is answered and carries none" "$out" "bare running False []"
# a login that did not turn them on: the beat's read carries none, counts none, asks nothing
rm -rf "$WORK/conf/control"; : > "$WORK/claude.calls"
out=$(off env FLEET_PS_CACHE_DIR="$(psdir)" FLEET_CONTROL_READ_CACHE=0 python3 - "$BIN" "$WORK/conf" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import fleet_control

class C(fleet_control.Control):
    def adapter(self, mode, *a, **k):
        return 0, b"", b""
beat = C(conf_dir=sys.argv[2]).workers({"name": "fleet-a", "fleet_id": "00000000-0000-4000-8000-00000000000a", "agent": "claude"}, borrow=True)
print("off", beat["state"], "direct" in beat, beat["workers"], beat["park_metrics"]["sessions_working"])
PY
)
st_has "D not turned on: the beat's read carries none and counts none" "$out" "off running False [] 0"
st_eq "D …and claude was not asked" "0" "$(calls)"

# --- E. codex --------------------------------------------------------------------------
cat > "$WORK/sc.sh" <<'SH'
#!/bin/bash
case "$1" in
  mint) printf 'direct\t18923\tfcp1.SECRET\n' ;;
  codex-home) mkdir -p "$DS_T/ch"; echo "$DS_T/ch" ;;
esac
SH
cat > "$WORK/bin/codex" <<'SH'
#!/bin/bash
for f in "$FLEET_CONF_DIR"/direct/run-*; do [ -f "$f" ] && { echo "REC ${f##*/} $(cat "$f")"; echo "MODE $(ls -l "$f" | cut -c1-10)"; }; done
echo "PPID $PPID"
SH
chmod +x "$WORK/sc.sh" "$WORK/bin/codex"
out=$(cd "$WORK/proj" && FLEET_POOL_SESSION_CRED="$WORK/sc.sh" bash "$BIN/fleet-pool-run.sh" codex exec x 2>/dev/null)
pp=$(printf '%s\n' "$out" | sed -n 's/^PPID //p')
st_has "E a pooled codex run leaves its record while it runs: tool · pid · start · directory" "$out" "REC run-$pp codex	$pp	"
st_has "E …in the directory it was typed in" "$out" "	$WORK/proj"
st_hasnt "E …and no credential in it" "$out" "SECRET"
st_has "E …readable by this login alone" "$out" "MODE -rw-------"
st_eq "E gone at the agent's exit" "0" "$(find "$WORK/conf/direct" -name 'run-*' 2>/dev/null | grep -c . || true)"
out=$(cd "$WORK/proj" && off env FLEET_POOL_SESSION_CRED="$WORK/sc.sh" bash "$BIN/fleet-pool-run.sh" codex exec x 2>/dev/null)
st_hasnt "E not turned on: a codex run leaves no record (nobody would read it)" "$out" "REC "
st_has "E …and runs as it did" "$out" "PPID "
printf 'FLEET_HOST=1\nFLEET_DIRECT_SESSIONS=1\n' > "$WORK/conf/fleet.conf"
out=$(cd "$WORK/proj" && off env FLEET_POOL_SESSION_CRED="$WORK/sc.sh" bash "$BIN/fleet-pool-run.sh" codex exec x 2>/dev/null)
st_has "E turned on in fleet.conf: the record" "$out" "REC run-"
rm -f "$WORK/conf/fleet.conf"
cp "$WORK/bin/codex" "$WORK/bin/claude.real"; mv "$WORK/bin/claude" "$WORK/bin/claude.fake"; cp "$WORK/bin/codex" "$WORK/bin/claude"
out=$(FLEET_POOL_SESSION_CRED="$WORK/sc.sh" bash "$BIN/fleet-pool-run.sh" claude -p x 2>/dev/null)
st_hasnt "E a claude run leaves none (Claude Code lists its own)" "$out" "REC "
mv "$WORK/bin/claude.fake" "$WORK/bin/claude"; rm -f "$WORK/bin/claude.real"
# the reader: a live runner's record is a row; a dead one's, and one whose pid is another program's now, are removed
sleep 300 & LIVE=$!
sleep 300 & OTHER=$!
DEAD=$(sh -c 'echo $$')
mkdir -p "$WORK/conf/direct"
printf 'codex\t%s\t%s\t%s\n' "$LIVE" "$(date +%s)" "$WORK/proj" > "$WORK/conf/direct/run-$LIVE"
printf 'codex\t%s\t%s\t%s\n' "$OTHER" "$(date +%s)" "$WORK/proj" > "$WORK/conf/direct/run-$OTHER"
printf 'codex\t%s\t%s\t%s\n' "$DEAD" "$(date +%s)" "$WORK/proj" > "$WORK/conf/direct/run-$DEAD"
cp "$WORK/ps.rows" "$WORK/ps.keep"
printf '%s 1000 ttys001 bash %s/fleet-pool-run.sh codex\n%s 1000 ttys002 sleep 300\n' "$LIVE" "$BIN" "$OTHER" >> "$WORK/ps.rows"
out=$(list)
st_eq "E a live runner's record is a row: codex, in a terminal, state unknown (never counted as working)" "shell|codex|unknown|ttys001|$WORK/proj" \
  "$(q "$out" '"|".join((by["x'"$LIVE"'"]["direct"]["type"], by["x'"$LIVE"'"]["agent"], by["x'"$LIVE"'"]["state"], by["x'"$LIVE"'"]["direct"]["tty"], by["x'"$LIVE"'"]["direct"]["cwd"]))')"
st_eq "E a dead runner's record and a reused pid's are removed" "run-$LIVE" "$(cd "$WORK/conf/direct" && echo run-*)"
kill "$LIVE" "$OTHER" 2>/dev/null; wait "$LIVE" "$OTHER" 2>/dev/null
st_eq "E …and the live one's once its runner is gone" "0|run-*" "$(q "$(list)" 'len([k for k in by if k.startswith("x")])')|$(cd "$WORK/conf/direct" && echo run-*)"
cp "$WORK/ps.keep" "$WORK/ps.rows"

# --- F. going in -----------------------------------------------------------------------
cat > "$WORK/runner" <<'SH'
#!/bin/bash
printf '%s|%s\n' "$PWD" "$*" >> "$DS_T/runner.calls"
SH
chmod +x "$WORK/runner"
att() { env FLEET_PS_CACHE_DIR="$(psdir)" FLEET_DIRECT_RUNNER="$WORK/runner" bash "$ATT" "$@" 2>"$WORK/err"; }
: > "$WORK/runner.calls"
att ab12cd34; rc=$?
st_eq "F up: claude attach <id>, in its directory, through the runner" "0|$WORK/proj|claude attach ab12cd34" "$rc|$(cat "$WORK/runner.calls")"
: > "$WORK/runner.calls"
att bb12cd34 >/dev/null
st_eq "F blocked on its person is up too: attach" "$WORK/proj|claude attach bb12cd34" "$(cat "$WORK/runner.calls")"
: > "$WORK/runner.calls"
att cb12cd34; rc=$?
st_eq "F ended: claude --resume <session id>, in its directory" "0|$WORK/proj|claude --resume 00000000-0000-4000-8000-000000000003" "$rc|$(cat "$WORK/runner.calls")"
: > "$WORK/runner.calls"
att db12cd34; rc=$?
st_eq "F ended and its directory gone: refused, nothing run" "5|" "$rc|$(cat "$WORK/runner.calls")"
st_has "F …and said" "$(cat "$WORK/err")" "目录不在了"
att 10000000; rc=$?
st_eq "F open in a terminal: rc 4, nothing run" "4|" "$rc|$(cat "$WORK/runner.calls")"
st_has "F …said where: its pid and terminal" "$(cat "$WORK/err")" "pid 1001 · ttys001"
st_has "F …and that it is not taken over" "$(cat "$WORK/err")" "不接管"
att 20000000; rc=$?
st_eq "F a fleet window's own agent is no direct session: rc 3" "3|" "$rc|$(cat "$WORK/runner.calls")"
att ffffffff; rc=$?
st_eq "F an unknown id: rc 3, nothing run" "3|" "$rc|$(cat "$WORK/runner.calls")"
att 'a;b' >/dev/null; st_eq "F a word that is no id: usage" 2 "$?"
att >/dev/null; st_eq "F no id: usage" 2 "$?"
: > "$WORK/claude.calls"
off env FLEET_PS_CACHE_DIR="$(psdir)" FLEET_DIRECT_RUNNER="$WORK/runner" bash "$ATT" ab12cd34 2>"$WORK/err"; rc=$?
st_eq "F not turned on for this login: rc 6, nothing run, nothing asked" "6||0" "$rc|$(cat "$WORK/runner.calls")|$(calls)"
st_has "F …said so" "$(cat "$WORK/err")" "没开直连会话"
st_has "F …and how to turn it on" "$(cat "$WORK/err")" "fleet-conf.sh set-line FLEET_DIRECT_SESSIONS FLEET_DIRECT_SESSIONS=1"
st_eq "F nothing was run by any refusal" "" "$(cat "$WORK/runner.calls")"
st_eq "F --print: the command, and the runner is bin/fleet-pool-run.sh" "cd $WORK/proj && bash $BIN/fleet-pool-run.sh claude attach ab12cd34" \
  "$(FLEET_PS_CACHE_DIR="$(psdir)" bash "$ATT" ab12cd34 --print 2>/dev/null)"
st_eq "F …which ran nothing" "" "$(cat "$WORK/runner.calls")"

# --- G. the hub's list -----------------------------------------------------------------
ME=$(id -un)
S="dsess$$"
F=11111111-2222-3333-4444-555555555555
G="$WORK/tmp/.claude-dash/global"
mkdir -p "$G" "$WORK/hconf/fleets/$S"
printf 'FLEET_REPO=acme/app\n' > "$WORK/hconf/fleets/$S/conf"
printf '%s\tacme-app\tacme/app\n' "$S" > "$G/sessmap"
python3 - "$WORK/sessions.json" "$F" "$ME" "$WORK/proj" <<'PY'
import json, sys
path, f, me, cwd = sys.argv[1:5]
def row(login, machine, **w):
    return dict(worker_id=w.pop("wid", None), machine_name=machine, os_user=login, fleet_id=f, fleet_name="x",
                availability="online", worker=w, observed_at="2026-10-06T10:00:00Z")
def direct(i, name, state="working", kind="background", **d):
    return dict(kind="direct", name=name, state=state, agent="claude", park_na=True, born=1700000000,
                direct=dict(type=kind, id=i, cwd=cwd, state=state, **d))
sessions = [row(me, "mac-d.local", wid=f + "/issue-31", key="issue-31", issue=31, name="RQ", state="working", lifecycle="awake", agent="claude", repo="acme/app"),
            row(me, "mac-d.local", **direct("ab12cd34", "nightly build", session_id="00000000-0000-4000-8000-000000000001", pid=3001)),
            row(me, "mac-b.local", **direct("10000000", "at my shell", "idle", "interactive", tty="ttys001", pid=1001)),
            row("someone", "mac-b.local", **direct("99999999", "not mine")),
            row(me, "mac-b.local", kind="direct", name="no direct object", state="working"),
            row(me, "mac-b.local", **direct("bad id!", "bad"))]
json.dump({"machines": [], "sessions": sessions, "nodes": []}, open(path, "w"), ensure_ascii=False)
PY
env -u CCQUOTA_HUB_URL -u CCQUOTA_VIEWER_TOKEN -u FLEET_HUB_URL -u FLEET_HUB_SESSIONS_USER -u XDG_CONFIG_HOME \
  PATH="$WORK/bin:$REALPATH" TMPDIR="$WORK/tmp" FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/hconf" CCQUOTA_FLEET=1 \
  FLEET_HUB_SESSIONS_CMD="cat '$WORK/sessions.json'" FLEET_NODE_ALIASES="mac-d=mac-a" \
  bash "$BIN/fleet-hub-sessions.sh" --refresh 2>"$WORK/err" || st_miss "G --refresh failed" "$(cat "$WORK/err")"
D=$(cat "$G/direct_rows.json" 2>/dev/null || echo '[]')
st_eq "G direct_rows.json: this login's two, keyed by machine and id" "direct:mac-a/ab12cd34 direct:mac-b/10000000" \
  "$(printf '%s' "$D" | python3 -c 'import json,sys; print(" ".join(r["key"] for r in json.load(sys.stdin)))')"
st_eq "G a row: its machine, login, kind, type and no worker_id" "mac-a|$ME|direct|background|" \
  "$(printf '%s' "$D" | python3 -c 'import json,sys; r=json.load(sys.stdin)[0]; print("|".join((r["node"], r["login"], r["kind"], r["direct"]["type"], r["worker_id"])))')"
st_eq "G the session cache holds the session and no direct one" "1|0" \
  "$(grep -c '^wid:' "$G/remote_$S" 2>/dev/null || true)|$(grep -c 'nightly\|ab12cd34\|at my shell' "$G/remote_$S" 2>/dev/null || true)"

# --- H. fleet ls / show / open -----------------------------------------------------------
T=$'\t'; U=$'\x1f'
printf '%s\n' "wid:F/issue-12${T}working${T}●${T}登录页重做${T}mac-a${T}acme/web (1)${T}${T}#12${T}—${T}merged${T}登录页重做${T}acme/web" > "$WORK/rows.tsv"
printf '#ts%s1800000000\n#me%smac-a\n' "$U" "$U" > "$WORK/remote"
cat > "$WORK/write" <<EOF
#!/bin/bash
printf '%s %s\n' "\$1" "\$2" >> "$WORK/writes"
echo '{"operation_id":"op1","status":"succeeded","result":{}}'
EOF
cat > "$WORK/attach" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$WORK/attach.calls"
EOF
chmod +x "$WORK/write" "$WORK/attach"
python3 - "$WORK/direct.json" "$WORK/proj" "$ME" <<'PY'
import json, sys
path, cwd, me = sys.argv[1:4]
def r(node, i, name, state, kind, login, **d):
    return dict(key="direct:%s/%s" % (node, i), kind="direct", name=name, title="", state=state, node=node, login=login,
                agent="claude", issue="", pr="", reap="", group="", repo="", record_only=True, lost=False, fleet_id="",
                worker_id="", direct=dict(type=kind, id=i, cwd=cwd, state=d.pop("native", state), **d))
json.dump([r("mac-a", "ab12cd34", "nightly build", "working", "background", me, session_id="00000000-0000-4000-8000-000000000001", pid=3001),
           r("mac-b", "bb12cd34", "waits", "idle", "background", "frank", native="blocked"),
           r("mac-b", "10000000", "at my shell", "idle", "interactive", "frank", tty="ttys001", pid=1001),
           r("mac-b", "cb12cd34", "finished", "done", "background", "frank"),
           r("mac-b", "eb12cd34", "登录页重做 nightly", "idle", "background", "frank")], open(path, "w"), ensure_ascii=False)
PY
cli() { FLEET_SESSION_CLI_ROWS="$WORK/rows.tsv" FLEET_SESSION_CLI_WRITE="$WORK/write" FLEET_SESSION_CLI_CACHE="$WORK/remote" \
        FLEET_SESSION_CLI_NOW=1800000000 FLEET_SESSION_CLI_ATTACH="$WORK/attach" python3 "$BIN/fleet-session-cli.py" "$@"; }
dcli() { FLEET_SESSION_CLI_DIRECT="$WORK/direct.json" cli "$@"; }
echo '[]' > "$WORK/none.json"
st_eq "H no direct session: ls is byte for byte what it was" "$(cli ls)" "$(FLEET_SESSION_CLI_DIRECT="$WORK/none.json" cli ls)"
st_eq "H …and ls --json" "$(cli ls --json)" "$(FLEET_SESSION_CLI_DIRECT="$WORK/none.json" cli ls --json)"
out=$(dcli ls)
st_has "H ls: the sessions first, unchanged" "$out" "$(cli ls)"
st_has "H ls: the group of their own" "$out" "直连会话 · 4 个"
st_has "H ls: its columns" "$out" "名称                机器   Agent   类型  状态        目录"
st_has "H ls: a working background session" "$out" "nightly build       mac-a  Claude  后台  在干活      $WORK/proj  direct:mac-a/ab12cd34"
st_has "H ls: one blocked on its person says so" "$out" "waits               mac-b  Claude  后台  等你"
st_has "H ls: one open in a terminal" "$out" "at my shell         mac-b  Claude  终端  终端里开着"
st_hasnt "H ls: an ended one is off the default list" "$out" "finished"
st_has "H ls --all: …and on it under --all" "$(dcli ls --all)" "finished"
st_eq "H ls --archived: none" "" "$(dcli ls --archived 2>/dev/null | grep -c 直连 | grep -v '^0$' || true)"
J=$(dcli ls --json)
st_eq "H --json: the session keeps its shape (no kind), the direct ones are marked" "-|direct|direct|direct|direct" \
  "$(printf '%s' "$J" | python3 -c 'import json,sys; print("|".join(r.get("kind", "-") for r in json.load(sys.stdin)))')"
st_eq "H --json: a direct row — key · machine · login · state · type · id · no worker_id · agent" "direct:mac-a/ab12cd34|mac-a|$ME|working|background|ab12cd34||Claude" \
  "$(printf '%s' "$J" | python3 -c 'import json,sys; r=json.load(sys.stdin)[1]; print("|".join((r["key"], r["node"], r["login"], r["state"], r["direct"]["type"], r["direct"]["id"], r["worker_id"], r["agent"])))')"
st_eq "H --json: …with every key a session row has" "True" \
  "$(printf '%s' "$J" | python3 -c 'import json,sys; r=json.load(sys.stdin); print(set(r[0]) <= set(r[1]))')"
out=$(dcli show direct:mac-a/ab12cd34); rc=$?
st_eq "H show rc" 0 "$rc"
st_has "H show: its id" "$out" "id       ab12cd34"
st_has "H show: its session id" "$out" "00000000-0000-4000-8000-000000000001"
st_has "H show: its directory" "$out" "$WORK/proj"
st_has "H show by direct:<id>" "$(dcli show direct:bb12cd34)" "direct:mac-b/bb12cd34"
st_has "H show by a name no session answers to" "$(dcli show waits)" "direct:mac-b/bb12cd34"
st_has "H a name a session answers to picks the session, as it did" "$(dcli show 登录页重做)" "wid:F/issue-12"
dcli show nosuch >/dev/null 2>&1; st_eq "H no such: 3" 3 "$?"
# open — a terminal is needed; one in a terminal is never taken over
: > "$WORK/attach.calls"
dcli open direct:mac-a/ab12cd34 >/dev/null 2>"$WORK/err"; rc=$?
st_eq "H open with no terminal: refused, nothing run" "1|" "$rc|$(cat "$WORK/attach.calls")"
st_has "H …and said how" "$(cat "$WORK/err")" "fleet open direct:mac-a/ab12cd34"
dcli open direct:mac-b/10000000 >/dev/null 2>"$WORK/err"; rc=$?
st_eq "H open of one in a terminal: refused" "1|" "$rc|$(cat "$WORK/attach.calls")"
st_has "H …said where, not taken over" "$(cat "$WORK/err")" "mac-b 的终端里（ttys001"
ptyrun() { python3 - "$@" <<'PY'
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[1], sys.argv[1:])
try:
    while os.read(fd, 65536):
        pass
except OSError:
    pass
sys.exit(os.waitpid(pid, 0)[1] >> 8)
PY
}
export FLEET_SESSION_CLI_ROWS="$WORK/rows.tsv" FLEET_SESSION_CLI_CACHE="$WORK/remote" FLEET_SESSION_CLI_NOW=1800000000 \
       FLEET_SESSION_CLI_ATTACH="$WORK/attach" FLEET_SESSION_CLI_DIRECT="$WORK/direct.json" FLEET_SESSION_CLI_WRITE="$WORK/write"
ptyrun python3 "$BIN/fleet-session-cli.py" open direct:mac-a/ab12cd34; rc=$?
st_eq "H open on a terminal, this machine's: the attach helper with its id" "0|ab12cd34" "$rc|$(cat "$WORK/attach.calls")"
: > "$WORK/attach.calls"
ptyrun python3 "$BIN/fleet-session-cli.py" open direct:mac-b/bb12cd34
st_eq "H open of another machine's: over that machine's link, as its login" "--far mac-b frank bb12cd34" "$(cat "$WORK/attach.calls")"
unset FLEET_SESSION_CLI_ROWS FLEET_SESSION_CLI_CACHE FLEET_SESSION_CLI_NOW FLEET_SESSION_CLI_ATTACH FLEET_SESSION_CLI_DIRECT FLEET_SESSION_CLI_WRITE
# the list with no seam: the hub's word of the other machines beside this login's
# own read — and with the switch off here, the other machines' alone
python3 - "$WORK/direct_rows.json" "$WORK/proj" "$ME" <<'PY'
import json, sys
path, cwd, me = sys.argv[1:4]
def r(node, i, name, login):
    return dict(key="direct:%s/%s" % (node, i), kind="direct", name=name, title="", state="working", node=node, login=login,
                agent="claude", issue="", pr="", reap="", group="", repo="", record_only=True, lost=False, fleet_id="",
                worker_id="", direct=dict(type="background", id=i, cwd=cwd, state="working"))
json.dump([r("mac-a", "0ldw0rd0", "the hub's last word of mine", me), r("mac-b", "bb12cd34", "waits", "frank")],
          open(path, "w"), ensure_ascii=False)
PY
real() { env "$@" FLEET_PS_CACHE_DIR="$(psdir)" FLEET_CONTROL_READ_CACHE=0 FLEET_SESSION_CLI_CACHE="$WORK/remote" python3 - "$BIN" <<'PY'
import importlib.util, sys
sys.path.insert(0, sys.argv[1])
spec = importlib.util.spec_from_file_location("cli", sys.argv[1] + "/fleet-session-cli.py")
cli = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cli)
print(" ".join(sorted(r["key"] for r in cli.direct_rows())))
PY
}
rm -rf "$WORK/conf/control"; : > "$WORK/claude.calls"
st_eq "H not turned on here: the other machines' are listed, none of this login's own — not the hub's last word of them" \
  "direct:mac-b/bb12cd34" "$(real -u FLEET_DIRECT_SESSIONS)"
st_eq "H …and claude was not asked" "0" "$(calls)"
out=$(real)
st_has "H turned on here: this login's own, read here…" "$out" "direct:mac-a/ab12cd34"
st_has "H …beside the other machines'" "$out" "direct:mac-b/bb12cd34"
st_hasnt "H …in place of the hub's word of them" "$out" "0ldw0rd0"
# every other verb refuses a direct key, before any write
: > "$WORK/writes"
for v in "close" "close --yes" "rename" "reap" "answer" "archive --yes" "unarchive" "continue"; do
  # shellcheck disable=SC2086
  set -- $v
  verb=$1; shift
  case "$verb" in rename) set -- "$@" direct:mac-a/ab12cd34 newname ;; reap) set -- "$@" direct:mac-a/ab12cd34 keep ;; answer) set -- "$@" direct:mac-a/ab12cd34 y ;; *) set -- "$@" direct:mac-a/ab12cd34 ;; esac
  dcli "$verb" "$@" >/dev/null 2>"$WORK/err"; rc=$?
  st_eq "H $v on a direct session: refused" "1" "$rc"
  st_has "H $v: …as a direct session" "$(cat "$WORK/err")" "是直连会话，不是 fleet 窗口"
done
st_eq "H …and no write left this computer" "" "$(cat "$WORK/writes")"

# --- I. `fleet` at a managed login's shell ---------------------------------------------
if command -v zsh >/dev/null 2>&1; then
  mkdir -p "$WORK/fl/shell" "$WORK/fl/bin" "$WORK/pathfleet"
  cp "$BIN/../shell/fleet-pool.zsh" "$WORK/fl/shell/"
  : > "$WORK/fl/bin/fleet-pool-run.sh"
  printf '#!/bin/sh\necho "INSTALL $*"\n' > "$WORK/fl/bin/fleet"
  printf '#!/bin/sh\necho "PATHS $*"\n' > "$WORK/pathfleet/fleet"
  chmod +x "$WORK/fl/bin/fleet" "$WORK/pathfleet/fleet"
  z() { env "$@" zsh -fc "source '$WORK/fl/shell/fleet-pool.zsh'; fleet ls --json" 2>&1; }
  st_eq "I a plain shell with no fleet on PATH: this install's" "INSTALL ls --json" "$(z PATH=/usr/bin:/bin)"
  st_eq "I a fleet on PATH (a client's, a session's own) is the one that runs" "PATHS ls --json" "$(z PATH="$WORK/pathfleet:/usr/bin:/bin")"
  out=$(z PATH=/usr/bin:/bin FLEET_SHELL_POOL=0); rc=$?
  st_eq "I FLEET_SHELL_POOL=0: the word is what it was — not found" "127" "$rc"
  st_hasnt "I …and the install's did not run" "$out" "INSTALL"
  touch "$HOME/.fleet-pool-off"
  out=$(z PATH=/usr/bin:/bin); rc=$?
  st_eq "I ~/.fleet-pool-off: the same" "127|0" "$rc|$(printf '%s' "$out" | grep -c INSTALL)"
  st_eq "I …and a fleet on PATH still runs" "PATHS ls --json" "$(z PATH="$WORK/pathfleet:/usr/bin:/bin")"
  rm -f "$HOME/.fleet-pool-off"
  rm -f "$WORK/fl/bin/fleet"
  st_eq "I an install with no bin/fleet defines none" "0" "$(PATH=/usr/bin:/bin zsh -fc "source '$WORK/fl/shell/fleet-pool.zsh'; whence -w fleet" 2>&1 | grep -c function)"
  printf '#!/bin/sh\necho "INSTALL $*"\n' > "$WORK/fl/bin/fleet"; chmod +x "$WORK/fl/bin/fleet"
  # the body is plain sh: a tool that replays this shell's functions in bash runs it too
  PATH=/usr/bin:/bin zsh -fc "source '$WORK/fl/shell/fleet-pool.zsh'; whence -f fleet" > "$WORK/fn.sh" 2>/dev/null
  st_eq "I the function replayed in bash" "INSTALL a b" "$(PATH=/usr/bin:/bin bash -c ". '$WORK/fn.sh'; fleet a b" 2>&1)"
  st_has "I claude and codex are still routed" "$(PATH=/usr/bin:/bin zsh -fc "source '$WORK/fl/shell/fleet-pool.zsh'; whence -f claude codex" 2>&1)" "fleet-pool-run.sh codex"
else
  echo "fleet-direct-sessions selftest: zsh absent — leg I skipped"
fi

# --- J. the link -----------------------------------------------------------------------
mkdir -p "$WORK/pconf"
FLEET_CONF_DIR="$WORK/pconf" python3 "$BIN/fleet-peerlink.py" exec mac-b --login frank --tty -- bash x.sh id >/dev/null 2>"$WORK/err"; rc=$?
st_eq "J exec --tty with no link up: rc 3 (the words parsed)" "3" "$rc"
st_has "J …said" "$(cat "$WORK/err")" "no link up to mac-b"
FLEET_CONF_DIR="$WORK/pconf" python3 "$BIN/fleet-peerlink.py" exec mac-b --tty >/dev/null 2>&1; st_eq "J no words: usage" 2 "$?"
st_has "J --tty asks for a terminal and leaves stdin to the person" "$(grep -A1 'if tty:' "$BIN/fleet-peerlink.py")" '"-tt"'

st_done
