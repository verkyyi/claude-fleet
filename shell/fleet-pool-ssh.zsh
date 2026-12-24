# fleet-pool-ssh.zsh — `claude` / `codex` / `fleet` given as an ssh COMMAND to a
# managed login whose connection lands on the machine's own sshd (port 22, no
# entry in front of it — a managed Mac reached over the tailnet) are what they
# are typed at the login's shell (BREAK-IT `cred-pool-ssh-zshenv`). An empty PATH
# is left empty.
#
# sshd runs a command as `$SHELL -c '<command>'`: a non-interactive zsh, which
# reads ~/.zshenv and nothing else — no ~/.zshrc, so none of shell/fleet-pool.zsh's
# functions. The words were the plain programs («Not logged in») or not found.
# On the entry port bin/fleet-entry.sh puts this install's bin/pool-shim first on
# the command's PATH; port 22 has no such script, so ~/.zshenv is the one place
# left. fleet-install-apply.sh's conf pass keeps ONE marked block at the END of
# ~/.zshenv (FLEET_POOL_SSH=1, a managed login; taken out again otherwise) that
# sources this file. The block itself leaves at once — no file is opened — in an
# interactive shell, with no SSH_CONNECTION, with no command string (a script, a
# shell reading stdin), and inside tmux; this file decides the rest.
#
# ~/.zshenv is read by EVERY zsh of the login. So: nothing is started (builtins
# and at most one stat and one path resolution, both only for an ssh command that
# gets this far), nothing is printed, nothing can fail the shell, and nothing is
# left behind but PATH — an anonymous function under `emulate -L zsh`, locals only.
#
# What it does, in order:
#   0. Nothing at all in a fleet session or what one started (TMUX,
#      FLEET_SESSION_WRAP, FLEET_CRED_SID, FLEET_WORKER_CRED, FLEET_SESSION), nor
#      in a session's own shell opened from the 看台 (FLEET_SESSION_SHELL_WIN — it
#      drops TMUX and has bin/session-shell's `claude` / `codex` first): their
#      PATH is their launcher's, in the order it gave.
#   1. A pool-shim directory already on PATH (the entry put it there, or this file
#      did in a parent shell — a command that runs `zsh -c` itself) is moved back
#      to the front, where the ~/.zshenv line above the block moved it from. PATH
#      already led by one ⇒ nothing. bin/fleet-pool-run.sh takes the directory off
#      PATH before the agent runs, so an agent and what it starts never get here.
#   2. Otherwise this is a command's first shell, and the directory goes first on
#      PATH only when ALL hold:
#        · not an agent the pool runner started (FLEET_POOL_SID);
#        · the pool is on (FLEET_SHELL_POOL≠0, no ~/.fleet-pool-off);
#        · the command is a person's — bin/fleet-entry.sh's `pool_road` rules on
#          the command string: not sftp, not the 看台 arriving as a command
#          (fleet-remote-view.sh), not the entry itself (a ForceCommand is run
#          by this same shell: bin/fleet-entry.sh then orders PATH for its own
#          road, and step 1 keeps that), not the fleet's own programs by path
#          (`.claude/fleet/bin/`, this release's own bin/ by its real path or its
#          `current` link), not the login shell the thin client asks for
#          (`FLEET_NO_VIEW=1 exec …`); and two more that only this road meets: a
#          `tmux` command (a terminal — its panes' shells read the login's rc,
#          and a server it starts would keep the directory on every pane's PATH)
#          and the fleet's own probe of the login's PATH (bin/fleet-deps-link.sh);
#        · this install has the shims (bin/pool-shim/claude).
# From there the word is bin/pool-shim → bin/fleet-pool-run.sh: its own rules (an
# environment already wired, a pod's bare agent, the mint), and the directory
# leaves PATH again for whatever it runs.
#
# zsh only, and the login's first shell only: bash and sh read no such file for a
# command, and a login shell inside the command (`zsh -lc`) reads ~/.zprofile
# after this.
() {
  emulate -L zsh
  local shim=${1:h:h}/bin/pool-shim cmd=${ZSH_EXECUTION_STRING-} rt i
  [[ -n ${PATH-} ]] || return 0
  (( ${+TMUX} + ${+FLEET_SESSION_WRAP} + ${+FLEET_CRED_SID} + ${+FLEET_WORKER_CRED} + ${+FLEET_SESSION} +
     ${+FLEET_SESSION_SHELL_WIN} )) && return 0
  i=${path[(i)*/bin/pool-shim]}
  if (( i <= $#path )); then
    (( i == 1 )) || path=("$path[i]" "${(@)path[1,i-1]}" "${(@)path[i+1,-1]}")
    return 0
  fi
  (( ${+FLEET_POOL_SID} )) && return 0
  [[ ${FLEET_SHELL_POOL-1} == 0 ]] && return 0
  case $cmd in
    (*/sftp-server|*/sftp-server\ *|internal-sftp|internal-sftp\ *|*fleet-remote-view.sh*|*/bin/fleet-entry.sh*) return 0 ;;
    (*.claude/fleet/bin/*|*'FLEET_NO_VIEW=1 exec '*|*__FLEET_PATH__=*) return 0 ;;
    (tmux|tmux\ *|*/tmux|*/tmux\ *) return 0 ;;
  esac
  [[ -e ${HOME:-/nonexistent}/.fleet-pool-off ]] && return 0
  [[ -x $shim/claude ]] || return 0
  rt=${1:h:h:A}
  [[ $cmd == *"$rt/bin/"* || $cmd == *"${rt:h}/current/bin/"* ]] && return 0
  path=("$shim" "${(@)path}")
  return 0
} "${(%):-%x}"
