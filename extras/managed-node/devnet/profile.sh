# shellcheck shell=sh
# fleet: machine-wide dev settings for every login (claude-fleet#3348).
# Sourced by /etc/zsh/zshenv, /etc/bash.bashrc and login shells. The values live
# in /etc/fleet-devnet.env, which fleet-node-linux.py writes at each start from
# the pod's settings (render.py --cn-mirrors / --github-proxy); a value the login
# already has wins, and the login's own ~/.zshrc runs after this.
if [ -r /etc/fleet-devnet.env ] && [ -z "${FLEET_DEVNET_LOADED:-}" ]; then
  while IFS='=' read -r _fd_k _fd_v; do
    case "$_fd_k" in ''|'#'*|[0-9]*|*[!A-Za-z0-9_]*) continue ;; esac
    eval "[ -n \"\${$_fd_k:-}\" ] || export $_fd_k=\"\$_fd_v\""
  done < /etc/fleet-devnet.env
  unset _fd_k _fd_v
  export FLEET_DEVNET_LOADED=1
fi
# `codex` on a person's own pod outside any session (bin/fleet-codex-bare.sh):
# a pod whose FLEET_POD_BARE_AGENTS names codex, or a Codex-only one (cn-codex),
# puts the release's bin/pod-agent first, so plain `codex` and a script's
# `codex exec` get a pass from the hub, not OpenAI's sign-in screen. A fleet
# session's own launcher puts the release's Codex back in front.
case ",${FLEET_POD_BARE_AGENTS:-},:${FLEET_EXEC_REGION:-}" in
  *,codex,*|,,:cn-codex)
    _fd_s=/var/lib/fleet-runtime/current/bin/pod-agent
    if [ -x "$_fd_s/codex" ]; then
      case ":$PATH:" in *":$_fd_s:"*) ;; *) PATH="$_fd_s:$PATH"; export PATH ;; esac
    fi
    unset _fd_s ;;
esac
# The playwright MCP server's browser (BREAK-IT pod-browser-cannot-start). Its
# default is the Chrome channel — a system package under /opt/google, which a
# login here cannot install, and whose sandbox needs a privilege a pod does not
# have. `chromium` is Playwright's own build: downloaded into the login's home,
# started with no sandbox on Linux and headless when there is no DISPLAY. Only
# this image sets it — a Mac login's server is untouched — and a value the login
# already has wins.
[ -n "${PLAYWRIGHT_MCP_BROWSER:-}" ] || export PLAYWRIGHT_MCP_BROWSER=chromium
# fnm reads a repo's .nvmrc on cd — interactive shells only, and not for a login
# that brought its own nvm (its ~/.zshrc puts nvm's node first anyway).
case "$-" in
  *i*)
    if command -v fnm >/dev/null 2>&1 && [ ! -s "$HOME/.nvm/nvm.sh" ] && [ -z "${FNM_MULTISHELL_PATH:-}" ]; then
      if [ -n "${ZSH_VERSION:-}" ]; then eval "$(fnm env --use-on-cd --shell zsh 2>/dev/null)"
      elif [ -n "${BASH_VERSION:-}" ]; then eval "$(fnm env --use-on-cd --shell bash 2>/dev/null)"
      fi
    fi ;;
esac
