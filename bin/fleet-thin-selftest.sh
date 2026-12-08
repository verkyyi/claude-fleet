#!/bin/bash
# fleet-thin-selftest.sh — the thin client: one loop, one ssh to the home
# machine (issue #3003, EPIC #2999 C6). Drives bin/fleet-thin.py under a python
# pty, against a stand-in for ssh (runs the remote command in a sandbox HOME
# per machine) and a stand-in for the home's view (`fleet-remote-view.sh attach
# --thin`, EPIC 约定 6: says `cur` in OSC 7502, then reads lines) — never a live
# fleet, never the person's client.
#
#   A  fleet-connect.py --argv: the ssh as JSON, the host's index, -o before it;
#      --avoid takes the next machine; fleet-client-upload.py recv: this machine
#      → the inbox here, another one with no standing connection → rc 1, said
#   B  a connection: --view once, --want the first time, -tt + ControlMaster=no
#      + ControlPath=none + ServerAlive before the host; the OSC 7502s never reach
#      the terminal; the iTerm2 profile goes to fleet; the loop's only child is
#      the ssh (no tmux, no background process); no socket file anywhere
#   C  a drop: one line 「…重连（第 1 次）」, the reconnect is --resume on the
#      SAME view and lands on the same session
#   D  a 7502 with another token does nothing: `quit` ignored, its `cur` never
#      steers an upload
#   E  a drop of a file and ⌃V with a picture: the path ON THE HOME goes in, as
#      a bracketed paste; ⌃V with no picture is the ⌃V itself
#   F  three failed connections → --avoid <home>: a new home, a fresh view there
#   G  a new client between connections is exec'd, view kept (--resume)
#   H  (+ #3155: a `drawn` line the moment the view is up, before `connect`)
#   H  ⌘Q (quit with our token) → exit 0, the terminal's title cleared and the profile back; SIGHUP → the loop
#      and its ssh gone, nothing left; no terminal → exit 2
#   I  this machine is home (issue #3006): --argv for this machine + login →
#      local (FLEET_CONNECT_SELF=ssh keeps the ssh); --local → no hub asked, the
#      view's command the loop's only child, no ssh in the tree
#   K  the keys (issue #3185): each start writes iTerm2's profile — ⌘P + ⇧↵ only;
#      FLEET_KEYS_EXTRA adds its ⌘ chords and rides the remote command's environment
#   J  a newcomer with no fleet anywhere (issue #3054): the home answers rc 3 /
#      the hub says opening → the first-session road (a lease, `- home` placed,
#      the hub's opening progress), then the first connection lands on that
#      session on the machine it opened on; failed → three lines naming who to
#      ask and exit 1, never a backoff against a machine with no session
#   T  the connection events for the hub (T689): the spool holds start · up
#      (phase start) · drop (ssh's code) · up (phase reconnect, ms = drop → drawn),
#      every field a code / name / number — the hub unreachable keeps them all
#   R  the home restarts its tmux under a connected client (issue #3511): rc 3 from
#      the home it was just up on → 「家机器 … 在重启」, wait, --resume back on the
#      same session, no new session asked; past the bound, the old road
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/fthin.XXXXXX")"; T="$(cd "$T" && pwd -P)"
st_tally
cleanup() {
  pkill -f "$T/" 2>/dev/null
  rm -rf "$T"
}
trap cleanup EXIT

ME=$(python3 -c 'import platform; print(platform.node().split(".", 1)[0])')

# ---------------------------------------------------------------------------
# A — fleet-connect.py --argv, fleet-client-upload.py recv
# ---------------------------------------------------------------------------
H="$T/a"; mkdir -p "$H/.ssh" "$H/.config/claude-fleet"
cat > "$H/.ssh/fleet-ssh-config" <<'EOF'
Host m1 fleet-m1 fleet-m1-lan
  HostName 127.0.0.1
  Port 2222
  User u1
Host m2 fleet-m2 fleet-m2-lan
  HostName 127.0.0.2
  User u2
EOF
printf 'm1 lan\nm2 lan\n' > "$H/.config/claude-fleet/routes"
argv() { env -i HOME="$H" PATH="$PATH" XDG_CONFIG_HOME="$H/.config" XDG_CACHE_HOME="$H/.cache" \
           FLEET_CLIENT_LOG=0 python3 "$BIN/fleet-connect.py" --argv "$@"; }
j=$(argv m1 -o ControlMaster=no) || st_miss "A: --argv m1 exit $?"
python3 - "$j" <<'EOF' && st_ok_all "A: --argv m1 → the ssh as JSON, host index, -o before the host" || st_miss "A: --argv m1: $j"
import json, sys
j = json.loads(sys.argv[1])
a, h = j["argv"], j["host"]
assert a[0] == "ssh" and a[h] == "127.0.0.1" and h == len(a) - 1, j
assert a.index("ControlMaster=no") < h and "-l" in a and a[a.index("-l") + 1] == "u1", j
assert j["machine"] == "m1" and j["login"] == "u1" and j["route"] == {"kind": "direct", "name": "lan"}, j
EOF
j=$(argv --avoid m1) || st_miss "A: --argv --avoid m1 exit $?"
case $j in *'"machine": "m2"'*) st_ok_all "A: --avoid m1 → m2" ;; *) st_miss "A: --avoid m1: $j" ;; esac
UP="$BIN/fleet-client-upload.py"
p=$(printf 'abc' | HOME="$T/recv" FLEET_PASTE_LOG="$T/paste.log" python3 "$UP" recv "$ME" "$(id -un)" "x/fid1" --name n.txt)
if [ "$?" = 0 ] && [ "$(cat "$p" 2>/dev/null)" = abc ] && case $p in "$T/recv/.cache/claude-fleet/inbox/fid1/"*-n.txt) true ;; *) false ;; esac; then
  st_ok_all "A: recv for this machine → the inbox here, its path printed"
else st_miss "A: recv here: '$p'"; fi
e=$(printf 'abc' | HOME="$T/recv" FLEET_CONF_DIR="$T/recv/conf" FLEET_PASTE_LOG="$T/paste.log" FLEET_UI_LANG=en \
      python3 "$UP" recv elsewhere u9 "x/fid1" --name n.txt 2>&1 >/dev/null); rc=$?
[ "$rc" = 1 ] && case $e in *'no connection to elsewhere'*) true ;; *) false ;; esac \
  && st_ok_all "A: recv for another machine with no standing connection → rc 1, said" || st_miss "A: recv elsewhere rc=$rc '$e'"

# ---------------------------------------------------------------------------
# the stand-ins
# ---------------------------------------------------------------------------
# argv: the --argv seam — a home named, else m1 (m2 when --avoid m1)
cat > "$T/argv.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$T/argv.log"
home=m1
case " \$* " in *" --avoid m1 "*) home=m2 ;; esac
case "\${1:-}" in m*) home=\$1 ;; esac
printf '{"argv": ["sh", "$T/ssh.sh", "-o", "X=1", "%s"], "host": 4, "machine": "%s", "login": "u1", "route": {"kind": "direct", "name": "lan"}}\n' "\$home" "\$home"
EOF
# ssh: the remote command in the machine's sandbox HOME; a machine marked down → 255
cat > "$T/ssh.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$T/ssh.log"
for a; do prev=\$last; last=\$a; done
host=\$prev; remote=\$last
[ -e "$T/down.\$host" ] && { echo "ssh: connect to host \$host: Connection refused" >&2; exit 255; }
mkdir -p "$T/home/\$host"
cd "$T/home/\$host" && HOME="$T/home/\$host" HOST_NAME=\$host exec sh -c "\$remote"
EOF
for m in m1 m2; do
  mkdir -p "$T/home/$m/.claude/fleet/bin"
  ln -s "$BIN/fleet-thin-upload-fixture.py" "$T/home/$m/.claude/fleet/bin/fleet-client-upload.py"
  cat > "$T/home/$m/.claude/fleet/bin/fleet-remote-view.sh" <<EOF
#!/bin/bash
echo "\$HOST_NAME \$*" >> "$T/rv.log"
view= want= resume= token=
while [ \$# -gt 0 ]; do
  case \$1 in
    --view) view=\$2; shift ;; --want) want=\$2; shift ;; --resume) resume=1 ;;
    --token) token=\$2; shift ;; --device|--route) shift ;;
  esac; shift
done
# R: the home's tmux restarting — no fleet there for the next N reconnects (rc 3)
n=\$(cat "$T/nofleet.\$HOST_NAME" 2>/dev/null || echo 0)
if [ -n "\$resume" ] && [ "\$n" -gt 0 ]; then echo \$((n - 1)) > "$T/nofleet.\$HOST_NAME"
  echo "fleet-remote-view: no fleet session is live on \$HOST_NAME" >&2; exit 3; fi
mkdir -p "$T/views"; st="$T/views/\$HOST_NAME.\$view"
if [ -n "\$want" ]; then w=\$want; elif [ -n "\$resume" ] && [ -f "\$st" ]; then w=\$(cat "\$st"); else w=orch; fi
echo "\$w" > "\$st"
stty -echo lnext undef 2>/dev/null
[ ! -e "$T/echo-input" ] || stty echo 2>/dev/null
printf '\033]7502;cur;token=bad;m=evil;l=evil;w=evil\007'
printf '\033]7502;cur;token=%s;m=%s;l=%s;w=u/%s;g=fixture\007' "\$token" "$ME" "\$(id -un)" "\$w"
printf 'VIEW %s ON %s\r\n' "\$w" "\$HOST_NAME"
while IFS= read -r line; do
  case \$line in
    quit)     printf '\033]7502;quit;token=%s\007' "\$token"; exit 0 ;;
    fakequit) printf '\033]7502;quit;token=bad\007'; printf 'FAKE SENT\r\n' ;;
    drop)     exit 255 ;;
    *)        printf 'GOT[%s]\r\n' "\$(printf '%s' "\$line" | cat -v)" ;;
  esac
done
EOF
done
chmod +x "$T/argv.sh" "$T/ssh.sh"
mkdir -p "$T/iterm"; echo '{}' > "$T/iterm/fleet.json"
printf 'PNGDATA' > "$T/pic.png"
cat > "$T/clip.sh" <<EOF
#!/bin/sh
[ -e "$T/clip.on" ] || exit 1
cp "$T/pic.png" "\$1"
EOF
chmod +x "$T/clip.sh"
printf 'dropped' > "$T/drop me.txt"
echo v1 > "$T/version"

# the harness: fleet-thin.py under a pty, a script of (send, expect) steps
cat > "$T/drive.py" <<'EOF'
import os, pty, re, select, signal, subprocess, sys, time, json
T, BIN, script = sys.argv[1], sys.argv[2], sys.argv[3]
env = dict(os.environ, HOME=T + "/client", XDG_CACHE_HOME=T + "/client/.cache", FLEET_THIN_LOG=T + "/thin.log",
           FLEET_THIN_ARGV_CMD=os.environ.get("THIN_ARGV_CMD") or T + "/argv.sh", FLEET_THIN_BACKOFF="0.2", FLEET_THIN_UP_SECS="1.5",
           FLEET_THIN_UPDATE_CMD=T + "/update.sh", FLEET_CLIENT_XTVERSION="0", FLEET_UI_LANG="zh",
           FLEET_THIN_NET_WATCH="0",  # D4NW: no socket aimed off the box (the acceptance counts it); drilled in break-it
           FLEET_CLIENT_CLIP_CMD=T + "/clip.sh", FLEET_PASTE_LOG=T + "/paste.log",
           ITERM_PROFILE="Default", TERM_PROGRAM="iTerm.app", FLEET_ITERM_DIR=T + "/iterm")
for k in ("TMUX", "TMUX_PANE", "FLEET_CLIENT_UPDATED", "LC_TERMINAL"):
    env.pop(k, None)
args = json.loads(os.environ.get("THIN_ARGS", "[]"))
pid, fd = pty.fork()
if pid == 0:
    os.execvpe(sys.executable, [sys.executable, BIN + "/fleet-thin.py"] + args, env)
buf = b""
def read_until(pat, tmo=10):
    global buf
    end = time.time() + tmo
    while time.time() < end:
        if re.search(pat.encode(), buf):
            return True
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            try:
                d = os.read(fd, 65536)
            except OSError:
                return bool(re.search(pat.encode(), buf))
            if not d:
                break
            buf += d
    return bool(re.search(pat.encode(), buf))
rc = None
for step in json.load(open(script)):
    kind, arg = step[0], step[1]
    if kind == "send":
        os.write(fd, arg.encode("latin-1"))
    elif kind == "expect":
        if not read_until(arg, step[2] if len(step) > 2 else 10):
            print("TIMEOUT waiting for %r" % arg)
    elif kind == "sleep":
        time.sleep(arg)
    elif kind == "children":
        kids = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout.split()
        cmds = [subprocess.run(["ps", "-o", "command=", "-p", k], capture_output=True, text=True).stdout.strip() for k in kids]
        print("CHILDREN %d %s" % (len(kids), " | ".join(cmds)))
    elif kind == "hup":
        os.kill(pid, signal.SIGHUP)
    elif kind == "wait":
        end = time.time() + arg
        while time.time() < end:
            read_until("$^", 0.1)
            done, st = os.waitpid(pid, os.WNOHANG)
            if done == pid:
                rc = os.WEXITSTATUS(st) if os.WIFEXITED(st) else 128 + os.WTERMSIG(st)
                break
        print("RC %s" % rc)
        print("THINPID %d" % pid)
open(T + "/out." + os.path.basename(script), "wb").write(buf)
EOF
drive() {   # drive <name> <json steps>  → $T/res.<name> (harness notes), $T/out.<name> (the terminal)
  printf '%s' "$2" > "$T/$1"
  python3 "$T/drive.py" "$T" "$BIN" "$T/$1" > "$T/res.$1" 2>&1
}
printf '#!/bin/sh\nexit 0\n' > "$T/update.sh"; chmod +x "$T/update.sh"

# ---------------------------------------------------------------------------
# B C D E — one session: connect, drop, a fake quit, uploads, quit
# ---------------------------------------------------------------------------
: > "$T/rv.log"; : > "$T/ssh.log"
touch "$T/echo-input"  # observe automatic insertion, then send a fresh Enter
THIN_ARGS='["s1"]' drive main '[
 ["expect", "VIEW s1 ON m1"],
 ["children", ""],
 ["send", "drop\n"],
 ["expect", "VIEW s1 ON m1[\\s\\S]*VIEW s1 ON m1"],
 ["send", "fakequit\n"],
 ["expect", "FAKE SENT"],
 ["sleep", 0.5],
 ["send", "\u001b[200~'"$T"'/drop\\ me.txt\u001b[201~\n"],
 ["expect", "inbox"],
 ["send", "\n"],
 ["expect", "GOT\\[.*inbox"],
 ["send", "\u0016"],
 ["expect", "\u0016|\\^V"],
 ["send", "x\n"],
 ["expect", "GOT\\[\\^Vx\\]"],
 ["sleep", 0.2]
]' # (the session goes on in the next step through quit; this one ends on SIGHUP below)
out=$(cat "$T/out.main" 2>/dev/null); res=$(cat "$T/res.main")
case $res in *TIMEOUT*) st_miss "B-E: the harness timed out: $res" ;; esac
l1=$(sed -n 1p "$T/rv.log"); l2=$(sed -n 2p "$T/rv.log")
view=$(printf '%s\n' "$l1" | sed -n 's/.*--view \([^ ]*\).*/\1/p')
case $l1 in "m1 attach --thin --view $view --want s1 --device "*" --route lan --token "*) st_ok_all "B: first attach — --view, --want s1, --device, --route, --token" ;;
  *) st_miss "B: first attach: $l1" ;; esac
s1=$(sed -n 1p "$T/ssh.log")
case $s1 in *"-o X=1 -tt -o ControlMaster=no -o ControlPath=none -o ServerAliveInterval=5 -o ServerAliveCountMax=3 m1 FLEET_CLIENT_CAPS=show bash .claude/fleet/bin/fleet-remote-view.sh attach --thin"*)
  st_ok_all "B: -tt, ControlMaster=no, ControlPath=none, ServerAlive before the host; the view's command after (caps=show rides it, #3541)" ;;
  *) st_miss "B: ssh argv: $s1" ;; esac
case $out in *7502*) st_miss "B: an OSC 7502 reached the terminal" ;; *) st_ok_all "B: no OSC 7502 reaches the terminal (ours and the bad-token one)" ;; esac
case $out in $'\e]1337;SetProfile=fleet\a'*) st_ok_all "B: the iTerm2 profile goes to fleet first" ;; *) st_miss "B: no SetProfile=fleet first" ;; esac
case $res in *"CHILDREN 1 "*"fleet-remote-view.sh attach --thin "*) st_ok_all "B: the loop's only child is the ssh" ;; *) st_miss "B: children: $(grep CHILDREN "$T/res.main")" ;; esac
socks=$(find "$T/client" -type s 2>/dev/null | wc -l | tr -d ' ')
[ "$socks" = 0 ] && st_ok_all "B: no socket file under the client's HOME / cache" || st_miss "B: $socks socket file(s)"
case $out in *'正在重连 m1 · 0 秒后重试（第 1 次）'*) st_ok_all "C: a drop → the reconnect page 「正在重连 m1 · … 秒后重试（第 1 次）」" ;; *) st_miss "C: no reconnect page" ;; esac
case $l2 in "m1 attach --thin --view $view --resume --device "*) st_ok_all "C: the reconnect is --resume on the same view, back on s1" ;; *) st_miss "C: reconnect: $l2" ;; esac
[ "$(grep -c 'VIEW s1 ON m1' "$T/out.main")" -ge 2 ] || st_miss "C: not back on s1"
case $out in *'FAKE SENT'*'GOT['*) st_ok_all "D: a quit with another token does nothing" ;; *) st_miss "D: the loop ended on a bad token" ;; esac
got=$(grep -ao 'GOT\[[^]]*\]' "$T/out.main" | head -1)
case $got in *"^[[200~$T/home/m1/.cache/claude-fleet/inbox/s1/"*"-drop_me.txt^[[201~]") st_ok_all "E: a drop → the path on the home, bracket-pasted" ;;
  *) st_miss "E: drop: $got" ;; esac
[ "$(cat "$T"/home/m1/.cache/claude-fleet/inbox/*/*drop_me.txt 2>/dev/null)" = dropped ] \
  && st_ok_all "E: the dropped file's bytes are in the home's inbox" || st_miss "E: the file is not in the home's inbox"
grep -q 'evil' "$T/paste.log" 2>/dev/null && st_miss "D: an upload went by the bad-token cur" || st_ok_all "D: the bad-token cur never steered an upload"
case $out in *'GOT[^Vx]'*) st_ok_all "E: ⌃V with no picture is the ⌃V itself" ;; *) st_miss "E: ⌃V with no picture" ;; esac

# ⌃V with a picture, then quit
touch "$T/clip.on"; : > "$T/rv.log"
THIN_ARGS='[]' drive pic '[
 ["expect", "VIEW orch ON m1"],
 ["send", "\u0016"],
 ["expect", "inbox"],
 ["send", "\n"],
 ["expect", "GOT\\[.*clip.png"],
 ["send", "quit\n"],
 ["wait", 10]
]'
out=$(cat "$T/out.pic"); res=$(cat "$T/res.pic")
case $(grep -ao 'GOT\[[^]]*\]' "$T/out.pic") in *"^[[200~$T/home/m1/.cache/claude-fleet/inbox/orch/"*"-clip.png^[[201~]") st_ok_all "E: ⌃V with a picture → its path on the home, bracket-pasted" ;;
  *) st_miss "E: ⌃V picture: $(grep -ao 'GOT\[[^]]*\]' "$T/out.pic")" ;; esac
case $res in *'RC 0'*) st_ok_all "H: ⌘Q (quit, our token) → exit 0" ;; *) st_miss "H: quit: $res" ;; esac
case $out in *$'\e]1337;SetProfile=Default\a') st_ok_all "H: the iTerm2 profile back last" ;; *) st_miss "H: profile not restored at the end" ;; esac
case $out in *$'\e]0;\a\e]1337;SetProfile=Default\a') st_ok_all "H: the terminal's title cleared at the end (the 看台's fleet · <session> never stays on the tab)" ;; *) st_miss "H: title not cleared at the end" ;; esac
rm -f "$T/clip.on" "$T/echo-input"

# K — the keys (issue #3185, EPIC #3178 C7; T685): each start writes iTerm2's
# `fleet` profile with ONE ⌘ chord (⌘P) + ⇧↵ — every other ⌘ key is iTerm2's; a
# FLEET_KEYS_EXTRA's ⌘ chords are there and it rides the remote command's
# environment to the home, which binds them
kmap() { python3 -c 'import json,sys; print(" ".join(sorted(json.load(open(sys.argv[1]))["Profiles"][0]["Keyboard Map"])))' "$T/iterm/fleet.json" 2>/dev/null; }
[ "$(kmap)" = "0x70-0x100000 0xd-0x20000 0xf70f-0x800000" ] && st_ok_all "K: the start wrote the profile — ⌘P + ⇧↵ + F12 handed on to the session (T685, T705)" || st_miss "K: profile keys: $(kmap)"
grep -q 'FLEET_KEYS_EXTRA' "$T/ssh.log" && st_miss "K: no extras, yet the remote command names FLEET_KEYS_EXTRA" || st_ok_all "K: no extras → the remote command as before"
: > "$T/ssh.log"
FLEET_KEYS_EXTRA='next=cmd+down shell=ctrl+\\' THIN_ARGS='[]' drive keys '[
 ["expect", "VIEW orch ON m1"],
 ["send", "quit\n"],
 ["wait", 10]
]'
[ "$(kmap)" = "0x70-0x100000 0xd-0x20000 0xf701-0x300000 0xf70f-0x800000" ] && st_ok_all "K: FLEET_KEYS_EXTRA=next=cmd+down → ⌘↓ in the profile (⌃\\ is the terminal's own)" || st_miss "K: profile keys with extras: $(kmap)"
case $(sed -n 1p "$T/ssh.log") in *" m1 FLEET_KEYS_EXTRA='next=cmd+down shell=ctrl+"*"' FLEET_CLIENT_CAPS=show bash .claude/fleet/bin/fleet-remote-view.sh attach --thin "*)
  st_ok_all "K: the extras ride the remote command's environment" ;; *) st_miss "K: remote command: $(sed -n 1p "$T/ssh.log")" ;; esac

# ---------------------------------------------------------------------------
# F — three failures → another home
# ---------------------------------------------------------------------------
: > "$T/rv.log"; : > "$T/argv.log"
THIN_ARGS='[]' drive rehome '[
 ["expect", "VIEW orch ON m1"],
 ["sleep", 1.7],
 ["send", "drop\n"],
 ["expect", "VIEW orch ON m2", 15],
 ["send", "quit\n"],
 ["wait", 10]
]' &
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  [ -s "$T/rv.log" ] && break; sleep 0.2
done
touch "$T/down.m1"; wait
grep -q -- '--avoid m1' "$T/argv.log" && st_ok_all "F: three failed connections → --avoid m1" || st_miss "F: argv: $(cat "$T/argv.log")"
[ "$(grep -c '^m1 ' "$T/rv.log")" = 1 ] && [ "$(grep -c '^m1' "$T/ssh.log")" -ge 1 ] || :
l=$(grep '^m2 ' "$T/rv.log" | head -1)
case $l in "m2 attach --thin --view "*" --device "*) case $l in *--resume*) st_miss "F: --resume on a new home" ;; *) st_ok_all "F: on m2 with a fresh view (no --resume)" ;; esac ;;
  *) st_miss "F: never reached m2: $(cat "$T/rv.log")" ;; esac
grep -q 'rehome' "$T/thin.log" && st_ok_all "F: thin.log says rehome" || st_miss "F: no rehome line"
rm -f "$T/down.m1"

# ---------------------------------------------------------------------------
# G — a new version between connections
# ---------------------------------------------------------------------------
: > "$T/rv.log"
printf '#!/bin/sh\n[ -e "%s/updated" ] && exit 0\ntouch "%s/updated"; exit 3\n' "$T" "$T" > "$T/update.sh"
THIN_ARGS='[]' drive upd '[
 ["expect", "VIEW orch ON m1"],
 ["sleep", 1.7],
 ["send", "drop\n"],
 ["expect", "VIEW orch ON m1[\\s\\S]*VIEW orch ON m1", 15],
 ["send", "quit\n"],
 ["wait", 10]
]'
v1=$(sed -n '1s/.*--view \([^ ]*\).*/\1/p' "$T/rv.log"); l2=$(sed -n 2p "$T/rv.log")
grep -q "	exec	" "$T/thin.log" && st_ok_all "G: a new client between connections → exec (thin.log)" || st_miss "G: no exec line"
case $l2 in "m1 attach --thin --view $v1 --resume "*) st_ok_all "G: the new version resumes the same view" ;; *) st_miss "G: after exec: $l2" ;; esac
printf '#!/bin/sh\nexit 0\n' > "$T/update.sh"

# ---------------------------------------------------------------------------
# H — SIGHUP: nothing left; thin.log; no terminal
# ---------------------------------------------------------------------------
THIN_ARGS='[]' drive hup '[
 ["expect", "VIEW orch ON m1"],
 ["hup", ""],
 ["wait", 5]
]'
sleep 0.3
left=$(pgrep -f "$T/" | while read -r p; do ps -o command= -p "$p"; done | grep -v 'drive.py' | grep -c .)
[ "$left" = 0 ] && st_ok_all "H: SIGHUP → the loop and its ssh gone, nothing left" || st_miss "H: left after SIGHUP: $(pgrep -fl "$T/")"
case $(cat "$T/res.hup") in *'RC 129'*) st_ok_all "H: SIGHUP → exit 129" ;; *) st_miss "H: hup: $(cat "$T/res.hup")" ;; esac
awk -F '\t' '$2 == "connect" && NF >= 9 && $3 == "m1" && $4 == "lan" && $5 ~ /^[0-9]+$/ && $6 ~ /^[0-9]+$/ && $7 ~ /^[0-9]+$/ { n++ } END { exit !(n > 0) }' "$T/thin.log" \
  && st_ok_all "H: thin.log connect lines carry home · route · pick_ms · ssh_ms · first_ms" || st_miss "H: thin.log: $(head -3 "$T/thin.log")"
# the view drawn is written WHILE it is up (#3155), before that connection's own
# `connect` line — the onboarding drill reads it to call the client step landed
awk -F '\t' '$2 == "drawn" && $3 == "m1" && $4 == "lan" && $7 ~ /^[0-9]+$/ && !c { d = 1 } $2 == "connect" && $3 == "m1" { c = 1 }
  END { exit !d }' "$T/thin.log" \
  && st_ok_all "H: thin.log has a drawn line (home · route · first_ms) before its connect line" || st_miss "H: no drawn line: $(head -4 "$T/thin.log")"
e=$(python3 "$BIN/fleet-thin.py" </dev/null 2>&1); rc=$?
[ "$rc" = 2 ] && st_ok_all "H: no terminal → exit 2, one line" || st_miss "H: no tty rc=$rc $e"

# T — the connection events (T689): no hub here, so the spool keeps every one
sp="$T/client/.cache/claude-fleet/client-events.ndjson"
if python3 - "$sp" <<'PY'
import json, sys
evs = [json.loads(l) for l in open(sys.argv[1])]
kinds = [e["event"] for e in evs]
assert "start" in kinds, kinds
ups = [e for e in evs if e["event"] == "up"]
assert any(e.get("phase") == "start" and e.get("home") == "m1" and e.get("route") == "lan" for e in ups), ups
drops = [e for e in evs if e["event"] == "drop"]
assert drops and all(e.get("rc") == 255 and e.get("reason") for e in drops), drops
rec = [e for e in ups if e.get("phase") == "reconnect"]
assert rec and all(isinstance(e.get("ms"), int) for e in rec), rec
assert all(len(set(e.get("start") for e in evs if e.get("start"))) >= 1 for _ in [0])
allowed = {"id", "at", "event", "start", "phase", "home", "route", "to", "ms", "rc", "reason", "ver"}
assert all(set(e) <= allowed for e in evs), [set(e) - allowed for e in evs]
PY
then st_ok_all "T: the spool holds start · up(start) · drop(rc 255, a code) · up(reconnect, ms) — nothing but the fields"
else st_miss "T: spool: $(head -c 2000 "$sp" 2>/dev/null)"; fi

# ---------------------------------------------------------------------------
# I — this machine is home (issue #3006, C9): no ssh back to itself
# ---------------------------------------------------------------------------
LG=$(id -un)
cat >> "$H/.ssh/fleet-ssh-config" <<EOF
Host $ME fleet-$ME fleet-$ME-lan
  HostName 127.0.0.3
  User $LG
EOF
printf '%s lan\n' "$ME" >> "$H/.config/claude-fleet/routes"
j=$(argv "$ME") || st_miss "I: --argv $ME exit $?"
case $j in *'"local": true'*'"argv": []'*) st_ok_all "I: --argv for this machine and login → local, no ssh" ;; *) st_miss "I: --argv self: $j" ;; esac
j=$(env FLEET_CONNECT_SELF=ssh HOME="$H" PATH="$PATH" XDG_CONFIG_HOME="$H/.config" XDG_CACHE_HOME="$H/.cache" \
      FLEET_CLIENT_LOG=0 python3 "$BIN/fleet-connect.py" --argv "$ME")
case $j in *'"local"'*) st_miss "I: FLEET_CONNECT_SELF=ssh still local: $j" ;; *'"argv": ["ssh"'*) st_ok_all "I: FLEET_CONNECT_SELF=ssh → the ssh to itself" ;; *) st_miss "I: self=ssh: $j" ;; esac
mkdir -p "$T/client/.claude/fleet/bin"
cp "$T/home/m1/.claude/fleet/bin/fleet-remote-view.sh" "$T/client/.claude/fleet/bin/"
: > "$T/rv.log"; : > "$T/ssh.log"; : > "$T/argv.log"
THIN_ARGS='["--local"]' drive local '[
 ["expect", "VIEW orch ON"],
 ["children", ""],
 ["send", "quit\n"],
 ["wait", 10]
]'
res=$(cat "$T/res.local")
case $res in *'RC 0'*) st_ok_all "I: --local: up and ⌘Q → exit 0" ;; *) st_miss "I: --local: $res" ;; esac
case $res in *"CHILDREN 1 "*"fleet-remote-view.sh attach --thin "*) case $res in *ssh*) st_miss "I: an ssh in the tree: $res" ;;
  *) st_ok_all "I: --local: the view's command is the loop's only child — no ssh in the tree" ;; esac ;; *) st_miss "I: children: $(grep CHILDREN "$T/res.local")" ;; esac
[ -s "$T/argv.log" ] && st_miss "I: --local asked fleet-connect: $(cat "$T/argv.log")" || st_ok_all "I: --local asks no hub"
[ -s "$T/ssh.log" ] && st_miss "I: --local ran ssh: $(cat "$T/ssh.log")" || :

# ---------------------------------------------------------------------------
# J — a newcomer with no fleet anywhere (issue #3054)
# ---------------------------------------------------------------------------
# m3: the hub's pick, a machine with no fleet of theirs (its view exits 3)
mkdir -p "$T/home/m3/.claude/fleet/bin"
cat > "$T/home/m3/.claude/fleet/bin/fleet-remote-view.sh" <<EOF
#!/bin/sh
echo "\$HOST_NAME \$*" >> "$T/rv.log"
echo "fleet-remote-view: no fleet session is live on \$HOST_NAME" >&2
exit 3
EOF
chmod +x "$T/home/m3/.claude/fleet/bin/fleet-remote-view.sh"
# argv: a machine named → it; else m3 — or, once, the hub's opening answer
cat > "$T/argv-new.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$T/argv.log"
home=m3
case "\${1:-}" in m*) home=\$1 ;; *)
  if [ -e "$T/j.argv-opening" ]; then rm -f "$T/j.argv-opening"
    echo '{"opening": {"state": "opening", "eta_s": 50, "machine": "m2"}}'; exit 1; fi ;; esac
printf '{"argv": ["sh", "$T/ssh.sh", "%s"], "host": 2, "machine": "%s", "login": "u1", "route": {"kind": "direct", "name": "lan"}}\n' "\$home" "\$home"
EOF
# the lease: acquire / release, logged
cat > "$T/lease.sh" <<EOF
#!/bin/sh
echo "\$* dir=\$FLEET_CLIENT_DIR" >> "$T/lease.log"
case \$1 in acquire) printf 'active\tL1\tdev\t\t\n' ;; release) printf 'released\tL1\n' ;; esac
EOF
# the place: refused while j.opening holds a count > 0 (each ask takes one), then
# REMOTE m2 with the session's worker_id — or refused for good (j.fail)
cat > "$T/place.sh" <<EOF
#!/bin/sh
echo "\$* lease=\$(cat "\$FLEET_CLIENT_DIR/client.lease")" >> "$T/place.log"
[ -e "$T/j.fail" ] && { printf 'REFUSED NO_MACHINE\tno machine can take it\n'; exit 4; }
n=\$(cat "$T/j.opening" 2>/dev/null || echo 0)
if [ "\$n" -gt 0 ]; then echo \$((n - 1)) > "$T/j.opening"; printf 'REFUSED NO_MACHINE\tno machine can take it\n'; exit 4; fi
printf '{"worker_id": "fu/fid9", "machine": "m2"}' > "\$FLEET_PLACE_RESULT"
printf 'REMOTE m2 scratch done fu/fid9\tok\n'
EOF
# the hub's account word: opening while the place still refuses, failed with j.fail
cat > "$T/acct.sh" <<EOF
#!/bin/sh
[ -e "$T/j.fail" ] && { echo '{"state": "failed", "machine": "m2", "ask": "boss@example", "why": "useradd failed"}'; exit 0; }
n=\$(cat "$T/j.opening" 2>/dev/null || echo 0)
[ "\$n" -gt 0 ] && { echo '{"state": "opening", "eta_s": 40, "machine": "m2"}'; exit 0; }
echo '{}'
EOF
chmod +x "$T/argv-new.sh" "$T/lease.sh" "$T/place.sh" "$T/acct.sh"
jenv() { THIN_ARGV_CMD="$T/argv-new.sh" FLEET_CLIENT_LEASE_CMD="$T/lease.sh" FLEET_THIN_PLACE_CMD="$T/place.sh" \
         FLEET_THIN_ACCOUNT_CMD="$T/acct.sh" FLEET_THIN_FIRST_RETRY=0.3 "$@"; }
# J1: rc 3 at m3 → opening (two refusals) → placed on m2 → lands on fu/fid9
: > "$T/rv.log"; : > "$T/argv.log"; : > "$T/lease.log"; : > "$T/place.log"
echo 2 > "$T/j.opening"
THIN_ARGS='[]' jenv drive first '[
 ["expect", "VIEW fu/fid9 ON m2", 20],
 ["send", "quit\n"],
 ["wait", 10]
]'
out=$(cat "$T/out.first"); res=$(cat "$T/res.first")
case $res in *TIMEOUT*) st_miss "J1: timed out: $(tr -d '\r' < "$T/out.first" | tail -5)" ;; esac
grep -q '^m3 attach --thin' "$T/rv.log" && st_ok_all "J1: the hub's pick m3 answers no fleet (rc 3)" || st_miss "J1: rv: $(cat "$T/rv.log")"
case $out in *'m3 这台机器的登录 u1 下没有 fleet'*) st_ok_all "J1: says which login on which machine had no fleet (#3049)" ;; *) st_miss "J1: no no-fleet line" ;; esac
case $out in *'正在为你开机器（m2），约 40 秒'*) st_ok_all "J1: the hub's opening progress on the screen" ;; *) st_miss "J1: no opening line" ;; esac
case $out in *'第一个会话开在 m2'*) st_ok_all "J1: 「第一个会话开在 m2」" ;; *) st_miss "J1: no placed line" ;; esac
[ "$(grep -c -- '- home --agent claude --node auto lease=L1' "$T/place.log")" = 3 ] \
  && st_ok_all "J1: the old client's ask (- home --agent claude), signed by the lease, asked until placed" || st_miss "J1: place: $(cat "$T/place.log")"
l=$(grep '^m2 ' "$T/rv.log" | head -1)
case $l in "m2 attach --thin --view "*" --want fu/fid9 "*) st_ok_all "J1: the first connection to m2 lands on the placed session (--want)" ;;
  *) st_miss "J1: m2 attach: $l / $(cat "$T/rv.log")" ;; esac
grep -q '^release --lease L1' "$T/lease.log" && st_ok_all "J1: the lease is given back" || st_miss "J1: lease: $(cat "$T/lease.log")"
case $res in *'RC 0'*) st_ok_all "J1: ⌘Q → exit 0" ;; *) st_miss "J1: $res" ;; esac
[ "$(grep -c '^m3 ' "$T/rv.log")" = 1 ] && st_ok_all "J1: no reconnect to the machine with no session" || st_miss "J1: m3 asked $(grep -c '^m3 ' "$T/rv.log") times"
# J2: the hub says opening at the pick itself → the same road
: > "$T/rv.log"; : > "$T/place.log"; touch "$T/j.argv-opening"; echo 1 > "$T/j.opening"
THIN_ARGS='[]' jenv drive first2 '[
 ["expect", "VIEW fu/fid9 ON m2", 20],
 ["send", "quit\n"],
 ["wait", 10]
]'
grep -q '^m3 ' "$T/rv.log" && st_miss "J2: went to m3 while the hub said opening" || :
case $(cat "$T/res.first2") in *'RC 0'*) grep -q '^m2 attach --thin .*--want fu/fid9' "$T/rv.log" \
  && st_ok_all "J2: the pick's opening answer → placed, lands on m2" || st_miss "J2: rv: $(cat "$T/rv.log")" ;; *) st_miss "J2: $(cat "$T/res.first2")" ;; esac
# J3: the opening failed → three lines, who to ask, exit 1 — no backoff
: > "$T/rv.log"; : > "$T/lease.log"; touch "$T/j.fail"
THIN_ARGS='[]' jenv drive first3 '[
 ["expect", "下一步", 20],
 ["wait", 10]
]'
out=$(cat "$T/out.first3")
case $(cat "$T/res.first3") in *'RC 1'*) st_ok_all "J3: the opening failed → exit 1" ;; *) st_miss "J3: $(cat "$T/res.first3")" ;; esac
case $out in *'你的第一个会话没开出来'*'原因：useradd failed'*'下一步：找入口管理员 boss@example'*) st_ok_all "J3: 没开出来 · 原因 · 下一步 naming who to ask" ;;
  *) st_miss "J3: lines: $(printf '%s' "$out" | tr -d '\r' | tail -5)" ;; esac
case $out in *'重连'*) st_miss "J3: a reconnect line against the machine with no session" ;; *) st_ok_all "J3: no reconnect against m3" ;; esac
grep -q '^release --lease L1' "$T/lease.log" && st_ok_all "J3: the lease is given back" || st_miss "J3: lease: $(cat "$T/lease.log")"
rm -f "$T/j.fail" "$T/j.opening"
# J4 (issue #3062): the hub says opening, then — the login made, its fleet not yet
# reported — nothing ({}), while the place still answers 「没有你的登录」 three times
# more: the loop waits that out (the old client's #2941 settle), never two tries
cat > "$T/place.sh" <<EOF
#!/bin/sh
echo "\$* lease=\$(cat "\$FLEET_CLIENT_DIR/client.lease")" >> "$T/place.log"
n=\$(cat "$T/j.settle" 2>/dev/null || echo 0)
if [ "\$n" -gt 0 ]; then echo \$((n - 1)) > "$T/j.settle"; printf 'REFUSED NO_LOGIN\tNo fleet on any of your machines — m2: 没有你的登录\n'; exit 4; fi
printf '{"worker_id": "fu/fid9", "machine": "m2"}' > "\$FLEET_PLACE_RESULT"
printf 'REMOTE m2 scratch done fu/fid9\tok\n'
EOF
cat > "$T/acct.sh" <<EOF
#!/bin/sh
n=\$(cat "$T/j.acct" 2>/dev/null || echo 0)
[ "\$n" -gt 0 ] && { echo \$((n - 1)) > "$T/j.acct"; echo '{"state": "opening", "eta_s": 40, "machine": "m2"}'; exit 0; }
echo '{}'
EOF
: > "$T/rv.log"; : > "$T/place.log"; : > "$T/lease.log"; echo 4 > "$T/j.settle"; echo 1 > "$T/j.acct"
THIN_ARGS='[]' jenv drive first4 '[
 ["expect", "VIEW fu/fid9 ON m2", 20],
 ["send", "quit\n"],
 ["wait", 10]
]'
out=$(cat "$T/out.first4")
case $(cat "$T/res.first4") in *'RC 0'*) st_ok_all "J4: opening → {} with the place still refusing → waited, placed, exit 0" ;;
  *) st_miss "J4: $(cat "$T/res.first4") / $(printf '%s' "$out" | tr -d '\r' | tail -5)" ;; esac
[ "$(grep -c -- '- home --agent claude' "$T/place.log")" = 5 ] && st_ok_all "J4: asked until placed (5 asks), not given up after two" \
  || st_miss "J4: place asked $(grep -c -- '- home' "$T/place.log") times"
case $out in *'等它的 fleet 报上来'*) st_ok_all "J4: 「登录开好了，等它的 fleet 报上来」 on the screen" ;; *) st_miss "J4: no settle line" ;; esac
case $out in *'没开出来'*) st_miss "J4: judged a failure while the fleet was settling" ;; *) st_ok_all "J4: no failure" ;; esac
grep -q '^m2 attach --thin .*--want fu/fid9' "$T/rv.log" && st_ok_all "J4: lands on the placed session" || st_miss "J4: rv: $(cat "$T/rv.log")"
# J5: the fleet never reports → past the settle a failure naming why, never
# forever; and a terminal the installer just put on PATH (rc file only) is told
# how to type fleet (issue #3062)
: > "$T/rv.log"; echo 1000 > "$T/j.settle"; echo 1 > "$T/j.acct"
THIN_ARGS='[]' FLEET_THIN_FIRST_SETTLE=1 FLEET_INSTALL_PATH_NEW="$T/client/.local/bin" jenv drive first5 '[
 ["expect", "下一步", 20],
 ["wait", 10]
]'
out=$(cat "$T/out.first5")
case $(cat "$T/res.first5") in *'RC 1'*) st_ok_all "J5: the fleet never reported → exit 1" ;; *) st_miss "J5: $(cat "$T/res.first5")" ;; esac
case $out in *'原因：m2 上的登录开好后等了'*'没有你的登录'*) st_ok_all "J5: 原因 names the wait and the place's answer" ;;
  *) st_miss "J5: lines: $(printf '%s' "$out" | tr -d '\r' | tail -5)" ;; esac
case $out in *'下一步：稍后再敲 ~/.local/bin/fleet'*) st_ok_all "J5: 下一步 spells fleet's full path" ;; *) st_miss "J5: no full path in 下一步" ;; esac
case $out in *'这个终端还找不到 fleet 命令：先敲 exec '*) st_ok_all "J5: the exit says how to get fleet on this terminal's PATH" ;; *) st_miss "J5: no PATH hint" ;; esac
grep -q '^m2 ' "$T/rv.log" && st_miss "J5: connected to m2 with no session placed" || st_ok_all "J5: no connection"
rm -f "$T/j.settle" "$T/j.acct"

# ---------------------------------------------------------------------------
# R — the home restarts its tmux under a connected client (issue #3511)
# ---------------------------------------------------------------------------
renv() { FLEET_CLIENT_LEASE_CMD="$T/lease.sh" FLEET_THIN_PLACE_CMD="$T/place.sh" \
         FLEET_THIN_ACCOUNT_CMD="$T/acct.sh" FLEET_THIN_FIRST_RETRY=0.3 "$@"; }
# R1: up on m1, the connection drops, m1 has no fleet for two attaches → the loop
# says the home is restarting and waits, then --resume lands on the same session;
# never the first-session road (no place asked)
: > "$T/rv.log"; : > "$T/place.log"; echo 2 > "$T/nofleet.m1"
THIN_ARGS='["s1"]' FLEET_THIN_HOME_RESTART_POLL=0.2 renv drive restart '[
 ["expect", "VIEW s1 ON m1"],
 ["send", "drop\n"],
 ["expect", "VIEW s1 ON m1[\\s\\S]*VIEW s1 ON m1", 20],
 ["send", "quit\n"],
 ["wait", 10]
]'
out=$(cat "$T/out.restart")
case $(cat "$T/res.restart") in *'RC 0'*) st_ok_all "R1: home restarting → back on s1, ⌘Q → exit 0" ;;
  *) st_miss "R1: $(cat "$T/res.restart") / $(printf '%s' "$out" | tr -d '\r' | tail -5)" ;; esac
case $out in *'家机器 m1 在重启，稍等'*) st_ok_all "R1: 「家机器 m1 在重启，稍等」 on the screen" ;; *) st_miss "R1: no restarting line" ;; esac
[ "$(grep -c '^m1 attach --thin .*--resume' "$T/rv.log")" -ge 3 ] && st_ok_all "R1: every attach after the drop is --resume on the same view" \
  || st_miss "R1: rv: $(cat "$T/rv.log")"
[ -s "$T/place.log" ] && st_miss "R1: the first-session road asked for a new session: $(cat "$T/place.log")" || st_ok_all "R1: no new session asked"
case $out in *'下没有 fleet'*|*'没开出来'*) st_miss "R1: told the person there is no fleet" ;; *) st_ok_all "R1: no 「没有 fleet」 / 「没开出来」" ;; esac
# R2: the home never comes back → past FLEET_THIN_HOME_RESTART_SECS the old road
echo 1000 > "$T/nofleet.m1"; : > "$T/rv.log"; : > "$T/place.log"
THIN_ARGS='["s1"]' FLEET_THIN_HOME_RESTART_POLL=0.2 FLEET_THIN_HOME_RESTART_SECS=1 renv drive restart2 '[
 ["expect", "VIEW s1 ON m1"],
 ["send", "drop\n"],
 ["expect", "VIEW fu/fid9 ON m2", 20],
 ["send", "quit\n"],
 ["wait", 10]
]'
grep -q -- '- home --agent claude' "$T/place.log" && st_ok_all "R2: a home that never comes back → the first-session road, bounded" \
  || st_miss "R2: place: $(cat "$T/place.log") / $(tr -d '\r' < "$T/out.restart2" | tail -5)"
rm -f "$T/nofleet.m1"

echo
st_done
