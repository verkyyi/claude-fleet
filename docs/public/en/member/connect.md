# Connecting from a computer or phone

Sessions run on tokenman's devices, not on your computer or phone. Your computer and phone only open windows onto them: with the same account, whichever device you open it on, you see the same set of sessions. Every command you type in a terminal is on this page.

## On a computer (Mac or Linux)

**The first time**: paste the line your admin sent into the terminal and press Enter. An admin installing for themselves uses the hub's address followed by `/install`:

```sh
curl -fsSL https://hub.example.com/i/<invite-code> | sh     # member: the line in the invite
curl -fsSL https://hub.example.com/install | sh             # admin
```

When it is installed, tokenman opens and asks you to sign in once: a link or a QR code appears in the terminal; open it in a browser or scan it with your phone, sign in with WeChat, email or GitHub, and choose **Confirm**. `✓ 证书 · ✓ 已登记到入口` (certificate · registered with the hub) means you are connected.

**Every day after that**: in the terminal, type

```sh
fleet          # open it, back to where you left off
fleet quit     # close only the window on this computer; sessions keep working
```

On a Mac, iTerm2 is recommended: ⌘P opens the panel; in other terminals and on a phone use `F12` or `⌃] p`. tokenman takes that one key (in iTerm2, F12 stays the session's); everything else is in the panel.

### With the system's own ssh (an editor's remote, scp, rsync)

Once you have signed in, the system's own `ssh` reaches your machines too, under the name `fleet-<machine>` (the name in the panel's machine column). `scp`, `rsync` and an editor's remote development (VS Code, Zed, JetBrains) use the same name:

```sh
ssh fleet-<machine>                  # your own command line on that machine
scp report.pdf fleet-<machine>:~/    # copy a file
```

The route is chosen at the moment it connects, the way `fleet` chooses its own: at home, away, on another network, there is nothing to reconfigure; a sign-in about to run out is renewed first. A machine added later has its name after the next time you use `fleet` on this computer. If it says `证书续不了` (the sign-in can no longer be renewed from this computer), run `fleet login` once.

**If you keep your own ssh config** (it is not `~/.ssh/config`, or another tool needs it): `fleet ssh-config [machine]` prints the stanzas; paste them into your config. They need tokenman installed on this computer and one sign-in — the key and the route both come from it. One stanza per machine:

```
Host fleet-<machine>
  ProxyCommand python3 <install dir>/bin/fleet-connect.py --stdio <machine>
  User <your user name on that machine>
  IdentityFile ~/.ssh/fleet-cert
  CertificateFile ~/.ssh/fleet-cert-cert.pub
  IdentitiesOnly yes
  HostKeyAlias fleet-<machine>
  UserKnownHostsFile ~/.ssh/fleet-known-hosts ~/.ssh/known_hosts
  ServerAliveInterval 5
  ServerAliveCountMax 3
```

Take the paths and the user name from what `fleet ssh-config` prints; there is nothing to fill in by hand.

## What happens when you close your computer

| What you did | Sessions | When you come back |
|---|---|---|
| Closed the terminal window, shut the laptop, went offline | Keep working | Type `fleet`, everything is where you left it |
| Chose "Quit tokenman" in the panel, or typed `fleet quit` | Keep working (only the client on this computer quit) | Type `fleet` |
| Moved to another computer | Keep working | Install and sign in on the new computer (same account), type `fleet`: all your sessions are there |

One sign-in lasts 12 hours and this computer renews it by itself when it runs out; when it cannot, the client asks you to scan again.

## On a phone (iOS or Android)

On a phone, use **Termius** (on both iOS and Android) to connect to your own address; what you see is the same set of sessions as on your computer. It takes one setup, about 5 minutes:

1. Open the hub in a browser, sign in, and choose **Connect from a phone** in the navigation (the address is `https://<hub>/fleet/keys`, for example `https://hub.example.com/fleet/keys`).
2. Follow the page's six steps: install Termius → generate a key in Termius → paste the public key back on the page → add a host in Termius (address, port, username and key — each has a copy button on the page) → connect and trust the host key → once connected, press `F12` or `⌃] p` to open the panel.
3. Your address looks like `<name>.<the hub's domain>` (for example `alice.fleet.example.com`) and is written on the page; use the port the page shows too.

After that, on the phone:

- Open the panel: `F12` or `⌃] p` (Ctrl+], then p). Add `F12` to the extra-keys row above Termius's keyboard and one tap opens it.
- On a narrow screen the panel fills the screen; tap a row to switch to it.
- New phone, or lost it: revoke that key on the hub's **My connection** page and it can no longer connect, at once.
- A command line only, no panel: add an environment variable `LC_FLEET_ENTRY` with the value `shell` to that host in Termius, and connecting lands at your own command line on your home machine (from a computer: `ssh -p <port> -o SetEnv=LC_FLEET_ENTRY=shell <username>@<your address>`). Type `fleet` there for the panel.
- At your home machine's command line, `claude` and `codex` run on tokenman's shared subscriptions (the first line says so); `touch ~/.fleet-pool-off` to use your own account instead. The same holds when they are given as an ssh command (`ssh -p <port> <username>@<your address> 'claude -p "…"'`, a script, an editor's remote); there the first line is left out, so the output is the program's alone. To pick up one of your own sessions there: `codex fork <conversation id>` (a copy; the session itself is left alone) or `claude --resume <conversation id>`.
- Moved your home to another machine: with the address everyone shares (the page's first one), nothing changes — not even the host key. With the "Advanced: straight to this machine" way, that address follows your home: after a move it reaches the new machine, so the phone asks once to trust its host key — accept it only if it matches the fingerprint on the **Connect from your phone** page. If the two machines sit behind the same router, point the router's port forward at the new one; the page names its address on your home network.
- The phone says the host key changed and you don't know how to accept it: in Termius, Settings → Known Hosts → delete that address's entry → connect again, and tap Continue only if the fingerprint matches the **Connect from your phone** page; on a computer, `ssh-keygen -R '[address]:port'` then reconnect (`fleet` fetches the current key from the hub by itself). If it doesn't match, don't accept it — tell your admin.

## From your own AI agent (Claude Code, Codex, Gemini CLI, claude.ai)

Your everyday agent can see and run your tokenman sessions and scheduled tasks for you: ask it "what needs me in tokenman?", have it reply to a session, answer a session's question, stop one, start new ones on Claude or Codex, or set up a scheduled task ("every morning at 8, brief me on AI news on WeChat") — it runs in the cloud on your own machine, so it keeps running when your computer is off. It connects over MCP to `https://<hub>/mcp` as **you** — only your own sessions, only what you allowed — and you can cut it off at any time.

**Sign in with the browser (claude.ai, Claude Code, Gemini CLI):** add the address and approve once.

```sh
claude mcp add --transport http tokenman https://hub.example.com/mcp   # Claude Code; then /mcp → sign in
```

- WorkBuddy: add "Tokenman 云端定时任务" from the connectors, or a custom connector `https://tokenman.io/mcp` → scan with WeChat → Allow. A first WeChat sign-in opens a 7-day trial.
- claude.ai, Claude desktop or mobile: Settings → Connectors → Add custom connector → `https://hub.example.com/mcp` → sign in.
- Gemini CLI, in `~/.gemini/settings.json`: `"mcpServers": {"tokenman": {"httpUrl": "https://hub.example.com/mcp", "oauth": {"enabled": true}}}`.

The sign-in page shows what the agent asks for; untick anything you don't want and choose how long it may stay connected (30 days by default).

**Or a personal key (Codex, scripts, any agent):** in the console open **Me → Agents → Connect**, pick the agent and what it may do, and copy the snippet it gives you. The key is shown once; keep it in your environment, not in a file you share. For Codex, `~/.codex/config.toml`:

```toml
[mcp_servers.tokenman]
url = "https://hub.example.com/mcp"
bearer_token_env_var = "TOKENMAN_TOKEN"
```

**What it may do** — you choose per connection: see your sessions and tasks (always), message your sessions, start new sessions, stop and resume them, and answer permission prompts for you (an agent that answers prompts approves actions in your name). Every box starts ticked on the authorization page; untick what you do not want to give.

**Choosing the model:** when it starts a Claude session or sets up a scheduled task, it may name the model (`model`: `opus`, `sonnet` or `haiku` — whichever your hub allows); leave it out for the machine's default. For example, "start a session on sonnet that …".

**Cut it off:** **Me → Agents → Revoke**. Its next call is refused. Every connection shows when it was last used.
