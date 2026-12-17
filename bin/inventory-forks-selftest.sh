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
#                lazily minted identity, cfg ok · stale · renew · broken,
#                the measurement bus, pin / test / backfill / origin / source / from):
#                the output is BYTE FOR BYTE what the implementation before the
#                change printed for the same tmux state — pinned below, taken from
#                the old script on this fixture (INV_GOLDEN_WRITE=<file> rewrites
#                the pin's source; $WORK, the park census and the one minted id masked).
#   B. one     — `workers <fleet> <@id>` is exactly that window's row of A.
#   C. repos   — a second hosted repo changes NOT ONE BYTE of the rows whose
#                window carries its repo; the others answer `?`; no repo ⇒ empty.
#   D. budget  — 50 more windows: a whole read stays ≤ 12 external commands (it
#                was 186, then 22), and no more than the small fixture's + 2: none
#                per window.
#   E. procs   — the TRUE count, subshells included (the pid counter's advance
#                across one read): ≤ 25 processes at 66 windows (it was 66; D's
#                shim never saw two thirds of them). Asserted on a quiet host.
#   F. effects — what a read leaves besides its rows (two window options on the
#                first read, two state files) is what the old one left.
#   H. census  — the read's copy of the park census' window format is the census'.
#   I. cells   — orphanrep= / notices= on every row are what each script's own
#                `cell` command prints, with no process of their own.
#
# Real tmux on an isolated socket (the -S shim), a PATH shim that counts every
# command resolved through PATH, the pid counter for the rest. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_need python3 git
st_real_tmux
READ="${INV_READ_BIN:-$BIN}/fleet-control-read.sh"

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
# busy= (issue #1607): a `done` window whose @loop still holds a round, and one
# whose agent still owns a Bash-tool shell — a stand-in agent (FLEET_CLAUDE_COMM
# names it) with a child whose argv is a shell snapshot's
nw looping
mkdir -p "$WORK/fake/shell-snapshots"
printf '#!/bin/bash\n: > "%s/bg.up"\nsleep 3000\n:\n' "$WORK" > "$WORK/fake/shell-snapshots/snapshot-bash-1.sh"
printf '#!/bin/bash\nbash "%s/fake/shell-snapshots/snapshot-bash-1.sh" &\nwait\n' "$WORK" > "$WORK/fake/INVFAKEAGENT.sh"
tm new-window -d -t "$S:" -n bg -c "$WORK" "exec bash '$WORK/fake/INVFAKEAGENT.sh'"
export FLEET_CLAUDE_COMM=INVFAKEAGENT
_i=0; while [ ! -e "$WORK/bg.up" ] && [ "$_i" -lt 50 ]; do sleep 0.1; _i=$((_i + 1)); done
[ -e "$WORK/bg.up" ] || st_fail "fixture: the stand-in agent's Bash-tool shell did not start"
so() { local w=$1; shift; while [ $# -gt 1 ]; do tm set-option -w -t "$w" "$1" "$2"; shift 2; done; }
F=aaaaaaaa-0000-0000-0000-00000000000
so @0 @fleet_role home @born 1759000000
so @1 @issue 12 @repo acme/app @worktree "$WORK/main-issue-12" @claude_state working @cc_agent claude \
      @wid w1 @fleet_id "${F}1" @born 1759000001 @agent_cfg cfg1 @agent_ver v2 @reap_policy idle:2h \
      @ctx_left 62 @ctx_band ok @ctx_ts 1759000500 @model 'Opus 5 (1M)' @effort high @task_line 'never shown'
so @2 @issue 13 @worktree "$WORK/main-issue-13" @claude_state needs @claude_needs ask \
      @claude_needs_detail 'which one?' @fleet_id "${F}2" @born 1759000002 @agent_cfg cfg0 @origin_wid w1
so @3 @raw 1 @repo acme/app @worktree "$WORK/main-scratch-3" @claude_state 'done' @fleet_id "${F}3" \
      @born 1759000003 @agent_cfg cfg1 @task_line 'the first sentence'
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
      @reap_why bg:1759000900 @turn_activity_at 1759000800 @park_refusal bg
so @10 @raw 1 @repo acme/app @worktree "$WORK/main-scratch-10" @claude_state working @fleet_id "${F}a" \
      @born 1759000010 @backfill failed @test_identity 1 @reap_origin probe @session_source agent \
      @from_fid "${F}1"
so @11 @raw 1 @repo acme/app @worktree "$WORK/main-scratch-11" @claude_state working @fleet_id "${F}b" \
      @born 1759000011 @ctx_pct 30 @ctx_est 1 @agent_status '{"state":"working","kind":"","ts":1759000700}' \
      @reap_origin probe
so @12 @raw 1 @worktree "$WORK/wt/plain" @claude_state working @fleet_id "${F}c" @born 1759000012
so @13 @raw 1 @worktree "$WORK/wt/other" @claude_state working @fleet_id "${F}d" @born 1759000013
so @14 @raw 1 @repo acme/app @worktree "$WORK/main-scratch-14" @claude_state 'done' @fleet_id "${F}e" \
      @born 1759000014 @loop 'next=4102444800 ttl=600'
so @15 @raw 1 @repo acme/app @worktree "$WORK/main-scratch-15" @claude_state 'done' @fleet_id "${F}f" \
      @born 1759000015
printf '%s\t@2\tsha\thook gone\n' "$S" > "$WORK/conf/global/agent-cfg.broken"

# mask: the sandbox path, the park census (a live process reading — python's, not
# this change's) and the identity @7 gets minted on the first read
norm() {
  sed -e "s|$WORK|WORK|g" | LC_ALL=C sed -E \
    -e $'s/\tpark=\\{[^\t]*\\}/\tpark={}/' \
    -e 's/[0-9a-f]{8}-[0-9a-f]{4}-[1-9][0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}/MINTED/'
}
inv() { bash "$READ" workers "$S" "$@"; }

# What a read leaves behind besides its rows: every window's @options and every
# file where the fleet keeps state (conf dir, home, dash cache, the process
# snapshot's cache, the checkouts), taken before the first read and after — leg F
# pins the difference.
SE="$WORK/.se"; mkdir -p "$SE"
left() {   # <name> → $SE/<name>: `opt <window> <option> <value>` and `file <path>` lines
  { tm list-windows -t "=$S" -F '#{window_id}' | while IFS= read -r _w; do
      tm show-options -w -t "$_w" | sed -n "s/^@/opt $_w @/p"
    done
    (cd "$WORK" && find ./conf ./home ./ps ./.claude-dash ./main ./wt -type f ! -path '*/.git/*' 2>/dev/null | sed 's/^/file /')
  } | sed -e "s|$WORK|WORK|g" -e "s/$S/SESS/g" -e "s|/$(id -u)\\.json|/UID.json|" | LC_ALL=C sed -E \
      -e 's/[0-9a-f]{8}-[0-9a-f]{4}-[1-9][0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}/MINTED/' | LC_ALL=C sort > "$SE/$1"
}
left before

# --- A: golden ---------------------------------------------------------------------
inv > "$WORK/raw.1" 2> "$WORK/err.1" || st_fail "A: workers exited $?" "$(cat "$WORK/err.1")"
[ ! -s "$WORK/err.1" ] || st_fail "A: the read wrote to stderr" "$(cat "$WORK/err.1")"
left after1
norm < "$WORK/raw.1" > "$WORK/actual"
[ -z "${INV_GOLDEN_WRITE:-}" ] || cp "$WORK/actual" "$INV_GOLDEN_WRITE"
cat > "$WORK/golden" <<'GOLDEN'
@0								acme/app	home				busy=	born=1759000000	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park=	loop=0	nativewait=	activity=0
@1	12		WORK/main-issue-12	working	claude	w1		acme/app	issue-12			aaaaaaaa-0000-0000-0000-000000000001	busy=	born=1759000001	cfg=ok	title=Fix the thing	reap=idle:2h	detail=	role=	epic=	epicstale=	backfill=	ctxleft=62	ctxband=ok	ctxts=1759000500	model=Opus 5 (1M)	effort=high	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@2	13		WORK/main-issue-13	needs				acme/app	issue-13	w1	ask	aaaaaaaa-0000-0000-0000-000000000002	busy=	born=1759000002	cfg=broken	title=	reap=	detail=which one?	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@3		1	WORK/main-scratch-3	done				acme/app	scratch-3			aaaaaaaa-0000-0000-0000-000000000003	busy=	born=1759000003	cfg=renew	title=the first sentence	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@4		1	WORK/wt/app-scratch-4	done				acme/app	my name			aaaaaaaa-0000-0000-0000-000000000004	busy=	born=1759000004	cfg=unknown	title=my name	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@5				done	claude			?	norepo			aaaaaaaa-0000-0000-0000-000000000005	busy=	born=1759000005	cfg=unknown	title=no repo here	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=1	notices=	reapwhy=	origin=web	cantalk=1	park={}	loop=0	nativewait=	activity=0
@6								acme/app	hub				busy=	born=1759000006	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@7	20		WORK/main-issue-20	working				acme/app	issue-20			MINTED	busy=	born=1759000007	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@8		1	WORK/main-scratch-8	working				acme/app	epic			aaaaaaaa-0000-0000-0000-000000000008	busy=	born=1759000008	cfg=unknown	title=The batch	reap=	detail=	role=	epic=acme/app#30	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@9		1	WORK/main-scratch-9	done	codex			acme/app	codex-9			aaaaaaaa-0000-0000-0000-000000000009	busy=bg	born=1759000009	cfg=renew	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=bg:1759000900	origin=	cantalk=1	park={}	loop=0	nativewait=bg	activity=1759000800
@10		1	WORK/main-scratch-10	working				acme/app	probe			aaaaaaaa-0000-0000-0000-00000000000a	busy=	born=1759000010	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=failed	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=1	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0	source=agent	from=aaaaaaaa-0000-0000-0000-000000000001
@11		1	WORK/main-scratch-11	working				acme/app	ctx			aaaaaaaa-0000-0000-0000-00000000000b	busy=	born=1759000011	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=70	ctxband=	ctxts=	model=	effort=	agentstatus={"state":"working","kind":"","ts":1759000700}	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0	source=schedule
@12		1	WORK/wt/plain	working				acme/app	plain			aaaaaaaa-0000-0000-0000-00000000000c	busy=	born=1759000012	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@13		1	WORK/wt/other	working				other/thing	other			aaaaaaaa-0000-0000-0000-00000000000d	busy=	born=1759000013	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@14		1	WORK/main-scratch-14	done				acme/app	looping			aaaaaaaa-0000-0000-0000-00000000000e	busy=looping	born=1759000014	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
@15		1	WORK/main-scratch-15	done				acme/app	bg			aaaaaaaa-0000-0000-0000-00000000000f	busy=bg	born=1759000015	cfg=unknown	title=	reap=	detail=	role=	epic=	epicstale=	backfill=	ctxleft=	ctxband=	ctxts=	model=	effort=	agentstatus=	test=	orphanrep=	pin=	notices=	reapwhy=	origin=	cantalk=	park={}	loop=0	nativewait=	activity=0
GOLDEN
# tmux ≤ 3.4 prints a control byte in a format as the text `\037` even under -u,
# so the busy= facts never split there and the column is empty on every window
# (before the change as after): the two busy rows are pinned empty on such a tmux.
case "$(tm -u display-message -p -t "$S:" $'a\037b' 2>/dev/null)" in
  *$'\037'*) BUSYNOTE='' ;;
  *) BUSYNOTE=' (this tmux escapes the US byte: busy= is empty, as it always was there)'
     LC_ALL=C sed -e $'s/\tbusy=looping\t/\tbusy=\t/' -e $'s/\tbusy=bg\t/\tbusy=\t/' "$WORK/golden" > "$WORK/golden.e"
     mv "$WORK/golden.e" "$WORK/golden" ;;
esac
if ! cmp -s "$WORK/golden" "$WORK/actual"; then
  st_fail "A: the inventory is not byte for byte the pinned one" "$(diff "$WORK/golden" "$WORK/actual" | cat -v | head -20)"
fi
st_eq "A: the git worktree's repo was stamped once, as fleet_window_repo does" other/thing \
  "$(tm display-message -p -t @13 '#{@repo}')"
inv | norm > "$WORK/actual.2"
left after2
cmp -s "$WORK/actual" "$WORK/actual.2" || st_fail "A: a second read differs from the first" \
  "$(diff "$WORK/actual" "$WORK/actual.2" | cat -v | head -10)"
st_ok "A: 16 windows of every kind — byte for byte the pre-change inventory$BUSYNOTE"

# --- F: side effects ---------------------------------------------------------------
# The read is not a pure read, and never was. Pinned from the implementation
# before the change, on this fixture: the FIRST read stamps the repo a git
# worktree names (@13) and mints the identity a session window lacks (@7) — two
# window options, nothing else on tmux — and leaves the park census' CPU sample
# and the machine's process snapshot (its lock beside it) on disk. A SECOND read
# sets no option and adds no file. No log line, no cache of its own.
LC_ALL=C comm -13 "$SE/before" "$SE/after1" > "$SE/first"
[ -z "${INV_SE_WRITE:-}" ] || cp "$SE/first" "$INV_SE_WRITE"
cat > "$SE/golden" <<'GOLDEN'
file ./conf/global/park-cpu-SESS.json
file ./ps/UID.json
file ./ps/refresh.lock
opt @13 @repo other/thing
opt @7 @fleet_id MINTED
GOLDEN
cmp -s "$SE/golden" "$SE/first" || st_fail "F: the first read left something else behind" \
  "$(diff "$SE/golden" "$SE/first" | cat -v | head -12)"
st_eq "F: the first read removed nothing" '' "$(LC_ALL=C comm -23 "$SE/before" "$SE/after1")"
st_eq "F: a second read sets no option and adds no file" '' "$(diff "$SE/after1" "$SE/after2")"
st_ok "F: side effects — 2 window options on the first read, the census sample and the process snapshot on disk, nothing after"

# --- B: one window -----------------------------------------------------------------
for w in @0 @2 @5 @13 @14 @15; do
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
CNT="$WORK/cnt"; st_exec_counter "$CNT"
execs() {   # → how many commands one whole read ran
  : > "$WORK/cnt.log"
  CNT_LOG="$WORK/cnt.log" CNT_DIR="$CNT" PATH="$CNT:$PATH" bash "$READ" workers "$S" > "$WORK/counted" 2>/dev/null \
    || st_fail "D: the counted read exited $?"
  grep -c . "$WORK/cnt.log"
}
BUDGET="${INV_FORK_BUDGET:-12}"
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
  w="@$((16 + i))"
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
st_eq "D: the big read lists every window" 66 "$(grep -c . "$WORK/counted")"
st_eq "D: the added windows are sessions" '149 done' "$(awk -F'\t' '$1 == "@65" { print $2, $5 }' "$WORK/counted")"
st_eq "D: an unstamped window is the fleet's only repo" acme/app "$(col9 @16 "$WORK/counted")"
[ "$big" -le "$BUDGET" ] || st_fail "D: fork budget — a read at 66 windows ran $big external commands, want ≤ $BUDGET (it was 186 at 50, then 22)" \
  "$(sort "$WORK/cnt.log" | uniq -c | sort -rn | head -8)"
[ "$big" -le $((small + 2)) ] || st_fail "D: 50 more windows cost $((big - small)) more commands ($small → $big): a process per window is back" \
  "$(sort "$WORK/cnt.log" | uniq -c | sort -rn | head -8)"
st_ok "D: fork budget — $big external commands at 66 windows ($small at 16), ≤ $BUDGET"

# --- E: the true process count -----------------------------------------------------
# D's shim sees an exec through PATH. A `$(…)`, a pipeline stage or a `( )` that
# runs only builtins is a process it never sees — and those were most of a read:
# 66 processes here where D counted 22 commands. So the kernel's own pid counter
# is read across one whole read (st_proc_budget: two no-op forks a probe, nothing
# intercepted). Another process forking on the host only ever adds to a reading,
# so the least of 5 within the budget proves it on any host; one over it is a
# failure only when three reads between quiet windows are all over, and is
# reported otherwise (a shared runner).
PROCS="${INV_PROC_BUDGET:-25}"
st_proc_budget "$PROCS" 5 bash "$READ" workers "$S"; verdict=$?
procs=$ST_PROCS
[ -n "$procs" ] || st_fail "E: the pid counter gave no reading"
if [ "$verdict" = 0 ]; then
  st_ok "E: true process count — $procs processes a read at 66 windows, subshells included, ≤ $PROCS (it was 66)"
elif [ "$verdict" = 1 ]; then
  st_fail "E: a read at 66 windows created $procs processes on a quiet host, want ≤ $PROCS (it was 66): a subshell per window, or per list, is back"
else
  st_ok "E: true process count — at most $procs processes a read at 66 windows (NOT asserted against $PROCS: the host is busy, others' forks are in the count)"
fi
[ -z "${INV_HOLD:-}" ] || { echo "HOLD: WORK=$WORK S=$S PATH=$WORK/bin"; sleep "${INV_HOLD}"; }

# --- H: one census format ----------------------------------------------------------
# the read asks tmux for the park census' window list itself (one client for
# every list) and hands it over: the format it spells must be the census' own
pf=$(sed -n "s/^    pfmt=\(\$'.*'\)\$/\1/p" "$READ")
[ -n "$pf" ] || st_fail "H: no pfmt line in the read script"
eval "pf=$pf"
st_eq "H: the read's census format is fleet_park_metrics.CENSUS_FMT" \
  "$(PYTHONPATH="$BIN" python3 -c 'import fleet_park_metrics as m; print(m.CENSUS_FMT)')" "$pf"
st_ok "H: the read hands the census the list its own format asks for"

# --- I: the login's two cells --------------------------------------------------------
# orphanrep= and notices= are the same on every row, and each was a python of
# its own a read (when its book exists). The join now runs the same `cell`
# command of each script inside its own process: every row must carry exactly
# what the command prints, read the way the shell read it (a tab or a newline
# a space) — the framing bytes (RS, US) included.
export FLEET_ORPHAN_REPORT_DAYS=0
printf '%s\n' '{"ts":1759000100,"child_key":"acme/app:issue-12","repo":"acme/app","state":"done","pr":"#7","summary":"landed\tit"}' \
  '{"ts":1759000200,"child_key":"acme/app:scratch-3","repo":"acme/app","state":"failed","pr":"","summary":"could not"}' \
  > "$WORK/conf/global/orphan-reports.ndjson"
mkdir -p "$WORK/conf/logs"
python3 "$BIN/fleet_notice.py" notify warn 'the disk is filling' --no-draw --source selftest >/dev/null 2>&1 \
  || st_fail "I: fixture — no notice written"
want_o=$(python3 "$BIN/fleet-orphan-reports.py" cell 2>/dev/null); want_o=${want_o//$'\t'/ }; want_o=${want_o//$'\n'/ }
want_n=$(python3 "$BIN/fleet_notice.py" cell 2>/dev/null); want_n=${want_n//$'\t'/ }; want_n=${want_n//$'\n'/ }
case "$want_o" in *$'\036'*$'\037'*) ;; *) st_fail "I: fixture — the orphan cell holds no two framed reports" "$want_o" ;; esac
case "$want_n" in *$'\037'*'the disk is filling'*) ;; *) st_fail "I: fixture — the notices cell holds no notice" "$want_n" ;; esac
inv > "$WORK/cells" 2>/dev/null || st_fail "I: workers exited $?"
st_eq "I: every row carries both cells, byte for byte the scripts' own" 66 \
  "$(WO="$want_o" WN="$want_n" awk 'index($0, "\torphanrep=" ENVIRON["WO"] "\tpin=") && index($0, "\tnotices=" ENVIRON["WN"] "\treapwhy=") { n++ } END { print n + 0 }' "$WORK/cells")"
st_eq "I: no sentinel is left in a row" 0 "$(LC_ALL=C grep -c $'\001' "$WORK/cells")"
small=$(execs)
[ "$small" -le "$BUDGET" ] || st_fail "I: with both books, a read ran $small external commands, want ≤ $BUDGET" \
  "$(sort "$WORK/cnt.log" | uniq -c | sort -rn | head -8)"
rm -f "$WORK/conf/global/orphan-reports.ndjson" "$WORK/conf/logs/notices.ndjson"
st_ok "I: orphanrep= and notices= are the scripts' own cells on every row — no process of their own ($small commands a read)"

printf 'inventory-forks-selftest: all green\n'
