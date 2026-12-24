#!/bin/bash
# fleet-entry-pool-selftest.sh — `claude` / `codex` / `fleet` given as an ssh
# COMMAND on a managed login (BREAK-IT `cred-pool-ssh-command`).
#
# A managed login's interactive shell has the three words (shell/fleet-pool.zsh:
# functions over bin/fleet-pool-run.sh and bin/fleet). `ssh <login>@<node> 'claude
# -p hi'` is no login: it arrives at the entry port's ForceCommand,
# bin/fleet-entry.sh, whose command road ends in `exec "$SHELL" -c "$CMD"` — a
# non-interactive shell that reads no rc file and has sshd's own PATH, so all
# three were `command not found`. The entry now puts bin/pool-shim (three small
# programs that run bin/fleet-pool-run.sh under the word's name) first on that
# road's PATH, and nowhere else.
#
# bin/fleet-entry.sh runs here directly, as sshd runs it (no sshd — the same
# through a real one: bin/entry-e2e-selftest.sh `command-pooled`), from a sandbox
# release (the real entry, shims, runner and bin/fleet-pool-lib.sh; a stand-in
# fleet-session-cred.sh and bin/fleet) with a sandbox HOME whose agents live in
# ~/.local/bin — NOT on the command's PATH, as on the node this was measured on.
# Every leg under each shell there is (sh · bash · zsh · dash): the mechanism is
# a PATH entry, so the login's shell does not matter.
#
#   found       the word resolves, runs on the shared subscription (mint → wired →
#               revoke), argv intact (spaces, quotes, an empty word), stdout the
#               program's alone, nothing added to stderr off a terminal, the exit
#               status its own, stdin its own; inside a compound command, a
#               command substitution, a pipe and a script the command runs
#   clean       what the agent (and bin/fleet) runs with has no shim on its PATH,
#               and nothing else added: the command's own PATH
#   fleet       this install's bin/fleet; another `fleet` on PATH is the one that runs
#   off         ~/.fleet-pool-off · FLEET_SHELL_POOL=0 (in the command, or the
#               connection's environment): the plain programs — found, not minted;
#               `fleet` is `command not found` (127), as at the prompt
#   session     an environment already wired (FLEET_CRED_SID, ANTHROPIC_BASE_URL):
#               passed straight through, the runner's own rules
#   recursion   no real program anywhere ⇒ 127 at once, never a loop; a shim
#               directory named twice / through the `current` link is skipped by
#               identity
#   startup     a shell that reads a startup file before a command — ~/.zshenv
#               leading PATH with ~/.local/bin (the line a managed Mac's login
#               usually has, both of its shapes), $BASH_ENV — still resolves the
#               three words to the shims and runs pooled: the entry puts the
#               directory first again inside the command, after those files; the
#               opt-outs hold; the agent sees the login's PATH, no shim; the
#               older release is what it was
#   as-typed    with that head on the command: the shell's own message keeps its
#               line number, `$0` and `$#` are the same, a here-doc, a lone
#               assignment, a comment line and a syntax error behave as from the
#               older release, FLEET_ENTRY_SHIM reaches neither the command nor
#               the agent; the shell's argv is `-c <the command, byte for byte>`
#               on every road that is not a person's command and for a shell
#               that does not read sh; zsh still replaces itself with the
#               command's last word
#   older       a release with no bin/pool-shim: PATH untouched, `command not
#               found` — byte for byte what it was
#   roads       the 看台 arriving as a command, the fleet's own programs called by
#               path (fleet-open.sh · fleet-show.sh · fleet-direct-attach.sh · the
#               runtime's own bin), sftp, and the login shell the thin client /
#               `fleet shell` ask for: PATH untouched, output the same as from the
#               older release; scp · rsync · git: argv, stdin, stdout, status the same
#   terminal    `ssh -t … claude`: the notice is said, on the terminal
#   log         entry.ndjson says `exec`, never the command's text
#   cost        the entry starts no process for it (st_proc_budget against the
#               older release's count)
#
# perl bounds every arrival (its process group is killed when the time is up,
# status 142: a loop would be). Exit 0 = pass.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need perl
st_sandbox "${TMPDIR:-/tmp}/entrypool.XXXXXX" physical
st_tally count miss

EPATH=/usr/bin:/bin:/usr/sbin:/sbin      # what a Mac's sshd hands a command
H="$WORK/home"
mkdir -p "$H/.local/bin" "$H/.claude/fleet/bin" "$WORK/conf" "$WORK/libexec" "$WORK/tools" "$WORK/other" "$WORK/none"

# a release, as the entry's sshd names it: <dir>/bin/fleet-entry.sh
tree() {   # <dir> [noshim]
  local t
  mkdir -p "$1/bin"
  cp "$BIN/fleet-entry.sh" "$BIN/fleet-pool-run.sh" "$BIN/fleet-pool-lib.sh" "$1/bin/"
  cat > "$1/bin/fleet-session-cred.sh" <<'SH'
#!/bin/bash
echo "$*" >> "$POOL_T/sc.calls"
case "$1" in
  mint) printf 'direct\t18923\tfcp1.SECRET\n' ;;
  codex-home) mkdir -p "$POOL_T/ch"; echo "$POOL_T/ch" ;;
  revoke) : ;;
esac
SH
  cat > "$1/bin/fleet" <<'SH'
#!/bin/sh
printf '%s' "$PATH" > "$POOL_T/agent.path"
printf 'FLEET-INSTALL\n'
for a in "$@"; do printf 'arg=<%s>\n' "$a"; done
SH
  chmod +x "$1/bin/fleet-session-cred.sh" "$1/bin/fleet"
  [ "${2:-}" != noshim ] || return 0
  mkdir -p "$1/bin/pool-shim"
  for t in claude codex fleet; do
    cp "$BIN/pool-shim/$t" "$1/bin/pool-shim/$t" && chmod +x "$1/bin/pool-shim/$t"
  done
}
NEW="$WORK/rt"; OLD="$WORK/old"
tree "$NEW"; tree "$OLD" noshim
ln -s "$NEW" "$WORK/current"             # the release through its `current` link

# the agents themselves: they say what they were run with
for t in claude codex; do
  cat > "$H/.local/bin/$t" <<'SH'
#!/bin/bash
printf '%s' "$PATH" > "$POOL_T/agent.path"
env | grep '^FLEET_ENTRY_SHIM=' > "$POOL_T/agent.shimvar"
printf 'AGENT=%s\n' "${0##*/}"
for a in "$@"; do printf 'arg=<%s>\n' "$a"; done
printf 'base=%s tok=%s cx=%s\n' "${ANTHROPIC_BASE_URL:-}" "${CLAUDE_CODE_OAUTH_TOKEN:-}" "${FLEET_CODEX_SESSION_CRED:-}"
[ "${STANDIN_STDIN:-}" != 1 ] || { printf 'stdin=<'; cat; printf '>\n'; }
[ -z "${STANDIN_ERR:-}" ] || printf '%s\n' "$STANDIN_ERR" >&2
exit "${STANDIN_RC:-0}"
SH
  chmod +x "$H/.local/bin/$t"
done
# the roads that are not a person's command: each says the PATH it was given
road() { printf '#!/bin/sh\nprintf "ROAD %%s path=%%s argv=%%s\\n" "%s" "$PATH" "$*"\n' "$2" > "$1"; chmod +x "$1"; }
for s in fleet-remote-view.sh fleet-open.sh fleet-show.sh fleet-direct-attach.sh; do road "$H/.claude/fleet/bin/$s" "$s"; done
road "$WORK/libexec/sftp-server" sftp-server
for s in scp rsync git-upload-pack; do
  printf '#!/bin/sh\nprintf "TOOL %%s argv=%%s stdin=<" "%s" "$*"; cat; printf ">\\n"; exit 4\n' "$s" > "$WORK/tools/$s"
  chmod +x "$WORK/tools/$s"
done
printf '#!/bin/sh\necho OTHER-FLEET argv=$*\n' > "$WORK/other/fleet"; chmod +x "$WORK/other/fleet"
# a login shell that says its PATH when asked to be one (`-l`), a plain sh otherwise
printf '#!/bin/sh\ncase "${1:-}" in -l) printf "LOGIN path=%%s argv=%%s\\n" "$PATH" "$*" ;; *) exec /bin/sh "$@" ;; esac\n' > "$WORK/loginsh"
chmod +x "$WORK/loginsh"

# bounded.pl <secs> <command…> — the command in a process group of its own, killed
# whole when the time is up (status 142): a shim taken for the program is an exec
# loop in a CHILD of the command's shell, which an alarm on the shell would orphan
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
# ontty.py <command…> — the command on a terminal of its own (all three of its
# descriptors); what the terminal showed on stdout, the command's status its own.
# By hand: pty.spawn never returns on a BSD before Python 3.10 (its copy loop
# selects on nothing once the child is gone).
cat > "$WORK/ontty.py" <<'ONTTY'
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    try:
        os.execvp(sys.argv[1], sys.argv[1:])
    finally:
        os._exit(127)
out = b""
while True:
    try:
        b = os.read(fd, 65536)
    except OSError:
        break
    if not b:
        break
    out += b
st = os.waitpid(pid, 0)[1]
sys.stdout.buffer.write(out.replace(b"\r\n", b"\n"))
sys.stdout.flush()
os._exit(os.WEXITSTATUS(st) if os.WIFEXITED(st) else 1)
ONTTY
# one arrival: <release> <shell> <command> [VAR=value…] → OUT · RC · $WORK/err
arrive() {
  local t="$1" sh="$2" cmd="$3"; shift 3
  : > "$WORK/sc.calls"; rm -f "$WORK/agent.path" "$WORK/agent.shimvar"
  OUT=$( cd "$H" && env -i HOME="$H" PATH="${APATH:-$EPATH}" SHELL="$sh" FLEET_CONF_DIR="$WORK/conf" POOL_T="$WORK" \
           SSH_CONNECTION='192.0.2.9 5 192.0.2.1 22022' SSH_ORIGINAL_COMMAND="$cmd" "$@" \
           perl "$WORK/bounded.pl" 30 /bin/bash "$t/bin/fleet-entry.sh" 2>"$WORK/err" ); RC=$?
}
calls() { cat "$WORK/sc.calls" 2>/dev/null; }
apath() { cat "$WORK/agent.path" 2>/dev/null; }

SHELLS=/bin/sh
for s in bash zsh dash; do p=$(command -v "$s" 2>/dev/null) && [ -x "$p" ] && SHELLS="$SHELLS $p"; done
POOLED='base=http://127.0.0.1:18923 tok=fcp1.SECRET cx='
PLAIN='base= tok= cx='

for S in $SHELLS; do
  n=${S##*/}
  # ---- found: argv, stdout, stderr, status, stdin ---------------------------------
  arrive "$NEW" "$S" "claude -p \"a b\" 'c  d' \"\" e\\ f" </dev/null
  st_eq "found-claude[$n]" "AGENT=claude
arg=<-p>
arg=<a b>
arg=<c  d>
arg=<>
arg=<e f>
$POOLED" "$OUT"
  st_eq "found-claude-status[$n]" 0 "$RC"
  st_eq "found-claude-stderr-untouched[$n]" "" "$(cat "$WORK/err")"
  st_has "found-claude-minted[$n]" "$(calls)" "mint --provider claude --sid pool-"
  st_has "found-claude-revoked[$n]" "$(calls)" "revoke --sid pool-"
  st_eq "clean-agent-path[$n]" "$EPATH" "$(apath)"
  st_eq "clean-agent-env[$n]" "" "$(cat "$WORK/agent.shimvar" 2>&1)"

  arrive "$NEW" "$S" 'STANDIN_RC=7 STANDIN_ERR=oops claude -p x' </dev/null
  st_eq "status-is-the-programs[$n]" 7 "$RC"
  st_eq "stderr-is-the-programs[$n]" "oops" "$(cat "$WORK/err")"

  printf 'line 1\nline 2' > "$WORK/in"
  arrive "$NEW" "$S" 'STANDIN_STDIN=1 claude -p' < "$WORK/in"
  st_has "stdin-is-the-programs[$n]" "$OUT" "stdin=<line 1
line 2>"

  arrive "$NEW" "$S" 'codex exec "two words"' </dev/null
  st_has "found-codex[$n]" "$OUT" "AGENT=codex
arg=<-c>
arg=<model_provider=\"fleet\">"
  st_has "found-codex-argv[$n]" "$OUT" "arg=<exec>
arg=<two words>
base= tok= cx=fcp1.SECRET"
  st_has "found-codex-minted[$n]" "$(calls)" "mint --provider codex --sid pool-"

  # ---- inside a command: compound, substitution, pipe, a script it runs ------------
  arrive "$NEW" "$S" 'cd / && x=$(claude -p in | sed -n 1p); echo "got $x"; exit 3' </dev/null
  st_eq "inside-compound[$n]" "got AGENT=claude:3" "$OUT:$RC"
  printf '#!/bin/sh\nclaude -p "from a script" | sed -n "3p;4p"\n' > "$H/job.sh"; chmod +x "$H/job.sh"
  arrive "$NEW" "$S" './job.sh' </dev/null
  st_eq "inside-script[$n]" "arg=<from a script>
$POOLED" "$OUT"

  # ---- fleet -----------------------------------------------------------------------
  arrive "$NEW" "$S" "fleet ls --json 'a b'" </dev/null
  st_eq "fleet-is-this-install[$n]" "FLEET-INSTALL
arg=<ls>
arg=<--json>
arg=<a b>:0" "$OUT:$RC"
  st_eq "clean-fleet-path[$n]" "$EPATH" "$(apath)"

  # ---- older release: exactly what it was -------------------------------------------
  for w in claude codex fleet; do
    arrive "$OLD" "$S" "$w -p hi" </dev/null
    st_eq "older-not-found[$w $n]" ":127" "$OUT:$RC"
    st_has "older-not-found-said[$w $n]" "$(cat "$WORK/err")" "not found"
  done
  # shellcheck disable=SC2016  # $PATH is the far side's
  arrive "$OLD" "$S" 'printf %s "$PATH"' </dev/null
  st_eq "older-path-untouched[$n]" "$EPATH" "$OUT"
  # shellcheck disable=SC2016
  arrive "$NEW" "$S" 'printf %s "$PATH"' </dev/null
  st_eq "path-leads-with-the-shims[$n]" "$NEW/bin/pool-shim:$EPATH" "$OUT"

  # ---- as typed: the head the entry gives the command changes nothing of the command's ----
  i=0
  # shellcheck disable=SC2016  # every $… below is the far side's
  for c in 'echo one; no-such-word-zz; exit 5' \
           'printf "%s %s\n" "$0" "$#"' \
           'cat <<EOF
here $((1+1))
EOF' \
           'X=1' \
           '# a comment first
echo after' \
           'echo first
echo second )' \
           'printf %s "${FLEET_ENTRY_SHIM-unset}"'; do
    i=$((i + 1))
    arrive "$OLD" "$S" "$c" </dev/null; was="$OUT:$RC:$(cat "$WORK/err")"
    arrive "$NEW" "$S" "$c" </dev/null
    st_eq "as-typed[$n #$i]" "$was" "$OUT:$RC:$(cat "$WORK/err")"
  done
  st_eq "command-sees-no-variable[$n]" "unset" "$OUT"
done

# ---- a startup file that leads PATH with ~/.local/bin ----------------------------------
# zsh reads ~/.zshenv for `zsh -c`, AFTER the entry exported PATH: the line a managed
# Mac's login usually has there put the plain programs ahead of the shims again —
# `claude` was found, and answered «Not logged in». Both shapes of that line.
zenv_one='case "$PATH" in "$HOME/.local/bin"|"$HOME/.local/bin":*) ;; *) export PATH="$HOME/.local/bin:$PATH";; esac  # managed tools take priority'
zenv_block='# >>> managed tool path >>>
typeset -U path  # zsh-ok: the fixture ~/.zshenv, which zsh alone reads — its special parameter is the point
path=("$HOME/.local/bin" "${path[@]}")
export PATH
# <<< managed tool path <<<'
SHIMS="$NEW/bin/pool-shim/claude
$NEW/bin/pool-shim/codex
$NEW/bin/pool-shim/fleet"
Z=$(command -v zsh 2>/dev/null) || Z=''
if [ -n "$Z" ] && [ -x "$Z" ]; then
  for f in one block; do
    case "$f" in one) printf '%s\n' "$zenv_one" ;; *) printf '%s\n' "$zenv_block" ;; esac > "$H/.zshenv"
    arrive "$NEW" "$Z" 'command -v claude; command -v codex; command -v fleet' </dev/null
    st_eq "zshenv-$f-words-are-the-shims" "$SHIMS" "$OUT"
    arrive "$NEW" "$Z" 'claude -p "a b"' </dev/null
    st_eq "zshenv-$f-claude-pooled" "AGENT=claude
arg=<-p>
arg=<a b>
$POOLED:0" "$OUT:$RC"
    st_has "zshenv-$f-minted" "$(calls)" "mint --provider claude --sid pool-"
    st_eq "zshenv-$f-agent-path-is-the-logins" "$H/.local/bin:$EPATH" "$(apath)"
    st_eq "zshenv-$f-agent-env" "" "$(cat "$WORK/agent.shimvar" 2>&1)"
    st_eq "zshenv-$f-stderr-untouched" "" "$(cat "$WORK/err")"
    arrive "$NEW" "$Z" 'codex exec x' </dev/null
    st_has "zshenv-$f-codex-pooled" "$OUT" "base= tok= cx=fcp1.SECRET"
    arrive "$NEW" "$Z" 'fleet ls' </dev/null
    st_eq "zshenv-$f-fleet" "FLEET-INSTALL
arg=<ls>" "$OUT"
    arrive "$NEW" "$Z" 'FLEET_SHELL_POOL=0 claude -p hi' </dev/null
    st_has "zshenv-$f-off-is-plain" "$OUT" "$PLAIN"
    st_eq "zshenv-$f-off-not-minted" "" "$(calls)"
    # shellcheck disable=SC2016  # $PATH is the far side's
    arrive "$NEW" "$Z" 'bash .claude/fleet/bin/fleet-open.sh --browser x; printf %s "$PATH"' </dev/null
    st_hasnt "zshenv-$f-road-no-shim" "$OUT" "pool-shim"
    # the older release under the same file: the plain programs, as it was
    arrive "$OLD" "$Z" 'command -v claude; printf %s "$PATH"' </dev/null
    st_eq "zshenv-$f-older-as-it-was" "$H/.local/bin/claude
$H/.local/bin:$EPATH" "$OUT"
  done
  rm -f "$H/.zshenv"
  # zsh still replaces itself with the command's last word: the same parent as before
  # shellcheck disable=SC2016  # $PPID is the far side's
  arrive "$OLD" "$Z" '/bin/sh -c "ps -o command= -p \$PPID"' </dev/null; was=$OUT
  # shellcheck disable=SC2016
  arrive "$NEW" "$Z" '/bin/sh -c "ps -o command= -p \$PPID"' </dev/null
  st_eq zsh-last-word-still-replaces-the-shell "${was%% *}" "${OUT%% *}"
  st_hasnt zsh-last-word-parent-is-not-a-shell "$OUT" "FLEET_ENTRY_SHIM"
else
  printf 'note startup: no zsh on this host — the ~/.zshenv legs are not run\n'
fi
# bash reads $BASH_ENV before `bash -c` (and before every bash script on the way)
B=$(command -v bash 2>/dev/null) || B=''
if [ -n "$B" ] && [ -x "$B" ]; then
  # shellcheck disable=SC2016  # the file's own words
  printf '%s\n' 'export PATH="$HOME/.local/bin:$PATH"' > "$WORK/benv"
  arrive "$NEW" "$B" 'command -v claude; command -v codex; command -v fleet' BASH_ENV="$WORK/benv" </dev/null
  st_eq bashenv-words-are-the-shims "$SHIMS" "$OUT"
  arrive "$NEW" "$B" 'claude -p hi' BASH_ENV="$WORK/benv" </dev/null
  st_has bashenv-claude-pooled "$OUT:$RC" "$POOLED:0"
  st_hasnt bashenv-agent-path "$(apath)" "pool-shim"
fi

# ---- the shell's argv: `-c <the command>` and nothing else, where nothing is to be added ----
mkdir -p "$WORK/argsh"
for s in zsh fish; do
  cat > "$WORK/argsh/$s" <<'SH'
#!/bin/sh
printf 'n=%s\n' "$#"; for a in "$@"; do printf '<%s>\n' "$a"; done
printf 'var=%s\npath=%s\n' "${FLEET_ENTRY_SHIM-unset}" "$PATH"
SH
  chmod +x "$WORK/argsh/$s"
done
# shellcheck disable=SC2016  # ${SHELL…} is the far side's
for c in 'bash .claude/fleet/bin/fleet-remote-view.sh attach --thin --view v-1 --resume' \
         'bash .claude/fleet/bin/fleet-show.sh --fetch 12' \
         "$NEW/bin/fleet ls" \
         "$WORK/libexec/sftp-server -e" \
         'cd && FLEET_NO_VIEW=1 exec "${SHELL:-/bin/sh}" -l'; do
  arrive "$NEW" "$WORK/argsh/zsh" "$c" </dev/null
  st_eq "argv-byte-for-byte[${c%% --*}]" "n=2
<-c>
<$c>
var=unset
path=$EPATH" "$OUT"
done
# a shell that does not read sh: the exported PATH alone, the command as it came
arrive "$NEW" "$WORK/argsh/fish" 'claude -p "a b"' </dev/null
st_eq argv-other-shell "n=2
<-c>
<claude -p \"a b\">
var=unset
path=$NEW/bin/pool-shim:$EPATH" "$OUT"
# a shell that does: one head on the command's own first line, the directory in a variable
arrive "$NEW" "$WORK/argsh/zsh" 'claude -p "a b"
echo second' </dev/null
st_eq argv-head-is-one-line "6:echo second>" "$(printf '%s\n' "$OUT" | wc -l | tr -d ' '):$(printf '%s\n' "$OUT" | sed -n '4p')"
st_has argv-head-then-the-command "$OUT" 'unset FLEET_ENTRY_SHIM; claude -p "a b"
echo second>'
st_hasnt argv-no-directory-in-the-string "$(printf '%s\n' "$OUT" | sed -n '3,4p')" "$NEW"
st_has argv-directory-in-a-variable "$OUT" "var=$NEW/bin/pool-shim"

S=/bin/sh
# ---- fleet: whatever else answers to the word runs -------------------------------
APATH="$EPATH:$WORK/other" arrive "$NEW" "$S" 'fleet ls' </dev/null
st_eq fleet-other-wins "OTHER-FLEET argv=ls" "$OUT"

# ---- the opt-outs ------------------------------------------------------------------
touch "$H/.fleet-pool-off"
arrive "$NEW" "$S" 'claude -p hi' </dev/null
st_eq off-file-plain-claude "AGENT=claude
arg=<-p>
arg=<hi>
$PLAIN::" "$OUT:$(calls):$(cat "$WORK/err")"
arrive "$NEW" "$S" 'codex exec x' </dev/null
st_eq off-file-plain-codex "AGENT=codex
arg=<exec>
arg=<x>
$PLAIN:" "$OUT:$(calls)"
arrive "$NEW" "$S" 'fleet ls' </dev/null
st_eq off-file-fleet-not-found ":127" "$OUT:$RC"
st_has off-file-fleet-said "$(cat "$WORK/err")" "fleet: command not found"
APATH="$EPATH:$WORK/other" arrive "$NEW" "$S" 'fleet ls' </dev/null
st_eq off-file-fleet-other-still-runs "OTHER-FLEET argv=ls" "$OUT"
rm -f "$H/.fleet-pool-off"
arrive "$NEW" "$S" 'FLEET_SHELL_POOL=0 claude -p hi' </dev/null
st_has off-env-in-command "$OUT:$(calls)" "$PLAIN:"
arrive "$NEW" "$S" 'claude -p hi' FLEET_SHELL_POOL=0 </dev/null
st_has off-env-of-connection "$OUT:$(calls)" "$PLAIN:"
arrive "$NEW" "$S" 'fleet ls' FLEET_SHELL_POOL=0 </dev/null
st_eq off-env-fleet-not-found ":127" "$OUT:$RC"

# ---- an environment already wired: a fleet session's, the runner's own rules -------
arrive "$NEW" "$S" 'claude -p hi' FLEET_CRED_SID=s-1 </dev/null
st_has session-cred-sid-claude "$OUT:$(calls)" "$PLAIN:"
arrive "$NEW" "$S" 'codex exec x' FLEET_CRED_SID=s-1 </dev/null
st_eq session-cred-sid-codex "AGENT=codex
arg=<exec>
arg=<x>
$PLAIN:" "$OUT:$(calls)"
arrive "$NEW" "$S" 'claude -p hi' ANTHROPIC_BASE_URL=http://127.0.0.1:1 CLAUDE_CODE_OAUTH_TOKEN=fcp1.OWN </dev/null
st_has session-wired-claude "$OUT:$(calls)" "base=http://127.0.0.1:1 tok=fcp1.OWN cx=:"

# ---- no recursion --------------------------------------------------------------------
mkdir -p "$WORK/bare"
for w in claude codex; do
  H="$WORK/bare" arrive "$NEW" "$S" "$w -p hi" FLEET_TOOL_DIRS="$WORK/none" </dev/null
  st_eq "recursion-none-anywhere[$w]" ":127" "$OUT:$RC"
  st_has "recursion-none-said[$w]" "$(cat "$WORK/err")" "no $w on PATH"
done
# the shim directory named twice, once through the `current` link: both skipped, both gone
APATH="$NEW/bin/pool-shim:$EPATH" arrive "$WORK/current" "$S" 'claude -p hi' </dev/null
st_has recursion-twice-on-path "$OUT" "AGENT=claude"
st_eq recursion-twice-clean-path "$EPATH" "$(apath)"

# ---- the other roads: as they were ---------------------------------------------------
H_Q=$(printf '%s' "$H" | sed "s/'/'\\\\''/g")
# shellcheck disable=SC2016  # ${SHELL…} is the far side's, word for word what fleet-thin.py / fleet-shell.py send
set -- \
  'bash .claude/fleet/bin/fleet-remote-view.sh attach --thin --view v-1 --resume --device ZGV2 --route entry --token 0' \
  'FLEET_KEYS_EXTRA=x FLEET_CLIENT_CAPS=show bash .claude/fleet/bin/fleet-remote-view.sh attach --thin --view v-1' \
  'bash .claude/fleet/bin/fleet-open.sh --browser http://127.0.0.1:1/' \
  'bash .claude/fleet/bin/fleet-show.sh --fetch 12' \
  'bash .claude/fleet/bin/fleet-direct-attach.sh ab12cd34' \
  "bash '$H_Q/.claude/fleet/bin/fleet-direct-attach.sh' ab12cd34 --print" \
  "$WORK/libexec/sftp-server" \
  "$WORK/libexec/sftp-server -e" \
  'cd && FLEET_NO_VIEW=1 exec "${SHELL:-/bin/sh}" -l'
for c in "$@"; do
  sh="$S"; case "$c" in *FLEET_NO_VIEW*) sh="$WORK/loginsh" ;; esac
  arrive "$OLD" "$sh" "$c" </dev/null; was="$OUT:$RC"
  arrive "$NEW" "$sh" "$c" </dev/null
  st_eq "road-as-before[${c%% --*}]" "$was" "$OUT:$RC"
  st_has "road-path-untouched[${c%% --*}]" "$OUT" "path=$EPATH "
  st_hasnt "road-no-shim[${c%% --*}]" "$OUT" "pool-shim"
done
# the runtime's own programs, called by the path the entry itself was named by
arrive "$NEW" "$S" "$NEW/bin/fleet ls" </dev/null
st_eq road-runtime-bin-by-path "$EPATH" "$(apath)"
# scp · rsync · git: a person's files, never an agent — the same but for the PATH entry
for c in 'scp -t /tmp/x' 'rsync --server -logDtpre.iLsfxC . /tmp/' "git-upload-pack 'a b.git'"; do
  printf 'bytes' > "$WORK/in"
  APATH="$WORK/tools:$EPATH" arrive "$OLD" "$S" "$c" < "$WORK/in"; was="$OUT:$RC"
  APATH="$WORK/tools:$EPATH" arrive "$NEW" "$S" "$c" < "$WORK/in"
  st_eq "road-as-before[${c%% *}]" "$was" "$OUT:$RC"
  st_has "road-ran[${c%% *}]" "$OUT:$RC" "stdin=<bytes>:4"
done

# ---- on a terminal the notice is said --------------------------------------------------
if command -v python3 >/dev/null 2>&1; then
  got=$(cd "$H" && env -i HOME="$H" PATH="$EPATH" SHELL="$S" FLEET_CONF_DIR="$WORK/conf" POOL_T="$WORK" \
          SSH_CONNECTION='192.0.2.9 5 192.0.2.1 22022' SSH_ORIGINAL_COMMAND='claude -p hi' \
          perl "$WORK/bounded.pl" 30 python3 "$WORK/ontty.py" /bin/bash "$NEW/bin/fleet-entry.sh" 2>/dev/null </dev/null; echo "rc=$?")
  st_has terminal-notice-said "$got" "共享订阅"
  st_has terminal-agent-ran "$got" "$POOLED"
  st_has terminal-status "$got" "rc=0"
fi

# ---- the log: exec, never the command's text ---------------------------------------------
log=$(cat "$WORK/conf/logs/entry.ndjson" 2>/dev/null)
st_has log-exec "$log" '"how":"exec"'
st_has log-sftp "$log" '"how":"sftp"'
st_hasnt log-no-command-text "$log" "two words"
st_hasnt log-no-word "$log" "claude"

# ---- cost: no process more than the older release's entry starts --------------------------
arrive_true() { arrive "$1" /bin/sh true </dev/null; }
if st_proc_exact arrive_true "$OLD"; then
  base=$ST_PROCS
  st_proc_budget "$base" 3 arrive_true "$NEW"
  case $? in
    0) st_ok "cost: the command road starts $ST_PROCS processes with the shims, $base without" ;;
    1) st_miss cost "the entry starts $ST_PROCS processes for a command with the shims on its road, $base without" ;;
    *) printf 'note cost: cannot tell on this host (read %s, the older release %s)\n' "$ST_PROCS" "$base" ;;
  esac
else
  printf 'note cost: no steady reading of the older release on this host\n'
fi
st_done
