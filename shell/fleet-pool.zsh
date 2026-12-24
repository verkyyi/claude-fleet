# fleet-pool.zsh — `claude` and `codex` typed at a managed login's shell run on the
# fleet's shared subscriptions (task KEA0): bin/fleet-pool-run.sh mints a session
# credential from this login's proxy, as a fleet session's launcher does.
# fleet-install-apply.sh's `pool` pass sources this from ~/.zshrc on a managed login
# (the `# >>> fleet-pool` block) and takes the block out again when released.
#   touch ~/.fleet-pool-off   — back to the plain programs (FLEET_SHELL_POOL=0: this shell only)
#   command claude …          — the plain program once
#
# `fleet` is here too: a managed login's shell has no `fleet` on its PATH (the
# client's ~/.local/bin/fleet is a person's own computer's), so the list that
# shows what this login runs — `fleet ls`, and `fleet open <key>` into one —
# was command not found right where those sessions are. The function runs this
# install's bin/fleet, and only when nothing else answers: a `fleet` already on
# PATH (a client installed here, a fleet session's own) is the one that runs,
# and with the pool switched off the word is what it was without this file.
() {
  local run=${1:h}/../bin/fleet-pool-run.sh cli=${1:h}/../bin/fleet
  [[ -f $run ]] || return 0
  eval "claude() { bash ${(q)run} claude \"\$@\"; }"
  eval "codex() { bash ${(q)run} codex \"\$@\"; }"
  [[ -x $cli ]] || return 0
  # the PATH's own `fleet` is looked up in a subshell that has dropped this
  # function; plain sh words only, so a tool that replays the shell's functions
  # in another shell still runs it
  eval "fleet() {
    if [ -n \"\$(unset -f fleet 2>/dev/null; command -v fleet 2>/dev/null)\" ] ||
       [ \"\${FLEET_SHELL_POOL:-1}\" = 0 ] || [ -e \"\${HOME:-/nonexistent}/.fleet-pool-off\" ]; then
      command fleet \"\$@\"
    else
      ${(q)cli} \"\$@\"
    fi
  }"
} "${(%):-%x}"
