# Setting up a remote host

This guide sets up ymux on a Mac so that it shows and drives the goals of a `ymuxd` running on a Coder workspace, next to its own. It assumes the Mac can reach the workspace with `coder ssh`, and that you have access to the private `yixunx/ymux` repository. How it works: docs/ymuxd.md and docs/architecture.md, "Remote hosts".

What you need on the Mac: the GitHub CLI (`gh`, logged in with access to the repository) and the Coder CLI (`coder`, logged in to your deployment). What you need on the workspace: Linux x86_64, and the agent CLIs you want ymuxd to run (Claude Code, Codex), logged in there.

## 1. Install ymux

```sh
gh auth status                                   # logged in, with access to yixunx/ymux
mkdir -p ~/Downloads/ymux-release && cd ~/Downloads/ymux-release
gh release download --repo yixunx/ymux --pattern 'ymux-macos-arm64.zip' --pattern SHA256SUMS
shasum -a 256 -c --ignore-missing SHA256SUMS     # ymux-macos-arm64.zip: OK
ditto -x -k ymux-macos-arm64.zip .
xcrun stapler validate ymux.app && spctl --assess --type execute ymux.app
mv ymux.app /Applications/
open /Applications/ymux.app
```

Without a tag, `gh release download` takes the latest release. Use a release that has remote terminals (step 6c) or later. Since #310 this ZIP is ymux without phone access (no Settings → Phone, nothing listening; docs/development.md, "Builds without phone access"). For a Mac that pairs with the iPhone app, use `ymux-full-macos-arm64.zip` in the three lines that name the ZIP. Both unpack to `ymux.app` and replace each other in place, keeping the data. ymux runs on Apple Silicon with macOS 14 or later. To update later, quit ymux and repeat with the new release.

## 2. Check the connection to the workspace

```sh
coder list                                       # the workspace's name
coder ssh <workspace> -- uname -sm               # Linux x86_64
```

If `coder ssh` asks you to log in, run `coder login <your Coder URL>` first. ymux runs the connect command in a login shell, so `coder` from Homebrew is found even when ymux was opened from Finder.

## 3. Log in to the agent CLIs on the workspace

ymuxd starts Claude Code and Codex on the workspace with its own logins there. Do this once in a terminal on the workspace (`coder ssh <workspace>`): run `claude` and finish its login, and `codex login` for Codex. ymux never copies the Mac's logins.

## 4. Put the proxy and gateway settings in the login profile

For a script trigger requesting a variable in `env`, set it in the workspace environment inherited by the process that starts `ymuxd`. The running server and its supervisor keep that environment. Restart them from the updated workspace to pick up changes. The script runner reads requested names directly from the server process, independently of agent shell setup. The Mac does not forward values.

ymuxd gives agents the login shell's environment (`$SHELL -ilc env`), as the Mac app does. A variable an agent needs, such as a proxy or a company gateway, goes in the workspace's login profile, not only in an interactive shell's rc file: `~/.profile`, or `~/.bash_profile` / `~/.zprofile` for that shell. For example:

```sh
# ~/.profile on the workspace
export HTTPS_PROXY=http://proxy.example.com:3128
export HTTP_PROXY=$HTTPS_PROXY
export NO_PROXY=localhost,127.0.0.1
export ANTHROPIC_BASE_URL=https://gateway.example.com   # only if your company uses one
```

Check it with `coder ssh <workspace> -- 'bash -lc env' | grep -i proxy`. A change applies to agents started after ymuxd restarts: `coder ssh <workspace> -- '~/.local/bin/ymuxd' stop` (it starts again when the Mac reconnects).

## 5. Add the host in ymux

ymux → Settings → Remote Hosts → **Add Remote Host…**:

- **Name**: what the sidebar shows, for example `Work Coder`.
- **Connect command**: `coder ssh <workspace> -- '~/.local/bin/ymuxd' connect`, with your workspace's name. Keep the quotes around `~/.local/bin/ymuxd`: without them the Mac's shell would turn `~` into the Mac's home folder. The editor warns about an unquoted one.

Save. The host's row shows "Connecting…", then an error until ymuxd is installed; that's expected.

## 6. Install ymuxd

In the host's row, click **Install or Update ymuxd**. It downloads this app version's `ymuxd-linux-x86_64` with `gh` (so step 1's login is needed), checks it against the release's `SHA256SUMS`, copies it to `~/.local/bin/ymuxd` on the workspace over the connect command's SSH, checks it again there, and starts it. The log under the button says what it did. Later, when the app and the host's versions differ, the row offers **Update ymuxd**. Updating restarts ymuxd, which ends its agents' running turns, so do it when they're idle.


### Keep the host’s agent CLIs up to date

Both **Update ymuxd** (also **Install or Update ymuxd**) and `scripts/deploy-ymuxd.sh` run the executable `${XDG_CONFIG_HOME:-$HOME/.config}/ymux/update-agents` on the host **after renaming the new ymuxd into place, before starting or restarting it**. They call the new binary's `ymuxd update-agents` command, which shows the hook's stdout and stderr in the install log. The hook has a **10-minute timeout**; on failure or timeout the log gives its status and last ten output lines, and ymuxd installation/startup continues. The App's result summary reports an agent update failure. A missing or non-executable hook leaves agent CLIs unchanged and logs the hook path plus `--version` at the Codex, Claude Code and Pi paths in ymuxd's saved settings (or its normal discovery paths).

The hook runs even if ymuxd's version has not changed. The App asks for confirmation when that host has running agent turns, because updating CLI files may affect those turns. Afterwards it refreshes that host's model capabilities, as **Settings → Models → Refresh capabilities** does; a same-version ymuxd stays running. The deploy script preserves its existing `--restart` behavior; wait for agents to be idle before deploying. A failed model refresh is reported separately in the App log.

Create the hook on the host, make it executable (`chmod 755 "${XDG_CONFIG_HOME:-$HOME/.config}/ymux/update-agents"`), and adapt the following example to its installation paths and update policy. **Set PATH in the hook itself**: it runs through the connect command's runner, which does not necessarily start a login shell. ymux does not choose package managers, update commands, npm policy or credentials for you.

```sh
#!/bin/sh
set -eu
# This runner need not start a login shell. Choose this host's Node/npm explicitly.
export PATH="$HOME/.local/bin:/opt/nodejs/bin:/usr/local/bin:/usr/bin:/bin"
# Keep Claude in the persistent home too, rather than updating an image-owned copy.
npm install --global --prefix "$HOME/.local" @openai/codex @anthropic-ai/claude-code
# Keep the existing Pi wrapper and npm's configured min-release-age (e.g. 4).
# Do not use `pi update`: it overrides that age and contacts pi.dev.
npm install --global --prefix "$HOME/.local/share/pi-agent" @earendil-works/pi-coding-agent
"$HOME/.local/bin/codex" --version
"$HOME/.local/bin/claude" --version
"$HOME/.local/bin/pi" --version
```

### Refresh the host's model catalog

After adding a model to a host's CLI configuration (for example `~/.pi/agent/models.json`), use **Settings → Models → Refresh capabilities** on the Mac. It refreshes the Mac first, then all connected hosts whose ymuxd supports model refresh, in parallel. The button stays on **Loading…** until those requests finish or time out. Results name each host, including offline hosts, older ymuxd versions that need updating, and failures; one host's failure does not stop the others.

To refresh just one host, use **Settings → Remote Hosts → Refresh models** in its row. This only reloads the host's models: it does not copy ymuxd, run `update-agents`, restart the daemon, or ask for confirmation. Enable the desired model and effort in **Settings → Models** as well: a host offers a Pi choice only when its own catalog contains it and the Mac enables it. Host-only Pi models appear with the host's name and start disabled.

A running agent keeps the model list it received when it started. Refreshing the catalog makes the new choices available to agents started afterwards; start a new agent to give it the refreshed list. If a model comes from an environment variable, ymuxd must already have that variable in its environment; refresh does not reload a running daemon's environment.

## 7. Add the startup line to your dotfiles

ymuxd starts whenever the Mac connects. For agents to carry on after the workspace restarts while the Mac isn't connected, start it when the workspace starts. In the host's row, **Copy Startup Line** copies:

```sh
[ -x "$HOME/.local/bin/ymuxd" ] && ("$HOME/.local/bin/ymuxd" ensure-running >/dev/null 2>&1 &)
```

Add it to your dotfiles' install script (Coder runs it each time the workspace starts). If you don't use dotfiles, the template's startup script works too, or, as a last resort, `~/.profile` (which runs only when someone logs in).

## 8. Check that it works

1. The **Remote Hosts** button appears at the top right of the sidebar, a gray cloud while every host is connected; click it to see "Connected · ymux <version> on <host>" for each host. Its goals show in the same sections as your local ones, with a small cloud on their icon (hover it for the host's name). They start at the bottom of each section; drag them (or Move Up/Down) anywhere among your local goals. The order is kept on this Mac only. Its row in Settings shows `ymuxd <version> on <host>`.
2. On the workspace, `coder ssh <workspace> -- '~/.local/bin/ymuxd' status` says it's running and how many goals and agents it holds.
3. **New goal** (⌘N) → choose the host in the host chip above the title (⇧Tab from the title, then ←/→) → create a small goal ("Say hello and stop"). The goal shows in the sidebar with the cloud mark and its lead posts in the discussion.
4. Open the goal's agent panel (the inspector): the lead's terminal attaches and shows the agent. Type in it, and switch to another goal and back: it attaches again. A done goal's terminal stays detached until you press Attach or reopen the goal.
5. Reply in the goal's discussion; the lead answers. Paste an image into a reply: it shows in the discussion after it's sent.
6. ⇧⌘J goes through things that need you on both hosts; ⌘P finds the remote goal.
7. Quit and reopen ymux: the host's goals show at once from the cache, then reconnect. Quitting doesn't stop the host's agents: the quit question counts and interrupts only this Mac's sessions, and the host's turns keep running while the Mac is away (#328).

## When something is wrong

- **Offline, with a reason**: the host's goals stay in the sidebar from the last copy this Mac saved, with a crossed-out cloud on their icons. The sidebar's Remote Hosts button turns orange (an exclamation mark while some hosts are offline, a crossed-out cloud while all are), and its popover and the host's row in Settings show the connect command's last error output (for example `coder` not logged in, the workspace stopped, `ymuxd: No such file`) and when this Mac last had the host's goals. **Retry** reconnects at once; otherwise ymux retries with backoff up to a minute, and the host counts as offline while it retries.
- **The workspace stopped** (autostop): start it (`coder start <workspace>`). ymux reconnects; commands made while it was offline show as "Waiting to send" and are sent once.
- **Codex asks you to approve every command**: Codex runs commands in a bubblewrap sandbox, which needs unprivileged user namespaces. Where it can't start (as in the local Coder simulation), every command falls back to asking for approval, so an unattended Codex lead stops at each one. Check on the workspace with `bwrap --ro-bind / / /bin/true`. If that fails, ask whoever maintains the workspace template whether user namespaces can be enabled, or use Claude leads on that workspace.
- **Agents don't start**: the agent's last outcome says why. Usually a CLI isn't logged in on the workspace (step 3) or a proxy variable is missing from the login profile (step 4).
- **ymuxd's log**: `~/.local/share/ymux/ymuxd.log` on the workspace (`coder ssh <workspace> -- tail -100 .local/share/ymux/ymuxd.log`).
- **"Update ymuxd on … to see its agents' terminals"**: the host runs an older ymuxd; use **Update ymuxd** in Settings.
