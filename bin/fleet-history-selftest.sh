#!/bin/bash
# fleet-history-selftest.sh — hermetic tests for bin/fleet-history.sh, the
# landed-session history ledger (#130).
#
# Covers the parts with real logic (not the gh/git-touching resume exec):
#   A. record — derives transcript-dir + session-id (newest *.jsonl) from the
#      worktree path, writes a well-formed 10-column TSV row (the 10th is `state`,
#      #320), and sanitizes TAB/newline out of free-text fields so a row can never
#      break layout.
#   A2. record-closed (#320) — a landed-less closed-unlanded row: idempotent (no
#      duplicate), never shadows a landed row for the same session, skips a window
#      with no transcript (recorded transcript-less since #547, deduped).
#   A3. reused scratch slots (#543) — different session ids in the SAME transcript
#      directory both survive record/record-closed; retries and a later issue bind
#      still dedup the same session.
#   B. list / find_row — newest-first ordering and lookup by issue# and by #PR.
#   C. resume — verdict routing: RESUME when a transcript exists, FROM-PR when
#      only a PR is recorded, REVIEW-ONLY when neither (and for an unknown key);
#      plus reuse-if-present (#319): a worktree already on disk is REUSED (no
#      `git worktree add`), an absent one is reconstructed off the SHA.
#   D. rows — the dash landed view emits a header + a row whose field1 target
#      encodes the PR (or issue when PR-less).
#   E. meta — "<issue>\t<title>" for a landed row, by issue# and by #PR (#319).
#   F. state glyph (#320) — list/rows mark a landed row ✓, a closed-unlanded ✗.
#   H. Ledger defects (#492) — a BUSY transcript dir (400 sessions) still
#      resolves (the SIGPIPE-under-pipefail drop); the fleet's OWN classifier /
#      summarizer transcripts (same project dir, usually newer) are skipped, and
#      a dir holding only those is not indexed at all; a transcript-less row
#      dedups on key + pr/sha/worktree instead of duplicating, and never poisons
#      the transcript key for the real session that follows; newest-first is by
#      TIMESTAMP rather than append order.
#   G. SCRATCH rows (#466) — a session with no issue: col 2 carries its
#      `scratch-<N>` key, list/rows render `~<N>` (the dash id cell in INDIGO, so it
#      cannot be misread as a green `#<N>` — issue #529) and target
#      landed:scratch:<key>, record-closed stores the HEAD sha, and resume rebuilds
#      off that sha (or degrades to REVIEW-ONLY without one). Plus: --issue is still
#      an alias of --key.
#
# Fully hermetic: no gh, no git, no tmux, no network. FLEET_HISTORY_LEDGER points
# the ledger at a scratch file; CLAUDE_PROJECTS_DIR points the transcript lookup
# at a fake tree; TMPDIR scopes the summary cache. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
H="$BIN/fleet-history.sh"
[ -f "$H" ] || { printf 'selftest: %s not found\n' "$H" >&2; exit 2; }

st_sandbox "${TMPDIR:-/tmp}/fleet-history-selftest.XXXXXX"

export FLEET_HISTORY_LEDGER="$WORK/landed.tsv"
export FLEET_CONF_DIR="$WORK/conf" FLEET_AGENT=claude
export CLAUDE_PROJECTS_DIR="$WORK/projects"
export TMPDIR="$WORK"                       # so the dash summary cache lands under $WORK
mkdir -p "$CLAUDE_PROJECTS_DIR"

st_tally count
contains() { CHECKS=$((CHECKS + 1)); case "$2" in *"$3"*) ;; *) st_fail "$1 — [$2] does not contain [$3]";; esac; }

run() { bash "$H" "$@"; }

# ============================================================================
# A. record — transcript-dir + session-id derivation, TSV shape, sanitization
# ============================================================================
# Fake transcript tree for a worktree whose path contains a DOT and an UNDERSCORE
# (e.g. a dotted worktrees dir / versioned dir) — a REGRESSION GUARD that record
# encodes the cwd the way Claude Code actually does (every non-alnum byte → '-',
# not just '/'). Encode expectation with the same rule the fix uses. Two sessions;
# the NEWER mtime must win.
WT="/w/repo_v1.2/.claude-worktrees/issue-9"
ENC=$(printf '%s' "$WT" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
case "$ENC" in *.*|*_*|*/*) st_fail "encoding: dot/underscore/slash not collapsed → [$ENC]";; esac
CHECKS=$((CHECKS + 1))
TDIR="$CLAUDE_PROJECTS_DIR/$ENC"
mkdir -p "$TDIR"
: > "$TDIR/old-session-1111.jsonl";  touch -t 200001010000 "$TDIR/old-session-1111.jsonl"
: > "$TDIR/new-session-2222.jsonl";  touch -t 203001010000 "$TDIR/new-session-2222.jsonl"

# record with no --pr (no gh needed): title/pr/sha degrade to '-', summary explicit.
# The title carries a TAB and newline to prove sanitization collapses them.
out=$(run record --issue 9 --worktree "$WT" \
        --summary "$(printf 'fixed\tthe\nthing')")
contains "record: reports the session it captured" "$out" "new-session-2222"

row=$(cat "$FLEET_HISTORY_LEDGER")
# exactly 11 tab-separated columns (count tabs = 10) — the 10th is `state` (#320),
# the 11th the spawn provenance `origin` (#503).
tabs=$(printf '%s' "$row" | tr -cd '\t' | wc -c | tr -d ' ')
st_eq "record: row has 11 columns (10 tabs)" "10" "$tabs"

IFS=$'\t' read -r c_when c_iss _ c_pr c_sha c_wt c_td c_sid c_smry c_state c_origin <<<"$row"
st_eq "record: issue col"            "9"      "$c_iss"
st_eq "record: pr degrades to dash"  "-"      "$c_pr"
st_eq "record: sha degrades to dash" "-"      "$c_sha"
st_eq "record: worktree col"         "$WT"    "$c_wt"
st_eq "record: transcript-dir col"   "$TDIR"  "$c_td"
st_eq "record: newest session id"    "new-session-2222" "$c_sid"
st_eq "record: summary tab/nl flattened to spaces" "fixed the thing" "$c_smry"
st_eq "record: state column is 'landed'" "landed" "$c_state"
st_eq "record: origin degrades to dash (#503)" "-" "$c_origin"
# mergedAt auto-stamped (non-empty, dash-free ISO-ish) when not provided
case "$c_when" in ''|-) st_fail "record: mergedAt should auto-stamp, got [$c_when]";; esac
CHECKS=$((CHECKS + 1))

# --win path: with no --summary, col 9 is '-' — the dash-cache fallback it used to
# pull retired with the summary column (issue #535); a stale summary_* file must
# never leak back into the ledger. Each record below uses its OWN worktree — as issue-<N> worktrees really are
# distinct — because landed `record` is now idempotent on the session/transcript
# key (#384): reusing issue-9's worktree here would dedup these rows away (the same
# session already recorded) instead of appending the fresh rows these checks need.
DC="$TMPDIR/.claude-dash/global"; mkdir -p "$DC"   # a leftover pre-#535 cache file
WT10="/w/repo_v1.2/.claude-worktrees/issue-10"
ENC10=$(printf '%s' "$WT10" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
mkdir -p "$CLAUDE_PROJECTS_DIR/$ENC10"; : > "$CLAUDE_PROJECTS_DIR/$ENC10/sess-10.jsonl"
printf 'summary from the dash cache\n' > "$DC/summary_fleetA_77"
run record --issue 10 --worktree "$WT10" --win '@77' --session fleetA >/dev/null
last=$(tail -n1 "$FLEET_HISTORY_LEDGER"); smry_col=$(printf '%s' "$last" | awk -F'\t' '{print $9}')
st_eq "record: --win without --summary leaves col 9 '-' (no dash-cache fallback, #535)" "-" "$smry_col"

# …and the same for a second fleet (the row count downstream relies on both records).
WT11="/w/repo_v1.2/.claude-worktrees/issue-11"
ENC11=$(printf '%s' "$WT11" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
mkdir -p "$CLAUDE_PROJECTS_DIR/$ENC11"; : > "$CLAUDE_PROJECTS_DIR/$ENC11/sess-11.jsonl"
run record --issue 11 --worktree "$WT11" --win '@77' --session fleetB >/dev/null
last=$(tail -n1 "$FLEET_HISTORY_LEDGER"); smry_col=$(printf '%s' "$last" | awk -F'\t' '{print $9}')
st_eq "record: second fleet's --win record also leaves col 9 '-'" "-" "$smry_col"

# landed record is IDEMPOTENT (#384): record-before-remove now runs from TWO
# reapers (fleet-cleanup.sh AND worktree-autoclean.sh, both via fleet_reap_record),
# so recording the SAME session twice — or one reaper retrying after a failed
# worktree remove — must NOT append a second row. Re-record issue 9 (same worktree
# → same transcript/session) and assert the row count is unchanged + the skip noted.
before_dup=$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')
outdup=$(run record --issue 9 --worktree "$WT" --summary "second write, same session")
after_dup=$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')
contains "record: idempotent re-record is reported as skipped" "$outdup" "already in ledger"
st_eq "record: idempotent (#384) — same session writes no duplicate landed row" "$before_dup" "$after_dup"

# ============================================================================
# A2. record-closed — landed-less closed-unlanded row (idempotent, no-shadow) #320
# ============================================================================
: > "$FLEET_HISTORY_LEDGER"
WTC="$WORK/wtc/issue-42"; mkdir -p "$WTC"
ENCC=$(printf '%s' "$WTC" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
mkdir -p "$CLAUDE_PROJECTS_DIR/$ENCC"; : > "$CLAUDE_PROJECTS_DIR/$ENCC/sess-c-42.jsonl"

outc=$(run record-closed --repo o/r --issue 42 --worktree "$WTC" --title "fix-widget" --summary "poking the widget")
contains "record-closed: reports the closed-unlanded record" "$outc" "closed-unlanded #42"
rowc=$(cat "$FLEET_HISTORY_LEDGER")
tabsc=$(printf '%s' "$rowc" | tr -cd '\t' | wc -c | tr -d ' ')
st_eq "record-closed: row has 11 columns (10 tabs)" "10" "$tabsc"
IFS=$'\t' read -r cc_when cc_iss _ cc_pr cc_sha cc_wt _ cc_sid cc_smry cc_state _ <<<"$rowc"
st_eq "record-closed: issue col"       "42"                "$cc_iss"
st_eq "record-closed: no pr (dash)"    "-"                 "$cc_pr"
st_eq "record-closed: no sha (dash)"   "-"                 "$cc_sha"
st_eq "record-closed: worktree col"    "$WTC"              "$cc_wt"
st_eq "record-closed: session id"      "sess-c-42"         "$cc_sid"
st_eq "record-closed: summary col"     "poking the widget" "$cc_smry"
st_eq "record-closed: state marker"    "closed-unlanded"   "$cc_state"
case "$cc_when" in ''|-) st_fail "record-closed: closedAt should auto-stamp, got [$cc_when]";; esac
CHECKS=$((CHECKS + 1))

# idempotent: a second record-closed for the same session adds NO new row.
run record-closed --repo o/r --issue 42 --worktree "$WTC" >/dev/null
st_eq "record-closed: idempotent (no duplicate row)" "1" "$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')"

# no-shadow: a LANDED row already present for this session → record-closed skips
# (dedup on session-id keeps a merged session from getting a second, closed row).
: > "$FLEET_HISTORY_LEDGER"
run record --repo o/r --issue 42 --worktree "$WTC" --summary "landed the widget" >/dev/null
outs=$(run record-closed --repo o/r --issue 42 --worktree "$WTC")
contains "record-closed: skips when a landed row exists" "$outs" "already in ledger"
st_eq "record-closed: landed row not shadowed (still 1 row)" "1" "$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')"

# no transcript → recorded TRANSCRIPT-LESS (issue #547: a Codex worker never writes
# a ~/.claude/projects transcript; a Claude one that died before its first turn is
# still a closed session). cols 7/8 = '-', and a repeat dedups on key + worktree.
: > "$FLEET_HISTORY_LEDGER"
WTN="$WORK/wtn/issue-77"; mkdir -p "$WTN"
outn=$(run record-closed --repo o/r --issue 77 --worktree "$WTN")
contains "record-closed: no transcript → still recorded" "$outn" "closed-unlanded"
st_eq "record-closed: no-transcript writes ONE row" "1" "$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')"
st_eq "record-closed: transcript-less row has '-' for dir + session" "-	-" "$(cut -f7,8 "$FLEET_HISTORY_LEDGER")"
outn2=$(run record-closed --repo o/r --issue 77 --worktree "$WTN")
contains "record-closed: transcript-less repeat is deduped" "$outn2" "already in ledger"
st_eq "record-closed: transcript-less repeat writes no 2nd row" "1" "$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')"

# ============================================================================
# A3. A reused scratch cwd is not a session identity (#543)
# ============================================================================
WTR="$WORK/main-scratch-9"; mkdir -p "$WTR"
ENCR=$(printf '%s' "$WTR" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
TDIRR="$CLAUDE_PROJECTS_DIR/$ENCR"; mkdir -p "$TDIRR"
: > "$TDIRR/slot-session-1.jsonl"
touch -t 200001010000 "$TDIRR/slot-session-1.jsonl"
for mode in record-closed record; do
  : > "$FLEET_HISTORY_LEDGER"
  rm -f "$TDIRR/slot-session-2.jsonl"
  run "$mode" --key scratch-9 --worktree "$WTR" >/dev/null
  # The same scratch slot is opened again. Keep the old transcript on disk,
  # exactly as Claude does, and make the new session unambiguously newer.
  : > "$TDIRR/slot-session-2.jsonl"
  touch -t 203001010000 "$TDIRR/slot-session-2.jsonl"
  run "$mode" --key scratch-9 --worktree "$WTR" >/dev/null
  st_eq "$mode: reused scratch slot keeps both session ids" \
    $'slot-session-1\nslot-session-2' "$(cut -f8 "$FLEET_HISTORY_LEDGER")"
  st_eq "$mode: both sessions share the same transcript directory" \
    "$TDIRR" "$(cut -f7 "$FLEET_HISTORY_LEDGER" | sort -u)"
  repeated=$(run "$mode" --key scratch-9 --worktree "$WTR")
  contains "$mode: retry of the new session is skipped" "$repeated" "already in ledger"
  # Binding that same session to an issue must not create a third history row.
  run record-closed --issue 543 --worktree "$WTR" >/dev/null
  st_eq "$mode: retry and issue bind keep exactly two rows" \
    "2" "$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')"
done

# ============================================================================
# B. list / find_row — newest-first + lookup by issue and by #PR
# ============================================================================
# Fresh ledger with 3 rows; append order is oldest→newest, list must reverse.
: > "$FLEET_HISTORY_LEDGER"
printf '2026-01-01T00:00:00Z\t100\tfirst\t61\tabc1234\t-\t-\t-\t-\n'  >> "$FLEET_HISTORY_LEDGER"
printf '2026-01-02T00:00:00Z\t200\tsecond\t62\tdef5678\t-\t-\tsess-2\tsum2\n' >> "$FLEET_HISTORY_LEDGER"
printf '2026-01-03T00:00:00Z\t300\tthird\t63\t9abcdef\t-\t-\t-\t-\n'  >> "$FLEET_HISTORY_LEDGER"

listing=$(run list)
first_line=$(printf '%s\n' "$listing" | head -n1)
contains "list: newest row (#300) is first" "$first_line" "#300"
contains "list: shows short sha (7 chars)" "$listing" "9abcdef"

# filter narrows to matching rows only
filtered=$(run list second)
contains "list: filter keeps the match" "$filtered" "#200"
case "$filtered" in *'#100'*) st_fail "list: filter should drop non-matches (#100 leaked)";; esac
CHECKS=$((CHECKS + 1))

# ============================================================================
# C. resume — verdict routing
# ============================================================================
: > "$FLEET_HISTORY_LEDGER"
# Row 5: transcript on disk AND worktree already on disk → RESUME by session id
# (no recreate needed, so no git/--main required).
WT5="$WORK/wt5"; mkdir -p "$WT5"
mkdir -p "$WORK/projects/tdir5"; : > "$WORK/projects/tdir5/sid-abc.jsonl"
printf '2026-01-01T00:00:00Z\t5\ttitle5\t70\tSHA5\t%s\t%s\tsid-abc\t-\n' \
  "$WT5" "$WORK/projects/tdir5" >> "$FLEET_HISTORY_LEDGER"
# Row 55: transcript on disk but worktree GONE and sha='-' (unrecreatable) with a
# PR → must degrade to FROM-PR, NOT falsely claim RESUME. REGRESSION GUARD for the
# "RESUME points at a never-recreated worktree" bug.
mkdir -p "$WORK/projects/tdir55"; : > "$WORK/projects/tdir55/sid-x.jsonl"
printf '2026-01-02T00:00:00Z\t55\ttitle55\t80\t-\t/gone/issue-55\t%s\tsid-x\t-\n' \
  "$WORK/projects/tdir55" >> "$FLEET_HISTORY_LEDGER"
# Row 56: same, transcript present but unrecreatable AND no PR → REVIEW-ONLY.
mkdir -p "$WORK/projects/tdir56"; : > "$WORK/projects/tdir56/sid-y.jsonl"
printf '2026-01-03T00:00:00Z\t56\ttitle56\t-\t-\t/gone/issue-56\t%s\tsid-y\t-\n' \
  "$WORK/projects/tdir56" >> "$FLEET_HISTORY_LEDGER"
# Row 6: a PR but NO transcript → FROM-PR.
printf '2026-01-04T00:00:00Z\t6\ttitle6\t71\tSHA6\t/w/issue-6\t/nope\t-\t-\n' >> "$FLEET_HISTORY_LEDGER"
# Row 7: neither transcript nor PR → REVIEW-ONLY.
printf '2026-01-05T00:00:00Z\t7\ttitle7\t-\t-\t/w/issue-7\t/nope\t-\t-\n' >> "$FLEET_HISTORY_LEDGER"

v5=$(run resume 5);   contains "resume: worktree on disk → RESUME"          "$v5" "RESUME"
contains "resume: RESUME carries the session id"                            "$v5" "sid-abc"
contains "resume: RESUME points at the real worktree"                       "$v5" "$WT5"
v55=$(run resume 55); contains "resume: transcript but unrecreatable+PR → FROM-PR (not RESUME)" "$v55" "FROM-PR"
case "$v55" in *RESUME*) st_fail "resume: must NOT claim RESUME when the worktree can't be re-established (#130 review)";; esac
CHECKS=$((CHECKS + 1))
v56=$(run resume 56); contains "resume: transcript but unrecreatable, no PR → REVIEW-ONLY" "$v56" "REVIEW-ONLY"
case "$v56" in *RESUME*) st_fail "resume: REVIEW-ONLY row must not carry a RESUME verdict";; esac
CHECKS=$((CHECKS + 1))
v6=$(run resume 6);   contains "resume: no transcript, has PR → FROM-PR"    "$v6" "FROM-PR"
contains "resume: FROM-PR carries the PR number"                           "$v6" "71"
v7=$(run resume 7);   contains "resume: neither → REVIEW-ONLY"             "$v7" "REVIEW-ONLY"
vx=$(run resume 999); contains "resume: unknown key → REVIEW-ONLY"        "$vx" "REVIEW-ONLY"

# find_row by #PR (not issue): #70 → the issue-5 row.
vpr=$(run resume '#70'); contains "resume: lookup by #PR resolves the right row" "$vpr" "sid-abc"

# ---- reuse-if-present (issue #319): present worktree skips `git worktree add` ----
# A git PATH-shim logs every git call and fakes `worktree add <path>` by creating
# <path>, so we can assert exactly WHEN a reconstruct (add) fires under --exec.
mkdir -p "$WORK/gitbin"
cat > "$WORK/gitbin/git" <<'GITSHIM'
#!/bin/bash
printf '%s\n' "$*" >> "$GIT_LOG"
[ "${1:-}" = "-C" ] && shift 2          # drop a leading `-C <dir>`
if [ "${1:-}" = "worktree" ] && [ "${2:-}" = "add" ]; then
  shift 2; while [ "${1#-}" != "$1" ]; do shift; done   # --no-checkout and friends
  mkdir -p "$1" 2>/dev/null             # fake the checkout so [ -d "$wt" ] passes downstream
fi
exit 0
GITSHIM
chmod +x "$WORK/gitbin/git"
GIT_LOG="$WORK/gitlog"
FAKEMAIN="$WORK/fakemain"; mkdir -p "$FAKEMAIN"

: > "$FLEET_HISTORY_LEDGER"
# Row 900: worktree ALREADY on disk → reuse, must NOT run `git worktree add`.
WTP="$WORK/wt-present"; mkdir -p "$WTP"
mkdir -p "$WORK/projects/tdirP"; : > "$WORK/projects/tdirP/sid-p.jsonl"
printf '2026-02-01T00:00:00Z\t900\tt900\t-\tSHAP\t%s\t%s\tsid-p\t-\n' \
  "$WTP" "$WORK/projects/tdirP" >> "$FLEET_HISTORY_LEDGER"
# Row 901: worktree ABSENT but SHA+main present → reconstruct via `git worktree add`.
WTA="$WORK/gone/wt-absent"
mkdir -p "$WORK/projects/tdirA"; : > "$WORK/projects/tdirA/sid-a.jsonl"
printf '2026-02-02T00:00:00Z\t901\tt901\t-\tSHAA\t%s\t%s\tsid-a\t-\n' \
  "$WTA" "$WORK/projects/tdirA" >> "$FLEET_HISTORY_LEDGER"

: > "$GIT_LOG"
vP=$(PATH="$WORK/gitbin:$PATH" GIT_LOG="$GIT_LOG" run resume --exec --main "$FAKEMAIN" 900)
contains "resume: present worktree → RESUME"              "$vP" "RESUME"
contains "resume: present worktree → RESUME points at it" "$vP" "$WTP"
case "$(cat "$GIT_LOG")" in *"worktree add"*) st_fail "resume(#319): present worktree must NOT run git worktree add";; esac
CHECKS=$((CHECKS + 1))

: > "$GIT_LOG"
vA=$(PATH="$WORK/gitbin:$PATH" GIT_LOG="$GIT_LOG" run resume --exec --main "$FAKEMAIN" 901)
contains "resume: absent worktree → still RESUME (reconstructed)" "$vA" "RESUME"
contains "resume(#319): absent worktree reconstructs via git worktree add" \
  "$(cat "$GIT_LOG")" "worktree add --no-checkout $WTA SHAA"

# ============================================================================
# D. rows — dash landed view
# ============================================================================
# Self-contained ledger (one PR-bearing row: issue 5 / PR 70 / sid-abc) so this
# section doesn't hinge on leftover state from the resume tests above.
: > "$FLEET_HISTORY_LEDGER"
printf '2026-01-01T00:00:00Z\t5\ttitle5\t70\tSHA5\t/w/issue-5\t/nope\tsid-abc\t-\n' >> "$FLEET_HISTORY_LEDGER"
rows=$(run rows)
# The landed view now shares the live list's column header (issue · window ·
# title · act · PR · ctx) so the two read as one table (issue #228; the flex span
# is labelled "title" here since the summary column retired, #535).
contains "rows: emits the unified column header (window)"  "$rows" "window"
contains "rows: emits the unified column header (title)"   "$rows" "title"
contains "rows: emits the last-activity column header"     "$rows" "act"
contains "rows: PR-bearing row targets landed:<pr>" "$rows" "landed:70"
# field2 still carries the session id (used by the resume/restore path).
contains "rows: PR-bearing row carries its session id in field2" "$rows" "sid-abc"
# a PR-less row targets landed:issue:<n>
: > "$FLEET_HISTORY_LEDGER"
printf '2026-01-01T00:00:00Z\t8\tt8\t-\t-\t/w/issue-8\t/nope\t-\t-\n' >> "$FLEET_HISTORY_LEDGER"
rows2=$(run rows)
contains "rows: PR-less row targets landed:issue:<n>" "$rows2" "landed:issue:8"

# empty ledger → a friendly placeholder row, never a crash.
: > "$FLEET_HISTORY_LEDGER"
rows3=$(run rows)
contains "rows: empty ledger yields a placeholder" "$rows3" "no landed sessions"

# ============================================================================
# E. meta — "<issue>\t<title>" for a landed row (faithful resume naming, #319)
# ============================================================================
: > "$FLEET_HISTORY_LEDGER"
printf '2026-03-01T00:00:00Z\t42\tPolish the dash\t61\tabc1234\t-\t-\tsid-m\t-\n' >> "$FLEET_HISTORY_LEDGER"
m=$(run meta 42)
st_eq "meta: issue column by issue key" "42"              "$(printf '%s' "$m" | cut -f1)"
st_eq "meta: title column by issue key" "Polish the dash" "$(printf '%s' "$m" | cut -f2)"
# by #PR the row still resolves to its issue + title (a #PR resume binds @issue).
st_eq "meta: #PR key resolves to the row's issue" "42" "$(run meta '#61' | cut -f1)"
# unknown key → nothing (no crash, no stray row).
st_eq "meta: unknown key prints nothing" "" "$(run meta 999)"

# ============================================================================
# F. state glyph (#320): a landed row lists/renders ✓, a closed-unlanded row ✗. A
# legacy pre-#320 row (9 cols, no state) is treated as landed (✓) — see section D above.
# ============================================================================
: > "$FLEET_HISTORY_LEDGER"
printf '2026-01-01T00:00:00Z\t8\tt8\t-\t-\t/w/issue-8\t/nope\tsid-8\t-\tclosed-unlanded\n' >> "$FLEET_HISTORY_LEDGER"
printf '2026-01-02T00:00:00Z\t9\tt9\t63\tabc1234\t-\t-\tsid-9\t-\tlanded\n'                 >> "$FLEET_HISTORY_LEDGER"
lst=$(run list)
contains "list: closed-unlanded row shows the ✗ marker" "$lst" "✗ #8"
contains "list: landed row shows the ✓ marker"          "$lst" "✓ #9"
rws=$(run rows)
contains "rows: closed-unlanded row carries the ✗ glyph" "$rws" "✗"

# ============================================================================
# G. SCRATCH rows (#466) — an @raw session has NO issue: the ledger keys it by the
#    `scratch-<N>` slug, prints it `~<N>` (never `#<N>`, which would read as an
#    issue that doesn't exist), targets it `landed:scratch:<key>` in the dash, and
#    keeps it RESUMABLE after its worktree is reaped via the recorded HEAD sha.
# ============================================================================
: > "$FLEET_HISTORY_LEDGER"
SWT="/w/repo-scratch-7"
SENC=$(printf '%s' "$SWT" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
STDIR="$CLAUDE_PROJECTS_DIR/$SENC"
mkdir -p "$STDIR"; : > "$STDIR/sess-scr.jsonl"

out=$(run record-closed --key scratch-7 --worktree "$SWT" --title "scratch-7" \
        --summary "trying a thing" --sha deadbee1234)
contains "scratch: record-closed labels the row ~<N>, not #<N>" "$out" "~7"
IFS=$'\t' read -r _ g_key _ g_pr g_sha g_wt g_td g_sid _ g_state _ \
  <<<"$(cat "$FLEET_HISTORY_LEDGER")"
st_eq "scratch: col 2 carries the scratch key"          "scratch-7"       "$g_key"
st_eq "scratch: pr degrades to dash (no PR)"            "-"               "$g_pr"
st_eq "scratch: sha column carries the recorded HEAD"   "deadbee1234"     "$g_sha"
st_eq "scratch: worktree column"                        "$SWT"            "$g_wt"
st_eq "scratch: transcript dir resolved from the path"  "$STDIR"          "$g_td"
st_eq "scratch: session id is the newest transcript"    "sess-scr"        "$g_sid"
st_eq "scratch: state is closed-unlanded"               "closed-unlanded" "$g_state"

# list + rows render it as a scratch, not as issue #7.
lst=$(run list)
contains "scratch: list marks the key ~7"            "$lst" "✗ ~7"
rws=$(run rows)
contains "scratch: dash row targets landed:scratch:" "$rws" "landed:scratch:scratch-7"
# The dash id cell carries `~<N>` in INDIGO for a scratch and `#<N>` in green for a
# worker (issue #529) — the same grammar the live view paints, so ⌃t keeps one
# reading. #502 blanked this cell because the `~<N>` of the day was GREEN and so
# "indistinguishable from `#<N>` at a glance"; the colour is what fixes that, and
# what this assertion pins. The full cross-view grammar lives in
# bin/dash-rows-scratch-id-selftest.sh; this is the local guard on the landed half.
contains "scratch: dash row prints the id cell as INDIGO ~7" "$rws" $'\033[38;2;187;154;247m~7'
CHECKS=$((CHECKS + 1))
case "$rws" in *"#7"*) st_fail "dash row must NOT print #7 for a scratch (it is not an issue)";; esac
contains "scratch: dash row names the scratch window" "$rws" "scratch-7"

# RESUME: the worktree is gone (never existed here), but the recorded sha means it
# is reconstructable — the verdict points at the ORIGINAL path (where the transcript
# is keyed) and the recorded session id. This is the reaped-clean-scratch case.
v=$(run resume --main /w/main scratch-7)
st_eq "scratch: resume verdict RESUME (rebuild off the recorded sha)" "RESUME" "$(printf '%s' "$v" | cut -f1)"
st_eq "scratch: resume targets the original worktree path"           "$SWT"      "$(printf '%s' "$v" | cut -f2)"
st_eq "scratch: resume carries the recorded session id"              "sess-scr"  "$(printf '%s' "$v" | cut -f3)"
# meta feeds the restorer the key + title for BOTH shapes.
st_eq "scratch: meta returns the scratch key"   "scratch-7" "$(run meta scratch-7 | cut -f1)"
st_eq "scratch: meta returns the scratch title" "scratch-7" "$(run meta scratch-7 | cut -f2)"
# an issue lookup must never match a scratch row (keys share one column).
st_eq "scratch: issue key 7 does not match scratch-7" "" "$(run meta 7)"

# No sha and no PR (a pre-#466 row, or a worktree that was already gone at record
# time) → nothing to rebuild from: REVIEW-ONLY, never a pointer to a missing dir.
: > "$FLEET_HISTORY_LEDGER"
printf '2026-04-01T00:00:00Z\tscratch-8\tscratch-8\t-\t-\t%s\t%s\tsess-scr\t-\tclosed-unlanded\n' \
  "$SWT" "$STDIR" >> "$FLEET_HISTORY_LEDGER"
v2=$(run resume --main /w/main scratch-8)
st_eq "scratch: no sha + no PR degrades to REVIEW-ONLY" "REVIEW-ONLY" "$(printf '%s' "$v2" | cut -f1)"
contains "scratch: REVIEW-ONLY names the row ~8, not #8" "$v2" "~8"

# --sha is optional: with no worktree on disk to read a HEAD from, it degrades to '-'
# (the auto-capture only fires for a worktree that is still there).
: > "$FLEET_HISTORY_LEDGER"
run record-closed --key scratch-7 --worktree "$SWT" --title "scratch-7" >/dev/null
st_eq "scratch: sha degrades to dash when the worktree is gone" "-" \
   "$(cut -f5 "$FLEET_HISTORY_LEDGER")"

# --issue remains an accepted ALIAS for --key (a partially-synced install keeps working).
: > "$FLEET_HISTORY_LEDGER"
run record-closed --issue scratch-7 --worktree "$SWT" --title "alias" >/dev/null
st_eq "scratch: --issue is still accepted as an alias of --key" "scratch-7" \
   "$(cut -f2 "$FLEET_HISTORY_LEDGER")"

# An UNTITLED row rendered right after a titled one must fall back to its OWN
# conventional window name — never inherit the previous row's. (A bare `local
# wname` in cmd_rows' loop kept the prior iteration's value, so every untitled
# scratch row wore the window name of the row above it.)
: > "$FLEET_HISTORY_LEDGER"
printf '2026-01-02T00:00:00Z\t5\tPolish the dash\t70\tSHA5\t/w/issue-5\t/nope\tsid-abc\t-\tlanded\n' >> "$FLEET_HISTORY_LEDGER"
printf '2026-01-01T00:00:00Z\tscratch-9\t-\t-\t-\t/w/repo-scratch-9\t/nope\tsid-s9\t-\tclosed-unlanded\n' >> "$FLEET_HISTORY_LEDGER"
rw_untitled=$(run rows | grep 'landed:scratch:scratch-9')
contains "scratch: untitled row falls back to its own scratch-<N> name" "$rw_untitled" "scratch-9"
CHECKS=$((CHECKS + 1))
case "$rw_untitled" in *polish-the-dash*) st_fail "untitled scratch row must not inherit the previous row's window name";; esac

# ============================================================================
# H. issue #492 — the ledger's four silent defects
# ============================================================================

# H1. A BUSY transcript dir must still resolve (the SIGPIPE regression).
# `f=$(ls -t … | head -n1) || return 0` inherited ls's SIGPIPE death (141) under
# pipefail and returned EMPTY — but only once ls wrote enough to still be writing
# when head exited. So it dropped exactly the busiest dirs: 300+ sessions →
# skipped, 3 sessions → fine. The fixture MUST be big enough to trip that, or the
# test passes against the broken code too.
WTBUSY="/w/repo-scratch-busy"
ENCB=$(printf '%s' "$WTBUSY" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
TDIRB="$CLAUDE_PROJECTS_DIR/$ENCB"
mkdir -p "$TDIRB"
i=0; while [ "$i" -lt 400 ]; do : > "$TDIRB/sess-$i.jsonl"; i=$((i + 1)); done
touch -t 203001010000 "$TDIRB/sess-399.jsonl"     # newest by mtime
: > "$FLEET_HISTORY_LEDGER"
out=$(run record --key 4242 --worktree "$WTBUSY" --summary 'busy dir')
contains "busy transcript dir (400 sessions) still resolves its session" "$out" "sess-399"
st_eq "busy dir: session-id landed in col 8" "sess-399" "$(cut -f8 "$FLEET_HISTORY_LEDGER")"

# H2. Dedup when the transcript CANNOT be resolved. sid AND tdir both land as '-'
# (the observed shape: a caller that passed no --worktree), so the primary dedup
# key can never match and every retry appended another row — two `scratch-1` rows
# in the wild, identical but for sid/tdir. The fallback matches on key + one
# corroborating identity (pr / sha / worktree).
: > "$FLEET_HISTORY_LEDGER"
mkrow() {   # <key> <pr> <sha> <worktree> — a transcript-less row, as recorded in the wild
  printf '2026-08-01T00:00:00Z\t%s\tt\t%s\t%s\t%s\t-\t-\t-\tlanded\n' "$1" "$2" "$3" "$4" \
    >> "$FLEET_HISTORY_LEDGER"
}
mkrow scratch-1 1088 27e8a9b5 -
st_eq "fixture: one transcript-less row" 1 "$(grep -c . "$FLEET_HISTORY_LEDGER")"
run record --key scratch-1 --pr 1088 --summary 'retry, no worktree' >/dev/null 2>&1
st_eq "transcript-less retry dedups on key+pr (not appended twice)" 1 "$(grep -c . "$FLEET_HISTORY_LEDGER")"
# A DIFFERENT pr under the same reused scratch key is a different session → recorded.
run record --key scratch-1 --pr 2222 --summary 'later reuse of the slot' >/dev/null 2>&1
st_eq "same key, different PR → still recorded (scratch slots are reused)" 2 \
   "$(grep -c . "$FLEET_HISTORY_LEDGER")"
# The worktree corroborator covers the no-PR shape.
: > "$FLEET_HISTORY_LEDGER"
mkrow scratch-9 - - /w/repo-scratch-9
run record --key scratch-9 --worktree /w/repo-scratch-9 --summary 'again' >/dev/null 2>&1
st_eq "transcript-less retry dedups on key+worktree too" 1 "$(grep -c . "$FLEET_HISTORY_LEDGER")"

# H2b. A transcript-less row must not POISON the worktree's transcript key: it
# used to store the speculative encoded path, and the later REAL session at that
# same worktree then matched it and was skipped as "already in ledger".
: > "$FLEET_HISTORY_LEDGER"
WTP2="/w/repo-late-transcript"
run record --key 55 --worktree "$WTP2" --summary 'no transcript yet' >/dev/null 2>&1
st_eq "transcript-less row stores no transcript dir" "-" "$(cut -f7 "$FLEET_HISTORY_LEDGER")"
ENCP2=$(printf '%s' "$WTP2" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
mkdir -p "$CLAUDE_PROJECTS_DIR/$ENCP2"; : > "$CLAUDE_PROJECTS_DIR/$ENCP2/real-sid.jsonl"
out=$(run record --key 55 --pr 9 --worktree "$WTP2" --summary 'now it has one')
contains "the later REAL session at that worktree is still recorded" "$out" "real-sid"
st_eq "  …as its own row" 2 "$(grep -c . "$FLEET_HISTORY_LEDGER")"

# H2d. (T72A) A reaped slot recorded a SECOND time with no session — a reaper
# that could not tell the window's agent — must not hide the resumable row of the
# same key, worktree and sha. Every reader keeps the newest row of a key, so the
# empty row used to win: the panel offered 归档 and no 恢复 for a live transcript.
: > "$FLEET_HISTORY_LEDGER"
WTK=/w/repo-scratch-116; TDK="$WORK/tdir-116"; mkdir -p "$TDK"; : > "$TDK/sess-g85s.jsonl"
printf '2026-11-03T05:44:12Z\tscratch-116\tgroup chat\t-\t59210784\t%s\t%s\tsess-g85s\t-\tclosed-unlanded\n' "$WTK" "$TDK" >> "$FLEET_HISTORY_LEDGER"
printf '2026-11-03T06:22:21Z\tscratch-116\t-\t-\t59210784\t%s\t-\t-\t-\tclosed-unlanded\t-\tcodex\t-\t-\n' "$WTK" >> "$FLEET_HISTORY_LEDGER"
contains "key reuse: meta finds the resumable row, not the empty one" "$(run meta scratch-116)" "group chat"
contains "key reuse: resume carries the real session" "$(run resume --main /w/main scratch-116)" "sess-g85s"
st_eq "key reuse: rows lists the slot once" 1 "$(run rows | grep -c 'landed:scratch:scratch-116')"
contains "key reuse: …with the real session id" "$(run rows | grep 'landed:scratch:scratch-116')" "sess-g85s"
# A different HEAD is a different use of the slot: its empty row still shows.
printf '2026-11-03T07:00:00Z\tscratch-116\tlater\t-\tabcdef12\t%s\t-\t-\t-\tclosed-unlanded\t-\tcodex\t-\t-\n' "$WTK" >> "$FLEET_HISTORY_LEDGER"
contains "key reuse: a moved HEAD is a new use — still listed" "$(run meta scratch-116)" "later"
# The write side: the same slot again with no session is not appended.
: > "$FLEET_HISTORY_LEDGER"
printf '2026-11-03T05:44:12Z\tscratch-116\tgroup chat\t-\t59210784\t%s\t/t/dir\tsess-g85s\t-\tclosed-unlanded\n' "$WTK" >> "$FLEET_HISTORY_LEDGER"
out=$(run record-closed --key scratch-116 --worktree "$WTK" --sha 59210784 --agent claude 2>&1)
contains "key reuse: a session-less re-record of the slot is skipped" "$out" "already in ledger"
st_eq "  …and writes no row" 1 "$(grep -c . "$FLEET_HISTORY_LEDGER")"
out=$(run record-closed --key scratch-116 --worktree "$WTK" --sha abcdef12 --agent claude 2>&1)
st_eq "  …but a moved HEAD is recorded" 2 "$(grep -c . "$FLEET_HISTORY_LEDGER")"

# H2c. The fleet's OWN helper transcripts must not be indexed as "the session".
# The status classifier (and, until #535, the dashboard summarizer) runs `claude -p`
# from inside a window's worktree, so its transcripts land in the same project dir
# and — running on every Stop — are usually the NEWEST file there. The summarizer's
# transcripts are still on disk in older project dirs, so its rubric stays filtered. Indexing one makes resume drop you
# into the classifier's context. (A warm scratch-pool worktree is ALL of these: one
# real dir held 21 transcripts, every one a helper call.)
WTH="/w/repo-scratch-helper"
ENCH=$(printf '%s' "$WTH" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
TDIRH="$CLAUDE_PROJECTS_DIR/$ENCH"; mkdir -p "$TDIRH"
# the strings below are the fleet's own rubrics — pinned against their source files
# at the end of this block so a reworded prompt can't silently unteach the filter.
CLS='You are a status classifier for a coding-agent terminal session.'
CLS_OLD='You are a status classifier for a Claude Code terminal session.'
SUM='You are labeling a Claude Code session for a dashboard row.'
printf '{"type":"user","message":{"content":"%s reply with one word"}}\n' "$CLS" > "$TDIRH/helper-new.jsonl"
printf '{"type":"user","message":{"content":"%s"}}\n' "$CLS_OLD" > "$TDIRH/helper-old-rubric.jsonl"
printf '{"type":"user","message":{"content":"%s"}}\n' "$SUM" > "$TDIRH/helper-mid.jsonl"
printf '{"type":"user","message":{"content":"real work here"}}\n'        > "$TDIRH/real-session.jsonl"
touch -t 200001010000 "$TDIRH/real-session.jsonl"     # OLDEST — the helpers are newer
touch -t 202001010000 "$TDIRH/helper-mid.jsonl"
touch -t 203001010000 "$TDIRH/helper-new.jsonl"
: > "$FLEET_HISTORY_LEDGER"
out=$(run record --key 66 --worktree "$WTH" --summary 'skip the helpers')
contains "helper transcripts are skipped for the real session" "$out" "real-session"
st_eq "  …and the real session id is what lands in the row" "real-session" \
   "$(cut -f8 "$FLEET_HISTORY_LEDGER")"

# A dir with ONLY helper transcripts resolves NO session — since #547 that is a
# transcript-less row (session '-'), never a helper id promoted to the session.
WTHO="/w/repo-scratch-pool-slot"
ENCHO=$(printf '%s' "$WTHO" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
mkdir -p "$CLAUDE_PROJECTS_DIR/$ENCHO"
printf '{"type":"user","message":{"content":"%s"}}\n' "$CLS" > "$CLAUDE_PROJECTS_DIR/$ENCHO/only-helper.jsonl"
: > "$FLEET_HISTORY_LEDGER"
out=$(run record-closed --key scratch-77 --worktree "$WTHO")
contains "an all-helper dir is recorded transcript-less (#547)" "$out" "closed-unlanded"
st_eq "  …one row, with NO session id (helper never promoted)" "-" "$(cut -f8 "$FLEET_HISTORY_LEDGER")"
st_eq "  …and no transcript dir" "-" "$(cut -f7 "$FLEET_HISTORY_LEDGER")"

# Every rubric must still be in the filter (fleet_newest_human_session): the
# classifier's and the summarizer's scripts are gone (#2543, #535), but their old
# transcripts outlive them on disk.
# (the filter matches on a PREFIX of each rubric — assert the prefix is still a
# prefix of the string the test seeds, then that the lib still carries it.)
for _pfx in 'You are a status classifier for a coding-agent' 'You are a status classifier for a Claude Code' 'You are labeling a Claude Code session for a dashboard'; do
  CHECKS=$((CHECKS + 1))
  case "$CLS$CLS_OLD$SUM" in *"$_pfx"*) ;; *) st_fail "rubric prefix [$_pfx] no longer matches the seeded transcript text" ;; esac
  grep -qF -- "$_pfx" "$BIN/fleet-lib.sh" || \
    st_fail "fleet_newest_human_session no longer filters the rubric prefix [$_pfx]"
done

# H3. Newest-first is by TIMESTAMP, not append order. A row appended LAST but
# stamped a month earlier (a backfill / a late closed-unlanded row) must not float
# to the top — that is the `~1 · 1 mo` row that sat above rows from 3 hours ago.
: > "$FLEET_HISTORY_LEDGER"
{ printf '2026-08-20T00:00:00Z\t11\tmid\t-\t-\t-\t-\t-\t-\tlanded\n'
  printf '2026-08-22T00:00:00Z\t22\tnewest\t-\t-\t-\t-\t-\t-\tlanded\n'
  printf '2026-07-01T00:00:00Z\t33\toldest-but-appended-last\t-\t-\t-\t-\t-\t-\tlanded\n'
} >> "$FLEET_HISTORY_LEDGER"
st_eq "list is ordered newest-first by timestamp" "22 11 33" \
   "$(run list --repo o/r | sed -n 's/^. *#\([0-9]*\).*/\1/p' | tr '\n' ' ' | sed 's/ $//')"
# find_row's "newest wins" rides on the same order.
contains "find_row picks by the same time order" "$(run meta --repo o/r 22)" "newest"

# ============================================================================
# I. resumed (issue #1474) — a closed-unlanded session that came back LIVE
# ============================================================================
# The SessionEnd hook records the row the instant Claude exits; a migrate, a
# /fleet-history resume or a hand `claude --resume` brings the SAME session back
# seconds later. 2026-10-04: the restored「系统奔溃了」scratch ran as
# `claude --resume fc709f26…` while the ledger listed fc709f26 closed-unlanded.
# `resumed` appends a marker that supersedes the closed row: list / find hide
# both, and the session's NEXT close or land records afresh instead of being
# deduped away as "already in ledger".
: > "$FLEET_HISTORY_LEDGER"
WTI="$WORK/wti/issue-88"; mkdir -p "$WTI"
ENCI=$(printf '%s' "$WTI" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
mkdir -p "$CLAUDE_PROJECTS_DIR/$ENCI"; : > "$CLAUDE_PROJECTS_DIR/$ENCI/sess-i-88.jsonl"
run record-closed --repo o/r --issue 88 --worktree "$WTI" --title "widget-88" --origin scratch-3 >/dev/null
contains "resumed: before — the closed row is listed" "$(run list --repo o/r)" "#88"
outr=$(run resumed --session-id sess-i-88 --repo o/r)
contains "resumed: reports the superseded row" "$outr" "resumed #88"
st_eq "resumed: appends ONE marker row (append-only, nothing rewritten)" "2" "$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')"
st_eq "resumed: the closed row itself is untouched" "closed-unlanded" "$(sed -n '1p' "$FLEET_HISTORY_LEDGER" | cut -f10)"
IFS=$'\t' read -r ri_when ri_iss ri_title _ _ ri_wt _ ri_sid _ ri_state ri_origin <<<"$(tail -n1 "$FLEET_HISTORY_LEDGER")"
st_eq "resumed: marker keeps the key"       "88"        "$ri_iss"
st_eq "resumed: marker keeps the title"     "widget-88" "$ri_title"
st_eq "resumed: marker keeps the worktree"  "$WTI"      "$ri_wt"
st_eq "resumed: marker keeps the session"   "sess-i-88" "$ri_sid"
st_eq "resumed: marker keeps the origin"    "scratch-3" "$ri_origin"
st_eq "resumed: state column"               "resumed"   "$ri_state"
case "$ri_when" in ''|-) st_fail "resumed: marker must be stamped now, got [$ri_when]";; esac
CHECKS=$((CHECKS + 1))
# hidden wherever a reader looks: the list, and find_row (meta / resume / path)
CHECKS=$((CHECKS + 1)); case "$(run list --repo o/r)" in *'#88'*) st_fail "resumed: a live-again session must not be listed as closed";; esac
st_eq "resumed: meta finds no row for a live-again session" "" "$(run meta --repo o/r 88)"
# idempotent: a second `resumed` for the same session writes nothing more…
run resumed --session-id sess-i-88 --repo o/r >/dev/null
st_eq "resumed: a repeat writes no second marker" "2" "$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')"
# …and a session with NO closed-unlanded row writes nothing (every ordinary resume)
outn=$(run resumed --session-id never-closed --repo o/r)
contains "resumed: unknown session → nothing to supersede" "$outn" "nothing to supersede"
st_eq "resumed: unknown session writes nothing" "2" "$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')"
# the session ends AGAIN: record-closed records afresh — the dedup forgot the
# superseded row — and the list shows exactly the fresh close
outc2=$(run record-closed --repo o/r --issue 88 --worktree "$WTI" --title "widget-88 again")
contains "resumed: the next close records afresh (not 'already in ledger')" "$outc2" "closed-unlanded #88"
st_eq "resumed: 3 rows now (closed · resumed · closed)" "3" "$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')"
contains "resumed: the fresh close is listed" "$(run list --repo o/r)" "widget-88 again"
st_eq "resumed: exactly one #88 row listed" "1" "$(run list --repo o/r | grep -c '#88')"
contains "resumed: meta sees the fresh close" "$(run meta --repo o/r 88)" "widget-88 again"
# a closed → resumed session that then LANDS gets its landed row (before this the
# closed row shadowed it: every hook-path migrate left its session ✗ for good)
: > "$FLEET_HISTORY_LEDGER"
run record-closed --repo o/r --issue 88 --worktree "$WTI" --title "widget-88" >/dev/null
run resumed --session-id sess-i-88 --repo o/r >/dev/null
outl=$(run record --repo o/r --issue 88 --worktree "$WTI" --summary "landed the widget")
contains "resumed: a later land records (the closed row no longer shadows it)" "$outl" "landed #88"
st_eq "resumed: the landed row is the session's final word" "landed" "$(tail -n1 "$FLEET_HISTORY_LEDGER" | cut -f10)"
contains "resumed: the list shows the landed row ✓" "$(run list --repo o/r)" "✓"
# a landed session is never superseded: `resumed` on it writes nothing
run resumed --session-id sess-i-88 --repo o/r >/dev/null
st_eq "resumed: never supersedes a landed row" "3" "$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')"
# the SessionStart hook form: session_id + source off the payload; source=resume
# only; NOTHING on stdout (a SessionStart hook's stdout becomes model context)
: > "$FLEET_HISTORY_LEDGER"
run record-closed --repo o/r --issue 88 --worktree "$WTI" --title "widget-88" >/dev/null
printf '{"session_id":"sess-i-88","source":"startup","hook_event_name":"SessionStart"}' \
  | run resumed --stdin-json --repo o/r >/dev/null 2>&1
st_eq "resumed --stdin-json: source=startup writes nothing" "1" "$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')"
outj=$(printf '{"session_id":"sess-i-88","source":"resume","hook_event_name":"SessionStart"}' \
  | run resumed --stdin-json --repo o/r 2>"$WORK/res.err")
st_eq "resumed --stdin-json: prints NOTHING on stdout" "" "$outj"
st_eq "resumed --stdin-json: source=resume supersedes" "2" "$(wc -l < "$FLEET_HISTORY_LEDGER" | tr -d ' ')"
contains "resumed --stdin-json: says so on stderr" "$(cat "$WORK/res.err")" "superseded"
# WIRED: settings-hooks.json runs it on SessionStart(resume)
HOOKS_JSON="$BIN/../hooks/settings-hooks.json"
if [ -f "$HOOKS_JSON" ]; then
  CHECKS=$((CHECKS + 1))
  python3 - "$HOOKS_JSON" <<'PY' || st_fail "WIRED: SessionStart(resume) → fleet-history.sh resumed --stdin-json missing from settings-hooks.json"
import json, sys
t = json.load(open(sys.argv[1]))["hooks"].get("SessionStart", [])
assert any(g.get("matcher") == "resume" and any("fleet-history.sh resumed --stdin-json" in h.get("command", "")
           for h in g.get("hooks", [])) for g in t)
PY
fi

# ============================================================================
# T. a hub task record (issue #3387) — col 15 carries `T<n>` (a Claude row fills
#    12–14 with '-'), the title is the session's own words (@task_line) over the
#    window's default name, list/rows mark the row `T<n>`, resume still goes by the
#    session key; no task ⇒ the 11-column row as before; a bad ref writes nothing.
# ============================================================================
: > "$FLEET_HISTORY_LEDGER"
TWT="/w/repo-scratch-12"
TTDIR="$CLAUDE_PROJECTS_DIR/$(printf '%s' "$TWT" | LC_ALL=C tr -c 'A-Za-z0-9' '-')"
mkdir -p "$TTDIR"; : > "$TTDIR/sess-task.jsonl"
run record-closed --key scratch-12 --worktree "$TWT" --title scratch-12 --sha cafe1234 \
  --task T41 --task-line '把周报做成一页' >/dev/null
st_eq "task: the row has 15 columns" "14" "$(tr -cd '\t' < "$FLEET_HISTORY_LEDGER" | wc -c | tr -d ' ')"
IFS=$'\t' read -r _ t_key t_title _ _ _ _ t_sid _ _ _ t_ag t_h t_tr t_task <<<"$(cat "$FLEET_HISTORY_LEDGER")"
st_eq "task: col 15 is the record" "T41" "$t_task"
st_eq "task: a Claude row fills 12–14 with '-'" "-|-|-" "$t_ag|$t_h|$t_tr"
st_eq "task: the title is the session's own words" "把周报做成一页" "$t_title"
st_eq "task: still keyed by the session" "scratch-12|sess-task" "$t_key|$t_sid"
contains "task: list marks the row T41" "$(run list)" "~12   "
contains "task: list shows T41 + its words" "$(run list)" "T41 把周报做成一页"
contains "task: dash rows show T41 + its words" "$(run rows)" "T41 把周报做成一页"
contains "task: rows still target the session key" "$(run rows)" "landed:scratch:scratch-12"
contains "task: resume still by the session key" "$(run resume --main /w/main scratch-12)" "sess-task"
CHECKS=$((CHECKS + 1))
case "$(run resume --main /w/main scratch-12)" in *T41*) st_fail "task: col 15 leaked into resume's verdict";; esac
export FLEET_CONF_DIR="$WORK/task-control"
python3 - "$BIN" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from fleet_task_execution import ExecutionFence
ExecutionFence().request_stop('T41', 'stop-history', generation=2)
PY
contains "task: controlled history cannot bypass its stop" "$(run resume --main /w/main scratch-12 2>/dev/null)" "REVIEW-ONLY"
st_eq "task: refused resume preserves transcript" "yes" "$([ -f "$TTDIR/sess-task.jsonl" ] && echo yes)"
: > "$FLEET_HISTORY_LEDGER"
run record-closed --key scratch-12 --worktree "$TWT" --title 'a named scratch' --task T41 --task-line 'words' >/dev/null
st_eq "task: a real title wins over the words" "a named scratch" "$(cut -f3 "$FLEET_HISTORY_LEDGER")"
: > "$FLEET_HISTORY_LEDGER"
run record-closed --key scratch-12 --worktree "$TWT" --title scratch-12 --task X9 --task-line 'words' >/dev/null
st_eq "task: a bad ref ⇒ the 11-column row, title untouched" "10|scratch-12" \
  "$(tr -cd '\t' < "$FLEET_HISTORY_LEDGER" | wc -c | tr -d ' ')|$(cut -f3 "$FLEET_HISTORY_LEDGER")"

# J7BN: the model a session was fixed to for life (deepseek[-pro]) is col 16 — 12–15
# filled with '-' (or the task in 15) — and meta's col 4, so a reopen runs on it.
# None / not a DeepSeek profile ⇒ the row byte for byte as before.
: > "$FLEET_HISTORY_LEDGER"
run record-closed --key scratch-12 --worktree "$TWT" --title 'ds work' --sha cafe1234 --model deepseek-pro >/dev/null
st_eq "model: the row has 16 columns" "15" "$(tr -cd '\t' < "$FLEET_HISTORY_LEDGER" | wc -c | tr -d ' ')"
st_eq "model: 12–15 are '-', col 16 the model" "-|-|-|-|deepseek-pro" "$(cut -f12-16 "$FLEET_HISTORY_LEDGER" | tr '\t' '|')"
st_eq "model: meta col 4" "deepseek-pro" "$(run meta scratch-12 | cut -f4)"
contains "model: resume still by the session key" "$(run resume --main /w/main scratch-12)" "sess-task"
: > "$FLEET_HISTORY_LEDGER"
run record-closed --key scratch-12 --worktree "$TWT" --title 'ds task' --task T41 --task-line w --model deepseek >/dev/null
st_eq "model: beside a task — col 15 the record, 16 the model" "T41|deepseek" "$(cut -f15-16 "$FLEET_HISTORY_LEDGER" | tr '\t' '|')"
: > "$FLEET_HISTORY_LEDGER"
run record-closed --key scratch-12 --worktree "$TWT" --title 'plain' --model fable >/dev/null
st_eq "model: not a DeepSeek profile ⇒ the 11-column row" "10" "$(tr -cd '\t' < "$FLEET_HISTORY_LEDGER" | wc -c | tr -d ' ')"
st_eq "model: meta is its 3 columns with none" "2" "$(run meta scratch-12 | tr -cd '\t' | wc -c | tr -d ' ')"

# ============================================================================
# R. rows renders in ONE perl pass, byte for byte the bash loop's output
# ============================================================================
# The 看台's 已收起 reader rebuilds `rows` every minute; the bash loop forked per
# row and nested in quadratic string walks (3+ min on ~1400 rows, 7 at load 30).
# rows_render_pl is the same rules in one process. R1/R2: the two engines
# (FLEET_HISTORY_ROWS_ENGINE=bash forces the loop) print the same bytes on a
# ledger that walks every branch — nesting 3 deep, an orphan, a hub origin, a
# folded and an unfolded block, CJK / emoji / reserved / empty titles, a column
# collapsed by an empty field, T<n> rows, a prmap + deploy verdicts, strict and
# odd timestamps — at three widths, with and without the epoch column, and in
# a 2-repo fleet. R3: one pass forks perl once and `date` only for the clock
# (and a timestamp it cannot read itself). R4: a ledger that is not UTF-8 is
# the loop's. R5: FLEET_HISTORY_ROWS_SECS bounds a build — exit 4.
R_LEDGER="$WORK/r-landed.tsv"
r_row() { printf '%s\t%s\t%s\t%s\tSHA\t/w/wt\t/nope\t%s\t-\t%s\t%s\t-\t-\t-\t%s\n' "$@"; }
r_ledger() {  # when key title pr sid state origin task
  r_row 2026-09-20T10:00:00Z 101 'Fix the parser'            '#501' s1  landed          -           -
  r_row 2026-09-20T11:00:00Z 102 '修复 看台 的 已收起 列表 渲染很慢的问题，一行一行地 fork' 502 s2 landed issue-101 -
  r_row 2026-09-20T12:00:00Z 103 'child of 102 ✨ emoji 🚀'   503 s3 closed-unlanded issue-102 -
  r_row 2026-09-20T13:00:00Z 104 'grandgrandchild'            504 s4 landed          issue-103 -
  r_row 2026-09-20T14:00:00Z scratch-7 'Home'                 -   s5 landed          issue-104 -
  r_row 2026-09-20T15:00:00Z scratch-8 '-'                    -   s6 closed-unlanded scratch-7 -
  r_row 2026-09-21T09:00:00Z 105 'orphan 孤儿'                505 s7 landed          issue-999 -
  r_row 2026-09-21T10:00:00Z 106 'from the hub'               506 s8 landed          hub       -
  r_row 2026-09-21T11:00:00Z T12 '把周报做成一页'             -   s9 closed-unlanded -         T12
  r_row 2026-09-21T12:00:00Z scratch-9 'scratch-9'            -   -  landed          -         T41
  r_row 2026-02-30T00:00:00Z 107 'odd date'                   507 s10 landed         -         -
  r_row garbage               108 'garbage date'              508 s11 landed         -         -
  r_row -                     109 'no date'                   -   s12 landed         -         -
  printf '2026-09-22T01:00:00Z\t110\t\t510\tSHA\t/w/wt\t/nope\ts13\t-\tlanded\n'      # an empty title: the columns shift
  r_row 2026-09-22T02:00:00Z 111 "$(printf 'A%.0s' $(seq 1 90)) long" 511 s14 landed issue-110 -
  r_row 2026-09-22T03:00:00Z 112 'Ünïcödé ÀccÉnts – dash'     512 s15 landed         issue-101 -
  r_row 2026-09-22T04:00:00Z 101 'Fix the parser (again)'     513 s16 landed         -         -
}
r_ledger > "$R_LEDGER"
mkdir -p "$WORK/.claude-dash/global"
printf 'issue-101\n' > "$WORK/.claude-dash/global/dash_fold_landed_default"     # 101's block open, 110's shut
printf 'issue-1\t#501\tMERGED\tok\t\tm501\nissue-2\t#502\tMERGED\tok\tready\tm502\nissue-3\t#504\tMERGED\tok\t\tm504\n' > "$WORK/.claude-dash/prmap"
: > "$WORK/.claude-dash/prmap.ts"
printf 'live x\n' > "$WORK/.claude-dash/deploy_m501"; printf '  deploying\n' > "$WORK/.claude-dash/deploy_m502"; printf 'failed\n' > "$WORK/.claude-dash/deploy_m504"
r_both() {  # <label> [VAR=val …] — the two engines on the same input
  local l=$1; shift
  env "$@" bash "$H" rows > "$WORK/r-pl.out" 2>"$WORK/r-pl.err"
  env "$@" FLEET_HISTORY_ROWS_ENGINE=bash bash "$H" rows > "$WORK/r-sh.out" 2>/dev/null
  CHECKS=$((CHECKS + 1))
  cmp -s "$WORK/r-pl.out" "$WORK/r-sh.out" || st_fail "rows engines ($l): $(diff "$WORK/r-sh.out" "$WORK/r-pl.out" | head -6) $(cat "$WORK/r-pl.err")"
}
for c in 60 120 240; do for e in 0 1; do
  r_both "cols=$c epoch=$e" FLEET_HISTORY_LEDGER="$R_LEDGER" FZF_COLUMNS=$c FLEET_HISTORY_EPOCH=$e
done; done
contains "rows R1: the open block shows its grandchild" "$(cat "$WORK/r-sh.out")" "grandgrandchild"
contains "rows R1: a deploy verdict renders" "$(grep 'landed:502' "$WORK/r-sh.out")" "…"
CHECKS=$((CHECKS + 1))
case "$(cat "$WORK/r-sh.out")" in *AAAAAAAAAA*) st_fail "rows R1: 110's block should be folded";; esac

# R2 — a fleet hosting two repos: qualified keys, badges, @<repo> targets, a
# cross-repo parent and each repo's own prmap / fold file.
R_CONF="$WORK/r-conf"
mkdir -p "$R_CONF/fleets/RM/repos" "$R_CONF/logs" "$WORK/.claude-dash/fleets/o-a" "$WORK/.claude-dash/fleets/o-b"
: > "$R_CONF/fleets/RM/conf"
printf 'FLEET_REPO="o/a"\nFLEET_MAIN="/w/a"\nFLEET_BASE_BRANCH="main"\n' > "$R_CONF/fleets/RM/repos/o-a.conf"
printf 'FLEET_REPO="o/b"\nFLEET_MAIN="/w/b"\nFLEET_BASE_BRANCH="main"\n' > "$R_CONF/fleets/RM/repos/o-b.conf"
printf 'o-a\no-b\n' > "$R_CONF/fleets/RM/repos/.order"
r_ledger > "$R_CONF/logs/landed_o-a.tsv"
{ r_row 2026-09-20T10:30:00Z 101 'b one-oh-one' 501 b1 landed -           -
  r_row 2026-09-20T11:30:00Z 201 'b child of a' 601 b2 landed o-a:issue-101 -
  r_row 2026-09-20T12:30:00Z 202 'b child of b' 602 b3 closed-unlanded issue-201 -; } > "$R_CONF/logs/landed_o-b.tsv"
printf 'issue-1\t#501\tMERGED\tok\t\tma501\n' > "$WORK/.claude-dash/fleets/o-a/prmap"
printf 'issue-1\t#501\tMERGED\tok\t\tmb501\n' > "$WORK/.claude-dash/fleets/o-b/prmap"
printf 'live\n' > "$WORK/.claude-dash/fleets/o-b/deploy_mb501"
printf 'issue-101\n' > "$WORK/.claude-dash/global/dash_fold_landed_RM.o-a"
printf 'issue-201\n' > "$WORK/.claude-dash/global/dash_fold_landed_RM.o-b"
for c in 80 200; do
  r_both "2 repos cols=$c" FLEET_HISTORY_LEDGER= FLEET_CONF_DIR="$R_CONF" FLEET_SESSION=RM FZF_COLUMNS=$c FLEET_HISTORY_EPOCH=1
done
contains "rows R2: targets carry their repo" "$(cat "$WORK/r-sh.out")" "landed:601@o/b"
contains "rows R2: o/b's own deploy verdict" "$(grep 'b one-oh-one' "$WORK/r-sh.out")" "live"

# R3 — forks: perl once, `date` once (the clock) + once per timestamp it cannot
# read itself (107's 30 Feb, 108's garbage: GNU then BSD, so at most 2 each).
mkdir -p "$WORK/rbin"; : > "$WORK/r-forks"
for t in perl date; do
  printf '#!/bin/sh\necho %s >> "%s"\nexec %s "$@"\n' "$t" "$WORK/r-forks" "$(command -v $t)" > "$WORK/rbin/$t"
  chmod +x "$WORK/rbin/$t"
done
PATH="$WORK/rbin:$PATH" FLEET_HISTORY_LEDGER="$R_LEDGER" bash "$H" rows >/dev/null 2>&1
st_eq "rows R3: one perl process for the whole list" 1 "$(grep -c '^perl$' "$WORK/r-forks")"
CHECKS=$((CHECKS + 1))
[ "$(grep -c '^date$' "$WORK/r-forks")" -le 5 ] || st_fail "rows R3: date forked $(grep -c '^date$' "$WORK/r-forks") times (≤5: the clock + two odd timestamps)"

# R4 — not UTF-8: the perl pass declines and the loop renders the same list
{ cat "$R_LEDGER"; r_row 2026-09-23T00:00:00Z 113 "$(printf 'bad \377 byte')" - s20 landed - -; } > "$WORK/r-bad.tsv"
r_both "invalid UTF-8" FLEET_HISTORY_LEDGER="$WORK/r-bad.tsv" FZF_COLUMNS=120

# R5 — a bounded build: past FLEET_HISTORY_ROWS_SECS the loop stops, exit 4
for i in $(seq 1 40); do r_ledger; done > "$WORK/r-big.tsv"
FLEET_HISTORY_ROWS_ENGINE=bash FLEET_HISTORY_ROWS_SECS=1 FLEET_HISTORY_LEDGER="$WORK/r-big.tsv" bash "$H" rows >/dev/null 2>"$WORK/r-budget.err"
st_eq "rows R5: over the budget exits 4" 4 "$?"
contains "rows R5: says why" "$(cat "$WORK/r-budget.err")" "FLEET_HISTORY_ROWS_SECS"

printf 'selftest OK: fleet-history (%s assertions — record/record-closed/resumed/list/find/resume/reuse/meta/rows/state/scratch/busy-dir/helper-transcripts/dedup/time-order/task/rows-engine)\n' "$CHECKS"
