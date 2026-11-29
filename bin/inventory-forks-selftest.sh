#!/bin/bash
# inventory-forks-selftest.sh — the window inventory costs no process per window.
#
# `bin/fleet-control-read.sh workers <fleet>` is read by every login's node agent
# every 15 s and by the hub refresh loop (bin/fleet-hub-sessions.sh) after every
# nudge. It used to run three awk / cut pipelines and, for a window with no
# @repo, a tmux read + a repo count PER WINDOW: 186 external commands (761
# processes with their subshells) a read at 50 windows, measured on the busy
# machine as part of ~1100 process creations a second (2026-11-29). The lookups
# are bash now (inv_pick / inv_field in the script); this test holds both halves:
#
#   A. golden  — a fixture window of every kind the per-window lookups served
#                (repo stamped / the fleet's only / @norepo / a worktree that is a
#                git checkout / one that is a plain dir, an issue title, a first
#                sentence, a manual name, a cwd-keyed scratch, a keyless window, a
#                lazily minted identity, cfg ok · stale · renew · broken, busy=looping,
#                the measurement bus, pin / test / backfill / origin / source / from):
#                the output is BYTE FOR BYTE what the implementation before the
#                change printed for the same tmux state — pinned below, taken from
#                the old script on this fixture (INV_GOLDEN_WRITE=<file> rewrites
#                the pin's source; $WORK, the park census and the one minted id masked).
#   B. one     — `workers <fleet> <@id>` is exactly that window's row of A.
#   C. repos   — a second hosted repo changes NOT ONE BYTE of the rows whose
#                window carries its repo; the others answer `?`; no repo ⇒ empty.
#   D. budget  — 50 more windows: a whole read stays ≤ 30 external commands (it
#                was 186), and no more than the small fixture's + 2: none per window.
#
# Real tmux on an isolated socket (the -S shim), a PATH shim that counts every
# command resolved through PATH. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_need python3 git
st_real_tmux
READ="$BIN/fleet-control-read.sh"

st_sandbox "${TMPDIR:-/tmp}/invforks-selftest.XXXXXX" physical
trap '"$REAL_TMUX" -S "$WORK/s" kill-server 2>/dev/null; rm -rf "$WORK"' EXIT INT TERM
S="inv$$"
unset TMUX TMUX_PANE FLEET_SESSION CCQUOTA_FLEET
export TMPDIR="$WORK" FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/conf" HOME="$WORK/home"
export FLEET_PS_CACHE_DIR="$WORK/ps"
mkdir -p "$WORK/conf/fleets/$S" "$WORK/conf/global" "$WORK/home" "$WORK/main" "$WORK/bin" \
  "$WORK/wt/app-scratch-4" "$WORK/wt/plain" "$WORK/wt/other" "$WORK/.claude-dash/fleets/acme-app"
: > "$WORK/conf/fleets/$S/conf"
fx_repo "$WORK/conf" "$S" acme/app FLEET_MAIN="$WORK/main"
st_tmux_socket "$WORK/bin" "$WORK/s" strip
export PATH="$WORK/bin:$PATH"
tm() { tmux "$@"; }

# what the launch would be judged against, and the one window the sweep found broken
printf 'claude cfg1\ncodex cfg1\nver v2\n' > "$WORK/conf/global/agent-cfg.expected"
# the issue cache: milestone \t #num \t assignee \t title (a tab inside a title is a space)
printf 'm1\t#12\tann\tFix the\tthing\nm1\t#30\t\tThe batch\n-\t#99\t\tnot here\n' \
  > "$WORK/.claude-dash/fleets/acme-app/issues"
( cd "$WORK/wt/other" && git init -q . && git remote add origin https://github.com/other/thing.git ) >/dev/null 2>&1

# --- the fixture -------------------------------------------------------------------
tm -f /dev/null new-session -d -s "$S" -n home -x 120 -y 30 -c "$WORK" 'sleep 3000'
nw() { tm new-window -d -t "$S:" -n "$1" -c "${2:-$WORK}" 'sleep 3000'; }
nw issue-12; nw issue-13; nw scratch-3; nw 'my name' "$WORK/wt/app-scratch-4"; nw norepo; nw hub
nw issue-20; nw epic; nw codex-9; nw probe; nw ctx; nw plain; nw other
so() { local w=$1; shift; while [ $# -gt 1 ]; do tm set-option -w -t "$w" "$1" "$2"; shift 2; done; }
F=aaaaaaaa-0000-0000-0000-00000000000
so @0 @fleet_role home @born 1759000000
so @1 @issue 12 @repo acme/app @worktree "$WORK/main-issue-12" @claude_state working @cc_agent claude \
      @wid w1 @fleet_id "${F}1" @born 1759000001 @agent_cfg cfg1 @agent_ver v2 @reap_policy idle:2h \
      @ctx_left 62 @ctx_band ok @ctx_ts 1759000500 @model 'Opus 5 (1M)' @effort high @task_line 'never shown'
so @2 @issue 13 @worktree "$WORK/main-issue-13" @claude_state needs @claude_needs ask \
      @claude_needs_detail 'which one?' @fleet_id "${F}2" @born 1759000002 @agent_cfg cfg0 @origin_wid w1
so @3 @raw 1 @repo acme/app @worktree "$WORK/main-scratch-3" @claude_state 'done' @fleet_id "${F}3" \
      @born 1759000003 @agent_cfg cfg1 @task_line 'the first sentence' @loop 'kind=wakeup next=4102444800 ttl=600'
so @4 @raw 1 @repo acme/app @claude_state 'done' @fleet_id "${F}4" @born 1759000004 \
      @name_manual 'my name' @task_line 'beaten by the name'
so @5 @norepo 1 @claude_state 'done' @fleet_id "${F}5" @born 1759000005 @task_line 'no repo here' \
      @pin 1 @session_origin web @mod_accept idle.v2 @cc_agent claude
so @6 @fleet_id "${F}6" @born 1759000006
so @7 @issue 20 @repo acme/app @worktree "$WORK/main-issue-20" @claude_state working @born 1759000007
so @8 @raw 1 @repo acme/app @worktree "$WORK/main-scratch-8" @claude_state working @fleet_id "${F}8" \
      @born 1759000008 @epic 'acme/app#30' @task_line 'not the batch title'
so @9 @raw 1 @repo acme/app @worktree "$WORK/main-scratch-9" @claude_state 'done' @fleet_id "${F}9" \
      @born 1759000009 @cc_agent codex @codex_identity '{}' @agent_cfg cfg1 @agent_ver v1 @claude_wait bg \
      @reap_why bg:1759000900 @turn_activity_at 1759000800
so @10 @raw 1 @repo acme/app @worktree "$WORK/main-scratch-10" @claude_state working @fleet_id "${F}a" \
      @born 1759000010 @backfill failed @test_identity 1 @reap_origin probe @session_source agent \
      @from_fid "${F}1"
so @11 @raw 1 @repo acme/app @worktree "$WORK/main-scratch-11" @claude_state working @fleet_id "${F}b" \
      @born 1759000011 @ctx_pct 30 @ctx_est 1 @agent_status '{"state":"working","kind":"","ts":1759000700}' \
      @reap_origin probe
so @12 @raw 1 @worktree "$WORK/wt/plain" @claude_state working @fleet_id "${F}c" @born 1759000012
so @13 @raw 1 @worktree "$WORK/wt/other" @claude_state working @fleet_id "${F}d" @born 1759000013
printf '%s\t@2\tsha\thook gone\n' "$S" > "$WORK/conf/global/agent-cfg.broken"

# mask: the sandbox path, the park census (a live process reading — python's, not
# this change's) and the identity @7 gets minted on the first read
norm() {
  sed -e "s|$WORK|WORK|g" | LC_ALL=C sed -E \
    -e $'s/\tpark=\\{[^\t]*\\}/\tpark={}/' \
    -e 's/[0-9a-f]{8}-[0-9a-f]{4}-[1-9][0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}/MINTED/'
}
inv() { bash "$READ" workers "$S" "$@"; }

# --- A: golden ---------------------------------------------------------------------
inv > "$WORK/raw.1" 2> "$WORK/err.1" || st_fail "A: workers exited $?" "$(cat "$WORK/err.1")"
norm < "$WORK/raw.1" > "$WORK/actual"
[ -z "${INV_GOLDEN_WRITE:-}" ] || cp "$WORK/actual" "$INV_GOLDEN_WRITE"
cat > "$WORK/golden" <<'GOLDEN'
@0								acme/app	home				busy=	born=1759000000	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park=	loop=0	nativewait=	activity=0
@1	12		WORK/main-issue-12	working	claude	w1		acme/app	issue-12			aaaaaaaa-0000-0000-0000-000000000001	busy=	born=1759000001	cfg=ok	title=Fix the thing	reap=idle:2h	detail=	role=	epic=	epicstale=	backfill=	ctxleft=62	ctxband=ok	ctxts=1759000500	model=Opus 5 (1M)	effort=high	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@2	13		WORK/main-issue-13	needs				acme/app	issue-13	w1	ask	aaaaaaaa-0000-0000-0000-000000000002	busy=	born=1759000002	cfg=broken	title=	reap=	detail=which one?	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@3		1	WORK/main-scratch-3	done				acme/app	scratch-3			aaaaaaaa-0000-0000-0000-000000000003	busy=looping	born=1759000003	cfg=renew	title=the first sentence	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@4		1	WORK/wt/app-scratch-4	done				acme/app	my name			aaaaaaaa-0000-0000-0000-000000000004	busy=	born=1759000004	cfg=unknown	title=my name	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@5				done	claude			?	norepo			aaaaaaaa-0000-0000-0000-000000000005	busy=	born=1759000005	cfg=unknown	title=no repo here	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=1	notices=	reapwhy=	origin=web	cantalk=1	park={}	loop=0	nativewait=	activity=0
@6								acme/app	hub				busy=	born=1759000006	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@7	20		WORK/main-issue-20	working				acme/app	issue-20			MINTED	busy=	born=1759000007	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@8		1	WORK/main-scratch-8	working				acme/app	epic			aaaaaaaa-0000-0000-0000-000000000008	busy=	born=1759000008	cfg=unknown	title=The batch	reap=	detail=	role=	epic=acme/app#30	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@9		1	WORK/main-scratch-9	done	codex			acme/app	codex-9			aaaaaaaa-0000-0000-0000-000000000009	busy=	born=1759000009	cfg=renew	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=bg:1759000900	origin=	cantalk=1	park={}	loop=0	nativewait=bg	activity=1759000800
@10		1	WORK/main-scratch-10	working				acme/app	probe			aaaaaaaa-0000-0000-0000-00000000000a	busy=	born=1759000010	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=failed	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=1	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0	source=agent	from=aaaaaaaa-0000-0000-0000-000000000001
@11		1	WORK/main-scratch-11	working				acme/app	ctx			aaaaaaaa-0000-0000-0000-00000000000b	busy=	born=1759000011	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=70	ctxband=	ctxts=	model=	effort=	agentstatus={"state":"working","kind":"","ts":1759000700}	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0	source=schedule
@12		1	WORK/wt/plain	working				acme/app	plain			aaaaaaaa-0000-0000-0000-00000000000c	busy=	born=1759000012	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@13		1	WORK/wt/other	working				other/thing	other			aaaaaaaa-0000-0000-0000-00000000000d	busy=	born=1759000013	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
GOLDEN
if ! cmp -s "$WORK/golden" "$WORK/actual"; then
  st_fail "A: the inventory is not byte for byte the pinned one" "$(diff "$WORK/golden" "$WORK/actual" | cat -v | head -20)"
fi
st_eq "A: the git worktree's repo was stamped once, as fleet_window_repo does" other/thing \
  "$(tm display-message -p -t @13 '#{@repo}')"
inv | norm > "$WORK/actual.2"
cmp -s "$WORK/actual" "$WORK/actual.2" || st_fail "A: a second read differs from the first" \
  "$(diff "$WORK/actual" "$WORK/actual.2" | cat -v | head -10)"
st_ok "A: 14 windows of every kind — byte for byte the pre-change inventory"

# --- B: one window -----------------------------------------------------------------
for w in @0 @2 @5 @13; do
  st_eq "B: workers $w is that window's row" "$(grep "^$w	" "$WORK/actual.2")" "$(inv "$w" | norm)"
done
st_ok "B: a one-window read is that window's row of the whole list"

# --- C: a second repo, then none ---------------------------------------------------
col9() { awk -F'\t' -v w="$1" '$1 == w { print $9 }' "$2"; }
fx_repo "$WORK/conf" "$S" zeta/two FLEET_MAIN="$WORK/main2"
inv | norm > "$WORK/two"
for w in @1 @3 @4 @7 @8 @9 @10 @11 @13; do
  st_eq "C: adding a repo changed $w's row" "$(grep "^$w	" "$WORK/actual.2")" "$(grep "^$w	" "$WORK/two")"
done
for w in @2 @5 @6 @12; do st_eq "C: $w names no repo in a two-repo fleet" '?' "$(col9 "$w" "$WORK/two")"; done
rm -rf "$WORK/conf/fleets/$S/repos"
inv | norm > "$WORK/none"
for w in @0 @2 @5 @12; do st_eq "C: $w in a fleet hosting no repo" '' "$(col9 "$w" "$WORK/none")"; done
st_eq "C: a stamped repo stays with no repo hosted" acme/app "$(col9 @1 "$WORK/none")"
fx_repo "$WORK/conf" "$S" acme/app FLEET_MAIN="$WORK/main"
st_ok "C: a second repo moves no stamped row; an unknown repo is ? (or empty with none hosted)"

# --- D: the fork budget ------------------------------------------------------------
# every command on PATH → one counter: a line per exec, then the real one
CNT="$WORK/cnt"; mkdir -p "$CNT"
cat > "$CNT/.count" <<'COUNT'
#!/bin/sh
n=${0##*/}; echo "$n" >> "$CNT_LOG"
IFS=:
for d in $PATH; do
  [ "$d" = "$CNT_DIR" ] && continue
  [ -x "$d/$n" ] && [ ! -d "$d/$n" ] && exec "$d/$n" "$@"
done
exit 127
COUNT
chmod +x "$CNT/.count"
python3 - "$CNT" <<'PY'
import os, sys
cnt = sys.argv[1]; seen = set()
for d in os.environ["PATH"].split(":"):
    if not os.path.isdir(d) or os.path.realpath(d) == os.path.realpath(cnt): continue
    for f in os.listdir(d):
        p = os.path.join(d, f)
        if f in seen or f.startswith(".") or os.path.isdir(p) or not os.access(p, os.X_OK): continue
        seen.add(f); os.symlink(os.path.join(cnt, ".count"), os.path.join(cnt, f))
PY
execs() {   # → how many commands one whole read ran
  : > "$WORK/cnt.log"
  CNT_LOG="$WORK/cnt.log" CNT_DIR="$CNT" PATH="$CNT:$PATH" bash "$READ" workers "$S" > "$WORK/counted" 2>/dev/null \
    || st_fail "D: the counted read exited $?"
  grep -c . "$WORK/cnt.log"
}
small=$(execs)
norm < "$WORK/counted" > "$WORK/counted.n"
cmp -s "$WORK/counted.n" "$WORK/actual.2" || st_fail "D: the counted read is not the inventory" \
  "$(diff "$WORK/actual.2" "$WORK/counted.n" | cat -v | head -6)"
i=0; mk=()
while [ "$i" -lt 50 ]; do
  mk+=(new-window -d -t "$S:" -n "issue-$((100 + i))" -c "$WORK" 'sleep 3000' ';')
  i=$((i + 1))
done
tm ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null
i=0; mk=()
while [ "$i" -lt 50 ]; do
  w="@$((14 + i))"
  mk+=(set-option -w -t "$w" @issue "$((100 + i))" ';' set-option -w -t "$w" @claude_state 'done' ';'
       set-option -w -t "$w" @fleet_id "$(printf 'bbbbbbbb-0000-0000-0000-%012d' "$i")" ';'
       set-option -w -t "$w" @worktree "$WORK/main-issue-$((100 + i))" ';'
       set-option -w -t "$w" @ctx_left 50 ';' set-option -w -t "$w" @agent_cfg cfg1 ';')
  # every third has no @repo: the fleet's only repo, off the one list
  [ $((i % 3)) = 0 ] || mk+=(set-option -w -t "$w" @repo acme/app ';')
  i=$((i + 1))
  # ten windows a client: tmux refuses a longer command line
  [ $((i % 10)) = 0 ] && { tm ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "D: fixture"; mk=(); }
done
big=$(execs)
st_eq "D: the big read lists every window" 64 "$(grep -c . "$WORK/counted")"
st_eq "D: the added windows are sessions" '149 done' "$(awk -F'\t' '$1 == "@63" { print $2, $5 }' "$WORK/counted")"
st_eq "D: an unstamped window is the fleet's only repo" acme/app "$(col9 @14 "$WORK/counted")"
[ "$big" -le 30 ] || st_fail "D: fork budget — a read at 64 windows ran $big external commands, want ≤ 30 (it was 186 at 50)" \
  "$(sort "$WORK/cnt.log" | uniq -c | sort -rn | head -8)"
[ "$big" -le $((small + 2)) ] || st_fail "D: 50 more windows cost $((big - small)) more commands ($small → $big): a process per window is back" \
  "$(sort "$WORK/cnt.log" | uniq -c | sort -rn | head -8)"
st_ok "D: fork budget — $big external commands at 64 windows ($small at 14), ≤ 30"

printf 'inventory-forks-selftest: all green\n'
