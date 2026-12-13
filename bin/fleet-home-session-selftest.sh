#!/bin/bash
# fleet-home-session-selftest.sh — `fleet claude` / `fleet codex` (issue #2264,
# EPIC #2259 C5): bin/fleet → bin/fleet-home-session.sh → the home machine's
# bin/fleet-client-place.sh `- home` over `fleet-thin.py --run` (issue #3004; the
# old client's own road went with it, issue #3008) → the thin client onto it.
#
#   A. the dispatch: `fleet codex hi there` places `- home --agent codex --new`
#      on the home (a fake ssh, FLEET_THIN_ARGV_CMD) with "hi there" in its body
#      file, and the thin client goes to the window the place answered
#      (FLEET_HOME_THIN_CMD); --node travels; a RESUME answer goes back to that
#      session; a refused place says why with its code and attaches nothing; a
#      bad option is exit 2 and places nothing; no terminal is exit 2
#   C. --node <m> (BREAK-IT cli-node-no-lease): THIS computer takes a lease of
#      its own (fleet-client-lease.py acquire, FLEET_CLIENT_LEASE_CMD) and places
#      `- home --node <m>` itself, signed by it (FLEET_HOME_PLACE_CMD) — never
#      the home's lease-less --run; the lease is given back, its directory gone;
#      `nohub` → the home's road; a lease that cannot be taken is exit 1, said
#   E. a home that never starts the agent (BREAK-IT cli-home-agent-not-here): its
#      REFUSED NOT_HERE, or an older home's DECLINED 「runs Codex only」, is placed
#      by this computer under its own lease as --node auto; any other refusal, or
#      no hub to ask, stays the home's answer
#   B. `fleet claude --here …` is `fleet run claude …`: the same script, the same
#      words, the same answer (here: FLEET_CRED_PROXY off → exit 3, one line)
#   D. `fleet-client-place.sh - home` is `- scratch`; a home with a repo is exit 2
#   F. the guard (#1931): a session's `fleet codex` is a client start; `--here` is not
#
# No tmux, no network. Exit 0 = pass.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
ROOT="$(cd "$BIN/.." && pwd)"
st_need python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/fhs-st.XXXXXX")" || exit 2
WORK="$(cd "$WORK" && pwd -P)"
mkdir -p "$WORK/home" "$WORK/tmp" "$WORK/rbin" "$WORK/conf"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' INT TERM HUP

export HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" XDG_CONFIG_HOME="$WORK/home/.config" XDG_CACHE_HOME="$WORK/home/.cache"
export FLEET_SKIP_GLOBAL_CONF=1 TMPDIR="$WORK/tmp" FLEET_NODE_STATE="$WORK/no-node"
unset TMUX TMUX_PANE FLEET_HUB_URL FLEET_HUB_TOKEN CCQUOTA_FLEET CCQUOTA_HUB_URL FLEET_HOME_THIN_CMD

FAIL=0; CHECKS=0
eq()   { CHECKS=$((CHECKS + 1)); if [ "$2" = "$3" ]; then st_ok_all "$1"; else st_miss "$1: expected [$3], got [$2]"; fi; }
has()  { CHECKS=$((CHECKS + 1)); case "$2" in *"$3"*) st_ok_all "$1" ;; *) st_miss "$1: [$2] lacks [$3]" ;; esac; }

# --- A. the dispatch ------------------------------------------------------------------
# the home's one-shot ssh: runs the command it was handed, here
cat > "$WORK/ssh.sh" <<'SH'
#!/bin/bash
for a in "$@"; do last=$a; done
eval "$last"
SH
printf '#!/bin/sh\nprintf %s\n' "'{\"argv\": [\"bash\", \"$WORK/ssh.sh\", \"home\"], \"host\": 2, \"route\": \"lan\"}\\n'" > "$WORK/argv.sh"
# the home's place: one line per call (its argv and a body file's text), then the answer in $WORK/answer
cat > "$WORK/rbin/fleet-client-place.sh" <<EOF
#!/bin/bash
{ printf 'place:%s' "\$*"
  prev=''; for a in "\$@"; do [ "\$prev" = --body-file ] && printf '|body=%s' "\$(cat "\$a")"; prev=\$a; done
  printf '\n'; } >> "$WORK/place.log"
cat "$WORK/answer"
exit "\$(cat "$WORK/answer.rc" 2>/dev/null || echo 0)"
EOF
export FLEET_THIN_ARGV_CMD="sh $WORK/argv.sh" FLEET_THIN_LOG="$WORK/thin.log" FLEET_REMOTE_BIN="$WORK/rbin"
home() {   # home <fleet args…> → $rc, $out; the place's calls in place.log, the thin client's target in want
  : > "$WORK/place.log"; rm -f "$WORK/want"
  out=$(FLEET_HOME_THIN_CMD="printf '%s' \"\$1\" > '$WORK/want'" sh "$BIN/fleet" "$@" 2>&1 </dev/null); rc=$?
}
printf 'LOCAL -\t@7 issue\n' > "$WORK/answer"; rm -f "$WORK/answer.rc"
home codex hi there
eq "A fleet codex hi there: exit 0" "$rc" 0
has "A the home places a new home codex session" "$(cat "$WORK/place.log")" "place:- home --agent codex --new --body-file "
has "A the first sentence rides in the body file" "$(cat "$WORK/place.log")" "|body=hi there"
eq "A one place, nothing else" "$(wc -l < "$WORK/place.log" | tr -d ' ')" 1
eq "A the thin client goes to the window placed" "$(cat "$WORK/want" 2>/dev/null)" "@7"
printf '#!/bin/sh\nprintf "nohub\\t\\t\\t\\t\\n"\n' > "$WORK/lease-nohub.sh"
FLEET_CLIENT_LEASE_CMD="sh $WORK/lease-nohub.sh" home claude --node mac-a
eq "A --node, no hub here: the home places it, no body, no --new" "$(cat "$WORK/place.log")" "place:- home --agent claude --node mac-a"
printf 'RESUME - U/f1/scratch-3\tback\n' > "$WORK/answer"
home claude
eq "A RESUME: back to that session" "$(cat "$WORK/want" 2>/dev/null)" "U/f1/scratch-3"
printf 'REFUSED -\t没有机器能开 — mac-c 满了\n' > "$WORK/answer"; echo 4 > "$WORK/answer.rc"
home claude
eq "A a refused place: its code" "$rc" 4
has "A …says why" "$out" "没有机器能开"
eq "A …and attaches nothing" "$([ -e "$WORK/want" ] && echo attached)" ""
rm -f "$WORK/answer.rc"
home codex --bogus
eq "A a bad option: exit 2" "$rc" 2
eq "A a bad option places nothing" "$(wc -l < "$WORK/place.log" | tr -d ' ')" 0
: > "$WORK/place.log"
sh "$BIN/fleet" codex hi </dev/null >/dev/null 2>&1; rc=$?
eq "A no terminal: exit 2, nothing placed" "$rc:$(wc -l < "$WORK/place.log" | tr -d ' ')" "2:0"

# --- C. --node: a lease of this computer's own, then the place --------------------------
cat > "$WORK/lease.sh" <<EOF
#!/bin/sh
printf '%s|%s\n' "\$*" "\$FLEET_CLIENT_DIR" >> "$WORK/lease.log"
[ "\$1" = acquire ] || exit 0
[ -e "$WORK/lease.fail" ] && { echo "hub said no" >&2; exit 1; }
printf 'k\n' > "\$FLEET_CLIENT_KEY_FILE"; printf 'active\tL1\tdev\t\t\n'
EOF
cat > "$WORK/hplace.sh" <<EOF
#!/bin/bash
{ printf 'hplace:%s|lease=%s' "\$*" "\$(cat "\$FLEET_CLIENT_DIR/client.lease" 2>/dev/null)"
  prev=''; for a in "\$@"; do [ "\$prev" = --body-file ] && printf '|body=%s' "\$(cat "\$a")"; prev=\$a; done
  printf '\n'; } >> "$WORK/hplace.log"
printf 'REMOTE m2 op9 done U/f2/scratch-9\tok\n'
EOF
: > "$WORK/lease.log"; : > "$WORK/hplace.log"; rm -f "$WORK/lease.fail"
export FLEET_CLIENT_LEASE_CMD="sh $WORK/lease.sh" FLEET_HOME_PLACE_CMD="bash $WORK/hplace.sh"
home --test-identity codex --node m2 只回复 OK
eq "C --node m2: exit 0" "$rc" 0
eq "C …the home's lease-less road is not asked" "$(cat "$WORK/place.log")" ""
has "C …this computer places it under its lease" "$(cat "$WORK/hplace.log")" "hplace:- home --agent codex --node m2 --new --body-file "
has "C …signed by the lease it took" "$(cat "$WORK/hplace.log")" "|lease=L1"
has "C …the first sentence rides" "$(cat "$WORK/hplace.log")" "|body=只回复 OK"
ld=$(sed -n '1s/^acquire|//p' "$WORK/lease.log")
eq "C …the lease given back" "$(sed -n 2p "$WORK/lease.log")" "release --lease L1|$ld"
eq "C …its directory gone" "$([ -n "$ld" ] && [ ! -e "$ld" ] && echo gone)" "gone"
eq "C …the thin client onto the session there" "$(cat "$WORK/want" 2>/dev/null)" "U/f2/scratch-9"
: > "$WORK/hplace.log"; touch "$WORK/lease.fail"
home --test-identity codex --node m2
eq "C no lease to be had: exit 1" "$rc" 1
has "C …said as that" "$out" "拿不到客户端租约"
CHECKS=$((CHECKS + 1)); case "$out" in *连不上入口*) st_miss "C no lease said as 连不上入口: $out" ;; *) st_ok_all "C …never 连不上入口" ;; esac
eq "C …nothing placed anywhere" "$(cat "$WORK/place.log" "$WORK/hplace.log")" ""
unset FLEET_CLIENT_LEASE_CMD FLEET_HOME_PLACE_CMD; rm -f "$WORK/lease.fail"

# --- E. a home that never starts the agent (BREAK-IT cli-home-agent-not-here) --------
# a Codex-only pod home answers REFUSED NOT_HERE (an older one: its spawner's
# DECLINED 「runs Codex only」): this computer then places it under its own lease
# as --node auto, and the thin client lands on the session there
export FLEET_CLIENT_LEASE_CMD="sh $WORK/lease.sh" FLEET_HOME_PLACE_CMD="bash $WORK/hplace.sh"
for ans in "REFUSED NOT_HERE	这台 (pod) 不开 claude 会话|4" \
           "DECLINED pod - 1	dash-raw-session: this machine runs Codex only (FLEET_EXEC_REGION=cn-codex) — no Claude session starts here|5"; do
  printf '%s\n' "${ans%|*}" > "$WORK/answer"; printf '%s\n' "${ans##*|}" > "$WORK/answer.rc"
  : > "$WORK/lease.log"; : > "$WORK/hplace.log"
  home --test-identity claude 只回复 OK
  w=${ans%% *}
  eq "E $w: exit 0" "$rc" 0
  has "E $w: the home was asked first" "$(cat "$WORK/place.log")" "place:- home --agent claude --new --body-file "
  has "E $w: …then the hub places it as --node auto, under this computer's lease" "$(cat "$WORK/hplace.log")" "hplace:- home --agent claude --node auto --new --body-file "
  has "E $w: …the first sentence rides" "$(cat "$WORK/hplace.log")" "|body=只回复 OK"
  eq "E $w: …the lease given back" "$(sed -n 2p "$WORK/lease.log" | cut -d'|' -f1)" "release --lease L1"
  eq "E $w: …the thin client onto the session there" "$(cat "$WORK/want" 2>/dev/null)" "U/f2/scratch-9"
done
# any other refusal stays the home's answer: nothing asked of the hub
printf 'DECLINED pod - 2\tfull\n' > "$WORK/answer"; echo 5 > "$WORK/answer.rc"; : > "$WORK/hplace.log"
home --test-identity claude hi
eq "E another refusal: its code" "$rc" 5
eq "E …the hub is not asked" "$(cat "$WORK/hplace.log")" ""
# no hub to ask: the home's answer stands
printf 'REFUSED NOT_HERE\tnot here\n' > "$WORK/answer"; echo 4 > "$WORK/answer.rc"
FLEET_CLIENT_LEASE_CMD="sh $WORK/lease-nohub.sh" home --test-identity claude hi
eq "E no hub: the home's code" "$rc" 4
has "E …and its words" "$out" "not here"
unset FLEET_CLIENT_LEASE_CMD FLEET_HOME_PLACE_CMD; rm -f "$WORK/answer.rc"

# --- B. --here is fleet run -----------------------------------------------------------
oa=$(FLEET_CRED_PROXY=0 sh "$BIN/fleet" claude --here --model x 2>&1); ra=$?
ob=$(FLEET_CRED_PROXY=0 sh "$BIN/fleet" run claude --model x 2>&1); rb=$?
eq "B fleet claude --here answers as fleet run claude" "$ra|$oa" "$rb|$ob"
eq "B (switched off: exit 3)" "$ra" 3
oa=$(FLEET_CRED_PROXY=0 sh "$BIN/fleet" codex hi --here 2>&1); ra=$?
ob=$(FLEET_CRED_PROXY=0 sh "$BIN/fleet" run codex hi 2>&1); rb=$?
eq "B --here anywhere: the other words are fleet run's" "$ra|$oa" "$rb|$ob"

# --- D. client-place: home = a no-repo scratch ----------------------------------------
bash "$BIN/fleet-client-place.sh" o/a home >/dev/null 2>&1; rc=$?
eq "D a home with a repo: exit 2" "$rc" 2

# --- F. the guard ---------------------------------------------------------------------
g() { printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$1" \
        | env -u FLEET_HUB FLEET_WORKER_CRED=fwc1.x FLEET_HEAVY=0 FLEET_LIB=/nonexistent python3 "$ROOT/hooks/bash-guard.py" >/dev/null 2>&1
      echo $?; }
eq "F a session's fleet codex is a client start" "$(g 'fleet codex hi')" 2
eq "F fleet claude --here is not" "$(g 'fleet claude --here')" 0
eq "F fleet --test-identity codex passes" "$(g 'fleet --test-identity codex')" 0

printf '%s checks, %s failed\n' "$CHECKS" "$FAIL"
st_done
