#!/bin/bash
# fleet-break-it-thin-client-selftest.sh — docs/dev/BREAK-IT.md rows thin-* on the
# CLIENT side (issue #3007, EPIC #2999 C10): the thin loop on the person's own
# computer (bin/fleet-thin.py) against the three kinds of "connection state gone
# bad" (#2987) and the two ways its one line goes away. Its own file, on the cred
# runner (BREAK_CRED_LIB=1); bin/fleet-break-it-selftest.sh's lockstep lint reads
# the drill_* names here too.
#
#   thin-control-socket     a `ControlMaster auto` in the person's ssh config:
#                           every ssh the loop runs still resolves to no master
#                           and no control path (real `ssh -G`), no socket file
#                           anywhere after a session with an upload
#   thin-loop-orphan        the terminal SIGKILLed, then the loop itself
#                           SIGKILLed: nothing of ours left
#   thin-hangup-ssh-stuck   (issue #5788) the terminal gone while the ssh will not
#                           finish exiting, and with the SIGHUP never arriving
#                           (a tmux pane killed, the loop on its reconnect page):
#                           the loop gone within 3 s either way
#   thin-goto-spoof         a program inside a session prints OSC 7502 (bare and
#                           through tmux passthrough, a real isolated tmux with
#                           allow-passthrough on): no quit, the upload still goes
#                           where the home said
#   thin-restart-new-view   a plain `fleet` started four times in a row (⌘Q each
#                           time) on one device: the SAME 看台 every time, the
#                           start not growing; two terminals open at once get
#                           two 看台
#   thin-view-lost-on-drop  the person's own network down long enough for three
#                           failed connections: back on the SAME home, the same
#                           view, the same session — never 换家 to a fresh view
#   thin-home-down          the home machine down, the hub reachable: 换家 to
#                           another machine after three failures, said on the
#                           screen and on the new home's top line (T690)
#   thin-net-back-slow      (T690) the network back in the middle of a long
#                           backoff: the same view within 3 s, the screen held
#                           (「正在重连」 over its top row, never cleared)
#   thin-reconnect-speech   (EQBE) fleet-connect prints 6+ lines on a reconnect
#                           (no route works): the picture stays, no line of it
#                           scrolls, the mouse during the drop prints nothing
#   thin-home-alone-down    (issue #4829) the home down and no other machine: the
#                           换家 finds none, the loop goes back to the home and is
#                           on it again once it is up — never asking forever
#   thin-view-keeps-failing  (EPIC T651 C4, D4NW) the home answers but its 看台 never
#                           comes up / dies at once, three times: said on the
#                           reconnect page, still retried; s opens the home's
#                           login shell on the same route; exit → the 看台 again
#   thin-gives-up           (D4NW) the network down 26 s: the loop never leaves,
#                           ⌃C retries, ≤ 10 s between tries, the clock moves
#   thin-netchange-old-route  (D4NW) the network changes under a live view: ended
#                           at once (end=netchange), every route measured again
#   shell-hub-down          (EPIC T651 C5) `fleet shell` with the hub down and the
#                           certificate gone: the remembered entry route on the
#                           device key, the home's login shell (FLEET_NO_VIEW=1);
#                           a machine with no entry port is said, never ssh'd
#   thin-first-heals        (issue #4829) no fleet there yet, the hub refuses the
#                           first session «m1: not ready: creds» three times (the
#                           machine coming up): waited out, said, then placed
#   cli-node-no-lease       `fleet --test-identity codex --node m2 "只回复 OK"` on a
#                           client-only computer, the hub fine: this computer
#                           takes a lease and places it signed by it — the home's
#                           lease-less --run (the REAL fleet-client-place.sh in a
#                           sandbox home: a hub, a fleet, no lease) is never asked;
#                           asked directly, that home says «no lease», never
#                           「连不上入口」
#   cli-home-agent-not-here  `fleet --test-identity claude "只回复 OK"` (no --node)
#                           whose home is a Codex-only pod (FLEET_EXEC_REGION=
#                           cn-codex; the REAL fleet-client-place.sh in a sandbox
#                           home): the pod answers REFUSED NOT_HERE before any
#                           adapter, this computer places it under its own lease
#                           as --node auto and the 看台 lands on it there
#   thin-home-login-no-fleet  the person's fleet moved to another login on the
#                           machine (#3049): the hub's home answer names the
#                           login with the live fleet (Go tests by name, run when
#                           a toolchain is here), and the client enters as it
#   route-lan-elsewhere     (issue #3074) away from home with home's LAN line
#                           remembered: the pick never waits on that dark address
#   ssh-alias-first-route   stock `ssh fleet-<machine>` away from home: the old
#                           ~/.ssh/fleet-ssh-config binds the name to the first
#                           route (home's LAN, dark); one route list fetched and
#                           the same name is a stanza whose ProxyCommand
#                           (bin/fleet-connect.py --stdio) reaches the sshd over
#                           the tailnet — judged by the real `ssh -G`
#   client-pack-file-missing  (issue #4826) the client package, cut to what a
#                           client uses: every offline word runs with no missing
#                           file, a served script comes on first use, --check
#                           holds the package to what its scripts name
#   client-stays-old        (issue #4916) a new client staged while the 看台 stays
#                           connected for hours: while the person types nothing
#                           moves; once idle the loop drops its line, execs the
#                           new version and is back on the SAME view — and does
#                           it again for the next one (FLEET_CLIENT_UPDATED is
#                           once, not forever)
#   client-update-deletes-foreign  (issue #4827) an upgrade to a manifest that
#                           drops files: the fleet's own unchanged copies go,
#                           a file the person put in or edited stays — in place
#                           and across a whole-version switch
#
# The loop runs for real under a python pty (the terminal), with the real
# bin/fleet-connect.py --argv (a sandbox HOME, its own fleet-ssh-config + routes,
# no hub) and a stand-in `ssh` first on PATH: it logs its argv as JSON and runs
# the remote command in the machine's sandbox HOME (127.0.0.1 = m1, 127.0.0.2 =
# m2). The hub probe is the seam FLEET_THIN_HUB_PROBE_CMD (reachable unless the
# drill took the network down). tmux absent → SKIP (thin-goto-spoof needs one).
# shellcheck disable=SC2034  # CAP / SECS / WHY / WHAT are read by the sourced runner
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
RT=$(PATH=$(printf '%s' "$PATH" | tr ':' '\n' | grep -v tmux-shim | paste -sd: -) command -v tmux) \
  || { printf 'fleet-break-it-thin-client: tmux absent — SKIP\n'; exit 0; }
SSH_REAL=$(command -v ssh) || { printf 'fleet-break-it-thin-client: ssh absent — SKIP\n'; exit 0; }
# shellcheck source=fleet-break-it-cred-selftest.sh
BREAK_CRED_LIB=1 . "$BIN/fleet-break-it-cred-selftest.sh"
unset TMUX TMUX_PANE
ME=$(python3 -c 'import platform; print(platform.node().split(".", 1)[0])')

# tc_rig — a fresh client computer + two home machines under $R
tc_rig() {
  R=$(mktemp -d /tmp/tcr.XXXXXX); R=$(cd "$R" && pwd -P); printf '%s\n' "$R" >> "$WORK/tc-rigs"
  mkdir -p "$R/client/.ssh" "$R/client/.config/claude-fleet" "$R/client/tmp" "$R/bin" "$R/iterm" "$R/s"
  cat > "$R/client/.ssh/fleet-ssh-config" <<'EOF'
Host m1 fleet-m1 fleet-m1-lan
  HostName 127.0.0.1
  User u1
Host m2 fleet-m2 fleet-m2-lan
  HostName 127.0.0.2
  User u2
EOF
  printf 'm1 lan\nm2 lan\n' > "$R/client/.config/claude-fleet/routes"
  echo '{}' > "$R/iterm/fleet.json"
  # the person's own ~/.ssh/config, as #2987 found it: a master for every host
  printf 'Host *\n  ControlMaster auto\n  ControlPath %s/cm-%%C\n  ControlPersist 10m\n' "$R/client/.ssh" > "$R/client/.ssh/config"
  # the network down: ssh hangs in connect a while before it gives up, as a real one
# does — keys typed then land on its pty, which must not echo them (#3061)
cat > "$R/bin/ssh" <<EOF
#!/bin/sh
python3 -c 'import json, sys; print(json.dumps(sys.argv[1:]))' "\$@" >> "$R/ssh.ndjson"
for a; do prev=\$last; last=\$a; done
case \$prev in 127.0.0.1) host=m1 ;; 127.0.0.2) host=m2 ;; *) host=\$prev ;; esac
[ -e "$R/net.down" ] && { sleep 1.5; echo "ssh: connect to host \$prev: Network is unreachable" >&2; exit 255; }
[ -e "$R/down.\$host" ] && { echo "ssh: connect to host \$prev: Connection refused" >&2; exit 255; }
mkdir -p "$R/home/\$host"
cd "$R/home/\$host" || exit 255
[ -e "$R/stall-rig" ] || HOME="$R/home/\$host" HOST_NAME=\$host exec sh -c "\$last"
# thin-stall-drops: the line goes silent for \$(cat stall) seconds — ssh's own rule
# for it, off the argv it was given: ServerAliveCountMax keepalives in a row
# unanswered, one every ServerAliveInterval, and it gives the line up (255). The
# view stays in the foreground (its stdin is the pty); the watcher is the job.
ai=0 am=3
for a; do case \$a in ServerAliveInterval=*) ai=\${a#*=} ;; ServerAliveCountMax=*) am=\${a#*=} ;; esac; done
me=\$\$; rm -f "$R/cut.\$me"
( while kill -0 \$me 2>/dev/null; do
    if [ -e "$R/stall" ]; then
      d=\$(cat "$R/stall"); rm -f "$R/stall"; b=\$((ai * am))
      if [ "\$ai" -gt 0 ] && [ "\$d" -gt "\$b" ]; then
        sleep "\$b"; touch "$R/cut.\$me"; echo "Timeout, server \$prev not responding." >&2
        pkill -P \$me 2>/dev/null; exit 0
      fi
      echo "stalled \$d s, within \$b s" >> "$R/stalls"
    fi
    sleep 0.1
  done ) </dev/null &
HOME="$R/home/\$host" HOST_NAME=\$host sh -c "\$last"
rc=\$?
[ -e "$R/cut.\$me" ] && exit 255
exit \$rc
EOF
  local m
  for m in m1 m2; do
    mkdir -p "$R/home/$m/.claude/fleet/bin"
    ln -s "$BIN/fleet-thin-upload-fixture.py" "$R/home/$m/.claude/fleet/bin/fleet-client-upload.py"
    cat > "$R/home/$m/.claude/fleet/bin/fleet-remote-view.sh" <<EOF
#!/bin/bash
echo "\$HOST_NAME \$*\${FLEET_CLIENT_REHOMED:+ rehomed=\$FLEET_CLIENT_REHOMED}" >> "$R/rv.log"; echo \$\$ > "$R/rv.pid"
view= want= resume= token=
while [ \$# -gt 0 ]; do
  case \$1 in
    --view) view=\$2; shift ;; --want) want=\$2; shift ;; --resume) resume=1 ;;
    --token) token=\$2; shift ;; --device|--route) shift ;;
  esac; shift
done
# a 看台 that breaks (thin-view-keeps-failing): \`never\` dies before it draws, \`after\`
# draws, then dies — both with 7
case \$(cat "$R/crash.\$HOST_NAME" 2>/dev/null) in
  never) echo "fleet-remote-view: boom" >&2; exit 7 ;;
  after) printf '\033]7502;cur;token=%s;m=%s;l=%s;w=u/s1;g=fixture\007' "\$token" "$ME" "\$(id -un)"; sleep 0.2; exit 7 ;;
esac
# no fleet of yours yet (thin-first-heals): rc 3 until the first session is placed
[ -e "$R/empty.\$HOST_NAME" ] && { echo "fleet-remote-view: no fleet session is live on \$HOST_NAME" >&2; exit 3; }
# the home's tmux restarting (thin-home-restart-new-session): no fleet for N resumes
n=\$(cat "$R/nofleet.\$HOST_NAME" 2>/dev/null || echo 0)
if [ -n "\$resume" ] && [ "\$n" -gt 0 ]; then echo \$((n - 1)) > "$R/nofleet.\$HOST_NAME"
  echo "fleet-remote-view: no fleet session is live on \$HOST_NAME" >&2; exit 3; fi
mkdir -p "$R/views"; st="$R/views/\$HOST_NAME.\$view"
# thin-restart-new-view: a NEW 看台 costs more for each one the home still keeps
# (measured live: its panel server, the land step, new peer windows — 5-6 s with
# none kept, 9 s with four); taking back a kept one costs nothing extra
if [ -e "$R/view-cost" ] && [ ! -f "\$st" ]; then
  n=\$(ls "$R/views" 2>/dev/null | grep -c "^\$HOST_NAME\\.")
  sleep "\$(awk -v n="\$n" 'BEGIN { print 0.4 * n }')"
fi
if [ -n "\$want" ]; then w=\$want; elif [ -n "\$resume" ] && [ -f "\$st" ]; then w=\$(cat "\$st"); else w=orch; fi
echo "\$w" > "\$st"
printf '\033]7502;cur;token=%s;m=%s;l=%s;w=u/%s;g=fixture\007' "\$token" "$ME" "\$(id -un)" "\$w"
if [ -e "$R/tmux.attach" ]; then
  # a real session behind it: the home's tmux, allow-passthrough on (as a node)
  exec "$RT" -S "$R/s/home" attach -t w
fi
stty -echo lnext undef 2>/dev/null
[ ! -e "$R/echo-input" ] || stty echo 2>/dev/null
printf 'VIEW %s ON %s\r\n' "\$w" "\$HOST_NAME"
while IFS= read -r line; do
  case \$line in
    quit) printf '\033]7502;quit;token=%s\007' "\$token"; exit 0 ;;
    drop) exit 255 ;;
    *)    printf 'GOT[%s]\r\n' "\$(printf '%s' "\$line" | cat -v)" ;;
  esac
done
EOF
    chmod +x "$R/home/$m/.claude/fleet/bin/fleet-remote-view.sh"
  done
  chmod +x "$R/bin/ssh"
  printf 'dropped' > "$R/drop me.txt"
  : > "$R/rv.log"; : > "$R/ssh.ndjson"
  # the terminal: fleet-thin.py under a pty; a script of steps; its pid in drive.pid
  cat > "$R/drive.py" <<'EOF'
import json, os, pty, re, select, signal, sys, time
R, BIN, script = sys.argv[1], sys.argv[2], sys.argv[3]
open(R + "/drive.pid", "w").write(str(os.getpid()))
env = dict(os.environ, HOME=R + "/client", XDG_CACHE_HOME=R + "/client/.cache",
           XDG_CONFIG_HOME=R + "/client/.config", FLEET_CONF_DIR=R + "/client/.config/claude-fleet",
           TMPDIR=R + "/client/tmp", PATH=R + "/bin:" + os.environ["PATH"], FLEET_THIN_LOG=R + "/thin.log",
           FLEET_THIN_BACKOFF="0.3,0.6,1", FLEET_THIN_UP_SECS="1.5", FLEET_THIN_UPDATE_CMD="true",
           FLEET_THIN_HUB_PROBE_CMD="sh -c '[ ! -e %s/net.down ]'" % R, FLEET_CLIENT_LOG="0",
           FLEET_CLIENT_XTVERSION="0", FLEET_UI_LANG="zh", FLEET_CLIENT_CLIP_CMD="false",
           ITERM_PROFILE="Default", TERM_PROGRAM="iTerm.app", FLEET_ITERM_DIR=R + "/iterm", TERM="xterm-256color")
for k in ("TMUX", "TMUX_PANE", "FLEET_CLIENT_UPDATED", "LC_TERMINAL", "FLEET_HUB_URL", "FLEET_HUB_TOKEN", "SSH_CONNECTION"):
    env.pop(k, None)
env.update(json.loads(os.environ.get("THIN_ENV", "{}")))   # a drill's own knobs / seams
pid, fd = pty.fork()
if pid == 0:
    prog = os.environ.get("DRIVE_PROG") or "fleet-thin.py"   # shell-hub-down drives fleet-shell.py
    os.execvpe(sys.executable, [sys.executable, BIN + "/" + prog] + json.loads(os.environ.get("THIN_ARGS", "[]")), env)
open(R + "/thin.pid", "w").write(str(pid))
buf = b""
def pump(tmo):
    global buf
    r, _, _ = select.select([fd], [], [], tmo)
    if r:
        try:
            d = os.read(fd, 65536)
        except OSError:
            return False
        if not d:
            return False
        buf += d
        open(R + "/term.out", "wb").write(buf)
    return True
def until(pat, tmo):
    end = time.time() + tmo
    while time.time() < end:
        if re.search(pat.encode(), buf):
            return True
        if not pump(0.05):
            time.sleep(0.05)
    return bool(re.search(pat.encode(), buf))
for step in json.load(open(script)):
    kind, arg = step[0], step[1]
    if kind == "send":
        os.write(fd, arg.encode("latin-1"))
    elif kind == "expect":
        print("SAW %r %s" % (arg, until(arg, step[2] if len(step) > 2 else 10)), flush=True)
    elif kind == "await":
        end = time.time() + step[2]
        while time.time() < end and not os.path.exists(arg):
            pump(0.05)
        print("AWAITED %s %s" % (arg, os.path.exists(arg)), flush=True)
    elif kind == "sh":
        import subprocess
        subprocess.call(arg, shell=True)
    elif kind == "linger":
        end = time.time() + arg
        while time.time() < end:
            pump(0.05)
    elif kind == "wait":
        end, rc = time.time() + arg, None
        while time.time() < end:
            pump(0.05)
            done, st = os.waitpid(pid, os.WNOHANG)
            if done == pid:
                rc = os.WEXITSTATUS(st) if os.WIFEXITED(st) else 128 + os.WTERMSIG(st)
                break
        print("RC %s" % rc, flush=True)
EOF
}
tc_drive() {   # tc_drive <name> <json steps> — foreground; notes in $R/res.<name>
  printf '%s' "$2" > "$R/$1.json"
  python3 "$R/drive.py" "$R" "$BIN" "$R/$1.json" > "$R/res.$1" 2>&1
}
tc_left() {    # what of ours still runs: the loop, its ssh stand-in, the view stand-in
  { tc_alive "$(cat "$R/thin.pid" 2>/dev/null)" && echo loop
    tc_alive "$(cat "$R/rv.pid" 2>/dev/null)" && echo view
    pgrep -f "$R/" 2>/dev/null | while read -r p; do ps -o command= -p "$p" 2>/dev/null; done | grep -v 'drive.py'; } | grep -c .
}
tc_alive() { case $(ps -o stat= -p "${1:-0}" 2>/dev/null) in ""|Z*) return 1 ;; esac; }   # a zombie is gone
tc_none() { [ "$(tc_left)" = 0 ]; }
tc_drop_view() { kill "$(cat "$R/rv.pid")" 2>/dev/null; }   # the line under the view goes
tc_done() {
  pkill -9 -f "$R/" 2>/dev/null
  "$RT" -S "$R/s/home" kill-server 2>/dev/null
  return 0
}

drill_thin_control_socket() {
  CAP=8   # one session + an upload + ⌘Q, every ssh resolved by the real ssh -G
  local t0 bad n
  tc_rig; t0=$(now)
  touch "$R/echo-input"  # observe the inserted path before sending a NEW Enter
  # a static net first: the thin road never asks ssh for a master or a persisting one
  bad=$(grep -nE 'ControlMaster=(yes|auto|autoask|ask)|ControlPersist=' "$BIN/fleet-thin.py" "$BIN/fleet-thin-upload.py" 2>/dev/null)
  [ -z "$bad" ] || { WHY="the thin road asks for a master: $bad"; tc_done; return 1; }
  THIN_ARGS='["--home", "m1", "s1"]' tc_drive cs '[
   ["expect", "VIEW s1 ON m1"],
   ["send", "\u001b[200~'"$R"'/drop\\ me.txt\u001b[201~\n"],
   ["expect", "inbox"],
   ["send", "\n"],
   ["expect", "GOT\\[.*inbox"],
   ["send", "quit\n"],
   ["wait", 10]
  ]'
  grep -q 'RC 0' "$R/res.cs" || { WHY="the session did not run to ⌘Q: $(cat "$R/res.cs")"; tc_done; return 1; }
  n=$(grep -c . "$R/ssh.ndjson")
  [ "$n" -ge 2 ] || { WHY="expected the view's ssh and the upload's, saw $n"; tc_done; return 1; }
  # every ssh the loop ran, resolved by the real ssh against the person's config
  bad=$(python3 - "$R" "$SSH_REAL" <<'PY'
import json, subprocess, sys
R, ssh = sys.argv[1], sys.argv[2]
for line in open(R + "/ssh.ndjson"):
    a = json.loads(line)[:-1]            # the remote command off; the host is last now
    a = [x for x in a if x not in ("-tt", "-T", "-t")]
    out = subprocess.run([ssh, "-G", "-F", R + "/client/.ssh/config"] + a,
                         capture_output=True, text=True).stdout.lower().splitlines()
    kv = dict(l.split(" ", 1) for l in out if " " in l)
    if kv.get("controlmaster") != "false" or kv.get("controlpath", "none") != "none":
        print("%s → controlmaster=%s controlpath=%s" % (" ".join(a[-4:]), kv.get("controlmaster"), kv.get("controlpath")))
PY
)
  [ -z "$bad" ] || { WHY="an ssh would open a master under the person's config: $bad"; tc_done; return 1; }
  n=$(find "$R/client" -type s 2>/dev/null | grep -c .)
  [ "$n" = 0 ] || { WHY="$n socket file(s) left under the client's HOME / TMPDIR: $(find "$R/client" -type s)"; tc_done; return 1; }
  SECS=$(since "$t0")
  tc_done
  WHAT="个人配置 ControlMaster auto 下，看台连接和上传的 $(grep -c . "$R/ssh.ndjson") 条 ssh 经真 ssh -G 都是 controlmaster false / controlpath none；结束后客户端 HOME 和 TMPDIR 里没有控制文件"
}

drill_thin_loop_orphan() {
  CAP=3   # the terminal or the loop SIGKILLed → nothing of ours within this
  local t0 a b
  tc_rig
  # 1 — the terminal SIGKILLed (iTerm2's window closed hard): the loop gets its hangup
  ( THIN_ARGS='["--home", "m1", "s1"]' tc_drive t1 '[["expect", "VIEW s1 ON m1"], ["linger", 30]]' & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.t1" || { WHY="the view never came up: $(cat "$R/res.t1")"; tc_done; return 1; }
  [ "$(tc_left)" -ge 2 ] || { WHY="the loop + its ssh are not both running: $(tc_left)"; tc_done; return 1; }
  t0=$(now); kill -9 "$(cat "$R/drive.pid")"
  until_ok "$CAP" tc_none \
    || { WHY="the terminal SIGKILLed, still running: $(tc_left) — $(pgrep -fl "$R/")"; tc_done; return 1; }
  a=$(since "$t0"); wait 2>/dev/null
  # 2 — the loop itself SIGKILLed (no handler runs): its ssh holds a pty whose master died with it
  ( THIN_ARGS='["--home", "m1", "s1"]' tc_drive t2 '[["expect", "VIEW s1 ON m1"], ["linger", 30]]' & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.t2" || { WHY="the view never came up (2): $(cat "$R/res.t2")"; tc_done; return 1; }
  t0=$(now); kill -9 "$(cat "$R/thin.pid")"
  until_ok "$CAP" tc_none \
    || { WHY="the loop SIGKILLed, still running: $(tc_left) — $(pgrep -fl "$R/" | grep -v drive.py)"; tc_done; return 1; }
  b=$(since "$t0"); kill -9 "$(cat "$R/drive.pid")" 2>/dev/null; wait 2>/dev/null
  SECS=$(python3 -c 'import sys; print(max(float(sys.argv[1]), float(sys.argv[2])))' "$a" "$b")
  tc_done
  WHAT="终端被 SIGKILL：${a}s 内循环和 ssh 都没了；循环自己被 SIGKILL：${b}s 内它的 ssh 随 pty 收掉；什么都不剩"
}

drill_thin_hangup_ssh_stuck() {
  CAP=3   # the terminal gone → the loop gone within this, whatever its ssh does
  local t0 a b rc
  tc_rig
  # 1 — the ssh will not finish exiting (issue #5788, found on a client Mac: the
  # ssh SIGKILLed but stuck in the kernel's exit, ps `?E`; the loop in its SIGHUP
  # handler blocked in waitpid(ssh, 0) for hours, PPID 1, fds 0-2 revoked). The
  # REAL Thin.hangup, its ssh a real child on a real pty, whose blocking reap
  # never returns, as the kernel's did there.
  cat > "$R/stuck.py" <<'PY'
import importlib.util, os, signal, sys, time
spec = importlib.util.spec_from_file_location("fleet_thin", sys.argv[1] + "/fleet-thin.py")
ft = importlib.util.module_from_spec(spec); spec.loader.exec_module(ft)
master, slave = os.openpty()
pid = os.fork()
if pid == 0:
    os.setsid(); os.dup2(slave, 0); os.dup2(slave, 1)
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    os.write(1, b"R")                # its own session (the loop's ssh has one) before the hangup
    while True:
        time.sleep(1)
os.close(slave)
os.read(master, 1)
real = os.waitpid
def waitpid(p, opts):
    if p == pid:
        if opts & os.WNOHANG:
            return 0, 0              # still exiting
        open(sys.argv[2], "w").write("blocked\n")
        time.sleep(3600)             # the kernel's exit never completes
    return real(p, opts)
os.waitpid = waitpid
t = ft.Thin.__new__(ft.Thin)
t.ending, t.attachments, t.shell_pid, t.child, t.master = False, None, 0, pid, master
t.fwd = t.net = None
t.drawn = t.held = t.page_tty = False
t.attrs, t.home, t.local, t.version, t.start_id, t.view_fd = None, "m1", True, "", "", None
open(sys.argv[3], "w").write(str(pid))
t.hangup(signal.SIGHUP, None)
PY
  t0=$(now)
  FLEET_THIN_LOG="$R/thin.log" python3 "$R/stuck.py" "$BIN" "$R/stuck.blocked" "$R/stuck.child" </dev/null >/dev/null 2>&1 &
  local hp=$!
  until_ok "$CAP" sh -c '! kill -0 "$1" 2>/dev/null' _ "$hp"
  if kill -0 "$hp" 2>/dev/null; then
    WHY="SIGHUP with an ssh that will not finish exiting: the loop still there after ${CAP}s ($( [ -e "$R/stuck.blocked" ] && echo 'blocked in waitpid(ssh, 0)' || echo 'somewhere else'))"
    kill -9 "$hp" "$(cat "$R/stuck.child" 2>/dev/null)" 2>/dev/null; tc_done; return 1
  fi
  wait "$hp"; rc=$?; a=$(since "$t0")
  kill -9 "$(cat "$R/stuck.child" 2>/dev/null)" 2>/dev/null
  [ "$rc" = 129 ] || { WHY="the loop's hangup ended with $rc, not 129 (SIGHUP)"; tc_done; return 1; }
  # 2 — the person's terminal is a tmux pane, the SIGHUP never reaches the loop
  # (its mask blocks it), the loop on the reconnect page (the home refuses):
  # the pane's tmux server killed → the loop and its ssh gone, said as an orphan
  cat > "$R/term.sh" <<EOF
#!/bin/sh
export HOME="$R/client" XDG_CACHE_HOME="$R/client/.cache" XDG_CONFIG_HOME="$R/client/.config" \
  FLEET_CONF_DIR="$R/client/.config/claude-fleet" TMPDIR="$R/client/tmp" PATH="$R/bin:\$PATH" \
  FLEET_THIN_LOG="$R/thin.log" FLEET_THIN_BACKOFF="2,4,8" FLEET_THIN_UP_SECS="1.5" FLEET_THIN_REHOME_AFTER=99 \
  FLEET_THIN_UPDATE_CMD=true FLEET_THIN_HUB_PROBE_CMD="sh -c '[ ! -e $R/net.down ]'" FLEET_CLIENT_LOG=0 \
  FLEET_CLIENT_XTVERSION=0 FLEET_UI_LANG=zh FLEET_CLIENT_CLIP_CMD=false ITERM_PROFILE=Default \
  TERM_PROGRAM=iTerm.app FLEET_ITERM_DIR="$R/iterm" FLEET_THIN_TTY_SECS=0.5
unset TMUX TMUX_PANE FLEET_CLIENT_UPDATED LC_TERMINAL FLEET_HUB_URL FLEET_HUB_TOKEN SSH_CONNECTION
echo \$\$ > "$R/thin.pid"
exec python3 -c 'import os, signal, sys; signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGHUP}); os.execv(sys.executable, [sys.executable] + sys.argv[1:])' "$BIN/fleet-thin.py" --home m1 s1
EOF
  chmod +x "$R/term.sh"; : > "$R/rv.log"
  "$RT" -S "$R/s/client" -f /dev/null new-session -d -s c -x 120 -y 30 "$R/term.sh"
  until_ok 10 grep -q '^m1 attach' "$R/rv.log" || { WHY="the view never came up in the tmux pane: $(tr '\t' ' ' < "$R/thin.log" 2>/dev/null)"; tc_done; return 1; }
  touch "$R/down.m1"; tc_drop_view
  until_ok 10 grep -q '	connect	' "$R/thin.log" || { WHY="no reconnect after the drop: $(tr '\t' ' ' < "$R/thin.log")"; tc_done; return 1; }
  sleep 0.5
  tc_alive "$(cat "$R/thin.pid")" || { WHY="the loop left on its own before the terminal went: $(tr '\t' ' ' < "$R/thin.log")"; tc_done; return 1; }
  t0=$(now); "$RT" -S "$R/s/client" kill-server
  until_ok "$CAP" tc_none \
    || { WHY="the terminal's tmux killed with the SIGHUP blocked, the loop on its reconnect page: still running after ${CAP}s — $(pgrep -fl "$R/" | grep -v drive.py)"; tc_done; return 1; }
  b=$(since "$t0")
  SECS=$(python3 -c 'import sys; print(max(float(sys.argv[1]), float(sys.argv[2])))' "$a" "$b")
  tc_done
  WHAT="ssh 退不完（waitpid 永不返回）时挂断：${a}s 内循环以 129 退出；终端（tmux）被 kill-server、SIGHUP 被屏蔽、循环在重连页：${b}s 内循环和 ssh 都没了"
}

drill_thin_goto_spoof() {
  CAP=4   # the forged escapes printed → the loop still up and an upload landed by the home's cur
  local t0 up
  tc_rig
  cat > "$R/spoof.sh" <<EOF
#!/bin/sh
# a program inside a session: OSC 7502 bare, and wrapped in tmux passthrough
while :; do
  if [ -e "$R/spoof.go" ]; then
    rm -f "$R/spoof.go"
    printf '\033Ptmux;\033\033]7502;quit;token=bad\007\033\\'
    printf '\033]7502;quit;token=bad\007'
    printf '\033Ptmux;\033\033]7502;cur;token=bad;m=evil;l=evil;w=evil\007\033\\'
    printf '\033]7502;cur;m=evil;l=evil;w=evil\007'
    echo SPOOFED; touch "$R/spoofed"
  fi
  sleep 0.1
done
EOF
  chmod +x "$R/spoof.sh"
  "$RT" -S "$R/s/home" -f /dev/null new-session -d -s w -x 100 -y 30 "$R/spoof.sh"
  "$RT" -S "$R/s/home" set -g allow-passthrough on
  "$RT" -S "$R/s/home" set -g status off
  touch "$R/tmux.attach"
  ( THIN_ARGS='["--home", "m1", "s1"]' tc_drive sp '[
   ["await", "'"$R"'/attached", 15],
   ["await", "'"$R"'/spoofed", 10],
   ["linger", 1],
   ["send", "\u001b[200~'"$R"'/drop\\ me.txt\u001b[201~"],
   ["linger", 20]
  ]' & ) 2>/dev/null
  until_ok 10 sh -c '[ "$("$1" -S "$2" list-clients | grep -c .)" -ge 1 ]' _ "$RT" "$R/s/home" \
    || { WHY="the view never attached to the home's session"; tc_done; return 1; }
  sleep 0.5; touch "$R/attached"; t0=$(now); touch "$R/spoof.go"
  until_ok 3 test -e "$R/spoofed" || { WHY="the spoofing program never ran"; tc_done; return 1; }
  until_ok 6 test -e "$R/home/m1/.cache/claude-fleet/inbox/.target" || { WHY="no upload after the spoof (the loop gone? $(tail -n 2 "$R/thin.log" | tr '\t' ' '))"; tc_done; return 1; }
  SECS=$(since "$t0")
  kill -0 "$(cat "$R/thin.pid")" 2>/dev/null || { WHY="a forged quit ended the loop: $(tail -n 3 "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  grep -aq SPOOFED "$R/term.out" || { WHY="the session's output never reached the person's terminal"; tc_done; return 1; }
  grep -aq ']7502' "$R/term.out" && { WHY="an OSC 7502 reached the person's terminal"; tc_done; return 1; }
  up=$(cat "$R/home/m1/.cache/claude-fleet/inbox/.target")
  case $up in *evil*) WHY="the upload followed a forged target: $up"; tc_done; return 1 ;; esac
  [ -n "$up" ] || { WHY="no committed target"; tc_done; return 1; }
  tc_done; wait 2>/dev/null
  WHAT="会话里的程序（真 tmux，allow-passthrough on）印出伪造的 OSC 7502 quit / cur（直出与 passthrough）：循环照常，终端见不到 7502，随后的拖放仍按家机器的 cur 落到收件箱"
}

drill_thin_restart_new_view() {
  CAP=2   # a plain restart on this device: on the SAME 看台, its start not growing
  local t0 i n ids ms first last a b
  tc_rig
  touch "$R/view-cost"
  # four plain `fleet` starts in a row, each ended with ⌘Q (the 看台 kept on the home)
  t0=$(now)
  for i in 1 2 3 4; do
    THIN_ARGS='["--home", "m1"]' tc_drive r$i '[["expect", "VIEW orch ON m1", 15], ["send", "quit\n"], ["wait", 10]]'
    grep -q 'RC 0' "$R/res.r$i" || { WHY="start $i did not run to ⌘Q: $(tr '\n' ' ' < "$R/res.r$i")"; tc_done; return 1; }
  done
  ids=$(sed -n 's/.*--view \([^ ]*\).*/\1/p' "$R/rv.log" | sort -u)
  n=$(printf '%s\n' "$ids" | grep -c .)
  ms=$(awk -F'\t' '$2 == "drawn" { printf "%s ", $7 }' "$R/thin.log")
  [ "$n" = 1 ] || { WHY="each plain restart minted a new 看台: $n views on the home for 4 starts (first view in ms: $ms)"; tc_done; return 1; }
  first=$(printf '%s\n' $ms | head -n 1); last=$(printf '%s\n' $ms | tail -n 1)
  [ "$last" -le $((first + 300)) ] || { WHY="the 4th start took ${last} ms to its view, the 1st ${first} ms: it grows ($ms)"; tc_done; return 1; }
  grep -q '	view	' "$R/thin.log" || { WHY="no 'view … taken back' line in thin.log"; tc_done; return 1; }
  SECS=$(since "$t0")
  # two terminals open at the same time: never the same 看台
  : > "$R/rv.log"
  ( THIN_ARGS='["--home", "m1"]' tc_drive ta '[["expect", "VIEW orch ON m1", 15], ["linger", 12]]' & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.ta" || { WHY="the first terminal's view never came up: $(cat "$R/res.ta")"; tc_done; return 1; }
  THIN_ARGS='["--home", "m1"]' tc_drive tb '[["expect", "VIEW orch ON m1", 15], ["send", "quit\n"], ["wait", 10]]'
  a=$(sed -n '1s/.*--view \([^ ]*\).*/\1/p' "$R/rv.log"); b=$(sed -n '2s/.*--view \([^ ]*\).*/\1/p' "$R/rv.log")
  [ -n "$a" ] && [ -n "$b" ] || { WHY="expected two attaches, saw: $(cat "$R/rv.log")"; tc_done; return 1; }
  [ "$a" != "$b" ] || { WHY="two terminals open at once share one 看台 ($a)"; tc_done; return 1; }
  [ "$a" = "$ids" ] || { WHY="the open terminal is not on the remembered 看台 ($a, remembered $ids)"; tc_done; return 1; }
  tc_done; wait 2>/dev/null
  WHAT="同一台设备上连开 4 次 fleet（每次 ⌘Q）：家里始终是同一个看台（${ids}），首屏 ${ms% }ms 不随次数增长；两个终端同时开着时各用各的看台（${a} / ${b}）"
}

drill_thin_view_lost_on_drop() {
  CAP=4   # the network back → the same session, on the same home, the same view
  local t0 v n
  tc_rig
  # one terminal kept open across the drop: drive in the background, lingering
  ( THIN_ARGS='["--home", "m1", "s1"]' tc_drive dr2 '[["expect", "VIEW s1 ON m1"], ["await", "'"$R"'/net.down", 15],
    ["linger", 1.5], ["send", "\u001b[<35;10;5MJUNKTYPED\n"], ["linger", 40]]' & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.dr2" || { WHY="the view never came up: $(cat "$R/res.dr2")"; tc_done; return 1; }
  v=$(sed -n '1s/.*--view \([^ ]*\).*/\1/p' "$R/rv.log")
  # the lid closed / the Wi-Fi gone: every ssh fails, the hub does not answer either
  touch "$R/net.down"; tc_drop_view
  until_ok 15 sh -c '[ "$(grep -c "	connect	" "$1/thin.log")" -ge 5 ]' _ "$R" \
    || { WHY="the loop did not keep trying while the network was down: $(cat "$R/thin.log")"; tc_done; return 1; }
  rm -f "$R/net.down"; t0=$(now)
  until_ok "$CAP" sh -c 'tail -n 1 "$1/rv.log" | grep -q "^m[12] "' _ "$R" \
    || { WHY="nothing reconnected after the network came back"; tc_done; return 1; }
  until_ok "$CAP" sh -c '[ "$(grep -ac "VIEW s1 ON m1" "$1/term.out")" -ge 2 ]' _ "$R"
  SECS=$(since "$t0")
  n=$(tail -n 1 "$R/rv.log")
  case $n in "m1 attach --thin --view $v --resume "*) ;;
    *) WHY="after the drop the loop went to a fresh view: '$n' (was m1 --view $v); thin.log: $(grep -a rehome "$R/thin.log" | tail -n 2 | tr '\t' ' ')"; tc_done; return 1 ;; esac
  grep -aq 'VIEW orch ON m2\|VIEW s1 ON m2' "$R/term.out" && { WHY="it went to m2 on the way"; tc_done; return 1; }
  # the mouse moved / a key typed while the line was down: no echo, and never sent to the session (#3007)
  grep -aq '35;10;5M\|JUNKTYPED' "$R/term.out" && { WHY="input during the drop reached the screen or the session: $(grep -ao '.\{0,20\}JUNKTYPED.\{0,10\}\|.\{0,10\}35;10;5M' "$R/term.out" | head -2 | cat -v)"; tc_done; return 1; }
  tc_done; wait 2>/dev/null
  WHAT="网断到连续 $(grep -c '	connect	' "$R/thin.log") 次连不上（入口也连不上）：不换家，其间动鼠标、打字不回显也不送进会话；网回来 ${SECS}s 内回到 m1 同一个看台（--resume）的 s1"
}

drill_thin_net_back_slow() {
  CAP=3   # T690: the network back → the same view within 3 s, whatever the backoff had left
  local t0 n
  tc_rig
  # a long backoff (8 s every time): only the line watch can make it 3 s
  ( THIN_ENV='{"FLEET_THIN_BACKOFF": "8", "FLEET_THIN_LINE_PROBE_CMD": "sh -c \"[ ! -e '"$R"'/net.down ]\""}' \
      THIN_ARGS='["--home", "m1", "s1"]' tc_drive nb '[["expect", "VIEW s1 ON m1"], ["linger", 40]]' & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.nb" || { WHY="the view never came up: $(cat "$R/res.nb")"; tc_done; return 1; }
  n=$(wc -c < "$R/term.out")
  touch "$R/net.down"; tc_drop_view
  until_ok 12 sh -c '[ "$(grep -c "	connect	" "$1/thin.log")" -ge 2 ]' _ "$R" \
    || { WHY="the loop did not try again while the network was down: $(cat "$R/thin.log")"; tc_done; return 1; }
  sleep 1.2   # into the 8 s wait (or an ssh hanging on the dead network)
  rm -f "$R/net.down"; t0=$(now)
  until_ok 8 sh -c '[ "$(grep -ac "VIEW s1 ON m1" "$1/term.out")" -ge 2 ]' _ "$R" \
    || { WHY="never back on s1: $(tail -n 4 "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  SECS=$(since "$t0")
  le "$SECS" "$CAP" || { WHY="back ${SECS}s after the network returned (the backoff waited out): $(grep -a '	back	' "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  case $(tail -n 1 "$R/rv.log") in "m1 attach --thin --view "*" --resume "*) ;;
    *) WHY="not --resume on the same home: $(tail -n 1 "$R/rv.log")"; tc_done; return 1 ;; esac
  # the screen held: no leaving the alternate screen, no ssh error scrolled over it, 「正在重连」 said
  python3 - "$R/term.out" "$n" <<'PY2' || { WHY="the screen was not held: $(tail -c 400 "$R/term.out" | cat -v)"; tc_done; return 1; }
import sys
b = open(sys.argv[1], "rb").read()[int(sys.argv[2]):]
cut = b.find(b"VIEW s1 ON m1")
gap = b[:cut]
assert b"\x1b[?1049l" not in gap, "left the alternate screen"
assert "正在重连".encode() in gap, "no 正在重连"
assert b"unreachable" not in gap, "ssh's error reached the screen"
assert b"\x1b7" in gap and b"\x1b8" in gap, "not written over the top row"
PY2
  grep -aq '	back	' "$R/thin.log" || { WHY="thin.log has no back line"; tc_done; return 1; }
  tc_done; wait 2>/dev/null
  WHAT="退避每次 8 s、网断后又回来：线路监视看到网回来就不再等完退避，${SECS}s 内 --resume 回到 m1 同一个看台的 s1；断线期间看台原画面留着（不离开备用屏、不清屏），顶行写「正在重连」，ssh 的报错不刷屏；thin.log 记 back"
}

drill_thin_reconnect_speech() {
  CAP=4   # (EQBE) fleet-connect says 6+ lines on a reconnect: the view's picture stays
  local t0 n
  tc_rig
  cat > "$R/bin/argv-talk" <<EOF
#!/bin/sh
# a pick with the line down: the route table, as fleet-connect prints it when no route works
if [ -e "$R/net.down" ]; then
  for i in 1 2 3 4 5 6; do echo "fleet connect · SPEECHLINE-\$i" >&2; done
fi
exec python3 "$BIN/fleet-connect.py" --argv "\$@"
EOF
  chmod +x "$R/bin/argv-talk"
  ( THIN_ENV='{"FLEET_THIN_BACKOFF": "1", "FLEET_THIN_ARGV_CMD": "'"$R"'/bin/argv-talk", "FLEET_THIN_LINE_PROBE_CMD": "sh -c \"[ ! -e '"$R"'/net.down ]\""}' \
      THIN_ARGS='["--home", "m1", "s1"]' tc_drive rs '[["expect", "VIEW s1 ON m1"], ["await", "'"$R"'/net.down", 15],
      ["linger", 2], ["send", "\u001b[<35;10;5M\u001b[<35;11;6M"], ["linger", 40]]' & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.rs" || { WHY="the view never came up: $(cat "$R/res.rs")"; tc_done; return 1; }
  n=$(wc -c < "$R/term.out")
  touch "$R/net.down"; tc_drop_view
  until_ok 15 sh -c '[ "$(grep -c "	connect	" "$1/thin.log")" -ge 2 ]' _ "$R" \
    || { WHY="the loop did not try again while the network was down: $(cat "$R/thin.log")"; tc_done; return 1; }
  sleep 1
  rm -f "$R/net.down"; t0=$(now)
  until_ok 8 sh -c '[ "$(grep -ac "VIEW s1 ON m1" "$1/term.out")" -ge 2 ]' _ "$R" \
    || { WHY="never back on s1: $(tail -n 4 "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  SECS=$(since "$t0")
  python3 - "$R/term.out" "$n" <<'PY2' || { WHY="the picture was not kept: $(cat "$R/rs.why" 2>/dev/null)"; tc_done; return 1; }
import sys
b = open(sys.argv[1], "rb").read()[int(sys.argv[2]):]
gap = b[:b.find(b"VIEW s1 ON m1")]
why = open(sys.argv[1].rsplit("/", 1)[0] + "/rs.why", "w")
def bad(w):
    why.write(w); sys.exit(1)
if b"\x1b[?1049l" in gap:
    bad("left the alternate screen on fleet-connect's speech")
# each line may stand on the page as its note (drawn in the box, never a line of
# its own); none is written out as terminal text that scrolls
for i in range(1, 7):
    if b"SPEECHLINE-%d\r\n" % i in gap or b"SPEECHLINE-%d\n" % i in gap:
        bad("fleet-connect's line %d scrolled onto the screen" % i)
if b"35;10;5M" in gap or b"35;11;6M" in gap:
    bad("a mouse report during the drop reached the screen")
PY2
  tc_done; wait 2>/dev/null
  WHAT="断线重连时 fleet-connect 一次说 6 行（没有一条线能连通的路由表）：看台原画面留着、不离开备用屏，这些行不刷屏（最后一句在重连页上），断线期间的鼠标上报不上屏；网回来 ${SECS}s 回到 s1"
}

drill_thin_gives_up() {
  CAP=4   # D4NW: 26 s down — the loop never leaves, ⌃C retries, ≤ 10 s between tries, the countdown moves
  local t0 n
  tc_rig
  ( THIN_ENV='{"FLEET_THIN_BACKOFF": "", "FLEET_THIN_LINE_PROBE_CMD": "sh -c \"[ ! -e '"$R"'/net.down ]\""}' \
      THIN_ARGS='["--home", "m1", "s1"]' tc_drive gu '[["expect", "VIEW s1 ON m1"], ["await", "'"$R"'/net.down", 15],
      ["linger", 3], ["send", "\u0003"], ["linger", 4], ["send", "\u0003"], ["linger", 60]]' & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.gu" || { WHY="the view never came up: $(cat "$R/res.gu")"; tc_done; return 1; }
  n=$(wc -c < "$R/term.out")
  touch "$R/net.down"; tc_drop_view
  sleep 26
  kill -0 "$(cat "$R/thin.pid")" 2>/dev/null || { WHY="the loop ended while the network was down: $(tail -n 3 "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  rm -f "$R/net.down"; t0=$(now)
  until_ok 8 sh -c '[ "$(grep -ac "VIEW s1 ON m1" "$1/term.out")" -ge 2 ]' _ "$R" \
    || { WHY="never back on s1: $(tail -n 4 "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  SECS=$(since "$t0")
  le "$SECS" "$CAP" || { WHY="back ${SECS}s after the network returned"; tc_done; return 1; }
  python3 - "$R/term.out" "$n" "$R/thin.log" <<'PY2' || { WHY="$(cat "$R/gu.why" 2>/dev/null)"; tc_done; return 1; }
import calendar, re, sys, time
b = open(sys.argv[1], "rb").read()[int(sys.argv[2]):]
gap = b[:b.find(b"VIEW s1 ON m1")]
why = open(sys.argv[1].rsplit("/", 1)[0] + "/gu.why", "w")
def bad(w):
    why.write(w); sys.exit(1)
if b"\x1b[?1049l" in gap:
    bad("left the alternate screen during the outage")
secs = set(re.findall(rb"\xe6\x96\xad\xe5\xbc\x80 (\d+:\d\d)", gap))   # 断开 m:ss
if len(secs) < 15:
    bad("the down-for clock moved %d times in 26 s" % len(secs))
ts = [calendar.timegm(time.strptime(l.split("\t")[0][:19], "%Y-%m-%dT%H:%M:%S"))
      for l in open(sys.argv[3]) if "\tconnect\t" in l]
gaps = [b2 - a for a, b2 in zip(ts, ts[1:])]
if len(ts) < 5 or max(gaps or [99]) > 12:
    bad("tries: %d, the longest gap %ss" % (len(ts), max(gaps or [0])))
if any("\tquit\t" in l for l in open(sys.argv[3])):
    bad("thin.log has a quit")
PY2
  tc_done; wait 2>/dev/null
  WHAT="网断 26 s（入口也断）：循环一直在、⌃C 两次只是立即重试、没离开备用屏；相邻两次尝试 ≤ 10 s（退避封顶），重连页的「断开 m:ss」每秒在走；网回来 ${SECS}s 回到 s1"
}

drill_thin_netchange_old_route() {
  CAP=3   # D4NW: the network changes under a live view → ended at once, every route measured, back on s1
  local t0 n
  tc_rig
  echo "192.168.1.20|" > "$R/netkey"
  cat > "$R/bin/argv-wrap" <<EOF
#!/bin/sh
echo "retest=\${FLEET_CONNECT_RETEST-}" >> "$R/argv.log"
exec python3 "$BIN/fleet-connect.py" --argv "\$@"
EOF
  chmod +x "$R/bin/argv-wrap"
  ( THIN_ENV='{"FLEET_THIN_NET_KEY_CMD": "cat '"$R"'/netkey", "FLEET_THIN_NET_SECS": "0.2", "FLEET_THIN_ARGV_CMD": "'"$R"'/bin/argv-wrap"}' \
      THIN_ARGS='["--home", "m1", "s1"]' tc_drive nc '[["expect", "VIEW s1 ON m1"], ["linger", 40]]' & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.nc" || { WHY="the view never came up: $(cat "$R/res.nc")"; tc_done; return 1; }
  sleep 1
  echo "172.20.10.4|" > "$R/netkey"; t0=$(now)
  until_ok "$CAP" sh -c '[ "$(grep -ac "VIEW s1 ON m1" "$1/term.out")" -ge 2 ]' _ "$R" \
    || { WHY="not back on s1 after the network changed: $(tail -n 4 "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  SECS=$(since "$t0")
  grep -aq 'the line went with the old network' "$R/thin.log" || { WHY="the view was not ended on the change: $(tail -n 4 "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  grep -aq 'end=netchange' "$R/thin.log" || { WHY="the drop was not filed as netchange"; tc_done; return 1; }
  [ "$(tail -n 1 "$R/argv.log")" = "retest=1" ] || { WHY="the pick after the change did not measure every route: $(cat "$R/argv.log")"; tc_done; return 1; }
  case $(tail -n 1 "$R/rv.log") in "m1 attach --thin --view "*" --resume "*) ;;
    *) WHY="not --resume on the same home: $(tail -n 1 "$R/rv.log")"; tc_done; return 1 ;; esac
  tc_done; wait 2>/dev/null
  WHAT="看台连着时换网（家里局域网 → 手机热点）：不等 15 s 保活，当场结束旧连接（thin.log end=netchange），下一次选路 FLEET_CONNECT_RETEST=1 全部重测，${SECS}s 内 --resume 回到 s1"
}

drill_thin_stall_drops() {
  CAP=12   # an 8 s stall of the line → the session still there, no reconnect
  local t0 n bud
  tc_rig; touch "$R/stall-rig"
  ( THIN_ARGS='["--home", "m1", "s1"]' tc_drive st '[["expect", "VIEW s1 ON m1"], ["linger", 40]]' & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.st" || { WHY="the view never came up: $(cat "$R/res.st")"; tc_done; return 1; }
  # the keepalive the loop gave ssh: never so long a real cut goes unnoticed
  bud=$(python3 -c '
import json, sys
a = json.loads(open(sys.argv[1]).readline()); o = {}
for x in a:
    if "=" in x: k, v = x.split("=", 1); o[k] = v
print(int(o.get("ServerAliveInterval", 0)) * int(o.get("ServerAliveCountMax", 3)))' "$R/ssh.ndjson")
  [ "$bud" -ge 1 ] && [ "$bud" -le 30 ] || { WHY="the view's ssh keepalive gives a dead line up after ${bud}s (want 1..30): $(head -n 1 "$R/ssh.ndjson")"; tc_done; return 1; }
  # the hotspot / the Wi-Fi scan: 8 s of silence, then the line is back
  t0=$(now); echo 8 > "$R/stall"
  until_ok 10 test -s "$R/stalls" || n=dropped
  sleep 1
  if grep -aq '	connect	' "$R/thin.log" || [ -n "${n:-}" ]; then
    WHY="an 8 s stall dropped the live session (keepalive ${bud}s): $(grep -a '	connect	' "$R/thin.log" | tail -n 1 | tr '\t' ' ')"; tc_done; return 1
  fi
  [ "$(grep -c . "$R/rv.log")" = 1 ] || { WHY="the view was attached again: $(cat "$R/rv.log")"; tc_done; return 1; }
  SECS=$(since "$t0")
  tc_done; wait 2>/dev/null
  # a real cut is still given up — and the drop says why (thin.log end=)
  tc_rig; touch "$R/stall-rig"
  ( THIN_ARGS='["--home", "m1", "s1"]' FLEET_THIN_ALIVE_SECS=1 FLEET_THIN_ALIVE_MAX=2 \
      tc_drive sc '[["expect", "VIEW s1 ON m1"], ["linger", 20]]' & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.sc" || { WHY="the view never came up (2): $(cat "$R/res.sc")"; tc_done; return 1; }
  echo 60 > "$R/stall"
  until_ok 8 sh -c '[ "$(grep -ac "VIEW s1 ON m1" "$1/term.out")" -ge 2 ]' _ "$R" \
    || { WHY="a dead line was never given up and reconnected: $(tail -n 2 "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  grep -aq '	connect	m1	.*	255	up	.*end=timeout' "$R/thin.log" \
    || { WHY="the drop's connect line does not say end=timeout: $(grep -a '	connect	' "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  tc_done; wait 2>/dev/null
  WHAT="看台 ssh 的保活 ${bud}s：线路静默 8 s 再恢复，会话不断、不重连；真断（knob 1×2）照样判死、重连回 s1，thin.log 的断线行末尾记 end=timeout"
}

drill_thin_reconnect_slow_pick() {
  CAP=5   # remembered line dark, another LAN line up, a dead public one: not 2 + 3 × 2 s
  local sp D="$WORK/slow-pick" t0 out port
  mkdir -p "$D/home/.ssh" "$D/home/.cache/claude-fleet"
  python3 - "$D" <<'PY' &
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 0)); s.listen(8)
open(sys.argv[1] + "/port", "w").write(str(s.getsockname()[1]))
s.settimeout(30)
try:
    while True:
        c, _ = s.accept(); c.sendall(b"SSH-2.0-fake\r\n"); c.close()
except Exception:
    pass
PY
  sp=$!   # reaped below: left running it held the next drill's bare `wait` up to 30 s (T532)
  until_ok 5 test -s "$D/port" || { kill "$sp" 2>/dev/null; WHY="the fake sshd never listened"; return 1; }
  port=$(cat "$D/port")
  # m1's lines: lan (answers — loopback stands in for the LAN address), lan-4
  # (remembered, gone dark: a v6 address that changed), public (a TEST-NET address nothing answers)
  printf 'Host m1 fleet-m1 fleet-m1-lan\n  HostName 127.0.0.1\n  Port %s\n  User me\nHost fleet-m1-lan-4\n  HostName 192.0.2.44\n  User me\nHost fleet-m1-public\n  HostName 198.51.100.7\n  User me\n' "$port" > "$D/home/.ssh/fleet-ssh-config"
  python3 - "$D" "$port" <<'PY'
import json, sys, time
d, port = sys.argv[1], int(sys.argv[2])
lan = {"name": "lan", "kind": "direct", "host": "127.0.0.1", "port": port}
lan4 = {"name": "lan-4", "kind": "direct", "host": "192.0.2.44", "port": 22}
pub = {"name": "public", "kind": "direct", "host": "198.51.100.7", "port": 22}
m = {"hostname": "", "alias": "m1", "relay": False, "routes": [lan, lan4, pub], "login": "me"}
now = time.time() - 60
ent = {"at": now, "hub": "", "label": "m1", "machine": m, "login": "me", "route": lan4, "routes": [lan, lan4, pub],
       "by_net": {"192.0.2.1@192.0.2.0/24": {"route": lan4, "at": now}}}
json.dump({"last": "m1", "machines": {"m1": ent}}, open(d + "/home/.cache/claude-fleet/connect.json", "w"))
PY
  t0=$(now)
  out=$(env -u FLEET_HUB_URL -u FLEET_HUB_TOKEN HOME="$D/home" XDG_CACHE_HOME="$D/home/.cache" \
        XDG_CONFIG_HOME="$D/home/.config" FLEET_CONF_DIR="$D/home/.config/claude-fleet" FLEET_CLIENT_LOG=0 \
        FLEET_CONNECT_TIMEOUT=2 FLEET_CONNECT_RETEST=last \
        FLEET_CONNECT_LOCAL_ADDRS="192.0.2.5/24" FLEET_CONNECT_NET_KEY="192.0.2.1@192.0.2.0/24" \
        python3 "$BIN/fleet-connect.py" m1 --print 2>"$D/err")
  SECS=$(since "$t0")
  kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
  case $out in *"-p $port 127.0.0.1"*) ;;
    *) WHY="not the lan line: '$out' $(head -c 300 "$D/err")"; return 1 ;; esac
  le "$SECS" "$CAP" || { WHY="the pick took ${SECS}s: it waited out the dead lines (remembered lan-4 2 s, public 3 × 2 s)"; return 1; }
  WHAT="重连时记住的 lan-4 不通（2 s 超时），另一条 lan 通、public 是死线（3 × 2 s）：${SECS}s 选中 lan，没等 public 测完"
}

drill_thin_home_down() {
  CAP=6   # the home down, the hub there: three failures, then another home
  local t0 n
  tc_rig
  ( THIN_ARGS='["--home", "m1", "s1"]' tc_drive hd '[["expect", "VIEW s1 ON m1"], ["linger", 40]]' & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.hd" || { WHY="the view never came up: $(cat "$R/res.hd")"; tc_done; return 1; }
  touch "$R/down.m1"; t0=$(now); tc_drop_view
  until_ok "$CAP" grep -aq 'VIEW s1 ON m2' "$R/term.out" \
    || { WHY="no 换家 to m2: $(tail -n 4 "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  SECS=$(since "$t0")
  n=$(grep '^m2 ' "$R/rv.log" | head -n 1)
  case $n in *--resume*) WHY="--resume on a home that has no view of ours: $n"; tc_done; return 1 ;; esac
  grep -aq 'rehome' "$R/thin.log" || { WHY="thin.log has no rehome line"; tc_done; return 1; }
  # T690: the new home is told which home was given up (its top line says so),
  # once — the first attach on m1 carried nothing
  case $n in *' rehomed=m1') ;; *) WHY="the attach on m2 did not bring FLEET_CLIENT_REHOMED=m1: $n"; tc_done; return 1 ;; esac
  grep -q '^m1 .*rehomed=' "$R/rv.log" && { WHY="an attach on m1 said rehomed: $(grep '^m1 ' "$R/rv.log")"; tc_done; return 1; }
  grep -aq '家机器 m1 连不上，正在换到另一台' "$R/term.out" || { WHY="the screen never said it is moving off m1"; tc_done; return 1; }
  tc_done; wait 2>/dev/null
  WHAT="家机器 m1 停了、入口在：连续 3 次连不上后 ${SECS}s 换到 m2，新的看台（没有 --resume，仍按 --want 打开 s1），thin.log 记了 rehome；换的时候屏上说「家机器 m1 连不上，正在换到另一台」，m2 的 attach 带 FLEET_CLIENT_REHOMED=m1（顶栏说换到了哪台）"
}

drill_thin_home_alone_down() {
  CAP=10   # the home back up → on it again within a few backoffs
  local t0
  tc_rig
  # one machine only: a 换家 has nowhere to go
  printf 'Host m1 fleet-m1 fleet-m1-lan\n  HostName 127.0.0.1\n  User u1\n' > "$R/client/.ssh/fleet-ssh-config"
  printf 'm1 lan\n' > "$R/client/.config/claude-fleet/routes"
  ( THIN_ARGS='["--home", "m1", "s1"]' tc_drive ha '[["expect", "VIEW s1 ON m1"], ["linger", 40]]' & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.ha" || { WHY="the view never came up: $(cat "$R/res.ha")"; tc_done; return 1; }
  touch "$R/down.m1"; tc_drop_view
  until_ok 10 grep -aq 'asking for a home other than m1' "$R/thin.log" \
    || { WHY="no 换家 asked: $(tail -n 4 "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  sleep 2   # the 换家 finds nothing a few times while m1 is still down
  rm -f "$R/down.m1"; t0=$(now)
  until_ok "$CAP" sh -c '[ "$(grep -ac "VIEW s1 ON m1" "$1/term.out")" -ge 2 ]' _ "$R" \
    || { WHY="never back on m1 once it was up: $(tail -n 4 "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  SECS=$(since "$t0")
  grep -aq 'no other home: back to m1' "$R/thin.log" || { WHY="thin.log has no back-to-the-home line"; tc_done; return 1; }
  grep -aq '除了 m1 没有别的在线机器' "$R/term.out" || { WHY="the screen never said there is no other machine"; tc_done; return 1; }
  tc_done; wait 2>/dev/null
  WHAT="家机器 m1 停了、也没有别的机器：换家找不到就回到 m1（屏幕说「除了 m1 没有别的在线机器，回到它接着重连」），m1 起来后 ${SECS}s 回到 s1"
}

drill_thin_view_keeps_failing() {
  CAP=12  # three broken 看台 in a row → said on the reconnect page; s opens the home's command line
  local t0
  tc_rig
  # the login shell on the home: says how it was started, runs what it is typed
  cat > "$R/bin/stubsh" <<'EOF'
#!/bin/sh
printf 'HOME-SHELL pwd=%s noview=%s args=%s\r\n' "$PWD" "${FLEET_NO_VIEW-}" "$*"
while IFS= read -r l; do [ "$l" = exit ] && exit 0; eval "$l"; done
EOF
  chmod +x "$R/bin/stubsh"
  echo never > "$R/crash.m1"; t0=$(now)
  THIN_ENV='{"SHELL": "'"$R"'/bin/stubsh"}' THIN_ARGS='["--home", "m1", "s1"]' tc_drive vf '[
   ["expect", "看台连续 3 次没起来 — 按 s 进家机器命令行", '"$CAP"'],
   ["sleep", 1.5],
   ["send", "s"],
   ["expect", "HOME-SHELL", 10],
   ["sh", "rm -f '"$R"'/crash.m1"],
   ["send", "exit\n"],
   ["expect", "VIEW s1 ON m1", 10],
   ["sh", "echo after > '"$R"'/crash.m1"],
   ["send", "drop\n"],
   ["expect", "看台连续 3 次起来就退出（代码 7） — 按 s", 15],
   ["send", "s"],
   ["expect", "HOME-SHELL[\\s\\S]*HOME-SHELL", 10],
   ["sh", "rm -f '"$R"'/crash.m1"],
   ["send", "exit\n"],
   ["expect", "VIEW s1 ON m1[\\s\\S]*VIEW s1 ON m1", 10],
   ["send", "quit\n"],
   ["wait", 10]
  ]'
  SECS=$(python3 - "$R/thin.log" "$t0" <<'PY2'
import sys, time, calendar
for l in open(sys.argv[1]):
    f = l.rstrip("\n").split("\t")
    if len(f) > 8 and f[1] == "shell" and f[8].startswith("offered"):
        t = calendar.timegm(time.strptime(f[0][:19], "%Y-%m-%dT%H:%M:%S"))
        print("%.1f" % max(0.0, t - float(sys.argv[2]))); break
PY2
)
  grep -q 'SAW .看台连续 3 次没起来 — 按 s 进家机器命令行. True' "$R/res.vf" \
    || { WHY="the page never said the 看台 keeps failing: $(tail -n 4 "$R/thin.log" | tr '\t' ' ') — $(tail -c 300 "$R/term.out" 2>/dev/null)"; tc_done; return 1; }
  python3 - "$R/term.out" <<'PY3' || { WHY="the home's command line opened before s was pressed"; tc_done; return 1; }
import sys
t = open(sys.argv[1], "rb").read().decode("utf-8", "replace")
sys.exit(0 if 0 <= t.find("按 s 进家机器命令行") < t.find("HOME-SHELL") else 1)
PY3
  grep -aq "HOME-SHELL pwd=$R/home/m1 noview=1 args=-l" "$R/term.out" \
    || { WHY="the shell was not the home's login shell with FLEET_NO_VIEW=1: $(grep -a HOME-SHELL "$R/term.out")"; tc_done; return 1; }
  grep -q 'RC 0' "$R/res.vf" || { WHY="the session did not run back to the 看台 and ⌘Q: $(cat "$R/res.vf")"; tc_done; return 1; }
  grep -aq 'asking for a home other than' "$R/thin.log" && { WHY="it went 换家 instead"; tc_done; return 1; }
  tc_done; wait 2>/dev/null
  WHAT="家机器 m1 连得上、看台却连续 3 次没起来（退出码 7）：${SECS:-?}s 内重连页写「看台连续 3 次没起来 — 按 s 进家机器命令行」并继续重试，不自己跳走；按 s 才用同一路线开 m1 的登录 shell（\$HOME，FLEET_NO_VIEW=1），exit 后回到 s1；看台起来就崩 3 次同样；从不换家"
}

drill_shell_hub_down() {
  CAP=8   # the hub refuses at once (a closed port): --argv fails, the remembered entry route
  local t0
  tc_rig
  # m1 remembered with its entry port too; m2 only a LAN line
  cat > "$R/client/.ssh/fleet-ssh-config" <<'EOF2'
Host m1 fleet-m1 fleet-m1-lan
  HostName 127.0.0.1
  User u1
Host fleet-m1-entry
  HostName 127.0.0.1
  Port 22022
  User u1
Host m2 fleet-m2 fleet-m2-lan
  HostName 127.0.0.2
  User u2
EOF2
  # this computer's device key, no certificate beside it (expired and gone)
  ssh-keygen -q -t ed25519 -N '' -f "$R/client/.ssh/fleet-cert" >/dev/null 2>&1
  printf 'm1 entry\n' > "$R/client/.config/claude-fleet/routes"
  cat > "$R/bin/stubsh" <<'EOF2'
#!/bin/sh
printf 'HOME-SHELL pwd=%s noview=%s args=%s\r\n' "$PWD" "${FLEET_NO_VIEW-}" "$*"
while IFS= read -r l; do [ "$l" = exit ] && exit 0; eval "$l"; done
EOF2
  chmod +x "$R/bin/stubsh"
  local env='{"SHELL": "'"$R"'/bin/stubsh", "FLEET_HUB_URL": "http://127.0.0.1:9", "FLEET_SHELL_HUB_PROBE_CMD": "false"}'
  t0=$(now)
  DRIVE_PROG=fleet-shell.py THIN_ENV="$env" THIN_ARGS='["m1"]' tc_drive sh1 '[
   ["expect", "HOME-SHELL", '"$CAP"'],
   ["send", "echo where=$HOST_NAME\n"],
   ["expect", "where=m1", 5],
   ["send", "exit\n"],
   ["wait", 10]
  ]'
  SECS=$(since "$t0")
  grep -q 'SAW .HOME-SHELL. True' "$R/res.sh1" \
    || { WHY="no shell with the hub down: $(tr -d '\r' < "$R/term.out" | tail -n 6)"; tc_done; return 1; }
  grep -aq "HOME-SHELL pwd=$R/home/m1 noview=1 args=-l" "$R/term.out" \
    || { WHY="not m1's login shell in \$HOME with FLEET_NO_VIEW=1: $(grep -a HOME-SHELL "$R/term.out")"; tc_done; return 1; }
  grep -aq '入口连不上：用这台电脑上次记住的路线' "$R/term.out" && grep -aq '输入 fleet 回看台' "$R/term.out" \
    || { WHY="the screen never said the remembered route / how back: $(tr -d '\r' < "$R/term.out" | tail -n 6)"; tc_done; return 1; }
  grep -q 'RC 0' "$R/res.sh1" || { WHY="exit did not end it 0: $(cat "$R/res.sh1")"; tc_done; return 1; }
  python3 - "$R/ssh.ndjson" <<'PY2' || { WHY="the ssh was not the entry port on the device key with a tty: $(cat "$R/ssh.ndjson")"; tc_done; return 1; }
import json, sys
a = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert len(a) == 1, a
a = a[0]
assert "-tt" in a and "22022" in a and "IdentitiesOnly=yes" in a, a
assert not any(x.startswith("CertificateFile=") for x in a), a
assert a[-2] == "127.0.0.1" and "FLEET_NO_VIEW=1" in a[-1], a
PY2
  [ "$(grep -c . "$R/rv.log")" = 0 ] || { WHY="a 看台 was started: $(cat "$R/rv.log")"; tc_done; return 1; }
  # m2 has no entry port: said, no ssh at all
  : > "$R/ssh.ndjson"; : > "$R/term.out"
  DRIVE_PROG=fleet-shell.py THIN_ENV="$env" THIN_ARGS='["m2"]' tc_drive sh2 '[["wait", 10]]'
  grep -q 'RC 1' "$R/res.sh2" || { WHY="m2 with no way in did not exit 1: $(cat "$R/res.sh2")"; tc_done; return 1; }
  grep -aq '入口不在时进不去 m2' "$R/term.out" || { WHY="m2 not said: $(tr -d '\r' < "$R/term.out" | tail -n 4)"; tc_done; return 1; }
  [ -s "$R/ssh.ndjson" ] && { WHY="it ssh'd to m2 anyway: $(cat "$R/ssh.ndjson")"; tc_done; return 1; }
  tc_done; wait 2>/dev/null
  WHAT="入口不在、证书也没有：fleet shell m1 ${SECS}s 内走记住的入口端口（设备钥匙，不带证书）进 m1 的登录 shell（\$HOME，FLEET_NO_VIEW=1），先说「入口连不上：用上次记住的路线」+「输入 fleet 回看台」，不起看台；只有局域网线的 m2 直接说「入口不在时进不去 m2」，不 ssh"
}

drill_thin_first_heals() {
  CAP=12   # three «not ready» refusals 0.3 s apart, then placed and drawn (3 s warm, 8 s cold)
  local t0
  tc_rig
  touch "$R/empty.m1"
  cat > "$R/place.sh" <<PLACE
#!/bin/sh
n=\$(cat "$R/place.n" 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > "$R/place.n"
if [ \$n -le 3 ]; then
  printf 'DECLINED -\tNo machine can take a new session now — m1: not ready: creds; m2: 没有你的登录；正在更新（switched）\n'; exit 5
fi
rm -f "$R/empty.m1"; printf 'REMOTE m1 x y s1\n'
PLACE
  printf '#!/bin/sh\nprintf "active\\tL1\\n"\n' > "$R/lease.sh"
  chmod +x "$R/place.sh" "$R/lease.sh"; t0=$(now)
  ( THIN_ARGS='["--home", "m1", "s1"]' FLEET_THIN_FIRST_RETRY=0.3 FLEET_THIN_PLACE_CMD="$R/place.sh" \
      FLEET_CLIENT_LEASE_CMD="$R/lease.sh" FLEET_THIN_ACCOUNT_CMD="echo {}" \
      tc_drive fh '[["expect", "VIEW s1 ON m1", 20], ["linger", 2]]' & ) 2>/dev/null
  until_ok "$CAP" grep -aq 'VIEW s1 ON m1' "$R/term.out" \
    || { WHY="never placed and drawn: $(tail -n 4 "$R/thin.log" | tr '\t' ' ') / $(tr -d '\r' < "$R/term.out" | tail -n 3)"; tc_done; return 1; }
  SECS=$(since "$t0")
  grep -aq '没开出来' "$R/term.out" && { WHY="it told the person the first session did not open"; tc_done; return 1; }
  grep -aq '这会自己好' "$R/term.out" || { WHY="the screen never said it is waiting for the machine"; tc_done; return 1; }
  [ "$(cat "$R/place.n")" = 4 ] || { WHY="asked the hub $(cat "$R/place.n") times, not 4"; tc_done; return 1; }
  tc_done; wait 2>/dev/null
  WHAT="新人的第一个会话：入口三次说「m1: not ready: creds」（机器在起），客户端说「这会自己好，接着等」，第四次放下去，${SECS}s 画出 s1——不再两次就说没开出来"
}

drill_cli_node_no_lease() {
  CAP=10   # one lease, one place, one release; then the home's own answer
  local d t0 f out rc
  d=$(mktemp -d /tmp/cnl.XXXXXX); d=$(cd "$d" && pwd -P); printf '%s\n' "$d" >> "$WORK/tc-rigs"
  mkdir -p "$d/client/tmp" "$d/home/conf/fleets/tf" "$d/home/tmp" "$d/hbin"
  # the home: the real bin, a fleet (its conf + an adapter that records a start),
  # its hub known, no client lease — what `fleet-thin.py --run` lands on
  for f in "$BIN"/*; do ln -s "$f" "$d/hbin/"; done
  rm -f "$d/hbin/fleet-control-read.sh"
  printf '#!/bin/sh\necho "$*" >> "%s/home-started"\necho @5\n' "$d" > "$d/hbin/fleet-control-read.sh"
  chmod +x "$d/hbin/fleet-control-read.sh"
  printf 'FLEET_REPO=acme/web\n' > "$d/home/conf/fleets/tf/conf"
  cat > "$d/ssh.sh" <<EOF
#!/bin/bash
for a in "\$@"; do last=\$a; done
export HOME="$d/home" XDG_CONFIG_HOME="$d/home/.config" FLEET_CONF_DIR="$d/home/conf" TMPDIR="$d/home/tmp" \
  FLEET_CLIENT_DIR="$d/home" FLEET_HUB_URL=http://127.0.0.1:9 FLEET_CLIENT_LOG=0
unset FLEET_CLIENT_KEY_FILE FLEET_CLIENT_LEASE_CMD FLEET_HOME_PLACE_CMD
eval "\$last"
EOF
  printf '#!/bin/sh\nprintf %s\n' "'{\"argv\": [\"bash\", \"$d/ssh.sh\", \"home\"], \"host\": 2, \"route\": \"lan\"}\\n'" > "$d/argv.sh"
  # this computer's lease (the hub's answer) and the hub's place, as seams
  cat > "$d/lease.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$d/lease.log"
[ "\$1" = acquire ] || exit 0
printf 'k\n' > "\$FLEET_CLIENT_KEY_FILE"; printf 'active\tL7\tdev\t\t\n'
EOF
  cat > "$d/place.sh" <<EOF
#!/bin/bash
echo "\$*|lease=\$(cat "\$FLEET_CLIENT_DIR/client.lease" 2>/dev/null)" >> "$d/place.log"
printf 'REMOTE m2 op1 done U/f2/scratch-4\tok\n'
EOF
  t0=$(now)
  out=$(env -u FLEET_HUB_URL -u FLEET_HUB_TOKEN -u FLEET_CLIENT_DIR -u FLEET_CLIENT_KEY_FILE \
          HOME="$d/client" XDG_CONFIG_HOME="$d/client/.config" FLEET_CONF_DIR="$d/client/.config/claude-fleet" \
          TMPDIR="$d/client/tmp" FLEET_CLIENT_LOG=0 FLEET_REMOTE_BIN="$d/hbin" \
          FLEET_THIN_ARGV_CMD="sh $d/argv.sh" FLEET_THIN_LOG="$d/thin.log" \
          FLEET_CLIENT_LEASE_CMD="sh $d/lease.sh" FLEET_HOME_PLACE_CMD="bash $d/place.sh" \
          FLEET_HOME_THIN_CMD="printf '%s' \"\$1\" > '$d/want'" \
          sh "$BIN/fleet" --test-identity codex --node m2 只回复 OK 2>&1 </dev/null); rc=$?
  [ "$rc" = 0 ] || { WHY="fleet --test-identity codex --node m2 exited $rc: $out"; return 1; }
  [ "$(cat "$d/want" 2>/dev/null)" = U/f2/scratch-4 ] \
    || { WHY="the 看台 was not sent to the session on m2 (want '$(cat "$d/want" 2>/dev/null)'): $out"; return 1; }
  grep -q '^- home --agent codex --node m2 --new --body-file .*|lease=L7$' "$d/place.log" 2>/dev/null \
    || { WHY="not placed under this computer's own lease: $(cat "$d/place.log" 2>/dev/null)"; return 1; }
  grep -q '^release --lease L7$' "$d/lease.log" 2>/dev/null || { WHY="the lease was not given back: $(cat "$d/lease.log")"; return 1; }
  [ ! -e "$d/home-started" ] || { WHY="the home opened something: $(cat "$d/home-started")"; return 1; }
  # the home's own road, asked as before (an older client): a hub there, no lease
  out=$(bash "$d/ssh.sh" home "bash $d/hbin/fleet-client-place.sh - home --agent codex --node m2" 2>&1); rc=$?
  case "$out" in *连不上入口*) WHY="the lease-less home still says 连不上入口: $out"; return 1 ;; esac
  case "$rc|$out" in "4|REFUSED NO_LEASE"*) ;; *) WHY="the lease-less home answered rc $rc: $out"; return 1 ;; esac
  SECS=$(since "$t0")
  WHAT="客户端电脑 fleet --test-identity codex --node m2：本机先拿租约 L7、签名放置、开到 m2 的 U/f2/scratch-4，用完 release；家机器（有入口、没租约）被直接问时答 REFUSED NO_LEASE，不再说「连不上入口」"
}

drill_cli_home_agent_not_here() {
  CAP=10   # the home's answer, one lease, one place, one release
  local d t0 f out rc
  d=$(mktemp -d /tmp/chn.XXXXXX); d=$(cd "$d" && pwd -P); printf '%s\n' "$d" >> "$WORK/tc-rigs"
  mkdir -p "$d/client/tmp" "$d/home/conf/fleets/tf" "$d/home/tmp" "$d/hbin"
  # the home: a Codex-only pod (FLEET_EXEC_REGION=cn-codex) — the real bin, a fleet,
  # its hub known, no client lease; its adapter records a start and refuses Claude
  # the way the pod's spawner does
  for f in "$BIN"/*; do ln -s "$f" "$d/hbin/"; done
  rm -f "$d/hbin/fleet-control-read.sh"
  cat > "$d/hbin/fleet-control-read.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$d/home-started"
case "\$4" in claude) echo "dash-raw-session: this machine runs Codex only (FLEET_EXEC_REGION=cn-codex) — no Claude session starts here" >&2; exit 1 ;; esac
echo @5
EOF
  chmod +x "$d/hbin/fleet-control-read.sh"
  printf 'FLEET_REPO=acme/web\n' > "$d/home/conf/fleets/tf/conf"
  cat > "$d/ssh.sh" <<EOF
#!/bin/bash
for a in "\$@"; do last=\$a; done
export HOME="$d/home" XDG_CONFIG_HOME="$d/home/.config" FLEET_CONF_DIR="$d/home/conf" TMPDIR="$d/home/tmp" \
  FLEET_CLIENT_DIR="$d/home" FLEET_HUB_URL=http://127.0.0.1:9 FLEET_CLIENT_LOG=0 FLEET_EXEC_REGION=cn-codex
unset FLEET_CLIENT_KEY_FILE FLEET_CLIENT_LEASE_CMD FLEET_HOME_PLACE_CMD
eval "\$last"
EOF
  printf '#!/bin/sh\nprintf %s\n' "'{\"argv\": [\"bash\", \"$d/ssh.sh\", \"home\"], \"host\": 2, \"route\": \"lan\"}\\n'" > "$d/argv.sh"
  cat > "$d/lease.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$d/lease.log"
[ "\$1" = acquire ] || exit 0
printf 'k\n' > "\$FLEET_CLIENT_KEY_FILE"; printf 'active\tL8\tdev\t\t\n'
EOF
  cat > "$d/place.sh" <<EOF
#!/bin/bash
echo "\$*|lease=\$(cat "\$FLEET_CLIENT_DIR/client.lease" 2>/dev/null)" >> "$d/place.log"
printf 'REMOTE mac-b op2 done U/f9/scratch-2\tok\n'
EOF
  t0=$(now)
  out=$(env -u FLEET_HUB_URL -u FLEET_HUB_TOKEN -u FLEET_CLIENT_DIR -u FLEET_CLIENT_KEY_FILE -u FLEET_EXEC_REGION \
          HOME="$d/client" XDG_CONFIG_HOME="$d/client/.config" FLEET_CONF_DIR="$d/client/.config/claude-fleet" \
          TMPDIR="$d/client/tmp" FLEET_CLIENT_LOG=0 FLEET_REMOTE_BIN="$d/hbin" \
          FLEET_THIN_ARGV_CMD="sh $d/argv.sh" FLEET_THIN_LOG="$d/thin.log" \
          FLEET_CLIENT_LEASE_CMD="sh $d/lease.sh" FLEET_HOME_PLACE_CMD="bash $d/place.sh" \
          FLEET_HOME_THIN_CMD="printf '%s' \"\$1\" > '$d/want'" \
          sh "$BIN/fleet" --test-identity claude 只回复 OK 2>&1 </dev/null); rc=$?
  [ "$rc" = 0 ] || { WHY="fleet --test-identity claude (home = a Codex-only pod) exited $rc: $out"; return 1; }
  grep -q 'claude' "$d/home-started" 2>/dev/null && { WHY="the pod's adapter was asked to open Claude: $(cat "$d/home-started")"; return 1; }
  grep -q '^- home --agent claude --node auto --new --body-file .*|lease=L8$' "$d/place.log" 2>/dev/null \
    || { WHY="the hub was not asked to place it (--node auto, this computer's lease): $(cat "$d/place.log" 2>/dev/null) · $out"; return 1; }
  grep -q '^release --lease L8$' "$d/lease.log" 2>/dev/null || { WHY="the lease was not given back: $(cat "$d/lease.log")"; return 1; }
  [ "$(cat "$d/want" 2>/dev/null)" = U/f9/scratch-2 ] \
    || { WHY="the 看台 was not sent to the session the hub opened (want '$(cat "$d/want" 2>/dev/null)'): $out"; return 1; }
  # the pod asked directly: REFUSED NOT_HERE, before any adapter
  out=$(bash "$d/ssh.sh" home "bash $d/hbin/fleet-client-place.sh - home --agent claude" 2>&1); rc=$?
  case "$rc|$out" in "4|REFUSED NOT_HERE"*) ;; *) WHY="the pod answered rc $rc: $out"; return 1 ;; esac
  # …and a Codex start there still opens there
  out=$(bash "$d/ssh.sh" home "bash $d/hbin/fleet-client-place.sh - home --agent codex" 2>&1); rc=$?
  case "$out" in *NOT_HERE*) WHY="the pod refuses Codex too: $out"; return 1 ;; esac
  grep -q 'codex' "$d/home-started" 2>/dev/null || { WHY="a Codex start no longer reaches the pod's adapter: $out"; return 1; }
  SECS=$(since "$t0")
  WHAT="家是 Codex-only pod，客户端 fleet --test-identity claude（不带 --node）：pod 先答 REFUSED NOT_HERE（不碰 adapter），本机拿租约 L8、签名请入口按 --node auto 安排、看台落到 mac-b 的 U/f9/scratch-2，用完 release；pod 上的 Codex 照旧在 pod 开"
}

drill_thin_home_restart_new_session() {
  CAP=8   # the home's tmux back → the same session, never a new one asked for
  local t0
  tc_rig
  ( THIN_ARGS='["--home", "m1", "s1"]' FLEET_THIN_HOME_RESTART_POLL=0.3 FLEET_THIN_PLACE_CMD="sh -c 'echo asked >> $R/place.log; exit 4'" \
      tc_drive hr '[["expect", "VIEW s1 ON m1"], ["linger", 40]]' & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.hr" || { WHY="the view never came up: $(cat "$R/res.hr")"; tc_done; return 1; }
  # save · kill-server: the next three attaches find no fleet (rc 3), then restore
  echo 3 > "$R/nofleet.m1"; t0=$(now); tc_drop_view
  until_ok "$CAP" sh -c '[ "$(grep -ac "VIEW s1 ON m1" "$1/term.out")" -ge 2 ]' _ "$R" \
    || { WHY="not back on s1: $(tail -n 4 "$R/thin.log" | tr '\t' ' ')"; tc_done; return 1; }
  SECS=$(since "$t0")
  grep -aq '家机器 m1 在重启' "$R/term.out" || { WHY="the screen never said the home is restarting"; tc_done; return 1; }
  [ -s "$R/place.log" ] && { WHY="the loop asked the hub for a NEW session while the home restarted"; tc_done; return 1; }
  grep -aq '下没有 fleet\|没开出来' "$R/term.out" && { WHY="it told the person there is no fleet"; tc_done; return 1; }
  [ "$(grep -c '^m1 attach --thin .*--resume' "$R/rv.log")" -ge 4 ] || { WHY="an attach after the drop was not --resume: $(cat "$R/rv.log")"; tc_done; return 1; }
  tc_done; wait 2>/dev/null
  WHAT="家机器的 tmux 重启（save · kill-server · restore）：连着的看台连续 3 次 rc 3，屏幕说「家机器 m1 在重启，稍等」，${SECS}s 后 --resume 回到同一个 s1，没向入口要新会话"
}

drill_thin_home_login_no_fleet() {
  CAP=120; local t0 out rc tests f
  tests='TestHomeLoginIsTheOneWithALiveFleet TestHomeLoginNeverAnotherPersonsLogin'
  f="$ROOT/tokenledger/hub/api/fleet_home_login_test.go"
  for out in $tests; do
    grep -q "^func $out(" "$f" 2>/dev/null || { WHY="the hub half's test $out is not in ${f#$ROOT/}"; return 1; }
  done
  # the client half: a machine's own login wins, a no_fleet machine is no 换家
  # target, and rc 3 names the machine and the login
  grep -q 'hm\["login"\] != ent.get("login")' "$BIN/fleet-connect.py" && grep -q 'c.get("no_fleet")' "$BIN/fleet-connect.py" \
    || { WHY="fleet-connect.py no longer takes the home answer's per-machine login / skips no_fleet"; return 1; }
  grep -q 'thin_no_fleet_fmt' "$BIN/fleet-thin.py" || { WHY="the thin loop no longer says which login had no fleet"; return 1; }
  t0=$(now)
  WHAT='人的 fleet 搬到同机另一个登录（dave → carol）：入口的家答案每台机器带上有活 fleet 的那个登录（不是人的默认登录、不是别人的登录），别处有 fleet 时没有 fleet 的机器不当家、换家也不去；fleet-connect 照它进（FLEET_CONNECT_LOGIN 仍优先），看台遇到 rc 3 说「<机器> 这台机器的登录 <登录> 下没有 fleet」'
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT="${WHAT}（go test 两条）" ;;
    1) return 1 ;;
    2) WHAT="${WHAT}；Go 测试这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们" ;;
    3) WHAT="${WHAT}；没有 go：两条测试按名核对在，Go 门（tokenledger.yml）跑它们" ;;
  esac
  SECS=$(since "$t0")
}

drill_route_lan_elsewhere() {
  CAP=2   # away from home: no handshake to home's dark LAN address (FLEET_CONNECT_TIMEOUT=4)
  local sp D="$WORK/lan-elsewhere" t0 out port
  mkdir -p "$D/home/.ssh" "$D/home/.cache/claude-fleet"
  # a fake sshd for the tailnet line (loopback — always measured)
  python3 - "$D" <<'PY' &
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 0)); s.listen(8)
open(sys.argv[1] + "/port", "w").write(str(s.getsockname()[1]))
s.settimeout(30)
try:
    while True:
        c, _ = s.accept(); c.sendall(b"SSH-2.0-fake\r\n"); c.close()
except Exception:
    pass
PY
  sp=$!   # reaped below: left running it held the next drill's bare `wait` up to 30 s (T532)
  until_ok 5 test -s "$D/port" || { kill "$sp" 2>/dev/null; WHY="the fake sshd never listened"; return 1; }
  port=$(cat "$D/port")
  # home's LAN line is a TEST-NET address nothing answers (as 192.168.1.249 is from a hotspot)
  printf 'Host m1 fleet-m1 fleet-m1-lan\n  HostName 192.0.2.10\n  User me\nHost fleet-m1-tailnet\n  HostName 127.0.0.1\n  Port %s\n  User me\n' "$port" > "$D/home/.ssh/fleet-ssh-config"
  # …and it is what was picked at home a minute ago
  python3 - "$D" "$port" <<'PY'
import json, sys, time
d, port = sys.argv[1], int(sys.argv[2])
lan = {"name": "lan", "kind": "direct", "host": "192.0.2.10", "port": 22}
tl = {"name": "tailnet", "kind": "direct", "host": "127.0.0.1", "port": port}
m = {"hostname": "", "alias": "m1", "relay": False, "routes": [lan, tl], "login": "me"}
now = time.time() - 60
ent = {"at": now, "hub": "", "label": "m1", "machine": m, "login": "me", "route": lan, "routes": [lan, tl],
       "by_net": {"192.0.2.1@192.0.2.0/24": {"route": lan, "at": now}}}
json.dump({"last": "m1", "machines": {"m1": ent}}, open(d + "/home/.cache/claude-fleet/connect.json", "w"))
PY
  t0=$(now)
  out=$(env -u FLEET_HUB_URL -u FLEET_HUB_TOKEN HOME="$D/home" XDG_CACHE_HOME="$D/home/.cache" \
        XDG_CONFIG_HOME="$D/home/.config" FLEET_CONF_DIR="$D/home/.config/claude-fleet" FLEET_CLIENT_LOG=0 \
        FLEET_CONNECT_TIMEOUT=4 FLEET_CONNECT_PROBES=1 \
        FLEET_CONNECT_LOCAL_ADDRS="172.20.10.3/28,100.101.2.3/32" FLEET_CONNECT_NET_KEY="172.20.10.1@172.20.10.0/28" \
        python3 "$BIN/fleet-connect.py" m1 --print 2>"$D/err")
  SECS=$(since "$t0")
  kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
  case $out in *"-p $port 127.0.0.1"*) ;;
    *) WHY="not the tailnet line: '$out' $(head -c 300 "$D/err")"; return 1 ;; esac
  WHAT="离开家里的局域网（热点 172.20.10.0/28），记住的是家里的 lan 192.0.2.10：没对它握手，${SECS}s 选中 Tailscale"
}

# ssh-alias-first-route: stock `ssh fleet-<machine>` (an editor's remote, scp,
# git) reads ~/.ssh/fleet-ssh-config, where the hub's text binds the name to the
# machine's FIRST route — home's LAN address. Away from home that address is
# dark: ssh waits out its timeout and fails, though `fleet connect` gets in over
# the tailnet. The file as an old login left it, a hub that lists m1 (lan dark,
# tailnet up), the certificate: one route list fetched, and the SAME name is a
# stanza whose ProxyCommand (fleet-connect.py --stdio, run here for real, the
# way the real ssh resolved it) reaches the sshd — never a wait on the LAN.
drill_ssh_alias_first_route() {
  CAP=3   # the whole ProxyCommand to the sshd's banner; a dark LAN handshake alone is FLEET_CONNECT_TIMEOUT=4
  local sp hp D="$WORK/ssh-alias" t0 port hub before after pc out cf
  mkdir -p "$D/home/.ssh" "$D/home/.cache/claude-fleet" "$D/home/.config/claude-fleet"
  ssh-keygen -q -t ed25519 -N '' -f "$D/ca" && ssh-keygen -q -t ed25519 -N '' -f "$D/home/.ssh/fleet-cert" \
    && ssh-keygen -q -s "$D/ca" -I gh:me -n me -V -1m:+12h "$D/home/.ssh/fleet-cert.pub" 2>/dev/null \
    || { WHY="ssh-keygen could not make the certificate"; return 1; }
  # a fake sshd on the tailnet line (loopback — always measured) …
  python3 - "$D" <<'PY' &
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 0)); s.listen(8)
open(sys.argv[1] + "/port", "w").write(str(s.getsockname()[1]))
s.settimeout(30)
try:
    while True:
        c, _ = s.accept(); c.sendall(b"SSH-2.0-fake\r\n"); c.close()
except Exception:
    pass
PY
  sp=$!
  until_ok 5 test -s "$D/port" || { kill "$sp" 2>/dev/null; WHY="the fake sshd never listened"; return 1; }
  port=$(cat "$D/port")
  # … and a hub that answers the route list: home's LAN line (a TEST-NET address
  # nothing answers) FIRST, as the hub orders them, then the tailnet
  python3 - "$D" "$port" <<'PY' &
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
d, port = sys.argv[1], int(sys.argv[2])
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        ok = self.path == "/v1/fleet/routes"
        b = json.dumps({"hub": "", "login": "me", "machines": [{"hostname": "m1.example", "alias": "m1", "relay": False, "status": "online",
            "routes": [{"name": "lan", "host": "192.0.2.10", "prefix": 24}, {"name": "tailnet", "host": "127.0.0.1", "port": port}]}]}
                       if ok else {"error": "no"}).encode()
        self.send_response(200 if ok else 404); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
srv = HTTPServer(("127.0.0.1", 0), H)
open(d + "/hubport", "w").write(str(srv.server_port))
srv.timeout = 30
srv.serve_forever()
PY
  hp=$!
  printf '%s\n%s\n' "$sp" "$hp" >> "$WORK/cred-pids"
  until_ok 5 test -s "$D/hubport" || { kill "$sp" "$hp" 2>/dev/null; WHY="the fake hub never listened"; return 1; }
  hub="http://127.0.0.1:$(cat "$D/hubport")"
  printf 'export FLEET_HUB_URL="%s"\n' "$hub" > "$D/home/.config/claude-fleet/fleet.conf"
  cf="$D/home/.ssh/fleet-ssh-config"
  # the file as a login left it: the hub's text, the bare alias and fleet-m1 on the FIRST route
  printf '# fleet-ssh-config v1 — generated by the fleet hub; `fleet login` rewrites this file.\n\nHost m1 fleet-m1 fleet-m1-lan\n  HostName 192.0.2.10\n  User me\n\nHost fleet-m1-tailnet\n  HostName 127.0.0.1\n  Port %s\n  User me\n' "$port" > "$cf"
  # away from home: a hotspot's network, the tailnet up
  away() {
    env -u FLEET_HUB_URL -u FLEET_HUB_TOKEN HOME="$D/home" XDG_CACHE_HOME="$D/home/.cache" \
        XDG_CONFIG_HOME="$D/home/.config" FLEET_CONF_DIR="$D/home/.config/claude-fleet" FLEET_CLIENT_LOG=0 \
        FLEET_CONNECT_TIMEOUT=4 FLEET_CONNECT_PROBES=1 \
        FLEET_CONNECT_LOCAL_ADDRS="172.20.10.3/28,100.101.2.3/32" FLEET_CONNECT_NET_KEY="172.20.10.1@172.20.10.0/28" "$@"
  }
  conf_of() { away "$SSH_REAL" -G -F "$cf" "$1" 2>/dev/null | awk -v k="$2" '$1 == k { $1 = ""; sub(/^ /, ""); print; exit }'; }
  before=$(conf_of fleet-m1 hostname)
  [ "$before" = 192.0.2.10 ] || { kill "$sp" "$hp" 2>/dev/null; WHY="the rig is wrong: the old file gives fleet-m1 hostname '$before', not the LAN address"; return 1; }
  # any use that reads the route list (here `fleet connect --print`) brings the file up to date
  away python3 "$BIN/fleet-connect.py" m1 --print >/dev/null 2>"$D/err" \
    || { kill "$sp" "$hp" 2>/dev/null; WHY="fleet connect failed: $(head -c 300 "$D/err")"; return 1; }
  after=$(conf_of fleet-m1 hostname); pc=$(conf_of fleet-m1 proxycommand)
  case "$after|$pc|$(conf_of m1 proxycommand)" in
    "fleet-m1|"*"fleet-connect.py --stdio m1|"*"fleet-connect.py --stdio m1") ;;
    *) kill "$sp" "$hp" 2>/dev/null
       WHY="stock ssh still binds fleet-m1 to one address: hostname '$after' (was $before), ProxyCommand '${pc:-none}'"; return 1 ;;
  esac
  [ "$(conf_of fleet-m1-lan hostname)" = 192.0.2.10 ] \
    || { kill "$sp" "$hp" 2>/dev/null; WHY="the route's own name fleet-m1-lan lost its address"; return 1; }
  # the ProxyCommand as ssh resolved it, run: the sshd's banner, nothing else
  rm -f "$D/home/.cache/claude-fleet/connect.json"   # nothing remembered: every route is weighed
  t0=$(now)
  out=$(away sh -c "$pc" </dev/null 2>"$D/err2")
  SECS=$(since "$t0")
  kill "$sp" "$hp" 2>/dev/null; wait "$sp" "$hp" 2>/dev/null
  [ "$out" = "$(printf 'SSH-2.0-fake\r')" ] || { WHY="--stdio did not reach the sshd: stdout '$out' $(head -c 300 "$D/err2")"; return 1; }
  WHAT="离家（热点 172.20.10.0/28）：旧文件里 fleet-m1 = 第一条线 192.0.2.10（暗）；取过一次线路后同名（和裸别名）走 fleet-connect --stdio，${SECS}s 经 Tailscale 拿到 sshd 的 banner"
}

drill_thin_upload_blocks_input() {
  CAP=12
  local t0 out
  t0=$(now)
  out=$(python3 "$BIN/fleet-thin-upload-selftest.py" Pump 2>&1) || { WHY="$out"; return 1; }
  SECS=$(since "$t0")
  WHAT="慢剪贴板期间 PTY 输出和 resize 继续，Ctrl+C 只取消上传并及时恢复输入，暂停期文字回车不执行"
}


# client-pack-file-missing (issue #4826, EPIC #4823 C3): the client package
# leaves out a file a client road still runs. This tree's client, installed from
# a file:// copy of it (no hub) into a sandbox HOME: every word a client types
# offline runs with no missing-file error, the words whose scripts the package
# only serves fetch them on first use, and --check holds the package to what its
# scripts name. FLEET_CPM_SRC (another tree) is the seam that shows it red — a
# bin/fleet that knows no served file, against this manifest.
drill_client_pack_file_missing() {
  CAP=120
  local t0 src S H R M w out miss bad='' p
  t0=$(now)
  src=$(cd "${FLEET_CPM_SRC:-$BIN/..}" && pwd -P)
  S=$(mktemp -d /tmp/cpm.XXXXXX); S=$(cd "$S" && pwd -P); printf '%s\n' "$S" >> "$WORK/tc-rigs"
  M=tokenledger/hub/api/fleetclient/manifest
  mkdir -p "$S/src/$(dirname "$M")"; cp "$src/$M" "$S/src/$M"
  awk '!/^[[:space:]]*#/ && NF { print $1 }' "$S/src/$M" | while IFS= read -r p; do
    mkdir -p "$S/src/$(dirname "$p")"; cp -p "$src/$p" "$S/src/$p"
  done
  H="$S/home"; R="$H/.claude/fleet"; mkdir -p "$H"
  env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$H" LANG=C.UTF-8 TMPDIR="$S" FLEET_INSTALL_SRC="file://$S/src" \
    FLEET_INSTALL_NO_RUN=1 FLEET_INSTALL_NO_DEPS=1 FLEET_INSTALL_NO_HUB=1 FLEET_INSTALL_NO_NODE=1 FLEET_INSTALL_STATIC_TMUX=0 \
    sh "$S/src/bin/fleet-install.sh" >"$S/install.out" 2>&1 || { WHY="install: $(tail -n 2 "$S/install.out")"; return 1; }
  # the words, offline (test identity, no hub, no GitHub); a served file comes from the tree
  while IFS= read -r w; do
    # shellcheck disable=SC2086  # the word's arguments
    out=$(cd "$H" && env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$H" LANG=C.UTF-8 TERM=dumb TMPDIR="$S" \
      FLEET_CLIENT_IDENTITY=test FLEET_SERVED_FROM="file://$S/src" FLEET_STABLE_API="file://$S/no-api" \
      FLEET_CLIENT_CHECK_SECS=999999 FLEET_NOTIFY=0 "$R/bin/fleet" $w </dev/null 2>&1)
    miss=$(printf '%s\n' "$out" | grep -E "No such file|not found|can.t open|command not found|ModuleNotFoundError|unbound variable" | head -n 1)
    [ -z "$miss" ] || bad="$bad | fleet $w: $miss"
  done <<'EOF'
--help
status
update
doctor
host status
route
logout
ls --services
users --help
release stats --help
node status
config
claude --here
EOF
  for p in bin/fleet-users.py bin/fleet-hub-admin.py bin/fleet-release-stats.py; do
    [ -f "$R/$p" ] || bad="$bad | $p not fetched on first use"
  done
  [ -z "$bad" ] || { WHY="${bad# | }"; return 1; }
  # the package, held to what its scripts name (both ways)
  out=$(bash "$src/bin/fleet-client-runtime.sh" --check "$src/conf/client-runtime.list" "$src/$M" 2>&1) \
    || { WHY="fleet-client-runtime.sh --check: $(printf '%s' "$out" | head -n 3 | tr '\n' ' ')"; return 1; }
  SECS=$(since "$t0")
  WHAT="纯客户端：13 个词离线跑通、没有一处缺文件；fleet users / release stats 用到时才把 served 的脚本取来；--check 两个方向都对得上"
}

# client-update-deletes-foreign (issue #4827, EPIC #4823 C4): an installed
# client upgraded to a manifest that no longer lists two of its files. This
# tree's client from a file:// copy with two extra fleet files on its manifest
# (v1), then the tree's own manifest (v2, v3): the fleet's unchanged copy goes,
# the one the person edited and the ones they put in stay — in place (no
# version) and across whole-version switches (only the current + the one before
# kept). FLEET_CUF_SRC (another tree) is the seam that shows it red.
drill_client_update_deletes_foreign() {
  CAP=150
  local t0 src S M p v H R bad=''
  t0=$(now)
  src=$(cd "${FLEET_CUF_SRC:-$BIN/..}" && pwd -P)
  S=$(mktemp -d /tmp/cuf.XXXXXX); S=$(cd "$S" && pwd -P); printf '%s\n' "$S" >> "$WORK/tc-rigs"
  M=tokenledger/hub/api/fleetclient/manifest
  for v in v1 v2; do
    mkdir -p "$S/$v/$(dirname "$M")"; cp "$src/$M" "$S/$v/$M"
    awk '!/^[[:space:]]*#/ && NF && $2 != "served" { print $1 }' "$S/$v/$M" | while IFS= read -r p; do
      mkdir -p "$S/$v/$(dirname "$p")"; cp -p "$src/$p" "$S/$v/$p"
    done
  done
  printf '#!/bin/sh\n# fleet-gone-a.sh\n' > "$S/v1/bin/fleet-gone-a.sh"
  printf '#!/bin/sh\n# fleet-gone-b.sh\n' > "$S/v1/bin/fleet-gone-b.sh"
  printf 'bin/fleet-gone-a.sh\nbin/fleet-gone-b.sh\n' >> "$S/v1/$M"
  # cuf_install <home> <src> [version] — the install line, offline
  cuf_install() {
    env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$1" LANG=C.UTF-8 TMPDIR="$S" FLEET_INSTALL_SRC="file://$S/$2" \
      ${3:+FLEET_INSTALL_VERSION="$3"} FLEET_INSTALL_NO_RUN=1 FLEET_INSTALL_NO_DEPS=1 FLEET_INSTALL_NO_HUB=1 \
      FLEET_INSTALL_NO_NODE=1 FLEET_INSTALL_STATIC_TMUX=0 \
      sh "$S/$2/bin/fleet-install.sh" >>"$S/install.out" 2>&1
  }
  # cuf_person <root> — what a person does to an installed client
  cuf_person() {
    printf '#!/bin/sh\necho mine\n' > "$1/bin/my-tool.sh"
    printf 'MINE=1\n' > "$1/conf/my.conf"
    printf '# edited by hand\n' >> "$1/bin/fleet-gone-b.sh"
  }
  # cuf_check <root> <leg>
  cuf_check() {
    [ -f "$1/bin/fleet" ] || bad="$bad | $2: bin/fleet missing"
    [ ! -e "$1/bin/fleet-gone-a.sh" ] || bad="$bad | $2: the fleet's unchanged bin/fleet-gone-a.sh left behind"
    for p in bin/my-tool.sh conf/my.conf; do [ -f "$1/$p" ] || bad="$bad | $2: the person's $p deleted"; done
    grep -q 'edited by hand' "$1/bin/fleet-gone-b.sh" 2>/dev/null || bad="$bad | $2: the person's edit of bin/fleet-gone-b.sh deleted"
  }
  # in place: no version named → file by file in the one directory
  H="$S/h1"; R="$H/.claude/fleet"; mkdir -p "$H"
  cuf_install "$H" v1 || { WHY="install v1: $(tail -n 2 "$S/install.out")"; return 1; }
  cuf_person "$R"
  cuf_install "$H" v2 || { WHY="install v2: $(tail -n 2 "$S/install.out")"; return 1; }
  cuf_check "$R" 'in place'
  # whole versions: v1 → v2 → v3, the person's files carried each time
  H="$S/h2"; R="$H/.claude/fleet"; mkdir -p "$H"
  cuf_install "$H" v1 1111111111111111111111111111111111111111 || { WHY="install v1 (versioned): $(tail -n 2 "$S/install.out")"; return 1; }
  cuf_person "$R"
  cuf_install "$H" v2 2222222222222222222222222222222222222222 || { WHY="install v2 (versioned): $(tail -n 2 "$S/install.out")"; return 1; }
  [ -L "$R" ] || bad="$bad | versioned: $R is not a link after the switch"
  cuf_check "$R" 'versioned v2'
  cuf_install "$H" v2 3333333333333333333333333333333333333333 || { WHY="install v3 (versioned): $(tail -n 2 "$S/install.out")"; return 1; }
  cuf_check "$R" 'versioned v3'
  v=$(find "$R.versions" -mindepth 1 -maxdepth 1 -type d ! -name '.*' | wc -l | tr -d ' ')
  [ "$v" -le 2 ] || bad="$bad | versioned: $v version dirs kept (the current + the one before = 2)"
  [ -z "$bad" ] || { WHY="${bad# | }"; return 1; }
  SECS=$(since "$t0")
  WHAT="升级到少了两个文件的清单：fleet 原样的那个删了，人改过的、自己放的留着；整版切换两次也带着，版本目录只留当前 + 上一版"
}

drill_client_stays_old() {
  CAP=6   # staged, the person idle 1 s → the new version on the same view
  local t0 v steps i n
  tc_rig
  # the update's two halves (seams): poll says a new client is staged while
  # $R/new.ready is there; start switches to it (rc 3) and takes the mark away
  printf '#!/bin/sh\n[ -e "%s/new.ready" ] && exit 10\nexit 0\n' "$R" > "$R/poll.sh"
  printf '#!/bin/sh\nif [ -e "%s/new.ready" ]; then rm -f "%s/new.ready"; echo x >> "%s/switched"; exit 3; fi\nexit 0\n' "$R" "$R" "$R" > "$R/update.sh"
  chmod +x "$R/poll.sh" "$R/update.sh"
  # the person typing for 4 s (a key every 0.25 s), then idle for a long while
  steps='[["expect", "VIEW s1 ON m1"], ["await", "'"$R"'/new.ready", 15]'
  for i in $(seq 1 16); do steps="$steps"', ["send", "k"], ["linger", 0.25]'; done
  steps="$steps"', ["send", "\n"], ["linger", 40]]'
  ( THIN_ARGS='["--home", "m1", "s1"]' \
    THIN_ENV='{"FLEET_THIN_UPDATE_CMD": "'"$R"'/update.sh", "FLEET_THIN_POLL_CMD": "'"$R"'/poll.sh", "FLEET_THIN_POLL_SECS": "0.5", "FLEET_THIN_UPDATE_IDLE": "1"}' \
    tc_drive so "$steps" & ) 2>/dev/null
  until_ok 10 grep -q 'True' "$R/res.so" || { WHY="the view never came up: $(cat "$R/res.so")"; tc_done; return 1; }
  v=$(sed -n '1s/.*--view \([^ ]*\).*/\1/p' "$R/rv.log")
  # a release lands while the 看台 is up and the person is typing
  touch "$R/new.ready"; sleep 3.5
  [ ! -e "$R/switched" ] || { WHY="the client switched while the person was typing: $(tr '\t' ' ' < "$R/thin.log")"; tc_done; return 1; }
  t0=$(now)
  until_ok "$CAP" test -e "$R/switched" \
    || { WHY="a client staged while connected never took over (the 看台 stays on the old version until it is closed): $(tr '\t' ' ' < "$R/thin.log")"; tc_done; return 1; }
  until_ok "$CAP" sh -c '[ "$(grep -ac "VIEW s1 ON m1" "$1/term.out")" -ge 2 ]' _ "$R" \
    || { WHY="switched, but the view did not come back: $(tail -n 2 "$R/rv.log")"; tc_done; return 1; }
  SECS=$(since "$t0")
  n=$(sed -n 2p "$R/rv.log")
  case $n in "m1 attach --thin --view $v --resume "*) ;;
    *) WHY="after the switch the loop went to another view: '$n' (was m1 --view $v)"; tc_done; return 1 ;; esac
  grep -aq '	exec	' "$R/thin.log" || { WHY="no exec in thin.log: $(tr '\t' ' ' < "$R/thin.log")"; tc_done; return 1; }
  # the next release: the new process takes it too (not once per terminal)
  touch "$R/new.ready"
  until_ok "$CAP" sh -c '[ "$(grep -c . "$1/switched")" -ge 2 ] && [ "$(grep -ac "VIEW s1 ON m1" "$1/term.out")" -ge 3 ]' _ "$R" \
    || { WHY="the second release never took over (switched $(grep -c . "$R/switched")×): $(tr '\t' ' ' < "$R/thin.log")"; tc_done; return 1; }
  tc_done; wait 2>/dev/null
  WHAT="看台连着时取好了新版：人在打字不动；空闲 1 s 后 ${SECS}s 内断线、exec 新版、回到 m1 同一个看台（--resume）的 s1；下一版同样接上"
}

tc_cleanup() {
  local r
  if [ -f "$WORK/tc-rigs" ]; then
    while read -r r; do pkill -9 -f "$r/" 2>/dev/null; "$RT" -S "$r/s/home" kill-server 2>/dev/null
      [ -n "${BREAK_KEEP:-}" ] || rm -rf "$r"; done < "$WORK/tc-rigs"
  fi
  cleanup
}
trap tc_cleanup EXIT
cred_run_drills "$0"
