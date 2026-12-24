#!/bin/bash
# fleet-pool-ssh-selftest.sh — `claude` / `codex` / `fleet` given as an ssh COMMAND
# to a managed login whose connection lands on the machine's OWN sshd (port 22 —
# a managed Mac over the tailnet): no entry port, so no bin/fleet-entry.sh, and
# the words were the plain programs («Not logged in») or not found (BREAK-IT
# `cred-pool-ssh-zshenv`).
#
# sshd runs a command as `zsh -c '<command>'`, which reads ~/.zshenv alone. With
# FLEET_POOL_SSH=1 the conf pass of bin/fleet-install-apply.sh keeps one marked
# block at the end of a managed login's ~/.zshenv; it sources
# shell/fleet-pool-ssh.zsh, which puts the install's bin/pool-shim first on PATH
# for a person's ssh command and for nothing else. Everything below runs the real
# pass, the real hook file, the real shims and bin/fleet-pool-run.sh; only the
# agents, the credential proxy and bin/fleet are stand-ins. No sshd: a command is
# `zsh -c` with sshd's environment (SSH_CONNECTION, its own PATH), which is all
# the hook reads. zsh absent ⇒ SKIP.
#
#   pass        the conf pass: default off (no file made) · on for a managed login
#               (the block last, whatever the file was: missing, empty, ending
#               without a newline) · again = nothing · lines after it ⇒ moved back
#               to the end · an older release's words ⇒ rewritten · off / the line
#               dropped / the login released ⇒ ~/.zshenv byte for byte what it was
#               (a file the pass made is gone) · --dry-run writes nothing · a tree
#               without the hook file or the shims writes nothing
#   before      without the block: the plain programs, nothing minted — what a
#               managed Mac answered
#   words       with it, under each ~/.zshenv a managed Mac has (the two shapes of
#               the line that leads PATH with ~/.local/bin, and none): the three
#               words are the shims; claude and codex run pooled (mint → wired →
#               revoke), argv, stdin, stdout, stderr and the exit status the
#               program's own; the agent sees the login's PATH, no shim; `fleet`
#               is this install's
#   guards      PATH untouched, the command as without the block: an interactive
#               shell, no SSH_CONNECTION, a script, a shell reading stdin, tmux
#               (TMUX set, even empty; a real server started under an ssh
#               connection: its windows and jobs), a fleet session and what it starts
#               (FLEET_SESSION_WRAP · FLEET_CRED_SID · FLEET_WORKER_CRED ·
#               FLEET_SESSION), a session's own shell (FLEET_SESSION_SHELL_WIN),
#               an agent of the pool runner (FLEET_POOL_SID), the pool switched
#               off (FLEET_SHELL_POOL=0, ~/.fleet-pool-off), an empty PATH
#   roads       the fleet's own commands, byte for byte as without the block: sftp,
#               the 看台 as a command, `.claude/fleet/bin/…`, the release's own bin
#               by its real path and through `current`, a ForceCommand's entry,
#               the login shell the thin client asks for, a tmux command, the
#               PATH probe of bin/fleet-deps-link.sh; scp · rsync · git the same
#               but for the PATH entry
#   nested      a command that runs `zsh -c` itself, a script that does: still the
#               shims, once on PATH; PATH an entry already ordered (its own path
#               to the directory) ⇒ that entry kept first, none added; what a
#               pooled agent starts finds the plain program, never the shim
#   clean       nothing left behind: options, parameters, functions, aliases, `$?`,
#               `$0`, `$#` as without the block; nothing printed; a ~/.zshenv
#               that sets hostile options (ksharrays, shwordsplit, nounset,
#               errexit) changes nothing; the hook file or the shims gone ⇒ silent
#   cost        the block starts no process
#
# Drives bin/fleet-install-apply.sh, shell/fleet-pool-ssh.zsh, bin/pool-shim,
# bin/fleet-pool-run.sh, bin/fleet-pool-lib.sh, bin/fleet-conf.sh; holds
# bin/fleet-deps-link.sh's probe and bin/fleet-entry.sh's rules to the hook's.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
Z=$(command -v zsh 2>/dev/null) || Z=''
[ -n "$Z" ] && [ -x "$Z" ] || { echo 'fleet-pool-ssh-selftest: no zsh here — SKIP'; exit 0; }
st_sandbox "${TMPDIR:-/tmp}/poolssh.XXXXXX" physical
st_tally count miss
EPATH=/usr/bin:/bin:/usr/sbin:/sbin      # what a Mac's sshd hands a command
HOOK="$BIN/../shell/fleet-pool-ssh.zsh"

# ================================================================== the conf pass ==
# A root of links: the real bin/ (the pass under test), conf, shell — no fleet.conf
# beside it. ~/.claude/fleet is the login's stable path to it, as on a managed login.
R="$WORK/root"; H1="$WORK/h1"; mkdir -p "$R" "$H1/.claude" "$H1/.config/claude-fleet" "$WORK/fleet-node"
ln -s "$BIN" "$R/bin"
for d in conf shell hooks; do [ -e "$BIN/../$d" ] && ln -s "$BIN/../$d" "$R/$d"; done
ln -s "$R" "$H1/.claude/fleet"
ZE="$H1/.zshenv"
henv() { env -i HOME="$H1" USER=tester PATH="$PATH" FLEET_CONF_DIR="$H1/.config/claude-fleet" FLEET_INSTALL_LOGIN=tester \
           FLEET_NODE_STATE="$WORK/fleet-node" FLEET_INSTALL_PLATFORM=none "$@"; }
apply() { henv bash "$R/bin/fleet-install-apply.sh" --conf-only --root "${1:-$R}" ${2:+"$2"} 2>&1; }
managed() { printf '{"tester": {"managed": %s, "since": 1}}\n' "$1" > "$WORK/fleet-node/accounts.json"; }
switch() { henv bash "$R/bin/fleet-conf.sh" set-line FLEET_POOL_SSH "FLEET_POOL_SSH=$1" >/dev/null 2>&1; }
same() { cmp -s "$1" "$2" && echo same || echo differs; }
is_last() { [ "$(tail -n 1 "$1")" = "$2" ] && echo last || echo not-last; }
: > "$H1/.config/claude-fleet/fleet.conf"
# shellcheck disable=SC2016  # the file's own words
ONE='case "$PATH" in "$HOME/.local/bin"|"$HOME/.local/bin":*) ;; *) export PATH="$HOME/.local/bin:$PATH";; esac  # managed tools take priority'
BLK='# >>> managed tool path >>>
typeset -U path  # zsh-ok: the fixture ~/.zshenv, which zsh alone reads — its special parameter is the point
path=("$HOME/.local/bin" "${path[@]}")
export PATH
# <<< managed tool path <<<'
END='# <<< fleet-pool-ssh <<<'

# default off: a managed login, no switch — nothing is written, no file is made
managed true
out=$(apply); st_has pass-default-apply-ok "$out" "apply: ok"
st_eq pass-default-off-makes-no-file no "$([ -e "$ZE" ] && echo yes || echo no)"
st_hasnt pass-default-off-quiet "$out" ".zshenv"
# an existing file, default off: not a byte
printf '%s\n' "$ONE" > "$ZE"; cp "$ZE" "$WORK/orig.one"
out=$(apply); st_eq pass-default-off-file-untouched same "$(same "$ZE" "$WORK/orig.one")"

# on: the block, last, after the login's own lines; the lines above it as they were
switch 1
out=$(apply); st_has pass-on-says "$out" "pool: ~/.zshenv — claude / codex / fleet in an ssh command use the shared subscriptions"
st_eq pass-on-block-is-last last "$(is_last "$ZE" "$END")"
st_eq pass-on-three-lines-added "$(( $(wc -l < "$WORK/orig.one") + 3 ))" "$(wc -l < "$ZE" | tr -d ' ')"
st_eq pass-on-own-lines-kept "$ONE" "$(sed -n 1p "$ZE")"
st_has pass-on-sources-the-stable-path "$(sed -n 3p "$ZE")" 'source ~/.claude/fleet/shell/fleet-pool-ssh.zsh'
st_hasnt pass-on-names-no-version-directory "$(cat "$ZE")" "$R"
"$Z" -n "$ZE" 2>"$WORK/syn.err"; st_eq pass-on-file-parses "0:" "$?:$(cat "$WORK/syn.err")"
cp "$ZE" "$WORK/with.one"
BLOCK=$(tail -n 3 "$ZE")                 # the block as the pass writes it: what every leg below sources
# again: nothing
out=$(apply); st_hasnt pass-again-quiet "$out" ".zshenv"
st_eq pass-again-unchanged same "$(same "$ZE" "$WORK/with.one")"
# --dry-run writes nothing, on or off
switch 0; out=$(apply "$R" --dry-run); st_eq pass-dry-run-keeps same "$(same "$ZE" "$WORK/with.one")"
# off: the file byte for byte what it was
out=$(apply); st_has pass-off-says "$out" "pool: ~/.zshenv block taken out"
st_eq pass-off-byte-for-byte same "$(same "$ZE" "$WORK/orig.one")"
out=$(apply); st_hasnt pass-off-again-quiet "$out" ".zshenv"
# the line dropped from fleet.conf altogether
switch 1; apply >/dev/null; st_eq pass-on-again same "$(same "$ZE" "$WORK/with.one")"
henv bash "$R/bin/fleet-conf.sh" drop-line FLEET_POOL_SSH >/dev/null 2>&1
apply >/dev/null; st_eq pass-line-dropped-byte-for-byte same "$(same "$ZE" "$WORK/orig.one")"
# a login released from management, the switch still on
switch 1; apply >/dev/null
managed false
out=$(apply); st_has pass-released-says "$out" "pool: ~/.zshenv block taken out"
st_eq pass-released-byte-for-byte same "$(same "$ZE" "$WORK/orig.one")"
rm -f "$WORK/fleet-node/accounts.json"
apply >/dev/null; st_eq pass-unmanaged-machine-nothing same "$(same "$ZE" "$WORK/orig.one")"
managed true

# a file that ends without a newline: the block still on lines of its own, and the
# file comes back without the newline
printf '%s' "$BLK" > "$ZE"; cp "$ZE" "$WORK/orig.nonl"
apply >/dev/null
st_eq pass-no-newline-block-on-its-own-lines "# <<< managed tool path <<<" "$(tail -n 4 "$ZE" | sed -n 1p)"
st_has pass-no-newline-end-line-says "$(tail -n 1 "$ZE")" "(ended the last line)"
switch 0; apply >/dev/null; st_eq pass-no-newline-byte-for-byte same "$(same "$ZE" "$WORK/orig.nonl")"
# …unless the person wrote after the block meanwhile: their line end stays
switch 1; apply >/dev/null; printf 'export MINE=1\n' >> "$ZE"
switch 0; apply >/dev/null
st_eq pass-no-newline-then-own-lines "$BLK
export MINE=1" "$(cat "$ZE")"
# an empty file stays an empty file; no file stays no file
: > "$ZE"; switch 1; apply >/dev/null; st_eq pass-empty-file-on 3 "$(wc -l < "$ZE" | tr -d ' ')"
switch 0; apply >/dev/null; st_eq pass-empty-file-back "yes:0" "$([ -e "$ZE" ] && echo yes || echo no):$(wc -c < "$ZE" | tr -d ' ')"
rm -f "$ZE"; switch 1; apply >/dev/null
st_has pass-no-file-made-and-said "$(tail -n 1 "$ZE")" "(made the file)"
switch 0; apply >/dev/null; st_eq pass-no-file-gone-again no "$([ -e "$ZE" ] && echo yes || echo no)"
# a file the pass made, then written in by the person: theirs now, kept
switch 1; apply >/dev/null; printf 'export MINE=1\n' >> "$ZE"
switch 0; apply >/dev/null; st_eq pass-made-file-with-own-lines-kept "export MINE=1" "$(cat "$ZE")"

# kept last: lines after the block (a tool that appends its own PATH line) ⇒ the
# block goes back to the end, everything else in the order it was
printf '%s\n' "$ONE" > "$ZE"; switch 1; apply >/dev/null
printf '%s\n' 'export LATER="$HOME/later/bin:$PATH"' >> "$ZE"
out=$(apply); st_has pass-moved-says "$out" "pool: ~/.zshenv block written again"
st_eq pass-moved-block-is-last last "$(is_last "$ZE" "$END")"
st_eq pass-moved-rest-in-order "$ONE
export LATER=\"\$HOME/later/bin:\$PATH\"" "$(sed -n '1,2p' "$ZE")"
st_eq pass-moved-one-block 1 "$(grep -c '^# >>> fleet-pool-ssh' "$ZE")"
out=$(apply); st_hasnt pass-moved-then-quiet "$out" ".zshenv"
# an older release's words in the block ⇒ this release's
sed 's/^\[\[ -o interactive.*$/[ -r old ] \&\& source old/' "$ZE" > "$WORK/old.blk"; cat "$WORK/old.blk" > "$ZE"
out=$(apply); st_has pass-older-words-rewritten "$out" "pool: ~/.zshenv block written again"
st_eq pass-older-words-now-current "$BLOCK" "$(tail -n 3 "$ZE")"
# a begin line with no end line is not a block: nothing is cut
printf '%s\n%s\n' "$ONE" '# >>> fleet-pool-ssh: a stray line' > "$ZE"; cp "$ZE" "$WORK/stray"
switch 0; apply >/dev/null; st_eq pass-stray-begin-line-untouched same "$(same "$ZE" "$WORK/stray")"
# a tree without the hook file, or without the shims: nothing is written
printf '%s\n' "$ONE" > "$ZE"; switch 1
R2="$WORK/root2"; mkdir -p "$R2/shell"; ln -s "$BIN" "$R2/bin"; ln -s "$BIN/../conf" "$R2/conf"
out=$(apply "$R2"); st_eq pass-no-hook-file-nothing same "$(same "$ZE" "$WORK/orig.one")"
# the files the pass reads are named for the updater (a release that ships them enters the login)
st_has pass-home-input-hook "$(cat "$BIN/../conf/home-inputs.list")" "shell/fleet-pool-ssh.zsh"
st_has pass-home-input-shims "$(cat "$BIN/../conf/home-inputs.list")" "bin/pool-shim/"

# ==================================================================== the hook ====
# A release as a managed login has it: ~/.claude/fleet → <root>/current → <sha>,
# the real hook file, shims and runner; stand-ins for the proxy and bin/fleet.
H="$WORK/home"; RT="$WORK/rt"; SHA="$RT/0a1b2c3"
mkdir -p "$H/.local/bin" "$H/.claude" "$SHA/bin/pool-shim" "$SHA/shell" "$WORK/conf" "$WORK/libexec" "$WORK/tools" "$WORK/x"
cp "$BIN/fleet-pool-run.sh" "$BIN/fleet-pool-lib.sh" "$SHA/bin/"
cp "$HOOK" "$SHA/shell/fleet-pool-ssh.zsh"
for t in claude codex fleet; do cp "$BIN/pool-shim/$t" "$SHA/bin/pool-shim/$t"; chmod +x "$SHA/bin/pool-shim/$t"; done
cat > "$SHA/bin/fleet-session-cred.sh" <<'SH'
#!/bin/bash
echo "$*" >> "$POOL_T/sc.calls"
case "$1" in
  mint) printf 'direct\t18923\tfcp1.SECRET\n' ;;
  codex-home) mkdir -p "$POOL_T/ch"; echo "$POOL_T/ch" ;;
  revoke) : ;;
esac
SH
# what says the PATH it was given: bin/fleet, and the fleet's own roads
says() { printf '#!/bin/sh\nprintf "%s path=%%s argv=%%s\\n" "$PATH" "$*"\n' "$2" > "$1"; chmod +x "$1"; }
says "$SHA/bin/fleet" FLEET-INSTALL
says "$SHA/bin/fleet-entry.sh" ENTRY
chmod +x "$SHA/bin/fleet-session-cred.sh"
ln -s "$SHA" "$RT/current"; ln -s "$RT/current" "$H/.claude/fleet"
SHIM="$H/.claude/fleet/bin/pool-shim"
for s in fleet-remote-view.sh fleet-open.sh fleet-direct-attach.sh; do says "$SHA/bin/$s" "$s"; done
says "$WORK/libexec/sftp-server" sftp-server
says "$WORK/x/internal-sftp" internal-sftp
says "$WORK/x/tmux" tmux
mkdir -p "$WORK/elsewhere/bin"; says "$WORK/elsewhere/bin/fleet-entry.sh" ENTRY-ELSEWHERE
for s in scp rsync git-upload-pack; do
  printf '#!/bin/sh\nprintf "TOOL %%s argv=%%s stdin=<" "%s" "$*"; cat; printf ">\\n"; exit 4\n' "$s" > "$WORK/tools/$s"
  chmod +x "$WORK/tools/$s"
done
printf '#!/bin/sh\ncase "${1:-}" in -l) printf "LOGIN path=%%s\\n" "$PATH" ;; *) exec /bin/sh "$@" ;; esac\n' > "$WORK/loginsh"
chmod +x "$WORK/loginsh"
# the agents: they say what they were run with, and what a tool of theirs would find
for t in claude codex; do
  cat > "$H/.local/bin/$t" <<'SH'
#!/bin/bash
printf '%s' "$PATH" > "$POOL_T/agent.path"
printf 'AGENT=%s\n' "${0##*/}"
for a in "$@"; do printf 'arg=<%s>\n' "$a"; done
printf 'base=%s tok=%s cx=%s\n' "${ANTHROPIC_BASE_URL:-}" "${CLAUDE_CODE_OAUTH_TOKEN:-}" "${FLEET_CODEX_SESSION_CRED:-}"
[ "${STANDIN_STDIN:-}" != 1 ] || { printf 'stdin=<'; cat; printf '>\n'; }
[ -z "${STANDIN_ERR:-}" ] || printf '%s\n' "$STANDIN_ERR" >&2
[ "${STANDIN_TOOL:-}" != 1 ] || printf 'tool=%s\n' "$("$POOL_Z" -c 'command -v claude')"
exit "${STANDIN_RC:-0}"
SH
  chmod +x "$H/.local/bin/$t"
done
cat > "$WORK/bounded.pl" <<'PL'
my $t = shift;
my $p = fork;
exit 126 unless defined $p;
if (!$p) { setpgrp(0, 0); exec @ARGV or exit 127; }
$SIG{ALRM} = sub { kill 'KILL', -$p; exit 142; };
alarm $t;
waitpid($p, 0);
exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
PL
# one ssh command: <command> [VAR=value…] → OUT · RC · $WORK/err. sshd's own
# environment for it: HOME, its PATH, SSH_CONNECTION — and nothing of this test's.
ZARGS=(-c)
PERL=$(command -v perl)
run() {
  local cmd="$1"; shift
  : > "$WORK/sc.calls"; rm -f "$WORK/agent.path"
  OUT=$( cd "$H" && env -i HOME="$H" PATH="${APATH-$EPATH}" SHELL="$Z" FLEET_CONF_DIR="$WORK/conf" POOL_T="$WORK" POOL_Z="$Z" \
           FLEET_TOOL_DIRS="$H/.local/bin" SSH_CONNECTION='192.0.2.9 5 192.0.2.1 22' "$@" \
           "$PERL" "$WORK/bounded.pl" 30 "$Z" ${ZARGS[@]+"${ZARGS[@]}"} "$cmd" 2>"$WORK/err" ); RC=$?
}
calls() { cat "$WORK/sc.calls" 2>/dev/null; }
apath() { cat "$WORK/agent.path" 2>/dev/null; }
errs() { cat "$WORK/err" 2>/dev/null; }
# zshenv <form> [block] — the login's ~/.zshenv: its own PATH line, then the block
zshenv() {
  case "$1" in one) printf '%s\n' "$ONE" ;; block) printf '%s\n' "$BLK" ;; none) : ;; *) printf '%s\n' "$1" ;; esac > "$H/.zshenv"
  [ "${2:-}" != block ] || printf '%s\n' "$BLOCK" >> "$H/.zshenv"
}
POOLED='base=http://127.0.0.1:18923 tok=fcp1.SECRET cx='
PLAIN='base= tok= cx='
SHIMS="$SHIM/claude
$SHIM/codex
$SHIM/fleet"
WORDS='command -v claude; command -v codex; command -v fleet'

# ---- before: what a managed Mac answered --------------------------------------------
for f in one block; do
  zshenv "$f"
  run 'claude -p hi' </dev/null
  st_eq "before-plain-program[$f]" "AGENT=claude
arg=<-p>
arg=<hi>
$PLAIN" "$OUT"
  st_eq "before-nothing-minted[$f]" "" "$(calls)"
  run 'fleet ls' </dev/null
  st_eq "before-fleet-not-found[$f]" 127 "$RC"
done

# ---- words: with the block, under each ~/.zshenv ---------------------------------------
for f in one block none; do
  zshenv "$f"
  # shellcheck disable=SC2016  # $PATH is the command's
  run 'printf %s "$PATH"' </dev/null; LP=$OUT          # the login's own PATH, no block
  zshenv "$f" block
  run "$WORDS" </dev/null
  st_eq "words-are-the-shims[$f]" "$SHIMS" "$OUT"
  st_eq "words-nothing-on-stderr[$f]" "" "$(errs)"
  # shellcheck disable=SC2016
  run 'printf %s "$PATH"' </dev/null
  st_eq "path-is-the-shims-then-the-logins[$f]" "$SHIM:$LP" "$OUT"
  run "claude -p \"a b\" 'c  d' \"\" e\\ f" </dev/null
  st_eq "claude-pooled[$f]" "AGENT=claude
arg=<-p>
arg=<a b>
arg=<c  d>
arg=<>
arg=<e f>
$POOLED:0" "$OUT:$RC"
  st_has "claude-minted[$f]" "$(calls)" "mint --provider claude --sid pool-"
  st_has "claude-revoked[$f]" "$(calls)" "revoke --sid pool-"
  st_eq "claude-stderr-untouched[$f]" "" "$(errs)"
  st_eq "agent-path-is-the-logins[$f]" "$LP" "$(apath)"
  run 'codex exec "two words"' </dev/null
  st_has "codex-pooled[$f]" "$OUT" "arg=<exec>
arg=<two words>
base= tok= cx=fcp1.SECRET"
  st_has "codex-minted[$f]" "$(calls)" "mint --provider codex --sid pool-"
  run "fleet ls --json" </dev/null
  st_eq "fleet-is-this-install[$f]" "FLEET-INSTALL path=$LP argv=ls --json:0" "$OUT:$RC"
done
zshenv one block
run 'STANDIN_RC=7 STANDIN_ERR=oops claude -p x' </dev/null
st_eq status-and-stderr-are-the-programs "7:oops" "$RC:$(errs)"
printf 'line 1\nline 2' > "$WORK/in"
run 'STANDIN_STDIN=1 claude -p' < "$WORK/in"
st_has stdin-is-the-programs "$OUT" "stdin=<line 1
line 2>"
run 'cd / && x=$(claude -p in | sed -n 1p); echo "got $x"; exit 3' </dev/null
st_eq inside-a-compound-command "got AGENT=claude:3" "$OUT:$RC"
printf '#!/bin/sh\nclaude -p "from a script" | sed -n "3p;4p"\n' > "$H/job.sh"; chmod +x "$H/job.sh"
run './job.sh' </dev/null
st_eq inside-a-script "arg=<from a script>
$POOLED" "$OUT"
# the opt-out in the command itself is the runner's: found, plain, nothing minted
run 'FLEET_SHELL_POOL=0 claude -p hi' </dev/null
st_has off-in-the-command-plain "$OUT" "$PLAIN"
st_eq off-in-the-command-not-minted "" "$(calls)"

# ---- guards: PATH untouched, the command as without the block ------------------------------
# asis <name> <command> [VAR=value…] — the same from a ~/.zshenv with and without the block
asis() {
  local name="$1" cmd="$2" was; shift 2
  zshenv one;       run "$cmd" "$@" </dev/null; was="$OUT:$RC:$(errs)"
  zshenv one block; run "$cmd" "$@" </dev/null
  st_eq "$name" "$was" "$OUT:$RC:$(errs)"
  st_hasnt "$name-no-shim" "$OUT" "pool-shim"
}
# shellcheck disable=SC2016  # $PATH is the command's
P='command -v claude; printf "%s\n" "$PATH"'
asis guard-tmux "$P" TMUX=/tmp/tmux-1/fleet,1,0
asis guard-tmux-empty "$P" TMUX=
asis guard-session-wrap "$P" FLEET_SESSION_WRAP=4242
asis guard-session-cred "$P" FLEET_CRED_SID=w-1-2
asis guard-worker-cred "$P" FLEET_WORKER_CRED=fwc1.x
asis guard-session "$P" FLEET_SESSION=fleet
asis guard-session-shell "$P" FLEET_SESSION_SHELL_WIN=@7
asis guard-pool-agent "$P" FLEET_POOL_SID=pool-1
asis guard-off-env "$P" FLEET_SHELL_POOL=0
touch "$H/.fleet-pool-off"; asis guard-off-file "$P"; rm -f "$H/.fleet-pool-off"
# no SSH_CONNECTION: a local terminal's script, cron, launchd
zshenv one block
OUT=$(cd "$H" && env -i HOME="$H" PATH="$EPATH" "$Z" -c "$P" 2>"$WORK/err"); st_hasnt guard-no-ssh-connection "$OUT$(errs)" "pool-shim"
st_has guard-no-ssh-connection-plain "$OUT" "$H/.local/bin/claude"
# a script, a shell reading stdin: no command string
printf '%s\n' "$P" > "$WORK/s.zsh"
ZARGS=(); run "$WORK/s.zsh" </dev/null; st_hasnt guard-a-script "$OUT$(errs)" "pool-shim"
ZARGS=(-s); run '' < "$WORK/s.zsh"; st_hasnt guard-reading-stdin "$OUT$(errs)" "pool-shim"
# an interactive shell (`zsh -ic`, the stop-gap): its rc file's functions are the road
ZARGS=(-i -c); run "$P" </dev/null; st_hasnt guard-interactive "$OUT" "pool-shim"
ZARGS=(-c)
# an empty PATH stays empty (where the system's own zshenv leaves it so)
# shellcheck disable=SC2016
zshenv none;       APATH='' run 'print -r -- "[$PATH]"' </dev/null; was=$OUT
# shellcheck disable=SC2016
zshenv none block; APATH='' run 'print -r -- "[$PATH]"' </dev/null
[ "$was" != '[]' ] || st_eq guard-empty-path-stays-empty "[]" "$OUT"

# a real tmux server started under an ssh connection keeps SSH_CONNECTION for life, and
# hands it to every window and job it runs through `zsh -c` — a fleet window, an
# agent's tools: tmux's own TMUX is what tells them from a person's command. On a
# socket of this test's own.
TMUXBIN=$(command -v tmux 2>/dev/null) || TMUXBIN=''
if [ -n "$TMUXBIN" ]; then
  zshenv one block
  T() { env -i HOME="$H" PATH="$EPATH" SHELL="$Z" TERM=dumb SSH_CONNECTION='192.0.2.9 5 192.0.2.1 22' \
          "$TMUXBIN" -S "$WORK/t.sock" -f /dev/null "$@"; }
  # shellcheck disable=SC2016  # the window's own shell expands it
  W1='{ command -v claude; print -r -- "ssh=${SSH_CONNECTION:+kept} tmux=${TMUX:+set} $PATH" } > "$HOME/tmux.win.tmp" 2>&1; mv "$HOME/tmux.win.tmp" "$HOME/tmux.win"'
  if T new-session -d -s poolssh -x 80 -y 24 "$W1; sleep 20" 2>"$WORK/tmux.err"; then
    T run-shell -b "$Z -c '${W1//tmux.win/tmux.job}'" 2>>"$WORK/tmux.err"   # a job of the server's (a hook, a key bind) that runs zsh
    n=0; while { [ ! -e "$H/tmux.win" ] || [ ! -e "$H/tmux.job" ]; } && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
    T kill-server 2>/dev/null
    for k in win job; do
      st_eq "guard-real-tmux-$k" "$H/.local/bin/claude
ssh=kept tmux=set $H/.local/bin:$EPATH" "$(cat "$H/tmux.$k" 2>&1)"
    done
  else
    printf 'note guard-real-tmux: no tmux server could be started here (%s)\n' "$(head -n 1 "$WORK/tmux.err")"
  fi
fi

# ---- roads: the fleet's own commands, as without the block ---------------------------------
# shellcheck disable=SC2016  # ${SHELL…} is the far side's, word for word what fleet-thin.py / fleet-shell.py send
set -- \
  'bash .claude/fleet/bin/fleet-remote-view.sh attach --thin --view v-1 --resume --device ZGV2 --route tailnet' \
  'FLEET_KEYS_EXTRA=x FLEET_CLIENT_CAPS=show bash .claude/fleet/bin/fleet-remote-view.sh attach --thin --view v-1' \
  'bash .claude/fleet/bin/fleet-open.sh --browser http://127.0.0.1:1/' \
  'bash .claude/fleet/bin/fleet-direct-attach.sh ab12cd34' \
  "bash '$H/.claude/fleet/bin/fleet-direct-attach.sh' ab12cd34 --print" \
  "$SHA/bin/fleet ls" \
  "$RT/current/bin/fleet ls" \
  "/bin/bash '$RT/current/bin/fleet-entry.sh'" \
  "/bin/bash $WORK/elsewhere/bin/fleet-entry.sh" \
  "$WORK/libexec/sftp-server" \
  "$WORK/libexec/sftp-server -e" \
  'internal-sftp' \
  'internal-sftp -l INFO' \
  'tmux new-session -d -s stand-in' \
  "$WORK/x/tmux attach" \
  'cd && FLEET_NO_VIEW=1 exec "${SHELL:-/bin/sh}" -l'
i=0
for c in "$@"; do
  i=$((i + 1))
  sh="$Z"; case "$c" in *FLEET_NO_VIEW*) sh="$WORK/loginsh" ;; esac
  # the stand-ins' directory FIRST: `tmux` and `internal-sftp` here are never this computer's
  zshenv one;       APATH="$WORK/x:$EPATH" run "$c" SHELL="$sh" </dev/null; was="$OUT:$RC:$(errs)"
  zshenv one block; APATH="$WORK/x:$EPATH" run "$c" SHELL="$sh" </dev/null
  st_eq "road-as-before[#$i ${c%% --*}]" "$was" "$OUT:$RC:$(errs)"
  st_has "road-ran[#$i]" "$OUT" "path=$H/.local/bin:$WORK/x:$EPATH"
  st_hasnt "road-no-shim[#$i]" "$OUT" "pool-shim"
done
# the fleet's own probe of the login's PATH (bin/fleet-deps-link.sh login_path): the
# words it runs, taken from the script — the same answer with the block
probe=$(sed -n "s/^.*\"\\\$sh\" -lc '\\(printf .*__FLEET_PATH__=.*\\)' <\\/dev\\/null.*\$/\\1/p" "$BIN/fleet-deps-link.sh")
st_has road-probe-is-the-scripts "$probe" '__FLEET_PATH__=%s'
ZARGS=(-lc)
zshenv one;       run "$probe" </dev/null; was=$OUT
zshenv one block; run "$probe" </dev/null
st_eq road-path-probe-as-before "$was" "$OUT"
st_hasnt road-path-probe-no-shim "$OUT" "pool-shim"
ZARGS=(-c)
# bin/fleet-entry.sh's own rules are this file's: one list, in two languages
# shellcheck disable=SC2016  # the two files' own words
for w in '*/sftp-server|*/sftp-server\ *|internal-sftp|internal-sftp\ *|*fleet-remote-view.sh*' '*.claude/fleet/bin/*' "*'FLEET_NO_VIEW=1 exec '*"; do
  st_has "rules-in-the-entry[$w]" "$(cat "$BIN/fleet-entry.sh")" "$w"
  st_has "rules-in-the-hook[$w]" "$(cat "$HOOK")" "$w"
done
# scp · rsync · git: a person's files, never an agent — the same but for the PATH entry
for c in 'scp -t /tmp/x' 'rsync --server -logDtpre.iLsfxC . /tmp/' "git-upload-pack 'a b.git'"; do
  printf 'bytes' > "$WORK/in"
  zshenv one;       APATH="$WORK/tools:$EPATH" run "$c" < "$WORK/in"; was="$OUT:$RC:$(errs)"
  zshenv one block; APATH="$WORK/tools:$EPATH" run "$c" < "$WORK/in"
  st_eq "files-as-before[${c%% *}]" "$was" "$OUT:$RC:$(errs)"
  st_has "files-ran[${c%% *}]" "$OUT:$RC" "stdin=<bytes>:4"
done

# ---- nested --------------------------------------------------------------------------------
for f in one block; do
  zshenv "$f" block
  # shellcheck disable=SC2016  # the inner shell's
  run "$Z -c 'command -v claude; print -r -- \$PATH'" </dev/null
  st_eq "nested-zsh-word-is-the-shim[$f]" "$SHIM/claude" "$(printf '%s\n' "$OUT" | sed -n 1p)"
  st_eq "nested-zsh-shim-first-and-once[$f]" "$SHIM:1" "$(printf '%s\n' "$OUT" | sed -n 2p | cut -d: -f1):$(printf '%s\n' "$OUT" | sed -n 2p | tr ':' '\n' | grep -c pool-shim)"
  run "$Z -c \"$Z -c 'claude -p deep'\"" </dev/null
  st_has "nested-twice-pooled[$f]" "$OUT:$RC" "$POOLED:0"
done
zshenv one block
printf '#!/bin/sh\n%s -c "claude -p from-a-script-that-runs-zsh" | sed -n "4p"\n' "$Z" > "$H/zjob.sh"; chmod +x "$H/zjob.sh"
run './zjob.sh' </dev/null
st_eq nested-script-runs-zsh "$POOLED" "$OUT"
# what a pooled agent starts: the plain program — the runner took the directory off
# PATH and the hook does not put it back (FLEET_POOL_SID)
run 'STANDIN_TOOL=1 claude -p x' </dev/null
st_has nested-agent-tool-finds-the-plain-program "$OUT" "tool=$H/.local/bin/claude"
# PATH an entry already ordered, by its own path to the directory: that entry first
# again after the login's line, nothing added
# shellcheck disable=SC2016
APATH="$RT/current/bin/pool-shim:$EPATH" run 'print -r -- $PATH; command -v claude' </dev/null
st_eq nested-entry-order-kept "$RT/current/bin/pool-shim:$H/.local/bin:$EPATH
$RT/current/bin/pool-shim/claude" "$OUT"
# …also where this file would not have put it itself: the entry decided, the runner will
# shellcheck disable=SC2016
APATH="$RT/current/bin/pool-shim:$EPATH" run 'print -r -- $PATH' FLEET_SHELL_POOL=0 </dev/null
st_eq nested-entry-order-kept-with-the-pool-off "$RT/current/bin/pool-shim:$H/.local/bin:$EPATH" "$OUT"
# …but never in a session or a session's own shell: its PATH is its launcher's, in
# the order it gave, wherever a pool-shim stands on it
for v in TMUX=/tmp/t,1,0 FLEET_SESSION=fleet FLEET_SESSION_SHELL_WIN=@7 FLEET_CRED_SID=w-1-2; do
  # shellcheck disable=SC2016
  APATH="$WORK/x:$RT/current/bin/pool-shim:$EPATH" run 'print -r -- $PATH' "$v" </dev/null
  st_eq "session-order-is-its-launchers[${v%%=*}]" "$H/.local/bin:$WORK/x:$RT/current/bin/pool-shim:$EPATH" "$OUT"
done

# ---- clean: nothing left behind --------------------------------------------------------------
# shellcheck disable=SC2016  # the command's
S='print -r -- "$? $0 $#"; setopt; typeset +; functions +; alias'
zshenv one;       run "$S" </dev/null; was="$OUT:$RC:$(errs)"
zshenv one block; run "$S" </dev/null
st_eq clean-shell-state-as-without "$was" "$OUT:$RC:$(errs)"
zshenv one;       run "$S" TMUX=x </dev/null; was="$OUT:$RC:$(errs)"
zshenv one block; run "$S" TMUX=x </dev/null
st_eq clean-shell-state-as-without-in-tmux "$was" "$OUT:$RC:$(errs)"
# a ~/.zshenv that sets hostile options before the block
zshenv "setopt ksharrays shwordsplit nounset errexit
$ONE" block
run "$WORDS" </dev/null
st_eq clean-hostile-options "$SHIMS:0:" "$OUT:$RC:$(errs)"
run 'setopt' </dev/null
st_eq clean-hostile-options-kept "errexit ksharrays nounset shwordsplit" "$(printf '%s\n' "$OUT" | grep -E '^(errexit|ksharrays|nounset|shwordsplit)$' | sort | tr '\n' ' ' | sed 's/ $//')"
# the hook file gone (a release from before it), the shims gone, the install gone: silent, plain
zshenv one block
mv "$SHA/shell/fleet-pool-ssh.zsh" "$WORK/hook.away"
run "$P" </dev/null; st_eq clean-no-hook-file "$H/.local/bin/claude:0:" "$(printf '%s\n' "$OUT" | sed -n 1p):$RC:$(errs)"
mv "$WORK/hook.away" "$SHA/shell/fleet-pool-ssh.zsh"; mv "$SHA/bin/pool-shim" "$WORK/shims.away"
run "$P" </dev/null; st_eq clean-no-shims "$H/.local/bin/claude:0:" "$(printf '%s\n' "$OUT" | sed -n 1p):$RC:$(errs)"
mv "$WORK/shims.away" "$SHA/bin/pool-shim"; rm "$RT/current"
run "$P" </dev/null; st_eq clean-no-install "$H/.local/bin/claude:0:" "$(printf '%s\n' "$OUT" | sed -n 1p):$RC:$(errs)"
ln -s "$SHA" "$RT/current"
run "$WORDS" </dev/null; st_eq clean-back-again "$SHIMS" "$OUT"

# ---- cost: the block starts no process -----------------------------------------------------
quiet() { run true </dev/null; }
zshenv one
if st_proc_exact quiet; then
  base=$ST_PROCS
  zshenv one block
  st_proc_budget "$base" 3 quiet
  case $? in
    0) st_ok "cost: an ssh command's shell starts $ST_PROCS processes with the block, $base without" ;;
    1) st_miss cost "an ssh command's shell starts $ST_PROCS processes with the block in ~/.zshenv, $base without" ;;
    *) printf 'note cost: cannot tell on this host (read %s, without the block %s)\n' "$ST_PROCS" "$base" ;;
  esac
else
  printf 'note cost: no steady reading without the block on this host\n'
fi
st_done
