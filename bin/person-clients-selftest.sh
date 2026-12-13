#!/bin/bash
# person-clients-selftest.sh — "a tmux client is attached" is not "a person is
# watching": the fleet's own resident control-mode client (bin/fleet-render-watch.py
# `Control`, one per fleet, held by tmux-spinner.py) is attached all the time.
#
# ONE rule says whose client is a person's — bin/fleet-lib.sh `fleet_person_clients`
# (shell) and bin/fleet_clients.py `persons` (Python), both fleet-render-watch.py's
# own `internal_clients`: INTERNAL = control mode + a `<socket>.render-<pid>` marker
# naming its (pid, created) on this socket; everything else, an UNMARKED control
# client included, is a person. This test runs every reader that was moved onto
# the rule on a REAL tmux server (private socket) in the four states
#
#     none · person (a terminal client) · internal (the real Control only) · both
#
# plus `control` (an unmarked control-mode client: a person), each reader twice:
# as it is now, and with the rule taken out again (every client a person's — the
# reader as it was before). It asserts, per reader:
#   · none / person / both / control: now == before (nothing changed there);
#   · internal == none (the resident client is nobody);
#   · person != none (the reader does see a person);
#   · before, internal != none (the fault was real — what BREAK-IT
#     `internal-client-read-as-person` drills).
#
#   A. the rule            shell == Python, row for row, in all five states, and on
#                          hand-made markers (ints, reordered, pretty-printed,
#                          another socket's, torn)
#   B. fleet_login_unused  bin/fleet-lib.sh — the socket's u+x is set by the
#                          resident client too; a marked socket asks the clients
#   C. ph_escalate         bin/tmux-dash-collect.sh — default
#                          (FLEET_ESCALATE_PERSON_ONLY=0) is the old test in all
#                          four states, notifications sent and @escalated set
#                          alike; =1 escalates past the resident client
#   D. have_client         bin/dash-reap.sh — who can answer a y/n
#   E. operator_present    bin/fleet-handoff-cycle.sh — a keypress at this window
#   F. the /clear gate     bin/fleet-clear-send.sh — the same
#   G. Python readers      bin/fleet_dialog_answer.py `typing`, bin/fleet-loop.py
#                          `hold`; bin/fleet_transfer_source.py and
#                          bin/.fleet-transfer-wait.py read the same rows through
#                          the same two calls (held by name + their format in A)
#   H. processes           what one call costs, before and after (st_proc_count)
#   I. the census          every reader of `list-clients` / `#{session_attached}`
#                          / `#{window_active_clients}` in bin/ is on the list
#                          below with its class — a new one reds until classified
#
# The resident client here is the real class out of bin/fleet-render-watch.py, so
# the marker is whatever that file writes. Nothing touches a live server.
# Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_real_tmux
st_need python3

WORK="$(mktemp -d /tmp/pcs.XXXXXX)" || exit 2      # short: a socket path is ≤ 104 bytes
L=pcsfleet
export TMUX_TMPDIR="$WORK/t" HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" PYTHONDONTWRITEBYTECODE=1
unset TMUX TMUX_PANE
SD="$TMUX_TMPDIR/tmux-$(id -u)"
SOCK="$SD/$L"
PERSON='' INTERNAL='' CONTROL=''
T() { "$REAL_TMUX" -L "$L" "$@"; }
down() {
  local p
  for p in $PERSON $INTERNAL $CONTROL; do kill "$p" 2>/dev/null; done
  for p in $PERSON $INTERNAL $CONTROL; do wait "$p" 2>/dev/null; done
  PERSON='' INTERNAL='' CONTROL=''
  { exec 7>&-; } 2>/dev/null
}
cleanup() { down; T kill-server 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
trap 'exit 130' INT TERM
mkdir -p "$SD" "$HOME" "$FLEET_CONF_DIR" "$WORK/sess"; chmod 700 "$SD"

st_tally
ok() { CHECKS=$((CHECKS + 1)); printf '  ok   %s\n' "$1"; }
is() { if [ "$2" = "$3" ]; then ok "$1"; else st_miss "$1" "want [$2], got [$3]"; fi; }
isnt() { if [ "$2" != "$3" ]; then ok "$1"; else st_miss "$1" "both [$2]"; fi; }

# ---- the fixture ---------------------------------------------------------------------
cat > "$WORK/ptyhold.py" <<'PY'
import os, pty, select, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[1], sys.argv[1:])
while True:
    if select.select([fd], [], [], 1)[0]:
        try:
            if not os.read(fd, 65536):
                break
        except OSError:
            break
PY
cat > "$WORK/internal.py" <<'PY'
import importlib.util, signal, sys
spec = importlib.util.spec_from_file_location('render_watch', sys.argv[1])
watch = importlib.util.module_from_spec(spec); spec.loader.exec_module(watch)
control = watch.Control(sys.argv[2])            # the real resident client, its real marker
def bye(*_):
    control.close(); sys.exit(0)
signal.signal(signal.SIGTERM, bye)
while True:
    control.pump(1)
PY
T -f /dev/null new-session -d -s "$L" -x 100 -y 30 || st_fail "no private tmux server"
WID=$(T display-message -p -t "=$L:" '#{window_id}'); PANE=$(T display-message -p -t "=$L:" '#{pane_id}')
nclients() { T list-clients 2>/dev/null | grep -c .; }
await() {   # await <n clients> [marker]
  local i=0
  while [ "$i" -lt 100 ]; do
    if [ "$(nclients)" = "$1" ]; then
      [ "${2:-}" != marker ] && return 0
      ls "$SOCK".render-* >/dev/null 2>&1 && return 0
    fi
    sleep 0.05; i=$((i + 1))
  done
  st_fail "fixture: $(nclients) client(s), wanted $1 ${2:-}"
}
state() {
  down; await 0
  case "$1" in
    none) ;;
    person) TERM=xterm-256color python3 "$WORK/ptyhold.py" "$REAL_TMUX" -L "$L" attach-session -t "=$L" >/dev/null 2>&1 & PERSON=$!; await 1 ;;
    internal) python3 "$WORK/internal.py" "$BIN/fleet-render-watch.py" "$L" >/dev/null 2>&1 & INTERNAL=$!; await 1 marker ;;
    both) python3 "$WORK/internal.py" "$BIN/fleet-render-watch.py" "$L" >/dev/null 2>&1 & INTERNAL=$!; await 1 marker
          TERM=xterm-256color python3 "$WORK/ptyhold.py" "$REAL_TMUX" -L "$L" attach-session -t "=$L" >/dev/null 2>&1 & PERSON=$!; await 2 ;;
    control) rm -f "$WORK/ctl"; mkfifo "$WORK/ctl"
          "$REAL_TMUX" -L "$L" -C attach-session -t "=$L" < "$WORK/ctl" >/dev/null 2>&1 & CONTROL=$!
          exec 7> "$WORK/ctl"; await 1 ;;
  esac
}

# ---- the readers, as they are (new) and with the rule taken out (old) ----------------------
# the rule taken out: every client is a person's — what each reader did before
OLD_RULE='fleet_person_clients() {
  local tgt="" fmt; _FLEET_PC=""; _FLEET_PC_N=0
  if [ "${1:-}" = -t ]; then tgt=$2; shift 2; fi
  fmt=${1:-}; shift; [ -n "$fmt" ] || fmt="#{client_name}"
  if [ -n "$tgt" ]; then _FLEET_PC=$("$@" list-clients -t "$tgt" -F "$fmt" 2>/dev/null)
  else _FLEET_PC=$("$@" list-clients -F "$fmt" 2>/dev/null); fi
  [ -n "$_FLEET_PC" ] || return 1
  _FLEET_PC_N=$(printf "%s\n" "$_FLEET_PC" | grep -c .)
}'
lib() {   # lib <old|new> <snippet> — the snippet with fleet-lib.sh loaded
  local pre=''; [ "$1" = old ] && pre=$OLD_RULE
  env FLEET_MACHINE_SESSIONS_DIR="$WORK/sess" L="$L" WID="$WID" PANE="$PANE" WORK="$WORK" \
    bash -c '. "$1/fleet-lib.sh" >/dev/null 2>&1; eval "$2"; eval "$3"' _ "$BIN" "$pre" "$2"
}
fn_of() { awk -v re="$2" '$0 ~ re { f = 1 } f { print } f && /^\}/ { exit }' "$1"; }

# A — the rule itself, both halves
r_rule_sh() { lib "$1" 'fleet_person_clients "#{client_name}" tmux -L "$L"; printf "%s:%s" "$?" "$_FLEET_PC_N"'; }
r_rule_rows_sh() { lib new 'fleet_person_clients "#{client_name} #{client_activity}|#{window_id}" tmux -L "$L"; printf "%s\n" "$_FLEET_PC"'; }
r_rule_rows_py() { python3 "$BIN/fleet_clients.py" '#{client_name} #{client_activity}|#{window_id}' "$REAL_TMUX" -L "$L"; }

# B — fleet_login_unused; before: the socket's u+x alone
r_unused() {
  printf '0 %s 0\n' "$(date +%s)" > "$WORK/sess/home"
  if [ "$1" = old ]; then if [ -x "$SOCK" ]; then echo used; else echo unused; fi; return; fi
  lib new 'if fleet_login_unused "$L"; then echo unused; else echo used; fi'
}

# C — ph_escalate, the whole phase: a window 1000 s into `needs`, a recording notifier
PH_NEW=$(fn_of "$BIN/tmux-dash-collect.sh" '^ph_escalate\\(\\) \\{')
PH_OLD=$(printf '%s\n' "$PH_NEW" | awk '/fleet_escalate_watched/ { print "  [ -z \"$(tmux -L \"$sock\" list-clients 2>/dev/null)\" ] || continue"; next } { print }')
printf '#!/bin/sh\nprintf "%%s\\n" "$1" >> "%s/notify.log"\n' "$WORK" > "$WORK/notify.sh"; chmod +x "$WORK/notify.sh"
r_escalate() {   # r_escalate <old|new> [FLEET_ESCALATE_PERSON_ONLY]
  local body=$PH_NEW; [ "$1" = old ] && body=$PH_OLD
  : > "$WORK/notify.log"
  T set-window-option -t "$WID" @claude_state needs; T set-window-option -t "$WID" @claude_state_ts "$(( $(date +%s) - 1000 ))"
  T set-window-option -u -t "$WID" @escalated 2>/dev/null
  PH="$body" FLEET_NOTIFY_CMD="$WORK/notify.sh" FLEET_ESCALATE_PERSON_ONLY="${2:-0}" \
    lib new 'US=$(printf "\t"); SOCKETS=$L; now() { date +%s; }; eval "$PH"; ph_escalate'
  printf 'sent=%s escalated=%s' "$(grep -c 'waiting for your input' "$WORK/notify.log")" \
    "$([ -n "$(T show-options -wqv -t "$WID" @escalated)" ] && echo yes || echo no)"
  T set-window-option -t "$WID" @claude_state 'done'
}

# D — dash-reap.sh have_client (bare tmux: the pane's own server)
HAVE_NEW=$(grep '^have_client() ' "$BIN/dash-reap.sh")
HAVE_OLD='have_client() { [ -n "$(tmux list-clients -F '"'#{client_name}'"' 2>/dev/null)" ]; }'
r_have() {
  local def=$HAVE_NEW; [ "$1" = old ] && def=$HAVE_OLD
  DEF="$def" TMUX="$SOCK,$$,0" lib new 'eval "$DEF"; if have_client; then echo yes; else echo no; fi'
}

# E — fleet-handoff-cycle.sh operator_present
OP_NEW=$(fn_of "$BIN/fleet-handoff-cycle.sh" '^operator_present\\(\\) \\{')
r_operator() {
  DEF="$OP_NEW" lib "$1" 'DEFER_SECS=30; SOCKET=$L; TM() { tmux -L "$SOCKET" "$@"; }; eval "$DEF"
    if operator_present; then echo present; else echo absent; fi'
}

# F — fleet-clear-send.sh's keypress gate (the `if [ "$DEFER" -gt 0 ]` block)
CLEAR_NEW=$(awk '/^if \[ "\$DEFER" -gt 0 \]; then/ { f = 1 } f { print } f && /^fi/ { exit }' "$BIN/fleet-clear-send.sh")
r_clear() {
  DEF="$CLEAR_NEW" lib "$1" 'DEFER=30; WIN=$WID; FID=x; short=x; sock=$L; tm() { tmux -L "$sock" "$@"; }
    die() { echo "refused:$1"; exit 0; }; eval "$DEF"; echo clear'
}

# G — the Python readers
cat > "$WORK/pyreaders.py" <<'PY'
import importlib.util, os, sys, time
BIN, L, WID, PANE, MODE, WHICH = sys.argv[1:7]
sys.path.insert(0, BIN)
import fleet_clients
if MODE == 'old':     # the rule taken out: every client a person's
    fleet_clients.persons = lambda out: [l.split(fleet_clients.SEP, 4)[-1] for l in out.splitlines() if l]
def load(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_').replace('.', '_'), os.path.join(BIN, name))
    mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
    return mod
if WHICH == 'dialog':
    m = load('fleet_dialog_answer.py')
    print('typing' if m.typing(L, {'window_id': WID, 'pane_id': PANE}).startswith('a keypress') else 'nobody')
else:
    m = load('fleet-loop.py')
    m.wait_reasons = lambda r: []
    print(m.hold({'fleet': {'session': L, 'window_id': WID, 'pane_id': PANE}}, int(time.time())) or 'free')
PY
r_dialog() { python3 "$WORK/pyreaders.py" "$BIN" "$L" "$WID" "$PANE" "$1" dialog 2>&1; }
r_loop()   { python3 "$WORK/pyreaders.py" "$BIN" "$L" "$WID" "$PANE" "$1" loop 2>&1; }

# ---- run: every reader, both ways, in every state ------------------------------------
READERS='rule unused have operator clear dialog loop'
put() { eval "V_$1=\$2"; }
get() { eval "printf '%s' \"\${V_$1:-}\""; }
T set-window-option -t "$WID" @claude_state 'done'
for st in none person internal both control; do
  state "$st"
  put "rule_new_$st" "$(r_rule_sh new)";       put "rule_old_$st" "$(r_rule_sh old)"
  put "rows_sh_$st" "$(r_rule_rows_sh)";       put "rows_py_$st" "$(r_rule_rows_py)"
  put "unused_new_$st" "$(r_unused new)";      put "unused_old_$st" "$(r_unused old)"
  put "have_new_$st" "$(r_have new)";          put "have_old_$st" "$(r_have old)"
  put "operator_new_$st" "$(r_operator new)";  put "operator_old_$st" "$(r_operator old)"
  put "clear_new_$st" "$(r_clear new)";        put "clear_old_$st" "$(r_clear old)"
  put "dialog_new_$st" "$(r_dialog new)";      put "dialog_old_$st" "$(r_dialog old)"
  put "loop_new_$st" "$(r_loop new)";          put "loop_old_$st" "$(r_loop old)"
  put "esc0_new_$st" "$(r_escalate new 0)";    put "esc_old_$st" "$(r_escalate old)"
  put "esc1_new_$st" "$(r_escalate new 1)"
done
state none

printf '%-9s %-14s %-14s %-14s %-14s %-14s\n' reader none person internal both control
for r in $READERS esc0 esc1; do
  printf '%-9s' "$r"; for st in none person internal both control; do printf ' %-14s' "$(get "${r}_new_$st")"; done; echo
done
printf '%-9s' 'esc(old)'; for st in none person internal both control; do printf ' %-14s' "$(get "esc_old_$st")"; done; echo
for r in $READERS; do
  printf '%-9s' "$r(old)"; for st in none person internal both control; do printf ' %-14s' "$(get "${r}_old_$st")"; done; echo
done

# A: the two halves agree, row for row
for st in none person internal both control; do
  is "A: shell and Python give the same people's rows — $st" "$(get "rows_sh_$st")" "$(get "rows_py_$st")"
done
is "A: no client → rc 1, 0 rows"                          '1:0' "$(get rule_new_none)"
is "A: a terminal client is a person"                     '0:1' "$(get rule_new_person)"
is "A: the resident control client alone is nobody"       '1:0' "$(get rule_new_internal)"
is "A: resident + terminal: one person"                   '0:1' "$(get rule_new_both)"
is "A: an UNMARKED control-mode client is a person"       '0:1' "$(get rule_new_control)"

# B–G: the four-state contract, per reader (the rule's own rows are A's)
for r in $READERS; do
  [ "$r" != rule ] || continue
  for st in none person both control; do
    is "$r: $st — unchanged (now == before)" "$(get "${r}_old_$st")" "$(get "${r}_new_$st")"
  done
  is   "$r: only the resident client == no client"          "$(get "${r}_new_none")" "$(get "${r}_new_internal")"
  isnt "$r: a person's client is seen"                      "$(get "${r}_new_none")" "$(get "${r}_new_person")"
  is   "$r: resident + person == person"                    "$(get "${r}_new_person")" "$(get "${r}_new_both")"
  isnt "$r: before, the resident client read as a person"   "$(get "${r}_old_none")" "$(get "${r}_old_internal")"
done
is "B: an unused login with only the resident client attached is unused" unused "$(get unused_new_internal)"
is "D: nobody to answer a y/n with only the resident client"             no     "$(get have_new_internal)"

# C: the default is the old phase, effect for effect; =1 is the rule
for st in none person internal both control; do
  is "C: FLEET_ESCALATE_PERSON_ONLY=0 (default) — $st: notifications and @escalated as before" \
    "$(get "esc_old_$st")" "$(get "esc0_new_$st")"
done
is "C: default — nobody attached escalates"                          'sent=1 escalated=yes' "$(get esc0_new_none)"
is "C: default — the resident client still suppresses (as shipped)"  'sent=0 escalated=no'  "$(get esc0_new_internal)"
is "C: =1 — only the resident client attached: escalates"            'sent=1 escalated=yes' "$(get esc1_new_internal)"
is "C: =1 — a person attached: no escalation"                        'sent=0 escalated=no'  "$(get esc1_new_person)"
is "C: =1 — resident + person: no escalation"                        'sent=0 escalated=no'  "$(get esc1_new_both)"
is "C: =1 — an unmarked control client is a person: no escalation"   'sent=0 escalated=no'  "$(get esc1_new_control)"
is "C: =1 — nobody attached escalates"                               'sent=1 escalated=yes' "$(get esc1_new_none)"
case "$PH_NEW" in *'fleet_escalate_watched "$sock" && continue'*) ok "C: ph_escalate asks fleet_escalate_watched" ;;
  *) st_miss "C: ph_escalate no longer asks fleet_escalate_watched" ;; esac

# G: the two readers this test does not drive read the same rows through the same calls
for f in fleet_transfer_source.py .fleet-transfer-wait.py; do
  if grep -q "fleet_clients.fmt(.#{client_activity} #{window_id}.)" "$BIN/$f" && grep -q 'in fleet_clients.persons(clients)' "$BIN/$f"; then
    ok "G: $f reads a keypress off fleet_clients (the rows A compares)"
  else st_miss "G: $f no longer reads its keypress rows through fleet_clients.fmt / persons"; fi
done

# ---- A, continued: hand-made markers, shell against Python ---------------------------------
# an unmarked control client, then a marker written for it by hand in each shape
state control
crow=$(T list-clients -F '#{client_pid} #{client_created} #{socket_path}')
cpid=${crow%% *}; rest=${crow#* }; ccr=${rest%% *}; csp=${rest#* }
ids=$(python3 -c 'import os,sys; s=os.stat(sys.argv[1]); print(s.st_dev, s.st_ino)' "$csp"); dev=${ids% *}; ino=${ids#* }
both_say() {   # both_say <what> <want rc:rows> — the marker file is already written
  is "A: marker $1 — shell" "$2" "$(r_rule_sh new)"
  is "A: marker $1 — Python" "$2" "$(python3 "$BIN/fleet_clients.py" '#{client_name}' "$REAL_TMUX" -L "$L" >"$WORK/py.out"; printf '%s:%s' "$?" "$(grep -c . "$WORK/py.out")")"
}
M="$csp.render-$cpid"
printf '{"pid": "%s", "created": "%s", "socket": [%s, %s]}' "$cpid" "$ccr" "$dev" "$ino" > "$M"
both_say "as fleet-render-watch.py writes it: internal" '1:0'
printf '{\n  "socket": [ %s ,\n %s ],\n  "note": "x",\n  "created": %s,\n  "pid": %s\n}\n' "$dev" "$ino" "$ccr" "$cpid" > "$M"
both_say "ints, reordered, pretty-printed, an extra key: internal" '1:0'
printf '{"pid": "%s", "created": "%s", "socket": [%s, %s]}' "$cpid" "$ccr" "$dev" "$((ino + 1))" > "$M"
both_say "of another socket (a replaced server): a person" '0:1'
printf '{"pid": "%s", "created": "%s", "socket": [%s, %s]}' "$cpid" "$((ccr + 1))" "$dev" "$ino" > "$M"
both_say "of another client generation (a reused pid): a person" '0:1'
printf '{"pid": "%s", "crea' "$cpid" > "$M"
both_say "torn: a person" '0:1'
is "B: a marked socket whose only client is a person's is in use" used "$(r_unused new)"
rm -f "$M"
# a marker its owner left behind (killed, never closed), a person attached / nobody
state person
printf '{"pid": "1", "created": "1", "socket": [%s, %s]}' "$dev" "$ino" > "$csp.render-1"
both_say "stale beside a terminal client: a person" '0:1'
is "B: a stale marker beside a person is in use" used "$(r_unused new)"
state none
is "B: a stale marker and nobody attached is unused" unused "$(r_unused new)"
rm -f "$csp.render-1"
# a view session's readers never see the resident client: it is attached to the fleet session
state internal
T new-session -d -t "$L" -s "$L@view-a" 2>/dev/null
is "view session: list-clients -t <view> does not list the fleet session's resident client" '' "$(T list-clients -t "=$L@view-a" -F x)"
is "view session: its #{session_attached} is 0 beside it" 0 "$(T display-message -p -t "=$L@view-a:" '#{session_attached}')"
T kill-session -t "=$L@view-a" 2>/dev/null

# ---- H: processes one call makes, before and after ------------------------------------------
# before = the old test (`$(tmux … list-clients)`, or the socket's u+x); the count
# is the kernel's pid counter — an upper bound, others' forks add to it — and the
# legs below are EQUALITIES of two counts, so they are asserted only when every
# asking had a quiet window (st_proc_quiet: 1 s, ≤ 2 forks) before it and after it
procs() {   # procs <snippet run with the lib loaded> → ST_PROCS of one run
  env FLEET_MACHINE_SESSIONS_DIR="$WORK/sess" L="$L" bash -c '. "$1/fleet-lib.sh" >/dev/null 2>&1; . "$1/selftest-lib.sh"
    old_any() { [ -n "$(tmux -L "$L" list-clients 2>/dev/null)" ]; }
    new_any() { fleet_person_clients "" tmux -L "$L"; }
    old_unused() {
      local f n ts z s d
      f="$(fleet_machine_sessions_dir)/$(fleet_machine_login)"
      { read -r n ts z < "$f"; } 2>/dev/null || return 1
      [ "$n" = 0 ] || return 1
      [ $(( $(date +%s) - ts )) -le 300 ] || return 1
      d="${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)"
      for s in "$@"; do [ -x "$d/$s" ] && return 1; done
      return 0
    }
    new_unused() { fleet_login_unused "$@"; }
    # the stat of the rule, spelled as fleet-lib.sh spells it for this OS (the one that works first)
    one_stat() {
      local v
      case "${OSTYPE:-}" in
        darwin*|*bsd*) v=$(stat -L -f "%d,%i" "$1" 2>/dev/null || stat -L -c "%d,%i" "$1" 2>/dev/null) ;;
        *) v=$(stat -L -c "%d,%i" "$1" 2>/dev/null || stat -L -f "%d,%i" "$1" 2>/dev/null) ;;
      esac
    }
    out=""
    for f in old_any new_any "old_unused $L" "new_unused $L" "fleet_escalate_watched $L" "one_stat /"; do
      st_proc_count 10 $f; out="$out ${ST_PROCS:-?}"
    done
    echo "$out"' _ "$BIN"
}
for st in none person internal both; do
  state "$st"; printf '0 %s 0\n' "$(date +%s)" > "$WORK/sess/home"
  # the least of two askings each: whatever else forks on the host only ever adds
  quiet=yes oa='' na='' ou='' nu='' ew='' os=''
  st_proc_quiet || quiet=no
  for _ in 1 2; do
    read -r a b c d e f <<EOF
$(procs)
EOF
    st_proc_quiet || quiet=no
    case "$a$b$c$d$e$f" in *[!0-9]*|'') quiet=no; continue ;; esac
    { [ -z "$oa" ] || [ "$a" -lt "$oa" ]; } && oa=$a; { [ -z "$na" ] || [ "$b" -lt "$na" ]; } && na=$b
    { [ -z "$ou" ] || [ "$c" -lt "$ou" ]; } && ou=$c; { [ -z "$nu" ] || [ "$d" -lt "$nu" ]; } && nu=$d
    { [ -z "$ew" ] || [ "$e" -lt "$ew" ]; } && ew=$e; { [ -z "$os" ] || [ "$f" -lt "$os" ]; } && os=$f
  done
  printf '  procs %-8s any-client: before %s, now %s · login_unused: before %s, now %s · escalate gate (default): %s · (one `$(stat)` here: %s)\n' \
    "$st" "$oa" "$na" "$ou" "$nu" "$ew" "$os"
  if [ "$quiet" = yes ]; then
    case "$st" in
      none|person) is "H: $st — fleet_person_clients costs what the old test did" "$oa" "$na"
                   is "H: $st — fleet_login_unused costs what it did" "$ou" "$nu" ;;
      *)           is "H: $st — fleet_person_clients is the one tmux + one stat" "$((oa + os))" "$na"
                   is "H: $st — fleet_login_unused asks the clients of a marked socket (one tmux, one stat)" "$((ou + oa + os))" "$nu" ;;
    esac
    is "H: $st — the escalate gate's default costs what the old test did" "$oa" "$ew"
  else
    ok "H: $st — host too busy to assert a process count (reported above)"
  fi
done
state none

# ---- I: the census ----------------------------------------------------------------------
# <file> <reading lines> <class>. A reading line is a non-comment line that spells
# `list-clients`, the rule (`fleet_person_clients`, `fleet_clients.fmt|persons|
# person_clients`), `#{session_attached}` or `#{window_active_clients}`. Classes:
#   rule      asks fleet_person_clients / fleet_clients (a person's client)
#   noctl     drops every control-mode client itself (#{client_control_mode}):
#             stricter than the rule — an unmarked control client is nobody there
#   view      asks a view session (`-t =<fleet>@view-<id>`) or a client by name /
#             pid: the resident client is attached to the fleet session, never
#             a view session, and is nobody's named client
#   any       means any client, or a server the resident client never attaches to
#   open      a person is meant and the resident client is still counted: left
#             as it was on purpose (see the PR / BREAK-IT), an owner's decision
# tmux-spinner.py and fleet-render-watch.py ARE the resident client and
# fleet_clients.py is the rule: not listed. tmux-dash-collect.sh's ph_escalate
# asks through fleet-lib.sh's fleet_escalate_watched (leg C holds it by name).
CENSUS='.fleet-transfer-wait.py 3 rule+open
dash-popup.sh 1 open
dash-reap.sh 1 rule
fleet-cleanup-idle.py 6 noctl+open
fleet-clear-send.sh 1 rule
fleet-client-lib.sh 1 noctl
fleet-client-retire.sh 1 any
fleet-handoff-cycle.sh 3 rule
fleet-lib.sh 7 rule+open
fleet-loop.py 1 rule
fleet-move-to-pod.sh 1 open
fleet-peerlink.py 1 rule
fleet-popup-lib.sh 1 view
fleet-reap-live.py 1 noctl
fleet-remote-view.sh 6 view
fleet-session-wrap.sh 1 open
fleet-status-7501.py 1 noctl
fleet-webterm.py 1 view
fleet_control.py 1 rule
fleet_dialog_answer.py 2 rule
fleet_notice.py 2 noctl
fleet_park_metrics.py 1 noctl
fleet_session_gate.py 1 noctl
fleet_thin_lease.py 1 view
fleet_transfer_source.py 2 rule
fleet_view.py 4 view'
census_now() {
  local f n
  for f in "$BIN"/* "$BIN"/.[a-z]*; do
    [ -f "$f" ] || continue
    case "${f##*/}" in *selftest*|tmux-spinner.py|fleet-render-watch.py|fleet_clients.py|*.txt|*.md) continue ;; esac
    n=$(grep -E 'list-clients|fleet_person_clients|fleet_clients\.(persons|fmt|person_clients)|#\{session_attached\}|#\{window_active_clients\}' "$f" 2>/dev/null | grep -cvE '^[[:space:]]*#')
    [ "$n" -gt 0 ] && printf '%s %s\n' "${f##*/}" "$n"
  done | LC_ALL=C sort
}
want=$(printf '%s\n' "$CENSUS" | awk '{ print $1, $2 }' | LC_ALL=C sort)
have=$(census_now)
if [ "$want" = "$have" ]; then ok "I: every reader of the attached clients in bin/ is classified ($(printf '%s\n' "$have" | grep -c .) files)"
else
  st_miss "I: a reader of the attached clients is not on this test's list (or left it)" \
    "$(diff <(printf '%s\n' "$want") <(printf '%s\n' "$have") | grep '^[<>]' | tr '\n' ' ') — a reader that means a PERSON asks fleet_person_clients (bin/fleet-lib.sh) / fleet_clients.persons (bin/fleet_clients.py); then set its line in CENSUS"
fi

printf '%d/%d checks passed\n' $((CHECKS - FAIL)) "$CHECKS"
st_done
