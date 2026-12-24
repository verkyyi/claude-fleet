#!/bin/bash
# fleet-pool-launch-selftest.sh — bin/fleet-pool-launch.sh (with bin/fleet-pool-lib.sh
# and bin/fleet-run-assert.py), the launcher Claude Code starts its own processes
# through (CLAUDE_CODE_PROCESS_WRAPPER) so a managed login's background sessions run
# on the shared subscriptions; and what turns it on: bin/fleet-hooks-merge.py
# `wrapper` and the conf pass of bin/fleet-install-apply.sh (FLEET_POOL_LAUNCH,
# set with bin/fleet-conf.sh). BREAK-IT `cred-pool-bg-no-pass` holds the legs by name.
#
# A stand-in fleet-session-cred.sh (FLEET_POOL_SESSION_CRED), a stand-in proxy for
# `node-hash`, and a stand-in for the Claude Code binary that writes down what it
# was started with. Every launcher run gets an environment built from nothing
# (env -i): what the program sees is what the launcher handed on.
#
#   A  a process with no pass mints one of its own — wired as the runner wires
#      claude, the pass held by the process itself (the pid survives the exec)
#   B  the launcher contract: argv byte for byte, the directory, stdin, stdout and
#      stderr, the inherited environment whole — on every road
#   C  the decision rules, in order: off · a re-exec of itself reuses · the terminal
#      host needs none · a Fleet session's own process passes through · the
#      background service and each child of it mint their own
#   D  any failure ⇒ the process starts unchanged and ONE line says why; a mint
#      that hangs, one that answers and lingers, a keeper that hangs: the launcher
#      still reaches exec inside its budget
#   E  the worker assertion: signed here always, verified, in no argv / log / output
#   F  FLEET_POOL_LAUNCH_TRACE=1 logs each decision, never a secret
#   G  the settings key: set / kept / removed (fleet-hooks-merge.py wrapper)
#   H  the conf pass: default off · on for a managed login · off again with the
#      switch, ~/.fleet-pool-off, a released login · a person's value never touched
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_sandbox "${TMPDIR:-/tmp}/poollaunch.XXXXXX" physical
st_tally count miss
cleanup() {
  local p
  for p in $(cat "$WORK"/*.pid 2>/dev/null); do kill -KILL "$p" 2>/dev/null; done
  rm -rf "$WORK"
}
trap cleanup EXIT

mkdir -p "$WORK/fl/bin" "$WORK/home" "$WORK/conf" "$WORK/prog" "$WORK/a dir"
cp "$BIN/fleet-pool-launch.sh" "$BIN/fleet-pool-lib.sh" "$BIN/fleet-pool-run.sh" "$BIN/fleet-run-assert.py" "$WORK/fl/bin/"
chmod +x "$WORK/fl/bin/fleet-pool-launch.sh"
L="$WORK/fl/bin/fleet-pool-launch.sh"
PROG="$WORK/prog/claude"
LOG="$WORK/conf/logs/pool-launch.log"

cat > "$WORK/fl/bin/fleet-cred-proxy.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$POOL_T/proxy.calls"
[ "$1" = node-hash ] && [ -n "${POOL_NODE_HASH:-}" ] || { echo 'fleet-cred-proxy: node-hash: no answer' >&2; exit 1; }
printf '%s\n' "$POOL_NODE_HASH"
SH
# the mint: says what it was asked (argv, holder, assertion, stdin) and answers as told
cat > "$WORK/sc.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$POOL_T/sc.calls"
[ "$1" = mint ] || exit 0
printf '%s\n' "${FLEET_WORKER_ASSERT:-}" > "$POOL_T/assert"
printf '%s\n' "${FLEET_SESSION_WRAP:-}" >> "$POOL_T/wraps"
cat > "$POOL_T/mint.stdin"
echo 'the mint says this on stderr: fcp1.STDERR-SECRET' >&2
case "${POOL_MINT:-ok}" in
  ok)      printf 'direct\t18923\tfcp1.SECRET-%s\n' "$$" ;;
  central) [ -n "${FLEET_WORKER_ASSERT:-}" ] || {
             echo 'fleet-session-cred: central route: this session has no worker assertion (FLEET_WORKER_CRED, a hub) — no pass' >&2; exit 1; }
           printf 'central\t18924\tfcp-h2.PASS.SIG\n' ;;
  rc*)     exit "${POOL_MINT#rc}" ;;
  garbage) echo 'not an answer' ;;
  noport)  printf 'direct\tabc\tfcp1.SECRET\n' ;;
  nocred)  printf 'direct\t18923\t\n' ;;
  hang)    echo $$ > "$POOL_T/hang.pid"; sleep 30 & echo $! > "$POOL_T/hangchild.pid"; wait ;;
  linger)  sleep 30 & echo $! > "$POOL_T/linger.pid"; printf 'direct\t18923\tfcp1.SECRET-%s\n' "$$" ;;
esac
SH
# the Claude Code binary's stand-in
cat > "$PROG" <<'SH'
#!/bin/bash
printf '%s\0' "$@" > "$POOL_T/argv.bin"
pwd -P > "$POOL_T/prog.cwd"
env | grep -vE '^(_|SHLVL|PWD|OLDPWD)=' | LC_ALL=C sort > "$POOL_T/prog.env"
cat > "$POOL_T/prog.stdin"
printf 'pid=%s arg1=%s base=%s tok=%s marker=%s sid=%s\n' "$$" "${1:-}" "${ANTHROPIC_BASE_URL:-}" \
  "${CLAUDE_CODE_OAUTH_TOKEN:-}" "${FLEET_POOL_LAUNCH_PID:-}" "${FLEET_POOL_LAUNCH_SID:-}" >> "$POOL_T/prog.log"
printf 'PROG-STDOUT\n'; printf 'PROG-STDERR\n' >&2
case "${PROG_ACT:-}" in
  reexec) PROG_ACT='' exec "$PROG_LAUNCHER" "$0" again ;;         # the same process, through the launcher again
  child)  PROG_ACT='' "$PROG_LAUNCHER" "$0" its-child </dev/null >/dev/null 2>&1 ;;   # a process it starts
esac
exit 0
SH
chmod +x "$WORK/fl/bin/fleet-cred-proxy.sh" "$WORK/sc.sh" "$PROG"

# lrun [VAR=value…] <command…> — one run in an environment built from nothing
lrun() {
  : > "$WORK/sc.calls"; : > "$WORK/proxy.calls"; : > "$WORK/assert"; : > "$WORK/wraps"; : > "$WORK/prog.log"
  rm -f "$WORK/argv.bin" "$WORK/prog.env" "$WORK/prog.stdin" "$WORK/mint.stdin" "$WORK/prog.cwd" "$LOG"
  env -i HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" POOL_T="$WORK" PATH=/usr/bin:/bin \
      FLEET_POOL_SESSION_CRED="$WORK/sc.sh" PROG_LAUNCHER="$L" "$@" > "$WORK/out" 2> "$WORK/err"
}
field() { sed -n "${2:-1}p" "$WORK/prog.log" | tr ' ' '\n' | sed -n "s/^$1=//p"; }
mints() { grep -c '^mint ' "$WORK/sc.calls"; }
logged() { if [ -f "$LOG" ]; then wc -l < "$LOG" | tr -d ' '; else echo 0; fi; }
now_ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }
# clean <leg> — the launcher itself put nothing on stdout or stderr
clean() {
  st_eq "$1-stdout" "PROG-STDOUT" "$(cat "$WORK/out")"
  st_eq "$1-stderr" "PROG-STDERR" "$(cat "$WORK/err")"
}
# secretless <leg> — no credential in any argv, the log, or what the launcher printed
secretless() {
  local f
  for f in "$WORK/sc.calls" "$WORK/proxy.calls" "$LOG" "$WORK/out" "$WORK/err"; do
    [ -f "$f" ] || continue
    st_hasnt "$1-no-secret:${f##*/}" "$(cat "$f")" "SECRET"
    st_hasnt "$1-no-pass:${f##*/}" "$(cat "$f")" "fcp"
  done
}

# ---- A. a process with no pass mints its own ---------------------------------
lrun ANTHROPIC_API_KEY=sk-own ANTHROPIC_AUTH_TOKEN=own CLAUDE_CODE_USE_BEDROCK=1 CLAUDE_CODE_USE_VERTEX=1 \
     CLAUDE_CODE_USE_FOUNDRY=1 CLAUDE_SECURESTORAGE_CONFIG_DIR=/x "$L" "$PROG" --bg-spare 3 < /dev/null
pid=$(field pid)
st_eq mint-wired-base "http://127.0.0.1:18923" "$(field base)"
st_has mint-wired-token "$(field tok)" "fcp1.SECRET-"
st_eq mint-marker-is-the-process "$pid" "$(field marker)"
st_has mint-sid-exported "$(field sid)" "pool-bg-$pid-"
st_eq mint-holder-is-the-process "$pid" "$(cat "$WORK/wraps")"
st_eq mint-asked-once "mint --provider claude --sid $(field sid)" "$(cat "$WORK/sc.calls")"
st_eq mint-stdin-is-devnull "" "$(cat "$WORK/mint.stdin")"
got=$(grep -E '^(ANTHROPIC_|CLAUDE_)' "$WORK/prog.env" | sed 's/SECRET-[0-9]*/SECRET/')
want="ANTHROPIC_BASE_URL=http://127.0.0.1:18923
CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
CLAUDE_CODE_OAUTH_TOKEN=fcp1.SECRET"
st_eq mint-exports-and-unsets "$want" "$got"
st_eq mint-quiet-log 0 "$(logged)"
clean mint; secretless mint
# the runner's claude branch, the same program, the same stubs: the same wiring
mkdir -p "$WORK/rpath"; ln -sf "$PROG" "$WORK/rpath/claude"
lrun ANTHROPIC_API_KEY=sk-own ANTHROPIC_AUTH_TOKEN=own CLAUDE_CODE_USE_BEDROCK=1 CLAUDE_CODE_USE_VERTEX=1 \
     CLAUDE_CODE_USE_FOUNDRY=1 CLAUDE_SECURESTORAGE_CONFIG_DIR=/x PATH="$WORK/rpath:/usr/bin:/bin" \
     bash "$WORK/fl/bin/fleet-pool-run.sh" claude --bg-spare 3 < /dev/null
st_eq wiring-same-as-runner "$got" "$(grep -E '^(ANTHROPIC_|CLAUDE_)' "$WORK/prog.env" | sed 's/SECRET-[0-9]*/SECRET/')"

# ---- B. the launcher contract, on every road ---------------------------------
# an argv with everything a shell could mangle, a directory with a space, stdin
ARGS=('' 'a b' $'two\nlines' '--flag=va lue' '--flag' 'va lue' '*' '$HOME' '`id`' '--' '-n' 'ünï' "it's" '"q"')
( cd "$WORK/a dir" && env -i POOL_T="$WORK" PATH=/usr/bin:/bin "$PROG" "${ARGS[@]}" < /dev/null > /dev/null 2>&1 )
cp "$WORK/argv.bin" "$WORK/argv.want"
# the environment the program must see again, whole — names the launcher's own
# working variables would collide with were they not `_fpl_…`
KEEP=(BIN=keep SC=keep sid=keep kind=keep rc=keep px=keep cred=keep port=keep route=keep wa=keep ms=keep
      POOL_CRED=keep TMPDIR=/tmp/keep LANG=C.UTF-8 EMPTY= 'SPACED=a b  c' FLEET_WORKER_ASSERT=fwa1.inherited.sig)
contract() {   # <leg> <mints wanted> [VAR=value…] — the same argv, directory, stdin and environment
  local leg=$1 n=$2; shift 2
  ( cd "$WORK/a dir" && printf 'one\ntwo\n' | lrun "${KEEP[@]}" "$@" "$L" "$PROG" "${ARGS[@]}" )
  cmp -s "$WORK/argv.want" "$WORK/argv.bin" || st_miss "$leg-argv" "the program's argv is not byte for byte what the launcher was given"
  st_eq "$leg-cwd" "$WORK/a dir" "$(cat "$WORK/prog.cwd")"
  st_eq "$leg-stdin" "one two" "$(tr '\n' ' ' < "$WORK/prog.stdin" | sed 's/ $//')"
  st_eq "$leg-mints" "$n" "$(mints)"
  clean "$leg"
  # the inherited environment: every variable back, byte for byte (the wiring apart)
  ( cd "$WORK/a dir" && printf 'one\ntwo\n' | env -i HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" POOL_T="$WORK" PATH=/usr/bin:/bin \
      FLEET_POOL_SESSION_CRED="$WORK/sc.sh" PROG_LAUNCHER="$L" "${KEEP[@]}" "$@" \
      env | grep -vE '^(_|SHLVL|PWD|OLDPWD)=' | LC_ALL=C sort > "$WORK/env.want" )
  local wired='^(ANTHROPIC_BASE_URL|CLAUDE_CODE_OAUTH_TOKEN|CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC|FLEET_POOL_LAUNCH_PID|FLEET_POOL_LAUNCH_SID)='
  if [ "$n" = 0 ]; then wired='^$'; fi
  st_eq "$leg-environment-whole" "$(grep -vE "$wired" "$WORK/env.want")" "$(grep -vE "$wired" "$WORK/prog.env")"
}
contract road-mint 1
contract road-off 0 FLEET_SHELL_POOL=0
contract road-passthrough 0 FLEET_CRED_SID=w-1 CLAUDE_CODE_OAUTH_TOKEN=fcp1.own ANTHROPIC_BASE_URL=http://127.0.0.1:1
contract road-failed 1 POOL_MINT=rc1 ANTHROPIC_API_KEY=sk-own
st_has road-failed-key-kept "$(cat "$WORK/prog.env")" "ANTHROPIC_API_KEY=sk-own"
# the script itself: it ends in exec "$@", never changes directory, hands no
# credential to a here-string (bash keeps one in a temp file)
st_eq ends-in-exec 'exec "$@"' "$(grep -v '^[[:space:]]*$' "$BIN/fleet-pool-launch.sh" | tail -1)"
st_eq no-cd "" "$(grep -nE '(^|[;&|({ ])cd ' "$BIN/fleet-pool-launch.sh" | grep -v '^[0-9]*:[[:space:]]*#')"
st_eq no-here-string "" "$(grep -n '<<<' "$BIN/fleet-pool-launch.sh" "$BIN/fleet-pool-lib.sh")"

# ---- C. the decision rules ---------------------------------------------------
# 1 · off
touch "$WORK/home/.fleet-pool-off"
lrun "$L" "$PROG" x < /dev/null
st_eq off-file "0:" "$(mints):$(field base)"
rm -f "$WORK/home/.fleet-pool-off"
lrun FLEET_SHELL_POOL=0 "$L" "$PROG" daemon run < /dev/null
st_eq off-env "0:" "$(mints):$(field base)"
# 2 · a re-exec of the very process that minted keeps its pass: one mint, one credential
lrun PROG_ACT=reexec "$L" "$PROG" first < /dev/null
st_eq reexec-two-starts "first again" "$(field arg1 1) $(field arg1 2)"
st_eq reexec-same-process "$(field pid 1)" "$(field pid 2)"
st_eq reexec-one-mint 1 "$(mints)"
st_eq reexec-pass-kept "$(field tok 1)" "$(field tok 2)"
st_eq reexec-marker-kept "$(field pid 1):$(field sid 1)" "$(field marker 2):$(field sid 2)"
# the marker of ANOTHER process (the one that started this one) is no pass of ours
lrun FLEET_POOL_LAUNCH_PID=1 CLAUDE_CODE_OAUTH_TOKEN=fcp1.parent ANTHROPIC_BASE_URL=http://127.0.0.1:1 "$L" "$PROG" x < /dev/null
st_eq marker-of-another-mints "1:$(field pid)" "$(mints):$(field marker)"
st_has marker-of-another-own-pass "$(field tok)" "fcp1.SECRET-"
# 3 · the terminal host makes no model call
for a in '--bg-pty-host' '--bg-pty-host=/tmp/s'; do
  lrun FLEET_POOL_LAUNCH_PID=1 "$L" "$PROG" "$a" /tmp/s < /dev/null
  st_eq "pty-host-no-mint[$a]" "0:1" "$(mints):$(field marker)"
done
# … and what only looks like it mints
for a in '--bg-spare' '--bg-pty-hostess' 'bg-pty-host-x'; do
  lrun "$L" "$PROG" "$a" < /dev/null
  st_eq "unsure-mints[$a]" 1 "$(mints)"
done
lrun "$L" "$PROG" -p -- --bg-pty-host < /dev/null
st_eq pty-host-after-dashdash-is-a-word 1 "$(mints)"
# 4 · a Fleet session's own process (an update relaunch, a teammate pane) keeps the session's pass
for kv in FLEET_CRED_SID=w-1 FLEET_POOL_SID=pool-1; do
  for t in fcp1.own fcp-h1.a.b fcp-h2.a.b; do
    lrun "$kv" CLAUDE_CODE_OAUTH_TOKEN="$t" ANTHROPIC_BASE_URL=http://127.0.0.1:1 "$L" "$PROG" --resume x < /dev/null
    st_eq "passthrough[${kv%%=*} ${t%%.*}]" "0:$t:http://127.0.0.1:1:" "$(mints):$(field tok):$(field base):$(field marker)"
  done
done
# not such a session: a token that is not a Fleet pass, or a pass with no session behind it
lrun FLEET_CRED_SID=w-1 CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-own "$L" "$PROG" --resume x < /dev/null
st_eq own-login-token-mints 1 "$(mints)"
lrun CLAUDE_CODE_OAUTH_TOKEN=fcp1.stray ANTHROPIC_BASE_URL=http://127.0.0.1:1 "$L" "$PROG" --resume x < /dev/null
st_eq pass-with-no-session-mints 1 "$(mints)"
# a child of the background service that was itself started inside a fleet session: its own
lrun FLEET_POOL_LAUNCH_PID=1 FLEET_CRED_SID=w-1 CLAUDE_CODE_OAUTH_TOKEN=fcp1.service "$L" "$PROG" --bg-spare < /dev/null
st_eq service-child-in-session-mints 1 "$(mints)"
# 5 · the background service ALWAYS gets its own — its starter's pass dies with the starter
for kv in FLEET_CRED_SID=w-1 FLEET_POOL_SID=pool-1; do
  lrun "$kv" CLAUDE_CODE_OAUTH_TOKEN=fcp1.own ANTHROPIC_BASE_URL=http://127.0.0.1:1 "$L" "$PROG" daemon run < /dev/null
  st_eq "service-mints-its-own[${kv%%=*}]" "1:http://127.0.0.1:18923:$(field pid)" "$(mints):$(field base):$(field marker)"
  st_has "service-own-pass[${kv%%=*}]" "$(field tok)" "fcp1.SECRET-"
done
# … and every process it starts mints again: two passes, two holders, two sids
lrun PROG_ACT=child "$L" "$PROG" daemon run < /dev/null
st_eq service-and-child-two-mints 2 "$(mints)"
st_eq service-and-child-two-holders "$(field pid 1) $(field pid 2)" "$(tr '\n' ' ' < "$WORK/wraps" | sed 's/ $//')"
[ "$(field pid 1)" != "$(field pid 2)" ] || st_miss service-child-is-another-process "the child ran in the service's own process"
[ "$(field tok 1)" != "$(field tok 2)" ] || st_miss service-child-own-pass "the child calls with the service's pass"
[ "$(field sid 1)" != "$(field sid 2)" ] || st_miss service-child-own-sid "the child's pass has the service's sid"
st_eq service-child-marker-is-its-own "$(field pid 2)" "$(field marker 2)"

# ---- D. any failure: the process starts unchanged, one line says why ------------
# failed <leg> <words in the log> [VAR=value…]
failed() {
  local leg=$1 words=$2; shift 2
  lrun ANTHROPIC_API_KEY=sk-own CLAUDE_CODE_OAUTH_TOKEN=tok-own "$@" "$L" "$PROG" --bg-spare 7 < /dev/null
  st_eq "$leg-started" "--bg-spare" "$(field arg1)"
  st_eq "$leg-env-untouched" "::tok-own" "$(field base):$(field marker):$(field tok)"
  st_has "$leg-key-kept" "$(cat "$WORK/prog.env")" "ANTHROPIC_API_KEY=sk-own"
  st_eq "$leg-one-line" 1 "$(logged)"
  st_has "$leg-says-why" "$(cat "$LOG" 2>/dev/null)" "$words"
  st_has "$leg-says-who" "$(cat "$LOG" 2>/dev/null)" "pid=$(field pid) session: "
  st_hasnt "$leg-no-argv-in-log" "$(cat "$LOG" 2>/dev/null)" "bg-spare"
  clean "$leg"; secretless "$leg"
}
failed mint-refused 'the mint failed (rc 1) — started without a pass' POOL_MINT=rc1
failed proxy-off 'switched off for this login (rc 3)' POOL_MINT=rc3
failed nothing-bound 'no account to bind (rc 4)' POOL_MINT=rc4
failed proxy-down 'is not answering (rc 6)' POOL_MINT=rc6
failed answer-garbage 'answered the mint with no session pass' POOL_MINT=garbage
failed answer-no-port 'answered the mint with no session pass' POOL_MINT=noport
failed answer-no-credential 'answered the mint with no session pass' POOL_MINT=nocred
failed no-mint-script 'the mint failed (rc 1)' FLEET_POOL_SESSION_CRED="$WORK/nowhere.sh"
failed python-not-there 'python3 could not run the mint (rc 127)' FLEET_POOL_LAUNCH_PYTHON="$WORK/nowhere/python3"
printf '#!/nowhere/interpreter\n' > "$WORK/badpy"; chmod +x "$WORK/badpy"
failed python-not-runnable 'python3 could not run the mint (rc 12' FLEET_POOL_LAUNCH_PYTHON="$WORK/badpy"
mkdir -p "$WORK/nolib"; cp "$BIN/fleet-pool-launch.sh" "$WORK/nolib/"; chmod +x "$WORK/nolib/fleet-pool-launch.sh"
lrun CLAUDE_CODE_OAUTH_TOKEN=tok-own "$WORK/nolib/fleet-pool-launch.sh" "$PROG" x < /dev/null
st_eq no-lib-started "x:0:tok-own" "$(field arg1):$(mints):$(field tok)"
st_has no-lib-says-why "$(cat "$LOG" 2>/dev/null)" "no fleet-pool-lib.sh beside the launcher"
clean no-lib
# a log that cannot be written is no reason not to start
lrun FLEET_CONF_DIR=/dev/null/nowhere POOL_MINT=rc1 "$L" "$PROG" x < /dev/null
st_eq unwritable-log-started "x" "$(field arg1)"; clean unwritable-log
# gone <leg> <pid file> — the process it names is not left running
gone() {
  local p i=0; p=$(cat "$2" 2>/dev/null)
  [ -n "$p" ] || { st_miss "$1" "no pid was written to ${2##*/}"; return; }
  while kill -0 "$p" 2>/dev/null && [ "$i" -lt 20 ]; do sleep 0.1; i=$((i + 1)); done
  ! kill -0 "$p" 2>/dev/null || st_miss "$1" "pid $p (${2##*/}) is still running"
}
# timed <leg> <at least ms> <under ms> <command…> — how long one start took, the
# program's own start included. A reading under the bound proves the launcher can
# make it; one over it on a busy runner proves nothing, so the bound is red only
# when three starts in a row are over. Too FAST is red at once.
timed() {
  local leg=$1 lo=$2 hi=$3 t0 t n=3; shift 3
  while :; do
    t0=$(now_ms); "$@"; t=$(( $(now_ms) - t0 ))
    [ "$t" -ge "$lo" ] || { st_miss "$leg" "took ${t} ms — under ${lo} ms, the deadline was not waited for"; return; }
    [ "$t" -lt "$hi" ] && return
    n=$((n - 1))
    [ "$n" -gt 0 ] || { st_miss "$leg" "took ${t} ms three times over, wanted under ${hi} ms"; return; }
    rm -f "$WORK/hang.pid" "$WORK/hangchild.pid" "$WORK/keeper.pid"
  done
}
# the mint hangs, and its child keeps the pipe open: out at the default 2.2 s —
# under Claude Code's three — the whole group killed, the process started plain
timed hang-default-budget 2000 3000 failed mint-hangs 'did not answer within 2200 ms' POOL_MINT=hang
gone hang-mint-killed "$WORK/hang.pid"; gone hang-mint-child-killed "$WORK/hangchild.pid"
rm -f "$WORK/hang.pid" "$WORK/hangchild.pid"
timed hang-short-budget 300 1500 failed mint-hangs-400 'did not answer within 400 ms' POOL_MINT=hang FLEET_POOL_LAUNCH_MS=400
gone hang-400-mint-killed "$WORK/hang.pid"; rm -f "$WORK/hang.pid" "$WORK/hangchild.pid"
# a budget that is no budget is the default (never more than Claude Code allows)
timed budget-absurd-is-default 2000 3000 failed mint-hangs-absurd 'did not answer within 2200 ms' POOL_MINT=hang FLEET_POOL_LAUNCH_MS=600000
rm -f "$WORK/hang.pid" "$WORK/hangchild.pid"
for v in 0 050 9 abc 2601 -5 1.5; do
  lrun FLEET_POOL_LAUNCH_MS="$v" "$L" "$PROG" x < /dev/null
  st_eq "budget-invalid-still-mints[$v]" 1 "$(mints)"
done
# the mint answers and exits while something it started still holds its stdout:
# the answer is read by its line, not by the pipe closing
timed linger-not-waited-for 0 1500 lrun POOL_MINT=linger "$L" "$PROG" x < /dev/null
st_has linger-wired "$(field tok)" "fcp1.SECRET-"
rm -f "$WORK/linger.pid.done"; kill -KILL "$(cat "$WORK/linger.pid" 2>/dev/null)" 2>/dev/null; rm -f "$WORK/linger.pid"
# the deadline keeper itself hangs: the watchdog ends it 300 ms after the deadline
printf '#!/bin/bash\necho $$ > "$POOL_T/keeper.pid"\nexec /bin/sleep 30\n' > "$WORK/hangpy"; chmod +x "$WORK/hangpy"
timed keeper-hang-bounded 600 1700 failed keeper-hangs 'deadline keeper hung and was killed after 700 ms' \
  FLEET_POOL_LAUNCH_PYTHON="$WORK/hangpy" FLEET_POOL_LAUNCH_MS=400
gone keeper-killed "$WORK/keeper.pid"; rm -f "$WORK/keeper.pid"
# the usual road is nowhere near the budget
timed mint-fast 0 1500 lrun "$L" "$PROG" x < /dev/null

# ---- E. the worker assertion ---------------------------------------------------
TOKEN="node-token-$$"; STOKEN="store-token-$$"
sha() { printf '%s' "$1" | python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'; }
THASH=$(sha "$TOKEN"); SHASH=$(sha "$STOKEN")
mkdir -p "$WORK/nconf" "$WORK/sconf"
printf 'CCQUOTA_TOKEN=%s\nCCQUOTA_HUB_URL=http://127.0.0.1:9\n' "$TOKEN" > "$WORK/nconf/node.env"
printf '{"run": "%s/run"}\n' "$WORK" > "$WORK/sconf/credsep.json"
ln -s "$WORK/store/node.env" "$WORK/sconf/node.env"
verify() { python3 -I - "$1" "$2" <<'PY'
import base64, hashlib, hmac, json, sys, uuid
tok, a = sys.argv[1], sys.argv[2]
h = hashlib.sha256(tok.encode()).hexdigest()
head, _, sig = a.rpartition(".")
want = base64.urlsafe_b64encode(hmac.new(h.encode(), head.encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
assert head.startswith("fwa1.") and sig == want, "signature"
p = head.split(".")[1]
c = json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))
fleet = str(uuid.uuid5(uuid.NAMESPACE_URL, "fleet-client:" + h))
assert c["v"] == 1 and c["fleet_uuid"] == fleet and c["worker_id"] == fleet + "/" + c["fid"], c
assert 0 < c["exp"] - c["iat"] <= 300, c
PY
}
# nowhere <leg> <secret>… — in no argv, not in the log, nothing the launcher printed
nowhere() {
  local leg=$1 x f; shift
  for x in "$@"; do
    [ -n "$x" ] || continue
    for f in "$WORK/sc.calls" "$WORK/proxy.calls" "$LOG" "$WORK/out" "$WORK/err"; do
      [ -f "$f" ] || continue
      st_hasnt "$leg:${f##*/}" "$(cat "$f")" "$x"
    done
  done
}
# central, a readable node.env: signed with the node token's sha256, the proxy not asked
lrun FLEET_CONF_DIR="$WORK/nconf" POOL_MINT=central "$L" "$PROG" daemon run < /dev/null
st_eq central-wired "http://127.0.0.1:18924:fcp-h2.PASS.SIG" "$(field base):$(field tok)"
a=$(cat "$WORK/assert")
verify "$TOKEN" "$a" 2>/dev/null || st_miss central-assert-verifies "the mint's FLEET_WORKER_ASSERT is not an fwa1 signed with the node token's sha256"
st_eq central-readable-no-proxy-ask "" "$(cat "$WORK/proxy.calls")"
nowhere central-assertion "$a" "$TOKEN" "$THASH"
# … and the assertion is the mint's alone: the program's environment has none
st_eq central-program-has-no-assertion "" "$(grep -E '^FLEET_WORKER_(ASSERT|CRED)=' "$WORK/prog.env")"
for x in "$a" "$TOKEN" "$THASH"; do st_hasnt central-program-env-clean "$(cat "$WORK/prog.env")" "$x"; done
# separated: the proxy's node-hash is the key
lrun FLEET_CONF_DIR="$WORK/sconf" POOL_NODE_HASH="$SHASH" POOL_MINT=central "$L" "$PROG" --bg-spare < /dev/null
st_eq separated-wired "http://127.0.0.1:18924:fcp-h2.PASS.SIG" "$(field base):$(field tok)"
st_eq separated-asks-node-hash "node-hash" "$(cat "$WORK/proxy.calls")"
a=$(cat "$WORK/assert")
verify "$STOKEN" "$a" 2>/dev/null || st_miss separated-assert-verifies "the assertion is not signed with the proxy's node-hash"
nowhere separated-assertion "$a"
st_hasnt separated-program-env-clean "$(cat "$WORK/prog.env")" "$a"
st_hasnt separated-key-in-no-argv "$(cat "$WORK/sc.calls" "$WORK/proxy.calls" "$LOG" 2>/dev/null)" "$SHASH"
# started from inside a fleet session: the session's credential is revoked when the
# session ends and the service lives on — the launcher signs its own, always, and
# what the program inherited is handed on as it was
lrun FLEET_CONF_DIR="$WORK/nconf" POOL_MINT=central FLEET_WORKER_CRED=fwc1.session FLEET_WORKER_ASSERT=fwa1.session.sig \
     FLEET_CRED_SID=w-1 CLAUDE_CODE_OAUTH_TOKEN=fcp1.own "$L" "$PROG" daemon run < /dev/null
a=$(cat "$WORK/assert")
verify "$TOKEN" "$a" 2>/dev/null || st_miss own-assertion-in-a-session "inside a fleet session the mint was handed the session's assertion, not one signed here"
st_has session-assertion-handed-on "$(cat "$WORK/prog.env")" "FLEET_WORKER_ASSERT=fwa1.session.sig"
st_has session-credential-handed-on "$(cat "$WORK/prog.env")" "FLEET_WORKER_CRED=fwc1.session"
# no key to sign with: the central mint refuses, the process starts plain, one line
failed central-no-key 'the mint failed (rc 1)' POOL_MINT=central
st_eq central-no-key-no-assertion "" "$(cat "$WORK/assert")"
# none of the pass-throughs sign, ask the proxy or mint
for kv in FLEET_SHELL_POOL=0 FLEET_POOL_LAUNCH_PID=self FLEET_CRED_SID=w-1; do
  if [ "$kv" = FLEET_POOL_LAUNCH_PID=self ]; then
    lrun FLEET_CONF_DIR="$WORK/sconf" POOL_NODE_HASH="$SHASH" bash -c 'export FLEET_POOL_LAUNCH_PID=$$; exec "$@"' _ "$L" "$PROG" x < /dev/null
  else
    lrun FLEET_CONF_DIR="$WORK/sconf" POOL_NODE_HASH="$SHASH" "$kv" CLAUDE_CODE_OAUTH_TOKEN=fcp1.own "$L" "$PROG" x < /dev/null
  fi
  st_eq "passthrough-asks-nothing[${kv%%=*}]" "x::" "$(field arg1):$(cat "$WORK/proxy.calls"):$(cat "$WORK/sc.calls")"
done

# ---- F. the trace --------------------------------------------------------------
lrun FLEET_POOL_LAUNCH_TRACE=1 PROG_ACT=reexec "$L" "$PROG" daemon run < /dev/null
st_has trace-minted "$(sed -n 1p "$LOG")" "pid=$(field pid) service: minted — route direct, sid $(field sid)"
st_has trace-reuse "$(sed -n 2p "$LOG")" "reuse — this process holds its pass"
lrun FLEET_POOL_LAUNCH_TRACE=1 "$L" "$PROG" --bg-pty-host x < /dev/null
st_has trace-skip "$(cat "$LOG")" "skip — the terminal host needs no pass"
lrun FLEET_POOL_LAUNCH_TRACE=1 FLEET_CRED_SID=w-1 CLAUDE_CODE_OAUTH_TOKEN=fcp1.own "$L" "$PROG" x < /dev/null
st_has trace-passthrough "$(cat "$LOG")" "passthrough — the session it was started from holds a pass"
lrun FLEET_POOL_LAUNCH_TRACE=1 "$L" "$PROG" x < /dev/null
secretless trace
# a long log is set aside, not grown without end
mkdir -p "$WORK/conf/logs"
lrun true; head -c 600000 /dev/zero | tr '\0' 'x' > "$LOG"
env -i HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" POOL_T="$WORK" PATH=/usr/bin:/bin FLEET_POOL_SESSION_CRED="$WORK/sc.sh" \
  POOL_MINT=rc1 "$L" "$PROG" x < /dev/null > /dev/null 2>&1
st_eq log-rotated "1:yes" "$(logged):$([ -s "$LOG.1" ] && echo yes)"
rm -f "$LOG.1"

# ---- G. the settings key (fleet-hooks-merge.py wrapper) --------------------------
HM="$BIN/fleet-hooks-merge.py"
G="$WORK/g"; mkdir -p "$G"
S="$G/settings.json"; ST="$G/pool-launch.json"
LP="/Users/alice/.claude/fleet/bin/fleet-pool-launch.sh"
wrap() { python3 "$HM" wrapper --settings "$S" --state "$ST" "$@" 2>&1; }
jget() { python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
for k in sys.argv[2].split("/"):
    d = d.get(k) if isinstance(d, dict) else None
print("" if d is None else d if isinstance(d, str) else json.dumps(d, sort_keys=True))' "$1" "$2"; }
# tokens <value> — the value read the way Claude Code reads it: a leading [ is a
# JSON string array; else whitespace separates tokens and double quotes group
tokens() { python3 -I -c '
import json, sys
v = sys.argv[1]
if v.startswith("["):
    out = json.loads(v)
else:
    out, cur, q = [], None, False
    for ch in v:
        if ch == "\"":
            q, cur = not q, cur or ""
        elif ch.isspace() and not q:
            if cur is not None:
                out.append(cur)
            cur = None
        else:
            cur = (cur or "") + ch
    if cur is not None:
        out.append(cur)
print("\n".join(out))' "$1"; }
# no settings file yet: made, with the one key; remembered
out=$(wrap --launcher "$LP")
st_has set-says "$out" "set     settings.json env.CLAUDE_CODE_PROCESS_WRAPPER"
st_eq set-value "$LP" "$(jget "$S" env/CLAUDE_CODE_PROCESS_WRAPPER)"
st_eq set-one-token "$LP" "$(tokens "$(jget "$S" env/CLAUDE_CODE_PROCESS_WRAPPER)")"
st_eq set-remembered "$LP" "$(jget "$ST" value)"
# again: nothing written
cp "$S" "$G/before"; sleep 1; touch -r "$S" "$G/stamp"
out=$(wrap --launcher "$LP")
st_has again-unchanged "$out" "unchanged"
cmp -s "$S" "$G/before" && [ ! "$S" -nt "$G/stamp" ] || st_miss again-not-rewritten "a second run rewrote settings.json"
st_eq no-temp-file-left "before pool-launch.json settings.json stamp" "$(ls "$G" | tr '\n' ' ' | sed 's/ $//')"
# off: the fleet's value goes, and the env object it made with it
out=$(wrap --remove --launcher "$LP")
st_has remove-says "$out" "removed settings.json env.CLAUDE_CODE_PROCESS_WRAPPER"
st_eq remove-leaves-nothing "{}" "$(python3 -I -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))))' "$S")"
[ ! -e "$ST" ] || st_miss remove-forgets "the state file outlived the value it remembered"
out=$(wrap --remove --launcher "$LP"); st_has remove-again-unchanged "$out" "unchanged"
# every other key stays, in its order, and the file keeps its mode
cat > "$S" <<'JSON'
{
  "permissions": {"allow": ["Bash(ls:*)"], "defaultMode": "bypassPermissions"},
  "env": {"MY_VAR": "1", "OTHER": "two words"},
  "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "true"}]}]},
  "theme": "dark"
}
JSON
chmod 600 "$S"
others() { python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
(d.get("env") or {}).pop("CLAUDE_CODE_PROCESS_WRAPPER", None)
print(json.dumps(d))' "$S"; }
before=$(others)
wrap --launcher "$LP" >/dev/null
st_eq others-kept-on-set "$before" "$(others)"
st_eq others-set "$LP" "$(jget "$S" env/CLAUDE_CODE_PROCESS_WRAPPER)"
st_eq mode-kept "600" "$(stat -c %a "$S" 2>/dev/null || stat -f %Lp "$S")"
wrap --remove >/dev/null
st_eq others-kept-on-remove "$before" "$(others)"
st_eq person-env-object-kept '{"MY_VAR": "1", "OTHER": "two words"}' "$(jget "$S" env)"
st_eq fleet-value-gone "" "$(jget "$S" env/CLAUDE_CODE_PROCESS_WRAPPER)"
# a value the person set is theirs: never overwritten, never removed
for own in /opt/corp/launcher '/opt/corp/launcher --profile cc' '["/opt/corp/launcher"]' "$LP --mine"; do
  python3 -I -c 'import json,sys; json.dump({"env": {"CLAUDE_CODE_PROCESS_WRAPPER": sys.argv[2]}, "k": 1}, open(sys.argv[1], "w"))' "$S" "$own"
  rm -f "$ST"; cp "$S" "$G/before"
  out=$(wrap --launcher "$LP"); st_has "own-kept-on-set[$own]" "$out" "kept    settings.json env.CLAUDE_CODE_PROCESS_WRAPPER — this login's own value"
  cmp -s "$S" "$G/before" || st_miss "own-not-overwritten[$own]" "settings.json was rewritten over the person's value"
  out=$(wrap --remove --launcher "$LP"); st_has "own-kept-on-remove[$own]" "$out" "kept    "
  cmp -s "$S" "$G/before" || st_miss "own-not-removed[$own]" "the person's value was taken out"
  [ ! -e "$ST" ] || st_miss "own-not-remembered[$own]" "the person's value was remembered as the fleet's"
done
# the fleet's value, then the person changes it: theirs from then on
echo '{}' > "$S"; rm -f "$ST"; wrap --launcher "$LP" >/dev/null
python3 -I -c 'import json,sys; json.dump({"env": {"CLAUDE_CODE_PROCESS_WRAPPER": "/mine"}}, open(sys.argv[1], "w"))' "$S"
out=$(wrap --remove --launcher "$LP"); st_has edited-is-the-persons "$out" "kept    "
st_eq edited-kept "/mine" "$(jget "$S" env/CLAUDE_CODE_PROCESS_WRAPPER)"
# a processWrapper key the person set: the env variable would outrank it — not written beside it
echo '{"processWrapper": "/opt/corp/launcher"}' > "$S"; rm -f "$ST"; cp "$S" "$G/before"
out=$(wrap --launcher "$LP"); st_has process-wrapper-kept "$out" "kept    settings.json processWrapper"
cmp -s "$S" "$G/before" || st_miss process-wrapper-untouched "settings.json was rewritten beside the person's processWrapper"
# the state file lost: the fleet's own path is still recognised, and taken out
echo '{"keep": true}' > "$S"; rm -f "$ST"; wrap --launcher "$LP" >/dev/null; rm -f "$ST"
out=$(wrap --remove --launcher "$LP"); st_has lost-state-recognised "$out" "removed "
st_eq lost-state-person-keys-kept "true" "$(jget "$S" keep)"
# the launcher moved (another home): the fleet's old value follows it
echo '{}' > "$S"; rm -f "$ST"; wrap --launcher "$LP" >/dev/null
wrap --launcher "/Users/bob/.claude/fleet/bin/fleet-pool-launch.sh" >/dev/null
st_eq moved-follows "/Users/bob/.claude/fleet/bin/fleet-pool-launch.sh" "$(jget "$S" env/CLAUDE_CODE_PROCESS_WRAPPER)"
# a home with a space (or anything Claude Code would split or refuse): still ONE token
for odd in "/Users/a b/.claude/fleet/bin/fleet-pool-launch.sh" '/Users/a"b/.claude/fleet/bin/fleet-pool-launch.sh' \
           '/Users/a;b/.claude/fleet/bin/fleet-pool-launch.sh' '/Users/张三/.claude/fleet/bin/fleet-pool-launch.sh'; do
  echo '{}' > "$S"; rm -f "$ST"; wrap --launcher "$odd" >/dev/null
  v=$(jget "$S" env/CLAUDE_CODE_PROCESS_WRAPPER)
  st_eq "odd-path-one-token[$odd]" "$odd" "$(tokens "$v")"
  st_eq "odd-path-array-form[$odd]" "[" "$(printf '%s' "$v" | cut -c1)"
  out=$(wrap --remove --launcher "$odd"); st_has "odd-path-removed[$odd]" "$out" "removed "
done
# listed in settings.fleet-override.json: never written, never removed
echo '{}' > "$S"; rm -f "$ST"; echo '["env.CLAUDE_CODE_PROCESS_WRAPPER"]' > "$G/settings.fleet-override.json"
out=$(wrap --launcher "$LP"); st_has override-kept "$out" "left to this login"
st_eq override-not-written "" "$(jget "$S" env)"
rm -f "$G/settings.fleet-override.json"
# refusals: a relative launcher, no state file, settings that are not an object
out=$(wrap --launcher bin/fleet-pool-launch.sh); st_eq relative-refused "2" "$?" "$out"
python3 "$HM" wrapper --settings "$S" --launcher "$LP" >/dev/null 2>&1; st_eq no-state-refused "2" "$?"
echo '[1]' > "$S"; wrap --launcher "$LP" >/dev/null; st_eq not-an-object-refused "2" "$?"
st_eq not-an-object-untouched "[1]" "$(cat "$S")"
# --dry-run writes nothing
echo '{}' > "$S"; rm -f "$ST"
out=$(wrap --launcher "$LP" --dry-run); st_has dry-run-says "$out" "dry run"
st_eq dry-run-writes-nothing "{}:no" "$(cat "$S"):$([ -e "$ST" ] && echo yes || echo no)"

# ---- H. the conf pass of fleet-install-apply.sh ----------------------------------
# A root of links: the real bin/ (the pass under test), no fleet.conf beside it, and
# nothing of the real install for the pass to move. ~/.claude/fleet is the login's
# stable path to it, as on a managed login.
R="$WORK/root"; H="$WORK/h"; mkdir -p "$R" "$H/.claude" "$H/.config/claude-fleet" "$WORK/fleet-node"
ln -s "$BIN" "$R/bin"
for d in conf shell hooks; do [ -e "$BIN/../$d" ] && ln -s "$BIN/../$d" "$R/$d"; done
ln -s "$R" "$H/.claude/fleet"
HL="$H/.claude/fleet/bin/fleet-pool-launch.sh"
HS="$H/.claude/settings.json"
henv() { env -i HOME="$H" USER=tester PATH="$PATH" FLEET_CONF_DIR="$H/.config/claude-fleet" FLEET_INSTALL_LOGIN=tester \
           FLEET_NODE_STATE="$WORK/fleet-node" FLEET_INSTALL_PLATFORM=none "$@"; }
apply() { henv bash "$R/bin/fleet-install-apply.sh" --conf-only --root "$R" 2>&1; }
hval() { if [ -f "$HS" ]; then jget "$HS" env/CLAUDE_CODE_PROCESS_WRAPPER; fi; }
managed() { printf '{"tester": {"managed": %s, "since": 1}}\n' "$1" > "$WORK/fleet-node/accounts.json"; }
: > "$H/.config/claude-fleet/fleet.conf"      # the login's one config file, nothing set in it
switch() { henv bash "$R/bin/fleet-conf.sh" set-line FLEET_POOL_LAUNCH "FLEET_POOL_LAUNCH=$1" >/dev/null 2>&1; }
# default off: a managed login, no switch — nothing is written, no file is made
managed true
out=$(apply); st_has default-apply-ok "$out" "apply: ok"
st_eq default-off-writes-nothing "no" "$([ -e "$HS" ] && echo yes || echo no)"
st_hasnt default-off-quiet "$out" "CLAUDE_CODE_PROCESS_WRAPPER"
# the switch on: the key, through the login's stable path — never a version directory
switch 1
out=$(apply); st_has on-says "$out" "pool: settings.json — Claude Code's background sessions use the shared subscriptions"
st_eq on-stable-path "$HL" "$(hval)"
st_hasnt on-not-the-resolved-root "$(hval)" "$R/"
st_eq on-launcher-is-there "yes" "$([ -x "$(tokens "$(hval)")" ] && echo yes)"
out=$(apply); st_hasnt on-again-quiet "$out" "CLAUDE_CODE_PROCESS_WRAPPER"
st_eq on-again-kept "$HL" "$(hval)"
# the launcher it names runs, from that path, with what beside it is real
: > "$WORK/prog.log"
env -i HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" POOL_T="$WORK" PATH=/usr/bin:/bin FLEET_SHELL_POOL=0 \
  "$(tokens "$(hval)")" "$PROG" via-settings < /dev/null > /dev/null 2>&1
st_eq named-launcher-runs "via-settings" "$(field arg1)"
# the person's other settings are theirs
python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1])); d["theme"] = "dark"; d["env"]["MINE"] = "1"
json.dump(d, open(sys.argv[1], "w"))' "$HS"
# ~/.fleet-pool-off: taken out, the rest kept
touch "$H/.fleet-pool-off"
out=$(apply); st_has pool-off-says "$out" "CLAUDE_CODE_PROCESS_WRAPPER taken out"
st_eq pool-off-removed ":dark:1" "$(hval):$(jget "$HS" theme):$(jget "$HS" env/MINE)"
rm -f "$H/.fleet-pool-off"
out=$(apply); st_eq pool-on-again "$HL" "$(hval)"
# the switch off (0, then no line at all): taken out
switch 0
out=$(apply); st_has switch-off-says "$out" "CLAUDE_CODE_PROCESS_WRAPPER taken out"
st_eq switch-off-removed ":dark" "$(hval):$(jget "$HS" theme)"
switch 1; apply >/dev/null; st_eq switch-on-again "$HL" "$(hval)"
henv bash "$R/bin/fleet-conf.sh" drop-line FLEET_POOL_LAUNCH >/dev/null 2>&1
out=$(apply); st_eq switch-dropped-removed "" "$(hval)"
# a login released from management: taken out though the switch is still on
switch 1; apply >/dev/null; st_eq before-release "$HL" "$(hval)"
managed false
out=$(apply); st_has released-says "$out" "CLAUDE_CODE_PROCESS_WRAPPER taken out"
st_eq released-removed "" "$(hval)"
rm -f "$WORK/fleet-node/accounts.json"
out=$(apply); st_eq unmanaged-machine-nothing "" "$(hval)"
# a person's own value: never touched, on or off
managed true
python3 -I -c 'import json,sys; json.dump({"env": {"CLAUDE_CODE_PROCESS_WRAPPER": "/opt/corp/launcher"}}, open(sys.argv[1], "w"))' "$HS"
out=$(apply); st_has own-on-says "$out" "keeps this login's own process wrapper"
st_eq own-on-kept "/opt/corp/launcher" "$(hval)"
switch 0; out=$(apply); st_eq own-off-kept "/opt/corp/launcher" "$(hval)"
st_hasnt own-off-quiet "$out" "taken out"
# no launcher at the stable path (a tree from before it): nothing is named
echo '{}' > "$HS"; switch 1; rm "$H/.claude/fleet"; mkdir -p "$H/.claude/fleet/bin"
out=$(apply); st_eq no-launcher-nothing-named "" "$(hval)"
# the launcher is one of the files a login's apply reads (a release that ships it enters the login)
st_has home-input-listed "$(cat "$BIN/../conf/home-inputs.list")" "bin/fleet-pool-launch.sh"
st_done
