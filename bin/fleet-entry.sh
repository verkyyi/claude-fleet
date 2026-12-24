#!/bin/bash
# fleet-entry.sh — the entry port's ForceCommand (issue #3071, EPIC #3067 C5,
# 共同约定 4): what a connection to `<name>.cf.example.com:22022` runs. It is a
# DISPATCH, not a limit — sshd runs it as the person's own login, with their
# shell, and a command goes on exactly as it would on port 22:
#
#   a command (SSH_ORIGINAL_COMMAND: `ssh … ls`, scp / rsync, a subsystem — sftp
#     arrives as the configured sftp-server's path, the thin client's attach and
#     uploads)                     ⇒ exec "$SHELL" -c "$SSH_ORIGINAL_COMMAND"
#     — a person's own command with this release's bin/pool-shim first on its
#     PATH, so `claude` / `codex` / `fleet` in it are what they are typed at the
#     login's shell (`pool_road` below; for a shell that reads sh the command
#     is headed by a few words that put it first again after ~/.zshenv ran)
#   no command, a terminal (SSH_TTY: a phone in Termius, plain `ssh -p 22022 …`)
#                                  ⇒ the 看台: `fleet-remote-view.sh attach --thin
#     --view <key>-<fp6> --resume [--want <last>] --device <b64> --route entry` —
#     the first screen is #3060's: the session you looked at last, else ⌘P's
#     panel on your most recently active session anywhere — a new one only
#     when you have none (task Q1A8, FLEET_VIEW_LAND); ⌃\ in the 看台 is the shell as always. A 看台 that cannot come
#     up (no fleet live here), or ends with any code but a leave (0 · 129 — a
#     crash, EPIC T651 C4), says so in one line and leaves you at the login
#     shell (FLEET_NO_VIEW=1: no 看台 started again there; `fleet` goes back).
#   no command, no terminal (`ssh -T`)
#                                  ⇒ the login shell
#   no command, a terminal, LC_FLEET_ENTRY=shell (task KEA0: Termius' host
#     environment, `ssh -o SetEnv=LC_FLEET_ENTRY=shell`; AcceptEnv LC_* carries it)
#                                  ⇒ the login shell, asked for — no 看台
#
# The view id is the KEY's, not the connection's: `<its name>-<6 hex of its
# fingerprint>`, so the same phone comes back to the same 看台 (`--resume`), and
# the last session it showed is kept in $FLEET_CONF_DIR/entry/<view>.cur for when
# that 看台 has gone (FLEET_VIEW_KEEP_SECS). Which key it was comes from
# ExposeAuthInfo ($SSH_USER_AUTH); its name from the entry's book
# ($FLEET_ENTRY_BOOK, root's 0644 state.json — the hub's label for it).
#
# The locale (issue #3196): the client's own LANG / LC_* win (the entry sshd's
# AcceptEnv); arriving with none — or a non-UTF-8 one — every path gets a UTF-8
# one before it is dispatched, or tmux takes the terminal for ASCII and the 看台
# draws Chinese as `_`. Port 22 gets the same from the system's AcceptEnv.
# What the client brought is kept FIRST (issue #3326, EPIC #3178): a filled-in
# locale is the door's, not the person's — `FLEET_CLIENT_LANG` = LC_ALL >
# LC_MESSAGES > LANG as they arrived, empty for none / C / POSIX (no language
# said: the hub's preference decides). The 看台 records it as its own `@view_lang`
# (exported, so a viewer older than `attach --thin --lang` still comes up), each
# client its own; entry.ndjson's `client_lang`.
#
# Each arrival is ONE line in $FLEET_CONF_DIR/logs/entry.ndjson — time, login,
# key fp, source, where it went (view · exec · sftp · shell), never the command's
# text. The door's own record (accepted / refused, by the listener's log) is the
# machine daemon's `<log>/entry.ndjson`, which also goes to the hub.
#
# On a person's pod (FLEET_USER_POD=1, the pod sshd's SetEnv) the login shell and a
# command also leave a PRESENCE record while they run — `presence` below — because
# the pod is put to sleep when its census sees nobody, and the census cannot see
# an ssh session's processes. The 看台 leaves none: it is a tmux client, counted
# already. Anywhere else nothing is started and nothing is written.
set -u
SH="${SHELL:-/bin/sh}"
[ -x "$SH" ] || SH=/bin/sh
CMD="${SSH_ORIGINAL_COMMAND-}"
C="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"
SRC="${SSH_CONNECTION%% *}"

# the client's own language, before entry_locale fills anything in
client_lang() {
  local v="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
  case "$v" in C|C.*|POSIX|POSIX.*|*[!A-Za-z0-9._@-]*) v='' ;; esac
  printf '%s' "$v"
}
FLEET_CLIENT_LANG="$(client_lang)"
export FLEET_CLIENT_LANG

# a UTF-8 locale unless the client brought one (LC_ALL > LC_CTYPE > LANG, as setlocale reads them)
entry_locale() {
  local eff u
  eff="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
  case "$eff" in *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) return 0 ;; esac
  u=en_US.UTF-8
  [ "$(uname -s 2>/dev/null)" = Linux ] && u=C.UTF-8
  export LANG="$u"
  [ -n "${LC_CTYPE:-}" ] && export LC_CTYPE="$u"
  [ -n "${LC_ALL:-}" ] && export LC_ALL="$u"
  return 0
}
entry_locale

# the key this connection logged in with: ExposeAuthInfo's file, `publickey <type> <b64>`
entry_fp() {
  local line
  [ -n "${SSH_USER_AUTH:-}" ] && [ -r "$SSH_USER_AUTH" ] || return 0
  line=$(awk '$1 == "publickey" { print $2 " " $3; exit }' "$SSH_USER_AUTH" 2>/dev/null)
  [ -n "$line" ] || return 0
  printf '%s\n' "$line" | ssh-keygen -l -f /dev/stdin 2>/dev/null | awk '{ print $2; exit }'
}
# through the cluster's door's jump (issue #4193) too: the key is the person's own
FP="$(entry_fp)"

entry_log() {   # <how>
  mkdir -p "$C/logs" 2>/dev/null || return 0
  printf '{"ts":%s,"login":"%s","fp":"%s","src":"%s","how":"%s","client_lang":"%s"}\n' \
    "$(date +%s)" "$(id -un 2>/dev/null)" "$FP" "$SRC" "$1" "$FLEET_CLIENT_LANG" >> "$C/logs/entry.ndjson" 2>/dev/null || :
}

# --- a person at a plain shell is somebody there (BREAK-IT pod-sleep-under-ssh-shell) --
# A person's pod is scaled to 0 when its census says nobody works there and nobody
# looks (fleet_control.py pod_people: the people's tmux clients). A login shell, or
# `ssh <pod> <command>`, is no tmux client, and it runs in the pod's sshd container:
# the census (the fleet container) shares the home and /tmp with it but not its
# processes or ptys — so a person working at a plain shell was nobody, and the pod
# went to sleep under them, the agent they had started with it.
#
# So these two roads leave a record on the shared home, one file a session:
#   $FLEET_CONF_DIR/shells/<start>-<pid>      one JSON line, 0600, written whole
#   {"v":1,"kind":"shell"|"command","pid":…,"start":…,"at":…,"active":…,"every":…,"tty":0|1}
# start · at · active are unix seconds: when the session began, when this line was
# written, and when the session was last ACTIVE — with a terminal the newer of
# the tty's atime (the session read the person's input) and its mtime (something
# wrote to it: an agent printing counts, an abandoned prompt goes stale); with no
# terminal, `at` itself (a command is active for as long as it runs). `every` is
# the keeper's own period, so the reader knows how old a live record may be.
#
# The keeper is one small process that outlives this script's exec:
#   · it watches the session's PID (the exec keeps it; a trap would not survive
#     the exec) — and on Linux that it is still the SAME process (its start tick
#     in /proc, so a recycled pid is not taken for it) and not a zombie;
#   · it is nobody's child (a double fork: the shell or command has no child it
#     did not start) and holds none of the session's descriptors — a held pipe
#     would keep `ssh host cmd` from returning after the command ended;
#   · the terminal's INT / QUIT / TSTP pass it by; a hangup only makes it look
#     again at once;
#   · it looks after 1, 2, 4 … seconds, then every FLEET_POD_SHELL_KEEP_SECS (60),
#     and writes first after the first second (`ssh pod true` writes nothing and
#     makes no directory), then once a period: a `stat`, a line, a rename;
#   · the session over, it takes its record away. Killed, it leaves a record that
#     goes stale — the reader ignores and collects those.
# Every failure is silent and none reaches the session: an unwritable directory
# is a keeper that ends. bin/fleet_control.py `pod_shells` is the reader.
PRESENCE_BORN=''; PRESENCE_STATE=''
presence_stat() {   # <pid> → PRESENCE_BORN (its start tick) · PRESENCE_STATE, from /proc; '' where there is none
  local line
  PRESENCE_BORN=''; PRESENCE_STATE=''
  [ -r "/proc/$1/stat" ] || return 0
  IFS= read -r line < "/proc/$1/stat" || return 0
  line="${line##*) }"                  # past `pid (comm) `: comm may hold spaces and brackets
  # shellcheck disable=SC2086  # the fields, split on purpose
  set -- $line
  PRESENCE_STATE="${1:-}"; PRESENCE_BORN="${20:-}"
}
presence_alive() {   # <pid> <start tick|''>
  kill -0 "$1" 2>/dev/null || return 1
  [ -n "$2" ] || return 0
  presence_stat "$1"
  [ -n "$PRESENCE_BORN" ] || return 0   # it answers the signal and /proc says nothing: alive
  [ "$PRESENCE_BORN" = "$2" ] && [ "$PRESENCE_STATE" != Z ]
}
presence_keep() {   # <kind> <session pid> <every> <tty|''> — the keeper itself
  local kind="$1" pid="$2" every="$3" tty="$4" dir="$C/shells" rec tmp t0 born now act a m
  local nap=1 wrote=0 hup=0 times
  trap '' INT QUIT TSTP TTIN TTOU PIPE
  trap 'hup=1' HUP
  umask 077
  t0=$(date +%s) || return 0
  case "$t0" in ''|*[!0-9]*) return 0 ;; esac
  rec="$dir/$t0-$pid"; tmp="$dir/.$t0-$pid.tmp"
  presence_stat "$pid"; born="$PRESENCE_BORN"
  act="$t0"
  while :; do
    sleep "$nap"
    presence_alive "$pid" "$born" || break
    now=$(date +%s)
    case "$now" in ''|*[!0-9]*) continue ;; esac
    if [ "$wrote" = 0 ] || [ $((now - wrote)) -ge "$every" ]; then
      if [ -z "$tty" ]; then
        act="$now"
      else
        # GNU stat FIRST: `stat -f` on GNU means "filesystem status"
        times=$(stat -c '%X %Y' "$tty" 2>/dev/null || stat -f '%a %m' "$tty" 2>/dev/null)
        a="${times%% *}"; m="${times##* }"
        case "$a$m" in
          ''|*[!0-9]*) ;;             # unreadable just now: what it last said stands
          *) [ "$a" -gt "$act" ] && act="$a"; [ "$m" -gt "$act" ] && act="$m" ;;
        esac
        [ "$act" -le "$now" ] || act="$now"
      fi
      [ "$wrote" != 0 ] || mkdir -p "$dir" 2>/dev/null || return 0
      if printf '{"v":1,"kind":"%s","pid":%s,"start":%s,"at":%s,"active":%s,"every":%s,"tty":%s}\n' \
           "$kind" "$pid" "$t0" "$now" "$act" "$every" "$([ -n "$tty" ] && echo 1 || echo 0)" > "$tmp" \
         && mv -f "$tmp" "$rec"; then
        wrote="$now"
      else
        rm -f "$tmp"
        [ "$wrote" != 0 ] || return 0   # nowhere to write: no keeper
      fi
    fi
    if [ "$hup" = 1 ]; then
      hup=0; nap=1                     # the line hung up: the session is ending — look again soon
    elif [ "$nap" -lt "$every" ]; then
      nap=$((nap * 2)); [ "$nap" -le "$every" ] || nap="$every"
    fi
  done
  rm -f "$rec" "$tmp"
}
presence() {   # <shell|command>, just before the hand-over: prints nothing, waits for nothing, never fails
  [ "${FLEET_USER_POD:-}" = 1 ] || return 0
  local every="${FLEET_POD_SHELL_KEEP_SECS:-60}" tty=''
  case "$every" in ''|*[!0-9]*) every=60 ;; esac
  [ "$every" -ge 1 ] 2>/dev/null && [ "$every" -le 3600 ] || every=60
  every=$((10#$every))                 # `060` is 60, and the record's number is JSON's
  [ -n "${SSH_TTY:-}" ] && [ -c "$SSH_TTY" ] && tty="$SSH_TTY"
  # $$ is the pid the shell / command is about to take over
  ( presence_keep "$1" "$$" "$every" "$tty" </dev/null >/dev/null 2>&1 & ) >/dev/null 2>&1
  return 0
}

# --- claude / codex / fleet in a command (BREAK-IT cred-pool-ssh-command) ----------
# At a managed login's own shell the three words work: ~/.zshrc sources
# shell/fleet-pool.zsh, whose functions run bin/fleet-pool-run.sh (the shared
# subscriptions) and bin/fleet. A command is run by a NON-interactive shell — no
# rc file, so no function, and sshd's own PATH, so not the programs' directory
# either: `ssh <login>@<node> 'claude -p hi'`, a script, an editor's remote all
# got `command not found`, for words that work after logging in.
#
# So a person's command gets this release's bin/pool-shim FIRST on its PATH: three
# small programs (claude · codex · fleet) that run bin/fleet-pool-run.sh under the
# word's name — the runner's own rules from there (the opt-outs ~/.fleet-pool-off
# and FLEET_SHELL_POOL=0, an environment already wired, a pod's bare agent), and
# it takes the directory off PATH again for whatever it runs. A PATH entry: the
# login's shell does not matter (sh, bash, zsh), and nothing is started here —
# one assignment. Only this road: no dotfile is written, and a login shell, a
# fleet session, cron, launchd and a local terminal never see it.
#
# Not every command is a person's. These run exactly as they did, PATH untouched:
#   · sftp, and the 看台 arriving as a command (the cases of the command road, below);
#   · the fleet's own programs called by path — `bash .claude/fleet/bin/<script>`,
#     as the thin client and a peer's link send them (fleet-open.sh, fleet-show.sh,
#     fleet-direct-attach.sh …), or this runtime's bin/ by the path the entry was
#     named with: they look up the agents themselves and may start a fleet;
#   · the login shell asked for as a command (the thin client's and `fleet shell`'s
#     `FLEET_NO_VIEW=1 exec "$SHELL" -l`): it reads the login's own rc.
# A release from before the shims (no bin/pool-shim beside this script), an entry
# named by a relative path, an empty PATH ⇒ nothing changes.
# A connection that lands on the machine's own sshd (port 22) never comes here:
# that road is shell/fleet-pool-ssh.zsh's (FLEET_POOL_SSH), whose rules for «not a
# person's command» are the case below — bin/fleet-pool-ssh-selftest.sh holds the
# two to one list.
#
# The exported PATH is not enough for a shell that reads a startup file before a
# command: zsh reads ~/.zshenv for `zsh -c` (bash: $BASH_ENV, and ~/.bashrc where
# it was built to under sshd), and a line there that leads PATH with ~/.local/bin
# — the usual one on a managed Mac — puts the plain programs ahead of the shims
# again: `claude` found, and «Not logged in». So for a shell that reads sh (by
# its name), the command is given one line's head, POOL_PRE, that puts the
# directory first again AFTER those files ran and takes its own variable back
# out of the environment: the command, and all it starts, never see
# FLEET_ENTRY_SHIM. The head is joined on the command's own first line (`; `),
# so a line number in the shell's own message is the command's, and it is a
# complete command of its own, so any command text follows it as it stood alone.
# The directory travels as a variable, never as text in the string. PATH already
# led by it (no such file) is left byte for byte. Any other shell (fish, csh …)
# gets the exported PATH alone, and its own startup files have the last word.
POOL_PRE=''
pool_road() {
  local d
  case "$CMD" in
    */sftp-server|*/sftp-server\ *|internal-sftp|internal-sftp\ *|*fleet-remote-view.sh*) return 0 ;;
    *.claude/fleet/bin/*|*"${0%/*}/"*|*'FLEET_NO_VIEW=1 exec '*) return 0 ;;
  esac
  case "$0" in /*) d="${0%/*}/pool-shim" ;; *) return 0 ;; esac
  [ -n "${PATH:-}" ] && [ -x "$d/claude" ] || return 0
  PATH="$d:$PATH"
  export PATH
  case "${SH##*/}" in
    sh|bash|zsh|dash|ksh|ash|mksh)
      export FLEET_ENTRY_SHIM="$d"
      # shellcheck disable=SC2016  # the command's shell expands it, not this one
      POOL_PRE='case "$PATH" in ""|"$FLEET_ENTRY_SHIM"|"$FLEET_ENTRY_SHIM":*) ;; *) PATH="$FLEET_ENTRY_SHIM:$PATH"; export PATH ;; esac; unset FLEET_ENTRY_SHIM; ' ;;
  esac
}

login_shell() {
  entry_log "${1:-shell}"
  presence shell
  cd "$HOME" 2>/dev/null || :
  exec -a "-${SH##*/}" "$SH"
}

# --- a command: exactly what port 22 does --------------------------------------
if [ -n "$CMD" ]; then
  case "$CMD" in
    */sftp-server|*/sftp-server\ *|internal-sftp|internal-sftp\ *)
      entry_log sftp
      presence command
      # internal-sftp is sshd's own and cannot run under a ForceCommand: the real server
      case "$CMD" in internal-sftp*)
        for s in /usr/libexec/sftp-server /usr/lib/openssh/sftp-server /usr/libexec/openssh/sftp-server \
                 /usr/lib/ssh/sftp-server; do
          [ -x "$s" ] && exec "$s"
        done
        echo "fleet-entry: no sftp-server on this machine" >&2; exit 1 ;;
      esac ;;
    # the 看台 arriving as a command (the thin client's and a peer's `attach --thin`):
    # a tmux client, which the census counts already — no record, or it counts twice
    *fleet-remote-view.sh*) entry_log exec ;;
    *) entry_log exec; presence command ;;
  esac
  pool_road
  exec "$SH" -c "$POOL_PRE$CMD"
fi

# --- no command, no terminal: the login shell ------------------------------------
[ -n "${SSH_TTY:-}" ] && [ -t 0 ] && [ -t 1 ] || login_shell shell

# --- no command, a terminal, the person asked for the shell (task KEA0) ------------
if [ "${LC_FLEET_ENTRY:-}" = shell ]; then
  unset LC_FLEET_ENTRY
  export FLEET_NO_VIEW=1
  login_shell shell-asked
fi

# --- no command, a terminal: the 看台 --------------------------------------------
VIEWER="${FLEET_ENTRY_VIEW:-$HOME/.claude/fleet/bin/fleet-remote-view.sh}"
[ -f "$VIEWER" ] || { echo "fleet-entry: 这台机器上没有你的 fleet（${VIEWER}）— 留在命令行" >&2; login_shell shell-nofleet; }
command -v tmux >/dev/null 2>&1 || PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
export PATH

# view id · device: one python3, no key text anywhere but the fingerprint
ENTRY_PY='
import base64, hashlib, json, re, sys
fp, book, login, src, host = sys.argv[1:6]
name = ""
try:
    ent = (json.load(open(book)).get("logins") or {}).get(login) or {}
    name = str((ent.get("names") or {}).get(fp) or "")
except Exception:
    pass
slug = re.sub(r"[^A-Za-z0-9]+", "-", name).strip("-")[:16].strip("-") or "key"
tail = hashlib.sha256(fp.encode()).hexdigest()[:6] if fp else "000000"
dev = {"device": name or ("key " + fp[7:15] if fp.startswith("SHA256:") else "entry"), "os": "",
       "terminal": "ssh", "via": "entry", "host": host, "caps": ["link"], "src": src}
print("e-%s-%s %s" % (slug, tail, base64.b64encode(json.dumps(dev, ensure_ascii=False, sort_keys=True).encode()).decode()))
'
OUT=$(python3 -c "$ENTRY_PY" "$FP" "${FLEET_ENTRY_BOOK:-}" "$(id -un 2>/dev/null)" "$SRC" "$(hostname -s 2>/dev/null)" 2>/dev/null)
VIEW=${OUT%% *}; DEV=${OUT#* }
case "${VIEW:-}" in ''|*[!A-Za-z0-9-]*) VIEW=e-key-000000 ;; esac
case "${DEV:-}" in ''|*[!A-Za-z0-9+/=]*) DEV=$(printf '{"via":"entry"}' | base64 | tr -d '\n') ;; esac

ROW="$C/remote-views/$VIEW"
LAST="$C/entry/$VIEW.cur"
cur_of_row() { awk -F '\t' 'NR == 1 { for (i = 6; i <= NF; i++) if (index($i, "cur=") == 1) { print substr($i, 5); exit } }' "$ROW" 2>/dev/null; }
remember() {
  local c
  c=$(cur_of_row)
  case "$c" in ''|*[!A-Za-z0-9@/:._-]*) return 0 ;; esac
  mkdir -p "$C/entry" 2>/dev/null && printf '%s\n' "$c" > "$LAST.$$" && mv -f "$LAST.$$" "$LAST" 2>/dev/null || :
}
remember                               # the row still kept from last time
WANT=$(head -n 1 "$LAST" 2>/dev/null)
case "$WANT" in *[!A-Za-z0-9@/:._-]*) WANT='' ;; esac
TOKEN=$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')

entry_log view
# the door's welcome (issue #3329, L4): printed only as you come in, in the language
# this connection will draw in (the person's choice, else what the client brought,
# else Chinese — fleet-ui-lang.sh); the 看台 covers it the moment it attaches
UILANG="$(dirname "$0")/fleet-ui-lang.sh"
if [ -f "$UILANG" ]; then
  HELLO=$(FLEET_CONF_DIR="$C" FLEET_VIEW_LANG="$FLEET_CLIENT_LANG" sh "$UILANG" t door_welcome 2>/dev/null)
  [ -z "$HELLO" ] || printf 'fleet · %s · %s\r\n%s\r\n' "$(hostname -s 2>/dev/null)" "$(id -un 2>/dev/null)" "$HELLO"
fi
trap ':' HUP                           # the attach's own HUP rule runs; we still remember
cd "$HOME" 2>/dev/null || :
bash "$VIEWER" attach --thin --view "$VIEW" --resume ${WANT:+--want "$WANT"} \
  --device "$DEV" --route entry --token "${TOKEN:-0}"
rc=$?
remember
# 0 / 129 are a leave (detach, ⌘Q, the line's own hangup): the connection ends. Any
# other code (EPIC T651 C4) is a 看台 that broke — the person lands in the login
# shell with one line saying why and how back, never a closed connection; the
# shell gets FLEET_NO_VIEW=1 so fleet-login.zsh does not start the 看台 again.
case "$rc" in
  0|129) exit 0 ;;
esac
case "$rc" in 1|2|3) KEY=entry_view_none_fmt; HOW=shell-noview ;; *) KEY=entry_view_crash_fmt; HOW=shell-viewcrash ;; esac
SAY=''
[ -f "$UILANG" ] && SAY=$(FLEET_CONF_DIR="$C" FLEET_VIEW_LANG="$FLEET_CLIENT_LANG" sh "$UILANG" t "$KEY" "$rc" "$(hostname -s 2>/dev/null)" 2>/dev/null)
[ -n "$SAY" ] || SAY="看台退出（${rc}）— 留在命令行。输入 fleet 回看台"
printf '\033[?1049l\033[?1000l\033[?1002l\033[?1003l\033[?1006l\r\nfleet-entry: %s\r\n' "$SAY" >&2
export FLEET_NO_VIEW=1
login_shell "$HOW"
