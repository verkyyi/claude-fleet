#!/bin/bash
# fleet-base-sync-quiet-selftest.sh — a repo where nothing moved costs the base-sync
# tick one `git ls-remote`, and the tick is otherwise the one it always was.
#
# bin/fleet-base-sync.sh runs every 60 s on every login and used to fetch + pull
# every hosted repo's base checkout under the land lease (bin/fleet-land-lease.sh)
# whether or not anything had moved: ~19 commands a repo (two trips to the remote),
# nine repos on a managed Mac — and nine «already current» lines a minute
# (2026-11-29). repo_quiet in that script now asks the remote ONE question first;
# this test holds it to the old tick:
#
#   A. same   — one story, played twice on the same paths and the same commits: the
#               quiet road on, and forced off (FLEET_BASE_SYNC_QUIET=0, the old
#               tick). Step by step — a current base, the remote's base moving, a
#               side branch pushed, a tag pushed, a branch deleted, a local commit
#               on the base, a held land lease, the base's refs packed, the base
#               left on a side branch and brought back — the log lines, the
#               checkout's HEAD and EVERY ref in it are the same, and no lease is
#               left behind.
#   B. quiet  — what a quiet tick ran: one `ls-remote` for the repo, no fetch, no
#               pull, no lease; the tick after any move on the remote fetches again;
#               a record older than FLEET_BASE_SYNC_FULL_SECS is not trusted; a
#               record of another checkout state (HEAD moved by hand) is not either.
#   C. budget — four more quiet repos add ≤ 3 commands each to a tick (the shared
#               counter, st_exec_counter in bin/selftest-lib.sh); forced off the same
#               four add ≥ 15 each — the saving is a number in the log.
#
# Real git on local repos (a bare «remote» + a base clone), a fake diskguard gate,
# fleets named on argv: no network, no tmux, no gh. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
SRC="${FBS_QUIET_SRC:-$BIN/fleet-base-sync.sh}"      # seam: an older copy to compare against
st_need git python3
st_sandbox "${TMPDIR:-/tmp}/fbsq-selftest.XXXXXX" physical
st_tally count

mkdir -p "$WORK/bin" "$WORK/conf" "$WORK/leases" "$WORK/gitbin"
cp "$SRC" "$WORK/bin/fleet-base-sync.sh"
for f in fleet-lib.sh fleet-client-core.sh fleet-job-lib.sh fleet_tick_lock.py fleet_ps.py fleet-land-lease.sh \
         fleet-deps-link.sh fleet-daemon-lib.sh; do
  cp "$BIN/$f" "$WORK/bin/$f"
done
printf '#!/bin/bash\nexit 0\n' > "$WORK/bin/fleet-diskguard.sh"
chmod +x "$WORK/bin/fleet-base-sync.sh" "$WORK/bin/fleet-deps-link.sh" "$WORK/bin/fleet-diskguard.sh"
# a `git` that writes down what it was asked (its subcommand), then is git
REAL_GIT=$(command -v git)
cat > "$WORK/gitbin/git" <<SHIM
#!/bin/sh
a=\$1; [ "\$a" = -C ] && a=\$3
[ -z "\${GIT_CALLS:-}" ] || echo "\$a" >> "\$GIT_CALLS"
exec "$REAL_GIT" "\$@"
SHIM
chmod +x "$WORK/gitbin/git"

export GIT_AUTHOR_DATE='2026-01-01T00:00:00Z' GIT_COMMITTER_DATE='2026-01-01T00:00:00Z'
g() { git -c user.email=fleet@test.local -c user.name=Fleet -c commit.gpgsign=false -c init.defaultBranch=master "$@"; }
commit_in() { printf '%s\n' "$2" > "$1/f"; g -C "$1" add f; g -C "$1" commit -q -m "$3"; }
# build <n> — repos 1..n: a bare remote @ A, a seed clone to push from, a base checkout
build() {
  local i
  rm -rf "$WORK"/remote*.git "$WORK"/seed* "$WORK"/main* "$WORK/conf" "$WORK/leases" "$WORK/log"
  mkdir -p "$WORK/conf" "$WORK/leases"; : > "$WORK/conf/s1.conf"; : > "$WORK/log"
  i=0
  while [ $((i += 1)) -le "$1" ]; do
    g init -q --bare "$WORK/remote$i.git"
    g clone -q "$WORK/remote$i.git" "$WORK/seed$i" 2>/dev/null
    commit_in "$WORK/seed$i" a A; g -C "$WORK/seed$i" push -q -u origin master 2>/dev/null
    g clone -q "$WORK/remote$i.git" "$WORK/main$i" 2>/dev/null
    fx_repo "$WORK/conf" s1 "fake/repo$i" FLEET_MAIN="$WORK/main$i" FLEET_BASE_BRANCH=master
  done
}
SEED="$WORK/seed1"; MAIN="$WORK/main1"
tick() {   # → appends the tick's log lines (clock taken off) to $WORK/log
  TMPDIR="$WORK" FLEET_CONF_DIR="$WORK/conf" FLEET_LAND_LEASE_DIR="$WORK/leases" PATH="$WORK/gitbin:$PATH" \
    bash "$WORK/bin/fleet-base-sync.sh" s1 2>&1 | sed -E 's/^[0-9-]{2}:[0-9-]{2}:[0-9-]{2} //' >> "$WORK/log"
}
state() {  # what a tick left: HEAD, every ref of the base checkout, no lease
  printf 'HEAD %s on %s\n' "$(g -C "$MAIN" rev-parse HEAD)" "$(g -C "$MAIN" symbolic-ref -q --short HEAD || echo detached)"
  g -C "$MAIN" for-each-ref --format='%(refname) %(objectname)'
  # shellcheck disable=SC2012  # names only, and only ours
  printf 'leases: %s\n' "$(ls "$WORK/leases" 2>/dev/null | tr '\n' ' ')"
}
step() { printf '== %s\n' "$1" >> "$WORK/log"; tick; state >> "$WORK/log"; }

# --- A. same ------------------------------------------------------------------------
story() {   # the whole story → $WORK/log
  build 1
  step 'a current base, never synced here'
  step 'again: nothing moved'
  step 'and again'
  commit_in "$SEED" b B; g -C "$SEED" push -q origin master 2>/dev/null
  step 'the remote base moved'
  step 'nothing moved since'
  g -C "$SEED" checkout -q -b topic; commit_in "$SEED" t T; g -C "$SEED" push -q -u origin topic 2>/dev/null
  g -C "$SEED" checkout -q master
  step 'a side branch was pushed (the base did not move)'
  step 'nothing moved since'
  g -C "$SEED" tag v1 master; g -C "$SEED" push -q origin v1 2>/dev/null
  step 'a tag was pushed'
  g -C "$SEED" push -q origin :topic 2>/dev/null
  step 'the side branch was deleted on the remote'
  step 'nothing moved since'
  g -C "$MAIN" pack-refs --all
  step 'the base checkout packed its refs'
  commit_in "$MAIN" c C
  step 'a local commit on the base (ahead of the remote)'
  commit_in "$SEED" d D; g -C "$SEED" push -q origin master 2>/dev/null
  step '…and the remote moved too: diverged'
  g -C "$MAIN" reset -q --hard origin/master
  step 'put back by hand onto the remote tip'
  step 'nothing moved since'
  mkdir -p "$WORK/leases/land-fake-repo1.lock"
  printf '99999\notherhost-zzz\n9999999999\nsomeone-else\n' > "$WORK/leases/land-fake-repo1.lock/holder"
  step 'someone else holds the land lease'
  rm -rf "$WORK/leases/land-fake-repo1.lock"
  step 'the lease is free again'
  g -C "$MAIN" checkout -q -b ops/side
  step 'the base checkout sits on a side branch'
  g -C "$MAIN" checkout -q --detach
  step '…on a detached HEAD'
  g -C "$MAIN" checkout -q master
  step 'back on the base branch'
  step 'nothing moved since'
}
FLEET_BASE_SYNC_QUIET=0 story; cp "$WORK/log" "$WORK/story.off"
FLEET_BASE_SYNC_QUIET=1 story; cp "$WORK/log" "$WORK/story.on"
[ -z "${FBS_QUIET_KEEP:-}" ] || cp "$WORK/story.on" "$FBS_QUIET_KEEP"
if ! cmp -s "$WORK/story.off" "$WORK/story.on"; then
  diff "$WORK/story.off" "$WORK/story.on" >&2
  st_fail "A: the quiet road changed what a tick logs or leaves (above: forced off < > on)"
fi
s=$(cat "$WORK/story.on")
st_eq "A: the story's 21 ticks each said one line" "21" "$(grep -c '^fleet-base-sync: ' "$WORK/story.on")"
st_eq "A: …16 of them «already current» (a pushed branch or tag, a deleted branch and a local commit ahead are that too)" "16" "$(grep -c 'already current at' "$WORK/story.on")"
st_eq "A: …one fast-forward, when the remote's base moved" "1" "$(grep -c ': ff ' "$WORK/story.on")"
st_has "A: …the diverged base refused" "$s" "would not fast-forward"
st_has "A: …the held lease respected" "$s" "land lease busy (held by someone-else)"
st_has "A: …the side branch reported, not pulled" "$s" "is on ops/side, not master"
st_has "A: …the pushed side branch fetched on its tick" "$s" "refs/remotes/origin/topic "
st_has "A: …the pushed tag too" "$s" "refs/tags/v1 "
st_ok "A: on and forced off — the same lines, the same HEAD, the same refs, no lease left"

# --- B. quiet -----------------------------------------------------------------------
export FLEET_BASE_SYNC_QUIET=1
calls() { : > "$WORK/calls"; GIT_CALLS="$WORK/calls" tick; LC_ALL=C sort "$WORK/calls" | uniq -c | awk '{ printf "%s%s×%s", (NR > 1 ? " " : ""), $2, $1 }'; }
build 1
first=$(calls)
st_has "B: the first tick here has no record — the mover runs" "$first" "pull×1"
st_eq "B: …and leaves one beside the refs it describes" "v1" "$(cut -d' ' -f1 "$MAIN/.git/fleet-base-sync" | head -n 1)"
st_eq "B: a quiet tick asks the remote once and runs nothing else" "ls-remote×1" "$(calls)"
st_eq "B: …no lease taken" "" "$(ls "$WORK/leases" 2>/dev/null)"
g -C "$MAIN" pack-refs --all
st_eq "B: packed refs: one rev-parse to read the base's commit, still no fetch" "ls-remote×1 rev-parse×1" "$(calls)"
g -C "$SEED" checkout -q -b topic; commit_in "$SEED" t T; g -C "$SEED" push -q -u origin topic 2>/dev/null
moved=$(calls)
st_has "B: a ref moved on the remote (not even the base) — the tick fetches" "$moved" "fetch×1"
st_has "B: …and pulls" "$moved" "pull×1"
st_eq "B: …then is quiet again" "ls-remote×1 rev-parse×1" "$(calls)"
st_has "B: a record older than FLEET_BASE_SYNC_FULL_SECS is not trusted" "$(FLEET_BASE_SYNC_FULL_SECS=0 calls)" "pull×1"
commit_in "$MAIN" c C
st_has "B: a HEAD that is not the one the record names — the mover" "$(calls)" "pull×1"
g -C "$MAIN" reset -q --hard origin/master
st_has "B: FLEET_BASE_SYNC_QUIET=0 — the old tick, no question asked" "$(FLEET_BASE_SYNC_QUIET=0 calls)" "fetch×1"
st_hasnt "B: …none" "$(FLEET_BASE_SYNC_QUIET=0 calls)" "ls-remote"
st_ok "B: quiet only when nothing moved, here or there"

# --- C. budget ----------------------------------------------------------------------
st_exec_counter "$WORK/cnt" || st_fail "C: could not build the exec counter"
count() {   # → commands one tick ran (the fixture's second: every repo has its record)
  : > "$WORK/cnt.log"
  TMPDIR="$WORK" FLEET_CONF_DIR="$WORK/conf" FLEET_LAND_LEASE_DIR="$WORK/leases" \
    CNT_LOG="$WORK/cnt.log" CNT_DIR="$WORK/cnt" PATH="$WORK/cnt:$PATH" \
    bash "$WORK/bin/fleet-base-sync.sh" s1 >/dev/null 2>&1
  wc -l < "$WORK/cnt.log" | tr -d ' '
}
build 2; tick; small=$(count); small_off=$(FLEET_BASE_SYNC_QUIET=0 count)
build 6; tick; big=$(count);   big_off=$(FLEET_BASE_SYNC_QUIET=0 count)
printf 'budget: a quiet tick ran %s commands at 2 repos, %s at 6 (forced off: %s and %s)\n' "$small" "$big" "$small_off" "$big_off"
[ $((big - small)) -le 12 ] || st_fail "C: four more quiet repos added $((big - small)) commands (budget 3 each): $(LC_ALL=C sort "$WORK/cnt.log" | uniq -c | tr '\n' ' ')"
[ "$big" -le 30 ] || st_fail "C: a quiet tick at 6 repos ran $big commands (budget 30)"
[ $((big_off - small_off)) -ge 60 ] || st_fail "C: forced off, four more repos should cost the old ≥ 15 commands each (got $((big_off - small_off))) — is FLEET_BASE_SYNC_QUIET=0 still the old tick?"
st_eq "C: …and every one of the 6 said «already current»" "6" "$(: > "$WORK/log"; tick; grep -c 'already current at' "$WORK/log")"
st_ok "C: ≤ 3 commands a quiet repo"

st_done "base-sync quiet"
