#!/bin/bash
# selftest-parts: 3 BREAK_PART
# fleet-break-it-thin-selftest.sh — docs/dev/BREAK-IT.md rows thin-* (issue #3005,
# EPIC #2999 C8): a thin client has no loop of its own, so its home machine keeps
# its lease and writes to its 看台's terminal itself. Its own file, like the
# peerlink drills, on the cred runner (BREAK_CRED_LIB=1);
# bin/fleet-break-it-selftest.sh's lockstep lint reads the drill_* names here too.
#
#   thin-notify-two-views  bin/fleet_thin_lease.py (beat · holder · notify): two
#                          看台 on one home machine; the person moves to the other
#   thin-open-no-loop      bin/fleet-open.sh with a thin lease: no hub action, no
#                          spool — OSC 7502 open with the 看台's token on its own
#                          terminal (issue #3538: the escape reached no one)
#   thin-cur-other-devpts  bin/fleet-remote-view.sh `cur` (issue #5785): the hook's
#                          `#{client_tty}` names a PANE's pty (a user pod: the hook in
#                          the fleet container, the client in the sshd container) —
#                          with the attach's FIFO the line goes there, never to a tty;
#                          without one nothing is written, and the row still moves on
#   view-far-new-unlisted  bin/fleet_view.py go_far / go_new_road: a session the
#                          hub just opened on another machine, not in the hub's
#                          rows here yet — dialled once the row comes (or at once
#                          by its fleet UUID, or by ⌘N's REMOTE machine), never
#                          「? is not connected yet」 on the home's shell
#   view-new-agent-not-here  bin/fleet_agent_allow.py / fleet-quick-dispatch.py on
#                          a Codex-only pod: Claude is offered in ⌘P's 新会话, not
#                          greyed by the hub's verdict for this machine
#   open-via-home-lost     bin/fleet-open.sh (issue #3538): the person watches this
#                          machine's session through ANOTHER machine's 看台 (经 mac-d);
#                          the open goes to that home (--from-peer, FLEET_OPEN_RELAY_CMD
#                          standing in for the peer link), whose 看台's loop gets the
#                          home's port and answers — `opened`, never a silent escape
#   view-popup-wide-bleed  a session streaming wrapped CJK behind the ⌘P list
#                          (issue #3058): the 看台's popup binds say --freeze, and
#                          through the real dash-popup.sh not one of the pane's wide
#                          glyphs reaches the terminal while the popup is up; the
#                          same over another machine's session (issue #3085): a peer
#                          window whose pane is a nested tmux, on a home server whose
#                          fleet-view an older release built (bare display-popup):
#                          attach's view-keys --if-stale rebuilds it
#   view-popup-window-moves  the panel open on a phone (45 columns, the message row
#                          opening and folding — T701's status 2 ↔ on) or a 140-column
#                          terminal, and the 看台's window changes under it (T741): a
#                          select-window (the ⚡ job's go), then the window behind
#                          closed — bin/fleet-popup-lib.sh's freeze follows the client,
#                          not one wide glyph of the new window reaches the terminal;
#                          the node conf keeps DECSLRM margins off (#2362, lost in #4423)
#   view-popup-top-edge    the 看台's two status lines where rv_thin_dress puts them, ⌘P
#                          open, whole repaints (set-option): the pane behind never
#                          draws over the frame's top edge (tmux 3.7c, task NFVN)
#   notice-test-into-real-book  bin/fleet_notice.py's refused() (T741): a selftest whose
#                          FLEET_CONF_DIR is the person's (run-selftests.sh's
#                          FLEET_NOTICE_FORBID), and a drill run against the live install
#                          with a fake hub (T672's https://127.0.0.1:9), each through
#                          fleet_ui_fail — dash-raw-session.sh's refusal road
#   test-into-real-exit-log  bin/fleet_notice.py test_why() + `guard` (T909): a selftest
#                          run BY HAND (no FLEET_NOTICE_FORBID) — a selftest file up its
#                          process chain, or a pane of a -S tmux server in a temp dir —
#                          aiming at the login's real conf dir writes no notice, and
#                          fleet-session-wrap.sh's session-exit.log / start-fail.log
#                          lines go through `book_ok` (the same guard)
#   view-far-reaped        bin/fleet_view.py hub_fresh + bin/fleet-hub-sessions.sh
#                          (issue #3079): a worker reaped on another machine while
#                          this one's copy of the hub's list had stopped
#   notice-flash-gone      bin/fleet_notice.py (T675, T701, NFVN): ⌘N's refusal opens the
#                          message row of the 看台 that pressed it, stays its hold
#                          (keys clear nothing) then folds by itself, recorded for ⌘P's
#                          ✦ 消息; seen, it folds at once
#   inbox-orphan-unreachable  bin/fleet_notice.py (T701): a result nobody took, here
#                          and on another machine — every 看台's message row, both in
#                          ⌘P's 消息, the top line no longer counting what ⌘P lacks
#   view-first-frame-hub-slow  bin/fleet_view.py popup (issue #3311): hub_ok stale,
#                          no loop, a hub that takes 6 s — ⌘P's first frame drawn
#                          from the cache at once, the hub asked behind it
#
# One isolated tmux server (-S under a short /tmp dir), the person's terminals
# python ptys that answer DA / XTVERSION as iTerm2 and record every byte, the hub a
# seam (FLEET_THIN_LEASE_CMD) keeping leases in a file. tmux absent → SKIP.
# shellcheck disable=SC2034  # CAP / SECS / WHY / WHAT are read by the sourced runner
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
RT=$(PATH=$(printf '%s' "$PATH" | tr ':' '\n' | grep -v tmux-shim | paste -sd: -) command -v tmux) \
  || { printf 'fleet-break-it-thin: tmux absent — SKIP\n'; exit 0; }
# shellcheck source=fleet-break-it-cred-selftest.sh
BREAK_CRED_LIB=1 . "$BIN/fleet-break-it-cred-selftest.sh"
unset TMUX TMUX_PANE

# th_box <name> — a home machine: fleet `fl`, 看台 a and b each with a terminal
# attached, their registry rows, the fake hub (PRIMARY names the primary lease).
th_box() {
  B=$(mktemp -d /tmp/thb.XXXXXX); printf '%s\n' "$B" >> "$WORK/thin-boxes"
  mkdir -p "$B/s" "$B/bin" "$B/conf/remote-views"
  cat > "$B/bin/tmux" <<EOS
#!/bin/bash
if [ "\${1:-}" = -L ]; then l=\$2; shift 2; exec "$RT" -S "$B/s/\$l" "\$@"; fi
exec "$RT" "\$@"
EOS
  chmod +x "$B/bin/tmux"
  export FLEET_THIN_TMUX="$B/bin/tmux" FLEET_CONF_DIR="$B/conf" FLEET_NOTIFY_LOG="$B/notify.ndjson" \
    FLEET_STATUS_G="$B/t/.claude-dash/global" \
    FLEET_THIN_LEASE_CMD="python3 $B/hub.py $B"
  TT() { "$RT" -S "$B/s/fl" "$@"; }
  TT -f /dev/null new-session -d -s fl -x 100 -y 30 'exec sleep 600'
  TT set -g status off
  cat > "$B/hub.py" <<'PY'
import json, os, sys
w = sys.argv[1]; req = json.load(sys.stdin)
open(os.path.join(w, "hub.log"), "a").write(json.dumps(req, sort_keys=True) + "\n")
if req.get("action") == "release":
    print(json.dumps({"state": "released"})); sys.exit(0)
lid = req.get("lease") or "L-" + req.get("device", "?")
pf = os.path.join(w, "PRIMARY")
print(json.dumps({"state": "active", "lease": {"id": lid}, "primary": open(pf).read().strip() if os.path.exists(pf) else lid}))
PY
  cat > "$B/term_pty.py" <<'PY'
import os, pty, select, sys, time
tmux, sock, sess, name, work = sys.argv[1:6]
pid, fd = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm-256color"
    os.execvp(tmux, [tmux, "-S", sock, "attach", "-t", sess])
out = open(os.path.join(work, "out-" + name), "ab", buffering=0)
ctl, seen, end = os.path.join(work, "ctl-" + name), b"", time.time() + 60
while time.time() < end:
    r, _, _ = select.select([fd], [], [], 0.05)
    if r:
        try:
            d = os.read(fd, 65536)
        except OSError:
            break
        if not d:
            break
        out.write(d); seen += d
        if b"\x1b[>q" in seen:
            os.write(fd, b"\x1b[?62;22c\x1b[>0;95;0c\x1bP>|iTerm2 3.6.1\x1b\\"); seen = b""
        seen = seen[-8:]
    if os.path.exists(ctl):
        data = open(ctl, "rb").read(); os.unlink(ctl); os.write(fd, data)
os.kill(pid, 9)
PY
  local v t
  for v in a b; do
    TT new-session -d -t fl -s "fl@view-$v"; TT set -t "fl@view-$v" @view_thin "$v"
    python3 "$B/term_pty.py" "$RT" "$B/s/fl" "fl@view-$v" "$v" "$B" & printf '%s\n' "$!" >> "$WORK/cred-pids"
    eval "PID_$v=$!"
  done
  until_ok 5 sh -c '[ "$("$1" -S "$2" list-clients | wc -l | tr -d " ")" -ge 2 ]' _ "$RT" "$B/s/fl" || return 1
  sleep 0.5
  for v in a b; do
    t=$(TT list-clients -F '#{client_session} #{client_tty}' | awk -v s="fl@view-$v" '$1 == s { print $2 }')
    printf '%s\tfl\tthin\t%s\t%s\tcur=\troute=-\tdevice=%s\ttoken=t\tfuid=u\tnode=home\n' "$t" "$(date +%s)" \
      "$(eval "printf %s \$PID_$v")" "$(printf '{"device":"dev-%s","terminal":"iTerm2 3.6.1"}' "$v" | base64 | tr -d '\n')" \
      > "$B/conf/remote-views/$v"
  done
}
th_done() { unset FLEET_NOTICE_STICKY_SECS; "$RT" -S "$B/s/fl" kill-server 2>/dev/null; }
osc9_in() { grep -aq $'\033]9;' "$B/out-$1"; }

drill_thin_notify_two_views() {
  CAP=4   # the person's input → the next beat moves the primary → the next notification there
  local t0
  th_box || { WHY="the two 看台 terminals did not attach"; th_done; return 1; }
  printf 'L-dev-a\n' > "$B/PRIMARY"
  python3 "$BIN/fleet_thin_lease.py" beat
  : > "$B/out-a"; : > "$B/out-b"
  python3 "$BIN/fleet_thin_lease.py" notify --title '#1 在问你' --body x --jump wid:u/f --log-key k1 --log-state ask
  until_ok 3 osc9_in a || { WHY="the primary's 看台 (a) got no OSC 9"; th_done; return 1; }
  osc9_in b && { WHY="both 看台 were notified (one person, two copies)"; th_done; return 1; }
  # the person picks up the other device and types: the hub's primary is now b
  # tmux client_activity is whole seconds. Cross the last beat's second so
  # this input is newer even on a fast runner; setup time is outside CAP.
  sleep 1.1
  printf 'L-dev-b\n' > "$B/PRIMARY"; printf 'x' > "$B/ctl-b"; t0=$(now)
  sleep 0.3
  python3 "$BIN/fleet_thin_lease.py" beat
  : > "$B/out-a"; : > "$B/out-b"
  python3 "$BIN/fleet_thin_lease.py" notify --title '#2 在问你' --body y --jump wid:u/f --log-key k2 --log-state ask
  until_ok 3 osc9_in b || { WHY="after the person moved, b got no OSC 9: $(tail -n 1 "$B/notify.ndjson")"; th_done; return 1; }
  SECS=$(since "$t0")
  osc9_in a && { WHY="a still notified after the person moved to b"; th_done; return 1; }
  printf 'L-elsewhere\n' > "$B/PRIMARY"; FLEET_THIN_LEASE_RENEW=0 python3 "$BIN/fleet_thin_lease.py" beat
  : > "$B/out-a"; : > "$B/out-b"
  python3 "$BIN/fleet_thin_lease.py" notify --title '#3' --body z --jump wid:u/f --log-key k3 --log-state ask
  sleep 0.8
  { osc9_in a || osc9_in b; } && { WHY="a notification went out while no 看台 here holds the lease"; th_done; return 1; }
  th_done
  WHAT="两个看台只对租约主那个写 OSC 9；人拿起 b 打字，下一拍主换到 b，下一条只到 b；租约在别处时一条不发"
}

drill_thin_open_no_loop() {
  CAP=4
  local t0 r p0 d
  th_box || { WHY="the two 看台 terminals did not attach"; th_done; return 1; }
  printf '#!/bin/sh\necho %s\n' "'{\"state\":\"active\",\"source\":\"hub\",\"via\":\"thin\"}'" > "$B/where.sh"
  printf '#!/bin/sh\necho called >> "%s/actions.called"; echo "{\\"state\\":\\"queued\\"}"\n' "$B" > "$B/actions.sh"
  chmod +x "$B/where.sh" "$B/actions.sh"
  printf 'z' > "$B/ctl-a"; sleep 0.4; : > "$B/out-a"
  p0=$("$RT" -S "$B/s/fl" list-panes -t fl -F '#{pane_id}' | head -n 1); t0=$(now)
  r=$(env TMUX="$B/s/fl,0,0" TMUX_PANE="$p0" PATH="$B/bin:$PATH" FLEET_OPEN_WHERE_CMD="$B/where.sh" \
        FLEET_OPEN_ACTIONS_BIN="$B/actions.sh" FLEET_OPEN_SECRET_FILE="$B/open.secret" FLEET_OPEN_URL_BIN=/usr/bin/false \
        FLEET_OPEN_ACK_WAIT=1 bash "$BIN/fleet-open.sh" https://example.com/p 2>"$B/open.err")
  until_ok 3 grep -aq $'\033]7502;open;token=t;j=' "$B/out-a" \
    || { WHY="no OSC 7502 open on 看台 a's terminal ($r: $(cat "$B/open.err"))"; th_done; return 1; }
  [ "$r" = unconfirmed ] || { WHY="no loop answered, yet fleet-open said '$r'"; th_done; return 1; }
  SECS=$(since "$t0")
  [ -f "$B/actions.called" ] && { WHY="the page went to the hub's action queue (nobody polls it for a thin client)"; th_done; return 1; }
  # a spool request: <view>.d/<epoch>-<pid>.json (C2 keeps the 看台's history in that dir too)
  for d in "$B"/conf/remote-views/*.d/[0-9]*-[0-9]*.json; do [ -f "$d" ] && { WHY="a spool nobody reads was made"; th_done; return 1; }; done
  th_done
  WHAT="租约 via=thin：fleet open 不进入口的动作队列、不建 spool，OSC 7502 open 带看台令牌直接到它的终端；没回执报 ${r}"
}

drill_thin_cur_other_devpts() {
  CAP=3
  local t0 pt pp
  th_box || { WHY="the two 看台 terminals did not attach"; th_done; return 1; }
  read -r pt pp <<EOF
$(TT list-panes -t fl -F '#{pane_tty} #{pane_pid}' | head -n 1)
EOF
  TT pipe-pane -O -t fl "cat >> '$B/pane.out'"
  # what the fleet container sees: the client's tty + pid name that pane
  mkdir -p "$B/shim"
  cat > "$B/shim/tmux" <<EOS
#!/bin/bash
out=\$("$RT" "\$@"); rc=\$?
case "\$*" in *list-clients*'#{client_tty} #{client_pid}'*) [ -z "\$out" ] || out="$pt $pp" ;; esac
[ -z "\$out" ] || printf '%s\n' "\$out"
exit \$rc
EOS
  chmod +x "$B/shim/tmux"
  : > "$B/out-a"
  # an attach with no FIFO: nothing is written anywhere, the row moves on
  PATH="$B/shim:$PATH" bash "$BIN/fleet-remote-view.sh" cur "$B/conf/remote-views" "$B/s/fl" fl@view-a
  grep -q 'upload_gen=' "$B/conf/remote-views/a" || { WHY="no FIFO: the row did not move on (an old selection would still take an upload)"; th_done; return 1; }
  # the attach's relay: a reader on the FIFO beside the row (its own container)
  mkfifo -m 600 "$B/conf/remote-views/.osc-a"
  ( exec 3<>"$B/conf/remote-views/.osc-a"; IFS= read -r -t 4 l <&3 && printf '%s' "$l" > "$B/relay.got" ) </dev/null >/dev/null 2>&1 &
  t0=$(now)
  PATH="$B/shim:$PATH" bash "$BIN/fleet-remote-view.sh" cur "$B/conf/remote-views" "$B/s/fl" fl@view-a
  until_ok 3 grep -aq $'\033]7502;cur;token=t;' "$B/relay.got" \
    || { WHY="the FIFO's reader got no OSC 7502 cur"; th_done; return 1; }
  SECS=$(since "$t0")
  sleep 0.3
  grep -aq '7502' "$B/pane.out" 2>/dev/null && { WHY="a token went into the pane whose pty client_tty named"; th_done; return 1; }
  grep -aq '7502;cur' "$B/out-a" && { WHY="the hook wrote a tty itself"; th_done; return 1; }
  th_done
  WHAT="client_tty 指向窗格的 pty（pod 两个容器）：有 FIFO 时 cur 交给 attach 一侧，没有时什么都不写；窗格里没有 token，登记行照样换代"
}

drill_open_via_home_lost() {
  CAP=6   # the open → relayed to the home → its 看台's loop → the receipt back
  local t0 r p0 lp
  th_box || { WHY="the two 看台 terminals did not attach"; th_done; return 1; }
  printf '#!/bin/sh\necho %s\n' "'{\"state\":\"active\",\"source\":\"hub\",\"via\":\"thin\"}'" > "$B/where.sh"
  # the session's machine: its only 看台 is the home's far one (b-via-home), b's tty
  mkdir -p "$B/sess/remote-views"
  sed 's/node=home/node=sessbox/' "$B/conf/remote-views/b" > "$B/sess/remote-views/b-via-home"
  # the peer link: run the home's fleet-open here, as the home (its conf, its 看台s)
  cat > "$B/relay.sh" <<EOS
#!/bin/sh
printf '%s\n' "\$*" > "$B/relay.argv"
shift
exec env FLEET_CONF_DIR="$B/conf" FLEET_OPEN_FWD_CMD="$B/fwd.sh" "\$@"
EOS
  printf '#!/bin/sh\necho 4242\n' > "$B/fwd.sh"   # the home's link to the session's machine: -L 4242 → 8765
  chmod +x "$B/where.sh" "$B/relay.sh" "$B/fwd.sh"
  # b is the client the person is at: its activity a second newer than a's
  sleep 1.1; printf 'z' > "$B/ctl-b"; sleep 0.4; : > "$B/out-a"; : > "$B/out-b"
  # the person's loop on b's line: read the 7502, answer the receipt on the home
  ( for _ in $(seq 1 50); do grep -aq $'\033]7502;open;' "$B/out-b" && break; sleep 0.1; done
    id=$(python3 -c 'import base64,json,re,sys
m = re.search(rb"\x1b\]7502;open;token=t;j=([A-Za-z0-9+/=]+)\x07", open(sys.argv[1],"rb").read())
d = json.loads(base64.b64decode(m.group(1))); print(d["id"] if d.get("rport") == 4242 else "")' "$B/out-b" 2>/dev/null)
    [ -z "$id" ] || FLEET_CONF_DIR="$B/conf" bash "$BIN/fleet-open.sh" --ack "$id" ok ) &
  lp=$!
  p0=$("$RT" -S "$B/s/fl" list-panes -t fl -F '#{pane_id}' | head -n 1); t0=$(now)
  r=$(env TMUX="$B/s/fl,0,0" TMUX_PANE="$p0" PATH="$B/bin:$PATH" FLEET_CONF_DIR="$B/sess" FLEET_OPEN_WHERE_CMD="$B/where.sh" \
        FLEET_OPEN_RELAY_CMD="$B/relay.sh" FLEET_REMOTE_BIN="$BIN" FLEET_OPEN_SECRET_FILE="$B/open.secret" \
        FLEET_OPEN_URL_BIN=/usr/bin/false FLEET_OPEN_ACK_WAIT=4 bash "$BIN/fleet-open.sh" ':8765/d/x/' 2>"$B/open.err")
  SECS=$(since "$t0")
  wait "$lp" 2>/dev/null
  [ "$r" = opened ] || { WHY="fleet-open said '$r', not opened ($(tr '\n' ' ' < "$B/open.err"))"; th_done; return 1; }
  case "$(cat "$B/relay.argv" 2>/dev/null)" in *"--from-peer sessbox:"*" -- http://127.0.0.1:8765/d/x/") ;;
    *) WHY="the home was not asked with --from-peer + the loopback URL: $(cat "$B/relay.argv" 2>/dev/null)"; th_done; return 1 ;; esac
  grep -aq $'\033]1337;Custom=' "$B/out-b" && { WHY="an iTerm2 escape went out on the side (the silent road)"; th_done; return 1; }
  th_done
  WHAT="经别的机器的看台看会话时，open 交给那台家（--from-peer），家把会话机器的回环端口转成自己的 4242 交给看台的循环，回执回来：${r}"
}

# view-popup-idle-redraw (issue #4410): an idle frozen popup must not scroll and
# redraw its whole frame every second. Real terminal output, not a screenshot.
drill_view_popup_idle_redraw() {
  CAP=30
  local t0 out
  t0=$(now)
  out=$(python3 "$BIN/fleet-popup-redraw-selftest.py" --idle 2>&1) || { WHY="$out"; return 1; }
  SECS=$(since "$t0")
  WHAT="真实 tmux 弹窗开着、背后持续中英输出：静止 2.25 秒整框重画 0 次、框线单元格不变；关闭后后台显示恢复"
}

# view-popup-wide-bleed — tmux 3.7c draws a wide character a pane writes under a
# popup through the wrong cells (issue #3058), so wrapped CJK behind the ⌘P list
# lands on its frame and rows: the pane behind must write NOTHING while the popup is
# up. Two legs, one real terminal each (popup_bleed_leg near|far):
# · near: this machine's session streams CJK; every 看台 popup bind names --freeze;
# · far (issue #3085): ⌘P over another machine's session — the 看台's window onto it
#   is a pane running that machine's tmux (fleet-peerlink.py pane → ssh → its bare
#   `-via-` 看台), and the home's fleet-view was built by an older release (⌘P a
#   bare display-popup) that nothing rebuilt: the conf re-source watched
#   fleet-quickopen.py, #3058 changed fleet_view.py. attach --thin's
#   `view-keys --if-stale` must rebuild a table another version built.
popup_bleed_leg() {
  local t0 pane binds n0 n1 b k who=${1}
  B=$(mktemp -d /tmp/thb.XXXXXX); printf '%s\n' "$B" >> "$WORK/thin-boxes"
  mkdir -p "$B/s" "$B/bin"
  printf '#!/bin/bash\nexec "%s" -S "%s/s/fl" "$@"\n' "$RT" "$B" > "$B/bin/tmux"; chmod +x "$B/bin/tmux"
  # 龘 is the glyph to count: wrapped lines, a wide char straddling every line end
  cat > "$B/cjk.sh" <<'EOS'
#!/bin/bash
s=$(printf '龘%.0s' $(seq 66)); n=0
while :; do printf '\033[H'; for r in $(seq 0 27); do printf '%*s%s' $(( (r + n) % 4 )) '' "$s"; [ $r -lt 27 ] && printf '\r\n'; done; n=$((n+1)); sleep 0.1; done
EOS
  chmod +x "$B/cjk.sh"
  TT() { "$RT" -S "$B/s/fl" "$@"; }
  if [ "$who" = far ]; then
    # the far machine: its own server, bare; home: the 看台's peer window onto it
    "$RT" -S "$B/s/far" -f /dev/null new-session -d -s far -x 120 -y 30 "$B/cjk.sh"
    "$RT" -S "$B/s/far" set -g status off
    TT -f /dev/null new-session -d -s fl -x 120 -y 30 "env -u TMUX '$RT' -u -S '$B/s/far' attach -t far"
    TT set -g status off \; set -w @fleet_role panel \; set -w @peer far@me \; set -w @peer_node far
  else
    TT -f /dev/null new-session -d -s fl -x 120 -y 30 "$B/cjk.sh"
    TT set -g status off
  fi
  cat > "$B/term.py" <<'PY'
import os, pty, select, sys, time, fcntl, termios, struct
tmux, sock, out = sys.argv[1:4]
pid, fd = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm-256color"; os.environ["LANG"] = "en_US.UTF-8"
    os.execvp(tmux, [tmux, "-u", "-S", sock, "attach", "-t", "fl"])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 120, 0, 0))
o, end = open(out, "ab", buffering=0), time.time() + 40
while time.time() < end:
    if select.select([fd], [], [], 0.05)[0]:
        try:
            d = os.read(fd, 65536)
        except OSError:
            break
        if not d:
            break
        o.write(d)
os.kill(pid, 9)
PY
  python3 "$B/term.py" "$RT" "$B/s/fl" "$B/out" & printf '%s\n' "$!" >> "$WORK/cred-pids"
  until_ok 5 sh -c '[ -n "$("$1" -S "$2" list-clients -F x)" ]' _ "$RT" "$B/s/fl" || { WHY="$who: the terminal did not attach"; return 1; }
  until_ok 5 grep -aq '龘' "$B/out" || { WHY="$who: the session's CJK never reached the terminal"; return 1; }
  # the 看台's own key tables, built here
  env TMUX="$B/s/fl,0,0" PATH="$B/bin:$PATH" python3 "$BIN/fleet-quickopen.py" view-keys >/dev/null 2>&1
  binds=$(TT list-keys -T fleet-view 2>/dev/null | grep 'dash-popup.sh')
  [ -n "$binds" ] || { WHY="$who: view-keys built no popup bind in fleet-view"; return 1; }
  if [ "$who" = far ]; then
    # the table an older release left: every popup bind the pre-#3044 bare one, then
    # what attach --thin runs on every attach (fleet-remote-view.sh rv_thin_dress)
    for k in $(printf '%s\n' "$binds" | awk '{ print $4 }'); do
      TT bind-key -T fleet-view "$k" run-shell -b "tmux display-popup -c '#{client_name}' -E 'sleep 1'"
    done
    TT set -gu @fleet_view_keys_sig
    env TMUX="$B/s/fl,0,0" PATH="$B/bin:$PATH" python3 "$BIN/fleet-quickopen.py" view-keys --if-stale >/dev/null 2>&1
    b=$(TT list-keys -T fleet-view 2>/dev/null | grep 'display-popup' | grep -v 'dash-popup.sh' | head -n 1)
    [ -z "$b" ] || { WHY="far: attach's view-keys --if-stale left another release's popup bind (no --freeze): $b"; return 1; }
  fi
  b=$(TT list-keys -T fleet-view 2>/dev/null | grep 'dash-popup.sh' | grep -v -e '--freeze' | head -n 1)
  [ -z "$b" ] || { WHY="$who: a 看台 popup bind without --freeze: $b"; return 1; }
  pane=$(TT list-panes -t fl -F '#{pane_id}')
  t0=$(now)
  ( env TMUX="$B/s/fl,0,0" PATH="$B/bin:$PATH" bash "$BIN/dash-popup.sh" --client "$(TT list-clients -F '#{client_name}' | head -n 1)" \
      --no-inline --freeze -w 90% -h 80% -- sleep 3 >/dev/null 2>&1 & )
  until_ok "$CAP" grep -aq '╭' "$B/out" || { WHY="$who: the popup never drew its frame"; return 1; }
  SECS=$(python3 -c 'import sys; print(max(float(sys.argv[1]), float(sys.argv[2])))' "${SECS:-0}" "$(since "$t0")")
  [ "$(TT display -p -t "$pane" '#{pane_in_mode}')" = 1 ] || { WHY="$who: the pane behind is not held while the popup is up"; return 1; }
  sleep 0.4; n0=$(grep -ao '龘' "$B/out" | wc -l); sleep 1.5; n1=$(grep -ao '龘' "$B/out" | wc -l)
  [ "$n1" = "$n0" ] || { WHY="$who: $((n1 - n0)) of the pane's wide glyphs reached the terminal while the popup was up (tmux 3.7c draws them over it)"; return 1; }
  until_ok 4 sh -c '[ "$("$1" -S "$2" display -p -t "$3" "#{pane_in_mode}")" = 0 ]' _ "$RT" "$B/s/fl" "$pane" \
    || { WHY="$who: the pane was left in copy-mode after the popup closed"; return 1; }
  sleep 0.5; [ "$(grep -ao '龘' "$B/out" | wc -l)" -gt "$n1" ] || { WHY="$who: the session never drew again after the popup closed"; return 1; }
}
drill_view_popup_wide_bleed() {
  CAP=6   # popup open → its frame on the terminal, the pane held still (each leg)
  local w
  SECS=0
  for w in near far; do
    popup_bleed_leg "$w"; local rc=$?
    "$RT" -S "$B/s/far" kill-server 2>/dev/null; th_done
    [ "$rc" = 0 ] || return 1
  done
  WHAT="会话背后一直在刷折行的中文（本机的、和看台里别的机器的 tmux）：看台的弹窗键都带 --freeze，别的版本建的旧表由 attach 的 view-keys --if-stale 重建；弹窗 ≤${SECS}s 画出来，开着的 1.9s 里背后一个宽字也没送到终端；关掉后退出 copy-mode、接着刷"
}

# view-popup-window-moves — the freeze held the window of the press only, so the
# moment the 看台's window changed under an open popup (the ⚡ box's job going onto
# its new session; the window behind closed and tmux moving the client on) the new
# window streamed live under it and tmux 3.7c's wide-glyph bug broke the frame
# (T741, on Termius: 「面板后面的字会透过去」). One leg per width: a real terminal
# (a pty recording every byte), the 看台's status on top as attach sets it, the
# message row opening and folding while the popup is up; window 0 (the press) is
# quiet, 1 and 2 stream CJK.
popup_follow_leg() {
  local w=$1 t0 cl n0 n1 p
  B=$(mktemp -d /tmp/thb.XXXXXX); printf '%s\n' "$B" >> "$WORK/thin-boxes"
  mkdir -p "$B/s" "$B/bin"
  printf '#!/bin/bash\nexec "%s" -S "%s/s/fl" "$@"\n' "$RT" "$B" > "$B/bin/tmux"; chmod +x "$B/bin/tmux"
  cat > "$B/cjk.sh" <<'EOS'
#!/bin/bash
s=$(printf '龘%.0s' $(seq 80)); n=0
while :; do printf '\033[H'; for r in $(seq 0 33); do printf '%*s%s' $(( (r + n) % 4 )) '' "$s"; [ $r -lt 33 ] && printf '\r\n'; done; n=$((n+1)); sleep 0.1; done
EOS
  chmod +x "$B/cjk.sh"
  TT() { "$RT" -S "$B/s/fl" "$@"; }
  # window 0 quiet (where the panel was opened), 1 and 2 stream CJK
  TT -f /dev/null new-session -d -s fl -x "$w" -y 38 "sleep 300"
  TT new-window -d -t fl:1 "$B/cjk.sh"; TT new-window -d -t fl:2 "$B/cjk.sh"
  TT set -g status 2 \; set -g status-position top \; set -g status-interval 1 \
    \; set -g 'status-format[1]' '✦ 消息 · 入口不通 中文中文中文 #(date +%S)'
  # the node conf's margins row, set on this server as the conf sets it
  local mg
  mg=$(awk '$1=="set" && $2=="-s" && $3=="terminal-overrides[90]" {v=$4} END {print v}' "$BIN/../conf/tmux-attention.conf" | tr -d "\"'")
  [ "$mg" = '*:Cmg@:Clmg@' ] || { WHY="$w: the node conf leaves the terminal's left/right margins on (#2362): ${mg:-no row}"; return 1; }
  TT set -s 'terminal-overrides[90]' "$mg"
  cat > "$B/term.py" <<'PY'
import os, pty, select, sys, time, fcntl, termios, struct
tmux, sock, out, cols = sys.argv[1:5]
pid, fd = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm-256color"; os.environ["LANG"] = "en_US.UTF-8"
    os.execvp(tmux, [tmux, "-u", "-S", sock, "attach", "-t", "fl"])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 38, int(cols), 0, 0))
o, end = open(out, "ab", buffering=0), time.time() + 40
while time.time() < end:
    if select.select([fd], [], [], 0.05)[0]:
        try:
            d = os.read(fd, 65536)
        except OSError:
            break
        if not d:
            break
        o.write(d)
os.kill(pid, 9)
PY
  python3 "$B/term.py" "$RT" "$B/s/fl" "$B/out" "$w" & printf '%s\n' "$!" >> "$WORK/cred-pids"
  until_ok 5 sh -c '[ -n "$("$1" -S "$2" list-clients -F x)" ]' _ "$RT" "$B/s/fl" || { WHY="$w: the terminal did not attach"; return 1; }
  cl=$(TT list-clients -F '#{client_name}' | head -n 1)
  t0=$(now)
  ( env TMUX="$B/s/fl,0,0" PATH="$B/bin:$PATH" bash "$BIN/dash-popup.sh" --client "$cl" \
      --no-inline --freeze -w 100% -h 100% -- sleep 8 >/dev/null 2>&1 & )
  until_ok "$CAP" grep -aq '╭' "$B/out" || { WHY="$w: the popup never drew its frame"; return 1; }
  SECS=$(python3 -c 'import sys; print(max(float(sys.argv[1]), float(sys.argv[2])))' "${SECS:-0}" "$(since "$t0")")
  # the window behind closes and tmux moves the client on to window 1 …
  # (the message row folds and opens meanwhile: a whole repaint, which draws the
  # held pane's still frame round a 90% popup — so the count starts after it)
  TT kill-window -t fl:0
  TT set -g status on; sleep 0.4; TT set -g status 2
  sleep 0.6; n0=$(grep -ao '龘' "$B/out" | wc -l); sleep 1; n1=$(grep -ao '龘' "$B/out" | wc -l)
  [ "$n1" = "$n0" ] || { WHY="$w: the window tmux moved the client to (the one behind closed) streamed $((n1 - n0)) wide glyphs onto the terminal"; return 1; }
  # … then the 看台 goes onto window 2 under the popup (what the ⚡ job's go does)
  TT select-window -t fl:2
  sleep 0.6; n0=$(grep -ao '龘' "$B/out" | wc -l); sleep 1; n1=$(grep -ao '龘' "$B/out" | wc -l)
  [ "$n1" = "$n0" ] || { WHY="$w: the window the 看台 moved to under the popup streamed $((n1 - n0)) wide glyphs onto the terminal"; return 1; }
  p=$(TT list-panes -t fl:2 -F '#{pane_id}')
  [ "$(TT display -p -t "$p" '#{pane_in_mode}')" = 1 ] || { WHY="$w: the window moved to is not held"; return 1; }
  until_ok 10 sh -c '[ "$("$1" -S "$2" display -p -t "$3" "#{pane_in_mode}")" = 0 ]' _ "$RT" "$B/s/fl" "$p" \
    || { WHY="$w: the pane was left in copy-mode after the popup closed"; return 1; }
  sleep 0.5; [ "$(grep -ao '龘' "$B/out" | wc -l)" -gt "$n1" ] || { WHY="$w: the session never drew again after the popup closed"; return 1; }
}
drill_view_popup_window_moves() {
  CAP=6   # popup open → its frame on the terminal (each width)
  local w
  SECS=0
  for w in 45 140; do
    popup_follow_leg "$w"; local rc=$?
    th_done
    [ "$rc" = 0 ] || return 1
  done
  WHAT="面板开着（45 列手机、140 列；顶栏下的消息行开开合合），看台的窗口在它底下换了（⚡ 的 go、背后的窗口关了 tmux 把客户端挪走）：冻结跟着客户端走，新窗口一个宽字也没送到终端；节点 conf 关着左右边距；弹窗 ≤${SECS}s 画出来，关掉后退出 copy-mode、接着刷"
}

# view-popup-top-edge — tmux 3.7c checks a popup against the WINDOW's rows when it
# repaints a pane, the terminal's when it draws the popup (screen_redraw_draw_pane:
# tty_check_overlay_range gets wy, not py). With the 看台's two status lines on top
# that is two rows off: every whole repaint (any set-option on the server — the
# fleet sets them all the time) drew the pane over the ⌘P frame's top edge and first
# row, then the popup again; the operator saw the top edge flicker (task NFVN). The
# 看台 is dressed as rv_thin_dress spells it; a real terminal records every byte.
drill_view_popup_top_edge() {
  CAP=6   # popup open → its frame on the terminal
  local t0 pos cl
  B=$(mktemp -d /tmp/thb.XXXXXX); printf '%s\n' "$B" >> "$WORK/thin-boxes"
  mkdir -p "$B/s"
  TT() { "$RT" -S "$B/s/fl" "$@"; }
  pos=$(sed -n '/^rv_thin_dress()/,/^}/p' "$BIN/fleet-remote-view.sh" | grep -o 'status-position [a-z]*' | head -n 1 | awk '{ print $2 }')
  [ -n "$pos" ] || { WHY="rv_thin_dress sets no status-position"; return 1; }
  TT -f /dev/null new-session -d -s fl -x 160 -y 40 "while :; do printf 'behind %s\\n' \$RANDOM; sleep 0.2; done"
  TT set -g status 2 \; set -g status-position "$pos" \; set -g 'status-format[1]' 'message row'
  cat > "$B/term.py" <<'PY2'
import os, pty, select, sys, time, fcntl, termios, struct
tmux, sock, out = sys.argv[1:4]
pid, fd = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm-256color"; os.environ["LANG"] = "en_US.UTF-8"
    os.execvp(tmux, [tmux, "-u", "-S", sock, "attach", "-t", "fl"])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 160, 0, 0))
o, end = open(out, "ab", buffering=0), time.time() + 20
while time.time() < end:
    if select.select([fd], [], [], 0.05)[0]:
        try:
            d = os.read(fd, 65536)
        except OSError:
            break
        if not d:
            break
        o.write(d)
os.kill(pid, 9)
PY2
  python3 "$B/term.py" "$RT" "$B/s/fl" "$B/out" & printf '%s\n' "$!" >> "$WORK/cred-pids"
  until_ok 5 sh -c '[ -n "$("$1" -S "$2" list-clients -F x)" ]' _ "$RT" "$B/s/fl" || { WHY="the terminal did not attach"; th_done; return 1; }
  cl=$(TT list-clients -F '#{client_name}' | head -n 1)
  t0=$(now)
  TT display-popup -c "$cl" -b rounded -T ' panel ' -w 90% -h 80% -E 'sleep 6' &
  until_ok "$CAP" grep -aq '╭' "$B/out" || { WHY="the popup never drew its frame"; th_done; return 1; }
  SECS=$(since "$t0")
  wc -c < "$B/out" > "$B/at"
  # whole repaints, as the fleet's own option writes cause them
  for k in 1 2 3 4 5; do TT set -g @nfvn_tick "$k"; sleep 0.2; done
  sleep 0.5
  WHY=$(python3 - "$B/out" "$(cat "$B/at")" <<'PY2'
import re, sys
raw = open(sys.argv[1], "rb").read()
s = re.sub(rb"\x1b\[[0-9;:]*m", b"", raw).decode("utf-8", "replace")
m = re.search(r"\x1b\[(\d+);(\d+)H╭", s)
if not m:
    print("no frame"); sys.exit()
top, left = int(m.group(1)), int(m.group(2))
tail = re.sub(rb"\x1b\[[0-9;:]*m", b"", raw[int(sys.argv[2]):]).decode("utf-8", "replace")
for row in (top, top + 1):
    for w in re.finditer(r"\x1b\[%d;1H([^\x1b]*)" % row, tail):
        if len(w.group(1)) >= left:
            print("a whole repaint drew the pane over the frame's row %d (%d cells from column 1; the popup starts at %d)"
                  % (row, len(w.group(1)), left)); sys.exit()
PY2
)
  th_done
  [ -z "$WHY" ] || return 1
  WHAT="看台两行状态栏（rv_thin_dress 的位置：${pos}）、⌘P 面板开着，服务器上连着 5 次 set-option 整屏重画：面板上沿和第一行一次也没被背后的窗格盖掉（tmux 3.7c 弹窗按窗口行算遮挡），弹窗 ≤${SECS}s 画出来"
}

# notice-test-into-real-book — 2026-10-20 18:18 PDT a worker ran a drill by hand on
# the live fleet (CCQUOTA_HUB_URL=https://127.0.0.1:9 bash dash-raw-session.sh …):
# its refusal went through fleet_ui_fail into the person's record and their ⌘P 消息
# (T741). Three legs on a sandbox record standing in for the person's: a test's
# (FLEET_NOTICE_FORBID, the runner's hit marker touched), a drill's (a hub this
# login does not talk to), and the person's own road (no override), which records.
drill_notice_test_into_real_book() {
  CAP=10
  local t0 d book hit out rc n
  d=$(mktemp -d /tmp/ntb.XXXXXX); printf '%s\n' "$d" >> "$WORK/thin-boxes"
  mkdir -p "$d/conf/logs"; book="$d/conf/logs/notices.ndjson"; hit="$d/hit"
  printf 'FLEET_HUB_URL="https://hub.example.test"\n' > "$d/conf/fleet.conf"
  t0=$(now)
  nb() { [ -f "$book" ] && wc -l < "$book" | tr -d ' ' || echo 0; }
  ui_fail() {  # <env…> — dash-raw-session.sh's refuse() road, its words
    env -u FLEET_NOTICE_FORBID -u FLEET_NOTICE_FORBID_HIT FLEET_CONF_DIR="$d/conf" FLEET_NOTICE_OWN_BOOK="$book" "$@" \
      bash -c '. "$1/fleet-ui-lang.sh"; BIN=$1; FLEET_UI_LANG=zh fleet_ui_fail "repo authority: 入口不通 — https://127.0.0.1:9: [Errno 61] Connection refused"' _ "$BIN" 2>&1
  }
  # a test: its conf IS the person's record
  out=$(ui_fail FLEET_NOTICE_FORBID="$book" FLEET_NOTICE_FORBID_HIT="$hit")
  n=$(nb); [ "$n" = 0 ] || { WHY="a test's notice reached the person's record ($n rows)"; return 1; }
  [ -s "$hit" ] || { WHY="the runner's marker was not touched — the test would stay green"; return 1; }
  # a drill against the live install: a hub this login does not talk to
  out=$(ui_fail CCQUOTA_HUB_URL=https://127.0.0.1:9)
  n=$(nb); [ "$n" = 0 ] || { WHY="a drill's notice (a fake hub) reached the person's record"; return 1; }
  out=$(env -u FLEET_NOTICE_FORBID -u FLEET_NOTICE_FORBID_HIT FLEET_CONF_DIR="$d/conf" FLEET_NOTICE_OWN_BOOK="$book" CCQUOTA_HUB_URL=https://127.0.0.1:9 \
        python3 "$BIN/fleet_notice.py" notify error 'x' 2>&1); rc=$?
  [ "$rc" = 4 ] || { WHY="fleet_notice.py notify under a fake hub: rc $rc, want 4"; return 1; }
  case "$out" in *'not recorded'*'127.0.0.1:9'*) ;; *) WHY="the refusal says nothing on stderr: $out"; return 1 ;; esac
  # the person's own road (their hub, no forbid) records as before
  out=$(ui_fail CCQUOTA_HUB_URL=https://hub.example.test)
  n=$(nb); [ "$n" = 1 ] || { WHY="the person's own refusal was not recorded ($n rows): $out"; return 1; }
  # the runner names the forbid list and the marker
  grep -q 'export FLEET_NOTICE_FORBID' "$BIN/run-selftests.sh" && grep -q 'FLEET_NOTICE_FORBID_HIT=' "$BIN/run-selftests.sh" \
    || { WHY="run-selftests.sh no longer guards the person's record"; return 1; }
  SECS=$(since "$t0")
  WHAT="dash-raw-session 的拒绝（fleet_ui_fail）：测试（FLEET_NOTICE_FORBID）写不进真实消息记录、标记让测试变红；对着假入口（127.0.0.1:9）的演练也写不进；本人自己的入口照常记一条"
}

# test-into-real-exit-log — 2026-10-18..21 a session ran session-wrap-selftest.sh /
# the break-it wrapper drills by hand: their fake windows (sid=SID-1, CX-9, window=w
# rf rw cx) landed in the operator's logs/session-exit.log and start-fail.log, ~24
# rows a day — no FLEET_NOTICE_FORBID outside the gate, and the wrapper's two logs had
# no guard at all (T909). FLEET_SELFTEST_REAL_CONF stands in for the real conf dir.
drill_test_into_real_exit_log() {
  CAP=10
  local t0 d out rc
  d=$(mktemp -d /tmp/tre.XXXXXX); printf '%s\n' "$d" >> "$WORK/thin-boxes"
  mkdir -p "$d/real/logs" "$d/own/logs"
  t0=$(now)
  ge() { env -u FLEET_NOTICE_FORBID -u FLEET_NOTICE_FORBID_HIT -u FLEET_SELFTEST_ROOT -u TMUX FLEET_SELFTEST_REAL_CONF="$d/real" "$@"; }
  # by hand, under this selftest: the wrapper's logs refused, its own conf allowed
  out=$(ge python3 "$BIN/fleet_notice.py" guard "$d/real/logs/session-exit.log" 2>&1); rc=$?
  [ "$rc" = 3 ] || { WHY="a hand-run test aiming at the real session-exit.log: rc $rc, want 3 ($out)"; return 1; }
  ge python3 "$BIN/fleet_notice.py" guard "$d/own/logs/start-fail.log" 2>/dev/null \
    || { WHY="the test's own conf was refused"; return 1; }
  ge FLEET_CONF_DIR="$d/real" python3 "$BIN/fleet_notice.py" notify error 'repo authority: 入口不通 — https://127.0.0.1:9' --no-draw 2>/dev/null
  [ ! -e "$d/real/logs/notices.ndjson" ] || { WHY="a hand-run test's notice reached the real record"; return 1; }
  # a pane of a -S tmux server in a temp dir is a test's on that alone
  out=$(ge TMUX="$d/s,1,0" python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import fleet_notice as N, subprocess
N.subprocess.run = lambda *a, **k: subprocess.CompletedProcess(a, 0, "", "")
print(N.test_why())' "$BIN" 2>&1)
  case "$out" in *"test's tmux server"*) ;; *) WHY="a -S temp socket's pane is not seen as a test's: $out"; return 1 ;; esac
  # every write the wrapper makes to its two logs asks book_ok first
  rc=$(grep -cE '\[ -d "\$\{(xlog|slog)%/\*\}" \]' "$BIN/fleet-session-wrap.sh")
  [ "$rc" -ge 4 ] && [ "$(grep -E '\[ -d "\$\{(xlog|slog)%/\*\}" \]' "$BIN/fleet-session-wrap.sh" | grep -vc 'book_ok')" = 0 ] \
    || { WHY="a fleet-session-wrap.sh write to session-exit.log / start-fail.log skips book_ok"; return 1; }
  SECS=$(since "$t0")
  WHAT="手动跑的自测（没有 FLEET_NOTICE_FORBID）：链上有自测文件、或是 -S 临时 tmux 服务器的窗格，写真实 conf 目录的消息 / session-exit.log / start-fail.log 一律拒绝；测试自己的 conf 照写"
}

drill_view_far_reaped() {
  CAP=10   # the issue's bound: the next ⌘P after the far reap
  local t0 out
  t0=$(now)
  out=$(bash "$BIN/fleet-view-hub-fresh-selftest.sh" B 2>&1) || { WHY=$(printf '%s\n' "$out" | grep -m1 FAIL); return 1; }
  SECS=$(since "$t0")
  WHAT="家机器的远端缓存停在 16 分钟前（采集器停了、没有刷新循环），另一台机器收掉的会话：下一次打开 ⌘P 先刷一次入口的清单再列，它不在了，刷新循环也起来了"
}

drill_view_first_frame_hub_slow() {
  CAP=30
  local t0 out
  t0=$(now)
  out=$(bash "$BIN/fleet-view-hub-fresh-selftest.sh" F 2>&1) || { WHY=$(printf '%s\n' "$out" | grep -m1 FAIL); return 1; }
  SECS=$(since "$t0")
  WHAT="入口清单过期、没有刷新循环、入口要 6 秒才答：⌘P 照缓存 1.5 秒内画出第一帧，入口在后台被问到"
}

drill_view_far_new_unlisted() {
  CAP=12  # the hub's rows catch up in a beat or two, the far 看台 in a few more
  local t0 d out u=7a7a7a7a-0000-4000-8000-00000000000a
  d=$(mktemp -d /tmp/vfn.XXXXXX); d=$(cd "$d" && pwd -P); printf '%s\n' "$d" >> "$WORK/thin-boxes"
  mkdir -p "$d/t/.claude-dash/global" "$d/conf/peerlink"
  printf '{"ts":%s,"peers":[],"accounts":[{"hostname":"mac-a","login":"bob"}]}\n' "$(date +%s)" > "$d/conf/peerlink/peers.json"
  # the hub's rows here: the home's own sessions only — the one `fleet claude` just
  # opened on mac-a is not in them yet (on a pod home: 5 s behind, live 2026-12-13)
  printf '#me\037pod\n' > "$d/t/.claude-dash/global/remote_fleet"
  t0=$(now)
  out=$(env -u FLEET_C -u FLEET_STATUS_G TMPDIR="$d/t" FLEET_CONF_DIR="$d/conf" FLEET_PEERLINK_HOME=pod FLEET_UI_LANG=en \
    FLEET_VIEW_FAR_WAIT=5 python3 - "$BIN" "$u" "$d/t/.claude-dash/global/remote_fleet" <<'PY'
import importlib.util, sys, threading, time
s = importlib.util.spec_from_file_location("fleet_view", sys.argv[1] + "/fleet_view.py"); v = importlib.util.module_from_spec(s)
sys.path.insert(0, sys.argv[1]); s.loader.exec_module(v)
u, rows = sys.argv[2], sys.argv[3]
calls, said = [], []
v.tm = lambda *a, **k: (calls.append(a), (0, "@9" if a[:1] == ("new-window",) else ""))[1]
v.toast = lambda client, text, *a, **k: said.append(text)
v.view_row = lambda vid: {"node": "pod", "fuid": "home-uuid"}
def dialled():
    return ",".join(a[-1].split(" pane ", 1)[-1] for a in calls if a[:1] == ("new-window",)) or "-"
# 1. `--want` (attach --thin → go … --how want): the row lands 1.5 s later
def later():
    time.sleep(1.5)
    with open(rows, "a") as f:
        f.write("wid:%s/fid-1\x1fmac-a\x1fonline\x1f\x1f\x1fworking\x1fclaude\n" % u)
threading.Thread(target=later, daemon=True).start()
t = time.monotonic()
m, rc = v.go_far("v1", "fleet", "fleet@view-v1", u + "/fid-1", {}, "", wait=None)[:2]
print("want:", m, rc, dialled(), round(time.monotonic() - t, 1), "|".join(said))
# 2. a second new session of that same fleet: its UUID's row answers at once
calls[:], said[:] = [], []
t = time.monotonic()
m, rc = v.go_far("v2", "fleet", "fleet@view-v2", u + "/fid-2", {}, "", wait=None)[:2]
print("same-fleet:", m, rc, dialled(), round(time.monotonic() - t, 1), "|".join(said))
# 4. the peer window is already there (made by view-peers at the attach), its pane
#    still attaching the far 看台: the far end says 5 (not there yet) for 5 s —
#    the go asks again until it is, never leaving a @peer_want the pane already passed
calls[:], said[:] = [], []
v.peer_windows = lambda fleet, vid: {"mac-a@bob": ("@7", "")}
pl = v.peerlink(); pl.up_sock = lambda m, l: "/tmp/sock"
t_ready = time.monotonic() + 5
v.peer_select = lambda m, l, sock, target, vid: (time.sleep(0.3), 5 if time.monotonic() < t_ready else 0)[1]
m, rc = v.go_far("v4", "fleet", "fleet@view-v4", u + "/fid-1", {}, "", wait=None)[:2]
wants = [a for a in calls if "@peer_want" in a and "-u" not in a]
print("attaching:", m, rc, "want-left" if wants else "no-want-left")
# 3. ⌘N's REMOTE (go_new): the machine rides the go — no row read at all
went = []
v.view_fleet = lambda vid, row=None: "fleet"
v.go = lambda qo, vid, target, how="go", client="", meta=None, record=True: (went.append((target, how, meta)), 0)[1]
v.new_agent = lambda fleet, vid: ("", "")
v.new_authority = lambda *a, **k: ""
import os
os.environ["FLEET_VIEW_NEW_CMD"] = "sh -c \"printf 'REMOTE\\\\tmac-b\\\\tbbbb/fid-9\\\\t@4\\\\n'\" seam"
rc = v.go_new_road(None, "v3", "", "", "claude")
print("new:", rc, went)
PY
)
  case "$out" in *"want: far-none"*|*"want: "*"? is"*) WHY="a session just opened on mac-a, not in the hub's rows yet: the 看台 gave up at once ($out)"; return 1 ;; esac
  printf '%s\n' "$out" | grep -q '^want: peer-wait 3 mac-a bob v1 ' \
    || { WHY="--want: the 看台 did not dial mac-a@bob once its row came: $out"; return 1; }
  printf '%s\n' "$out" | grep -q '^same-fleet: peer-wait 3 mac-a bob v2 0\.[0-4] ' \
    || { WHY="a second session of the same fleet (its UUID known) was not dialled at once: $out"; return 1; }
  printf '%s\n' "$out" | grep -q '^attaching: peer-select 0 no-want-left' \
    || { WHY="the far 看台 still attaching: the go left a @peer_want the pane never reads (it lands on its last session): $out"; return 1; }
  printf '%s\n' "$out" | grep -q "^new: 0 \[('bbbb/fid-9', 'new', {'machine': 'mac-b'})\]" \
    || { WHY="⌘N's REMOTE did not hand its machine to the go: $out"; return 1; }
  SECS=$(since "$t0")
  WHAT="家机器（pod）上 fleet claude / ⌘P 新会话由入口开到 mac-a：会话还不在本机的入口清单里，看台不再当场说「? 还没接上」留在家的命令行——⌘N 的 REMOTE 带着机器名去拨；--want 先按同一 fleet UUID 认机器，认不出就让清单马上去问、等它出现（FLEET_VIEW_FAR_WAIT），出现就拨 mac-a@bob；那台的看台还在连（每问一次 0.6 秒、要 5 秒）时一直问到它在（FLEET_VIEW_PEER_READY_SECS），不留一个窗格已经读过的 @peer_want"
}

drill_view_new_agent_not_here() {
  CAP=4
  local t0 out
  t0=$(now)
  # a Codex-only pod (FLEET_EXEC_REGION=cn-codex): the hub's verdict for THIS
  # machine leaves no Claude subscription (fleet.cred_pod_providers=codex) — that
  # is the machine's own rule, not the person's: ⌘P's 新会话 must still offer Claude
  # (its start goes to the hub's placement), and not grey it for a missing binary
  out=$(env FLEET_EXEC_REGION=cn-codex FLEET_AGENTS_BLOCKED=claude FLEET_DISPATCH_AGENTS_HERE=codex FLEET_UI_LANG=en \
    python3 - "$BIN" <<'PY'
import importlib.util, sys
sys.path.insert(0, sys.argv[1])
s = importlib.util.spec_from_file_location("fqd", sys.argv[1] + "/fleet-quick-dispatch.py"); q = importlib.util.module_from_spec(s)
s.loader.exec_module(q)
import fleet_agent_allow
print("blocked=%s missing=%s" % (",".join(sorted(fleet_agent_allow.blocked())) or "-",
                                 ",".join(sorted(q.agent_missing("fleet@view-v1"))) or "-"))
PY
)
  [ "$out" = "blocked=- missing=-" ] || { WHY="a Codex-only pod's 新会话 box greys Claude: $out"; return 1; }
  # anywhere else the hub's verdict stands, as before
  out=$(env -u FLEET_EXEC_REGION FLEET_DEVNET_ENV=/nonexistent FLEET_AGENTS_BLOCKED=claude FLEET_DISPATCH_AGENTS_HERE=claude,codex \
    python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import fleet_agent_allow; print(",".join(fleet_agent_allow.blocked()))' "$BIN")
  [ "$out" = claude ] || { WHY="off a pod the admin's block no longer greys Claude: [$out]"; return 1; }
  SECS=$(since "$t0")
  WHAT="Codex-only pod 当家：入口按这台机器答 Claude 没有订阅（pod 只给 Codex）——那是这台机器自己的规矩：⌘P 新会话照样能选 Claude（由入口安排到别的机器），不因为这台没装 claude 而变灰；别的机器上管理员的禁用照旧变灰"
}

# th_dress — 看台 a and b wear the very top line and message row attach sets (T701)
th_dress() {
  local v
  for v in a b; do TT set -t "fl@view-$v" status on \; set -t "fl@view-$v" status-interval 1 \; \
    set -t "fl@view-$v" 'status-format[0]' "$(TMPDIR="$B/t" bash "$BIN/fleet-remote-view.sh" thin-bar "$v" fl)" \; \
    set -t "fl@view-$v" 'status-format[1]' "$(TMPDIR="$B/t" bash "$BIN/fleet-remote-view.sh" thin-inbox)" \; \
    set -t "fl@view-$v" @view_inbox 1; done
}
rows_of() { TT show -qv -t "fl@view-$1:" status; }
drill_notice_flash_gone() {
  CAP=50   # past the old 10 s floor, a key, its own hold (25 s here), the 1 s status interval
  local t0 ca i
  th_box || { WHY="the two 看台 terminals did not attach"; th_done; return 1; }
  # every notice goes by itself (task NFVN): an unseen error holds the row for
  # FLEET_NOTICE_STICKY_SECS (30 s; 25 here, so the drill stays short), no longer for good
  TT set-environment -g FLEET_NOTICE_STICKY_SECS 25; export FLEET_NOTICE_STICKY_SECS=25
  th_dress
  ca=$(TT list-clients -F '#{client_session} #{client_name}' | awk '$1 == "fl@view-a" { print $2 }')
  : > "$B/out-a"; : > "$B/out-b"; t0=$(now)
  # what ⌘N's refusal does: dash-raw-session.sh's refuse → fleet_ui_fail, on the
  # client that pressed it (go_new hands FLEET_UI_CLIENT down)
  ( PATH="$B/bin:$PATH"; . "$BIN/fleet-ui-lang.sh"
    FLEET_UI_LANG=zh FLEET_UI_SOCK=fl FLEET_UI_CLIENT=$ca fleet_ui_fail '暂停开新：内存紧张' '关掉一个会话再试' )
  [ "$(rows_of a)" = 2 ] || { WHY="the refusal did not open 看台 a's message row (status $(rows_of a))"; th_done; return 1; }
  until_ok 3 grep -aq '暂停开新' "$B/out-a" || { WHY="看台 a's terminal never drew the refusal"; th_done; return 1; }
  for i in 1 2 3 4 5 6 7 8; do
    [ "$i" = 3 ] && printf 'x' > "$B/ctl-a"; [ "$i" = 7 ] && printf 'y' > "$B/ctl-a"   # keys clear nothing
    sleep 1
    [ "$(rows_of a)" = 2 ] || { WHY="$(since "$t0")s after the refusal (its hold 25 s), unseen, the message row folded"; th_done; return 1; }
  done
  [ "$(rows_of b)" = 2 ] || [ "$(rows_of b)" = on ] || { WHY="看台 b's rows: $(rows_of b)"; th_done; return 1; }
  [ "$(python3 "$BIN/fleet_notice.py" unread)" = 1 ] || { WHY="⌘P 消息 does not count it unseen: $(python3 "$BIN/fleet_notice.py" unread)"; th_done; return 1; }
  python3 "$BIN/fleet_notice.py" list | grep -q '暂停开新：内存紧张 — 关掉一个会话再试' \
    || { WHY="消息's record has no row for it: $(python3 "$BIN/fleet_notice.py" list)"; th_done; return 1; }
  # unseen past its hold: the row folds by itself, the message stays unseen in 消息
  until_ok 25 sh -c '[ "$("$1" -S "$2" show -qv -t "fl@view-a:" status)" = on ]' _ "$RT" "$B/s/fl" \
    || { WHY="25 s on, unseen, the message row never folded by itself (status $(rows_of a))"; th_done; return 1; }
  [ "$(python3 "$BIN/fleet_notice.py" unread)" = 1 ] || { WHY="folded, ⌘P 消息 lost it: $(python3 "$BIN/fleet_notice.py" unread)"; th_done; return 1; }
  # the page opening is the seeing: a new refusal's row folds at once when read
  ( PATH="$B/bin:$PATH"; . "$BIN/fleet-ui-lang.sh"
    FLEET_UI_LANG=zh FLEET_UI_SOCK=fl FLEET_UI_CLIENT=$ca fleet_ui_fail '会话已不在' )
  [ "$(rows_of a)" = 2 ] || { WHY="the second refusal did not open the row (status $(rows_of a))"; th_done; return 1; }
  python3 "$BIN/fleet_notice.py" read
  until_ok 4 sh -c '[ "$("$1" -S "$2" show -qv -t "fl@view-a:" status)" = on ]' _ "$RT" "$B/s/fl" \
    || { WHY="seen, the message row did not fold (status $(rows_of a))"; th_done; return 1; }
  SECS=$(since "$t0")
  th_done
  WHAT="⌘N 的拒绝（fleet_ui_fail）打开按键那个看台状态栏下的消息行：按键不清，留满自己的时长（这里 25 秒，默认 30 秒）后自己收起，⌘P「✦ 消息」仍记着、没看 1 条；看过（打开消息）立刻收起"
}
drill_inbox_orphan_unreachable() {
  CAP=10
  local t0 page
  th_box || { WHY="the two 看台 terminals did not attach"; th_done; return 1; }
  th_dress
  mkdir -p "$FLEET_STATUS_G" "$B/conf/global"
  : > "$B/out-a"; t0=$(now)
  # a result nobody took on THIS machine (orphan() files it, then books it) …
  printf '{"ts":%s,"child_key":"repro:issue-4789","state":"REAPED","pr":"","summary":"done, nobody to tell"}\n' \
    "$(date +%s)" > "$B/conf/global/orphan-reports.ndjson"
  PATH="$B/bin:$PATH" python3 "$BIN/fleet_notice.py" notify warn 'repro:issue-4789 REAPED — 派它的会话已不在' \
    --all --kind orphan --ref "$(python3 "$BIN/fleet-orphan-reports.py" list | cut -f1)" --sock fl
  # … and one another machine filed (the hub's cache, as fleet-hub-sessions.sh writes it)
  printf '%s\n' "$(printf 'aaaaaaaaaaaa\037mac-b\037online\037%s\037o/r\037T477\037SUCCEEDED\0374971\037merged\0370' "$(date +%s)")" \
    > "$FLEET_STATUS_G/orphanrep_fl"
  [ "$(rows_of a)" = 2 ] && [ "$(rows_of b)" = 2 ] || { WHY="the result did not open every 看台's message row ($(rows_of a)/$(rows_of b))"; th_done; return 1; }
  until_ok 3 grep -aq '✦ 2' "$B/out-a" || { WHY="看台 a's terminal never drew 「✦ 2」"; th_done; return 1; }
  [ "$(python3 "$BIN/fleet_notice.py" unread)" = 2 ] || { WHY="消息 does not count both machines' results: $(python3 "$BIN/fleet_notice.py" unread)"; th_done; return 1; }
  page=$(FLEET_UI_LANG=zh python3 "$BIN/fleet_notice.py" page </dev/null)
  case "$page" in *没人收的结果*4789*T477*mac-b*|*没人收的结果*T477*mac-b*4789*) ;;
    *) WHY="⌘P 消息's page does not list both under 没人收的结果: $page"; th_done; return 1 ;; esac
  case "$(TT show -qv -t 'fl@view-a:' 'status-format[0]')" in *orphan*) WHY="the top line still counts results"; th_done; return 1 ;; esac
  SECS=$(since "$t0")
  th_done
  WHAT="一条无主回报（本机）+ 一条别的机器的（hub 缓存）：两个看台的消息行都打开，⌘P「✦ 消息」数到 2 条、在「没人收的结果」下都列得出，顶栏不再提它"
}

th_cleanup() {
  local bx
  th_done 2>/dev/null
  if [ -f "$WORK/thin-boxes" ]; then
    while read -r bx; do "$RT" -S "$bx/s/fl" kill-server 2>/dev/null; "$RT" -S "$bx/s/far" kill-server 2>/dev/null; [ -n "${BREAK_KEEP:-}" ] || rm -rf "$bx"; done < "$WORK/thin-boxes"
  fi
  cleanup
}
trap th_cleanup EXIT
: "${BREAK_PART:=1/3}"
cred_run_drills "$0"
