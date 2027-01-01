# ymuxd: ymux on a Linux server

`ymuxd` is ymux's host without the Mac app, for a Linux server such as a Coder workspace. It runs a Coordinator whose agents live on pseudo-terminals (`PTYTerminalBackend`), runs the maintenance loop, and serves the host API (docs/host-api.md) on an owner-only Unix socket. The Mac's ymux reaches it over SSH, the way VS Code Remote does:

```sh
coder ssh <workspace> -- '~/.local/bin/ymuxd' connect     # or: ssh <server> '~/.local/bin/ymuxd' connect
```

`connect` bridges its stdin and stdout to the socket, starting the server first if it isn't running, so nothing has to be set up on the server beyond the binary. The plan this is part of is `023_remote_host_client.html` (step 6a).

## Antigravity on this host

Install the official CLI (agy 1.6.4 or later) under `~/.local/bin/agy` for the account that runs ymuxd. Sign in there yourself and check `agy models` in that account. The server never transfers login material. **Refresh capabilities** on the Mac and choose the models or efforts in **Settings → Models → Antigravity**. Entries labeled with the host name are enabled for that host alone.

The first writable session merges ymux hooks and MCP tools into this host's `~/.gemini/config` with a one-time backup of existing files. The project's trust and outside-workspace file access apply only to the TUI process. Use another provider for read-only work. To answer an approval or clear a draft, open the remote terminal from the Mac.

The single static `ymuxd-linux-x86_64` asset includes the Swift helper. Its `SHA256SUMS` entry covers both. No separate upload, installer or interpreter is required. The session launches `mcp`, `hook` and `agy-status` as short-lived or persistent subprocesses of the same executable. These modes require both a private loopback binding and the managed TUI as the direct parent process. A nested `agy` command can run independently without reporting status or connecting to the parent session's tools.

## Commands

| Command | What it does |
|---|---|
| `ymuxd serve` | Runs the server in the foreground. The supervisor starts it in a session of its own, with output appended to `ymuxd.log`. |
| `ymuxd supervise` | Runs `serve` as its child and starts it again when it ends by itself ("Supervisor" below). `connect` and `ensure-running` start it in a session of its own. |
| `ymuxd connect` | Bridges stdin and stdout to the host API, starting the server (through the supervisor) if needed. Ends when either side closes. |
| `ymuxd ensure-running` | Starts the server unless it's running; for startup hooks. Safe to run any number of times. |
| `ymuxd status` | Whether it's running, its host name, version and goal count, its supervisor and last heartbeat. Exits 0 after a successful host handshake, 3 if the socket is unavailable (including when only the supervisor is running), or 1 if the host fails to answer. Never starts it. |
| `ymuxd stop` | Sends SIGTERM to the supervisor and the server and waits for both to finish (below). Nothing restarts them. |
| `ymuxd update-agents` | Runs the optional agent CLI hook without starting the server; exit 0 on success, 3 if absent, 1 on failure, 124 on timeout. |
| `ymuxd version` | The version and commit it was built from. |

## Data directory

`$YMUXD_DATA`, else `$XDG_DATA_HOME/ymux`, else `~/.local/share/ymux`, owner-only (0700):

| Path | |
|---|---|
| `ymuxd.sock` | The host API socket, mode 0600. Each connection's peer must be the same user (`SO_PEERCRED`). A program that one of ymuxd's agents started may only read there (docs/host-api.md, "Caller"). |
| `ymuxd.lock`, `ymuxd.pid` | One server per data directory: `serve` holds an exclusive `flock` for its lifetime. |
| `ymuxd-supervisor.lock` | One supervisor per data directory: `supervise` holds an `fcntl` write lock, which also tells other commands its PID. |
| `ymuxd.heartbeat` | The time and uptime, rewritten every minute while the server runs; removed by a clean stop. |
| `ymuxd.log` | The log of the server, its supervisor, and the `connect`, `ensure-running` and `stop` commands that start, wake or stop them, with a record of any crash ("Crash records"). |
| `state/` | The Coordinator's data directory, as `~/Library/Application Support/ymux` is the Mac app's. |
| `projects/` | The server's projects folder, with `0_meta` (the home project) created on the first start. |

The host name in `hello` is the machine's, or `$YMUXD_HOST_NAME`.

## What's different from the Mac

- **Its own projects.** The catalog is the server's `projects/` folder (or another folder chosen in its settings), so `ymux_list_projects` lists only the server's projects.
- **The Mac's models.** The models come from the server's own CLIs (its catalog), but which of them new work may use and the default follow the connected Mac's Settings → Models, which it sends on each connection and change (`settings.setModels`, #273; docs/host-api.md, "Workspace (v2)"). A model only the server's CLIs have stays on. An older ymuxd ignores them until it's updated.
- **The Mac's terminal appearance** (#337). Claude Code's **Auto (match terminal)** theme follows the connected Mac's resolved terminal background, including running agents nobody is viewing and new Claude processes. `terminal.setAppearance` (feature `terminal.appearance`) lets the headless PTY answer background queries and report changes itself, without modifying global Claude configuration or restarting agents. The most recent Mac connection or theme change wins host-wide; it remains until another update or a ymuxd restart. An old Mac supplies nothing and keeps the previous behavior; a new Mac checks the feature and sends nothing to an old ymuxd. Codex's TUI still reads its colors at startup. See docs/host-api.md, "Terminal appearance (v2)".
- **A node preamble.** Every agent's instructions end with a `<ymux_node>` block (`ServerNode.preamble`, `Coordinator.nodePreamble`): it runs on this server, not the owner's Mac; Mac paths in its global instructions (`/Users/...`, `$OBSIDIAN_ROOT`) don't exist here; the project files are the server's own copy and may be older than the Mac's; the goal discussion and completion evidence are the only reliable record.
- **Moving goals** (#307, docs/goal-handover.md). ymuxd can send or receive a goal and its checkouts. When receiving, it reuses a matching clone, clones a missing repository from origin with its own credentials, or falls back to a full bundle. `YMUX_MOVE_HOME` isolates the move home for tests such as `ymux-probe --goal-move`.
- **Local tasks** (#313, docs/local-tasks.md). A goal's lead here can ask the owner's Mac to do one step this server can't (`ymux_request_local_task`; `Coordinator.offersLocalTasks`, feature `goal.localTasks`). The request waits on the goal until the user approves it on the Mac, where a local background goal does it; the result comes back to the lead's inbox as evidence from the Mac. The node preamble mentions the tool to leads.
- **Allowing a denied call** (#477). The request's buttons are on the Mac, and ymuxd sends the user's message itself (docs/architecture.md, "Allowing a denied call"). It records denials only while the Mac that connected last has the buttons; with an older Mac app the lead makes an ordinary request, and the user answers in the agent's terminal.
- **Agents can't act as the user.** A program that an agent started may read the host API but gets `forbidden` for every command (docs/host-api.md, "Caller"). This doesn't apply when ymuxd is its container's first process, so start it with `connect` or `ensure-running`, or run the container with an init.
- **Folder trust (decision A).** Claude Code and Codex each stop at a "trust this folder?" prompt the first time they run in a folder, and on a server nobody is there to answer. Right before ymuxd starts an agent (a Claude terminal, a Codex `thread/start` or `thread/resume`), it marks the folder trusted: `projects["<folder>"].hasTrustDialogAccepted = true` in `~/.claude.json`, or `[projects."<folder>"] trust_level = "trusted"` in `$CODEX_HOME/config.toml` (default `~/.codex`). Only on the server (`Coordinator.trustsManagedFolders`, which the Mac app never sets), only for folders ymux created (under the projects folder) or registered (a project's code workspace), keyed by the folder's real path as the CLI's `getcwd` reports it. The rest of each file is kept; an unreadable `~/.claude.json` is left alone and the error shown.
- **[Chat UI](architecture.md#chat-ui)**. To show a remote Claude Code, Codex or Pi conversation in the Mac’s agent panel without a terminal, choose **••• → Switch to Chat UI**. New ones follow the Mac's **Settings → Models**. The CLIs run with this server's login and settings, as in a terminal. Changes to the conversation go to the Mac as they come, without the parts it already has. An older ymuxd keeps its agents in their terminals.
- **Guided review** runs here: a lead's `ymux_review_diff` and `ymux_save_review_guide` read the server's checkouts with the server's git (`/usr/bin/git`, else the first `git` on `PATH`), and the guides and their pictures are stored in `state/`. The Mac's review pages read them through the host API (docs/host-api.md, "Review (v2)"); syntax highlighting is done on the Mac.
- **Claude's transport** listens with `LoopbackHTTPServer` (POSIX sockets) instead of Network.framework; it behaves the same (docs/architecture.md). Codex terminal attachments (`TerminalRelay`) listen with `LoopbackWebSocketServer` (POSIX sockets), with the Mac's behavior; the embedded Codex terminal's script runs under `/bin/sh` there instead of `zsh -f` (`CodexHost.scriptShell`), since a Coder workspace may have no zsh.

## Repository folders for goal moves

Repository folders tell this host where to look for Git clones when receiving a goal. New and resumed Antigravity sessions also add them to the workspace and shell sandbox (`--add-dir` and `trustedWorkspaces`). This expands access without limiting agents to those folders. With an empty list, Antigravity adds only `$GIT_ROOT` if set. It skips missing directories and `/`.

Ask a goal manager or lead on this host to inspect or change the list. `ymux_list_repository_folders` returns `folders`, `source`, `git_root` and `effective_agy_folders`. On request, `ymux_set_repository_folders` can add or remove individual entries with `add` and `remove`, replace the list with `folders`, or restore defaults with `folders: []`. Use absolute paths or paths beginning with `~/`. Added folders must exist, and removed entries can already be gone. The tool writes the file atomically and applies the change without restarting ymuxd.

To configure it manually, create `${XDG_CONFIG_HOME:-$HOME/.config}/ymux/repository-folders.json` as a JSON array of absolute paths or paths starting with `~/`:

```json
["/mnt/git", "~/git"]
```

Restart ymuxd to reload manual edits. For goal moves with no file or an empty list, ymuxd searches the login shell's exported `GIT_ROOT` first, then its standard home folders. A nonempty list replaces that default search and is searched in order. The first folder is where ymuxd puts new origin clones. The Move dialog shows the selected clone or the searched folders and how it will get the code. See [Moving a goal between hosts](goal-handover.md#repository-folders-and-bundles).

## Codex client identity

New remote Codex threads use the Codex default identity. To use `ymux` or a custom client name, create `${XDG_CONFIG_HOME:-$HOME/.config}/ymux/codex-client-identity.json` on the host, using a JSON string:

```json
"example-client"
```

Use 1–64 ASCII letters, digits, periods, underscores or hyphens. The internal names `codex-backend`, `codex_app_server_daemon` and `codex-tui` are reserved. Remove the file to restore the Codex default. With agents idle, run `ymuxd stop`, then let the Mac reconnect or run `ymuxd ensure-running`. This reloads the host setting and starts a fresh Codex app-server. Resumed threads retain their stored originator. Each host sets its own identity, independently of the Mac's Advanced settings.

## Agents' environment

ymuxd starts agents with the login shell's environment, as the Mac app does: Claude, Pi and Antigravity terminals and the Codex host get what `$SHELL -ilc env` prints (`ShellEnvironment.load`, read once per connection), with Antigravity connection variables removed. Terminal launches also exclude shell-only and Claude session variables. So variables an agent needs on the server, such as a company gateway's `ANTHROPIC_BASE_URL` or an API-key helper's settings, go in the login profile (`~/.profile`, or `~/.bash_profile` / `~/.zprofile` for that shell), not only in an interactive shell's rc file. A change takes effect for agents started after ymuxd restarts.

## From the Mac

Settings → Remote Hosts in the Mac app adds a host: a name and its connect command, `coder ssh <workspace> -- '~/.local/bin/ymuxd' connect` for a Coder workspace (any command whose stdin and stdout speak the host API works). The app runs it in a login shell (so `coder` from Homebrew is found), and that shell would expand an unquoted `~` to the Mac's home before `coder` passes it on, so the server's path is quoted; the editor warns about an unquoted one. The app keeps one connection to each and shows its goals in the sidebar's sections with the local ones, a cloud on their icons (docs/architecture.md, "Remote hosts"). There, **Install or Update ymuxd** copies this app version's ymuxd to `~/.local/bin/ymuxd` over the connect command's SSH (`YmuxdInstaller`): the release's `ymuxd-linux-x86_64`, fetched with `gh` (the repository is private), checked against the release's `SHA256SUMS` and again on the host, then started, or restarted when a different version is running. It shows the startup line afterwards. When the host's `hello` reports another version than the app's, the row offers the update. `YMUX_YMUXD_BINARY=<file>` makes the button install that file instead (a build not yet released).

The Mac's goal manager can create goals on a connected host too, when asked: `ymux_list_hosts` lists the hosts with their projects and models, `ymux_create_host_goal` creates the goal as New goal does with that host chosen, and `ymux_read_host_goals` reads the host's goals (#282; docs/architecture.md, "Remote hosts").

Update ymuxd in **Settings → Remote Hosts** to open these links. File links in a remote goal's description, discussion or current requests fetch a fresh read-only copy on each click. Documents open in their default Mac app and other files appear in Finder. Vault links use Obsidian and the synced Mac vault. If the host is offline, the path points to a folder, or the file is unavailable, the Mac shows the host and the path with **Copy path** and **Open in VS Code**. See [the host API](host-api.md#reads-v1).

### Open a remote checkout in VS Code

Install Visual Studio Code and the [Remote - SSH extension](https://code.visualstudio.com/docs/remote/ssh) on the Mac. For a Coder workspace, run `coder config-ssh` once on the Mac. Use **Open in VS Code** on a remote goal's worktree artifact, at the top of its guided review, or beside a reviewed file or change. The file actions open the working file at the displayed line.

In **Settings → Remote Hosts → Edit…**, leave **VS Code remote** blank to use the SSH target from the connect command or the `coder.<workspace>` alias for Coder. An explicit Coder owner uses `coder.<owner>--<workspace>`. If your Coder or SSH setup uses another alias, such as `<workspace>.coder`, or your host needs custom connection flags, enter the SSH alias VS Code uses. The field also accepts a full `vscode://` URL template containing `{path}` once, for example `vscode://vscode-remote/ssh-remote+my-alias{path}`. The preview below the field uses a sample checkout path.

The [Coder Remote extension's `/open` link](https://github.com/coder/vscode-coder#open) takes a workspace owner and name, and accepts a folder. Use an SSH alias if you want the same setting to open review files at a line.

## Stopping and starting

On SIGTERM, SIGINT or SIGHUP, ymuxd does what the Mac app does when it quits, without the questions (`Coordinator.shutdownForServer`): it stops listening and the maintenance loop, interrupts running Codex turns and their subagents (3 seconds for all of them), records the quit, saves, stops every terminal (SIGHUP and SIGTERM to its process group, SIGKILL after 2 seconds) and waits up to 5 seconds for them, then stops its Codex host itself (below), saves again and exits. The next start restores and resumes its agents through the existing recovery. As with the Mac app, a restart ends running agent turns, so upgrade when they're idle.

### Supervisor

`ymuxd connect` and `ensure-running` don't start `serve` themselves: they start `ymuxd supervise` in a session of its own, which starts `serve` as its child, also in a session of its own, and waits for it (`ServerSupervisor`, #429). When `serve` ends, the supervisor logs how: its exit status, or the signal that ended it.

```
2026-12-04T22:36:46Z ymuxd[8545] supervisor: serve (pid 8546) was killed by signal 9 (SIGKILL) after 3 h 7 min; restarting in 1.0 s
```

A server ended by a signal it can't catch (SIGKILL) writes nothing itself, so this line is the only record; one ended by a crash writes a crash record first ("Crash records" below). The supervisor then starts it again, so goals keep running while no Mac is connected:

- **Back-off.** It waits 1 second before the first restart and doubles the wait for each quick failure in a row (a run shorter than 10 minutes), up to 5 minutes. After 10 quick failures in a row it gives up and exits; the next `connect` or `ensure-running` starts a new supervisor. A run of 10 minutes or more starts the count again. `YMUXD_RESTART_DELAY`, `YMUXD_RESTART_MAX_DELAY`, `YMUXD_STABLE_RUN` (seconds) and `YMUXD_RESTART_LIMIT` change these, for tests.
- **What isn't restarted.** A server that stopped cleanly (exit status 0, after SIGTERM, SIGINT or SIGHUP to the server alone, such as a workspace shutdown or a `kill <pid>`): the supervisor exits too. A server that found another one holding the data directory's lock (status 3). Any server after the supervisor got SIGTERM, SIGINT or SIGHUP: it passes SIGTERM on to the server, waits for it to finish saving, and exits without restarting. `ymuxd stop` uses this.
- **Waking it.** A `connect` or `ensure-running` that finds no server while the supervisor is waiting sends it SIGUSR1, which ends the wait, and logs that it did.
- **One of each.** `serve` still holds its `flock`, so there's never a second server; a server that can't take the lock retries for a second (a probe or an exiting server) and then exits with status 3. A second `supervise` finds the first one's lock, wakes it and exits.
- **Updates.** The supervisor restarts the file it was started from (`/proc/self/exe`), so a crash after an update renamed a new `ymuxd` into place starts the version that was running; `stop && ensure-running` (what Install or Update ymuxd and `deploy-ymuxd.sh --restart` run) starts the new one under a new supervisor.
- **Without a supervisor.** `ymuxd serve` run by hand, a server started by an older ymuxd, or one whose supervisor was killed, runs unsupervised until its next restart: `status` says so, and its "serving" line says "not supervised". `YMUXD_NO_SUPERVISOR=1` makes `connect` and `ensure-running` start `serve` directly, as before.

The log also says who started or stopped what: `connect: serve isn't running; started a supervisor (pid N)`, `ensure-running: serve isn't running; asked the supervisor (pid N) to start it now`, and `stop: pid N (bash) asked to stop serve (pid N) and its supervisor (pid N)`. Every way `serve` ends is logged with its reason: `signal 15 (SIGTERM): stopping` … `stopped`, `not starting: ymuxd is already running`, `can't start: …`, and a line for an `exit()` from anywhere else. While it runs, `serve` rewrites `ymuxd.heartbeat` every minute and logs `alive: up …` every hour, so the last heartbeat bounds when a server that left nothing ended. The heartbeat runs on the main actor: a stale file while the process is alive means the server is stuck.

### Local time and recovery

A Linux host may know its time zone through Swift Foundation even when the matching system zoneinfo file is missing or unreadable. Older builds could crash while formatting the next retry after a failed check (#543). Linux now uses Swift date format styles for local dates and ISO 8601. An invalid retry or skipped-run timestamp is logged at startup by ID and omitted from the warning. A due schedule with an invalid recurrence is disabled with an error in `state/maintenance.log` and remains available to edit.

To recover from this crash, pause reconnects, run `ymuxd stop`, and back up the data directory including `state/` and all SQLite sidecars. Install a fixed build and run `ymuxd stop && ymuxd ensure-running && ymuxd status` with the new executable. Keep the checks, goal rows and logs. The count in `status` includes open goals and up to 20 recent completed goals.

### Crash records

`serve` and `supervise` catch the signals a crash raises (SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE, SIGABRT) and write a record to `ymuxd.log` before the signal ends the process as it would have: the supervisor still logs `was killed by signal 11 (SIGSEGV)`, and a core is still dumped where the system keeps cores (#429). The handler is C (`Sources/CYmuxdCrashLog`) and uses only async-signal-safe calls: `write(2)` to stderr, which is the log, and reads of `/proc/self/maps` and `/proc/self/task/<tid>/comm`; it allocates nothing and takes no lock. Its startup line is `crash log: on (build id …)`. A record looks like this (from a test build's `swift-overflow` crash on arm64, the timestamps cut):

```
ymuxd[2265] crash: SIGSEGV (signal 11), si_code 2 (SEGV_ACCERR, no permission for this access), fault address 0xffff82801fc0
ymuxd[2265] crash: thread 2270 "DispatchWorker", ymuxd issue429-segv (harness), binary /root/ymuxd build-id b89264d854859fe407b6f785802f94eb37215864 loaded at bias 0x0
ymuxd[2265] crash: registers: pc 0x129cd5c sp 0xffff82802030 fp 0xffff82802040 lr 0x7cdca8
ymuxd[2265] crash: where: STACK OVERFLOW: the address is 64 bytes below this thread's stack 0xffff82802000-0xffff83003000 rw-p (8196 KiB), in its guard 0xffff82800000-0xffff82802000 ---p; sp is 112 bytes above the address
ymuxd[2265] crash: backtrace (return addresses; symbolize the hex after "+" with the unstripped binary, see docs/ymuxd.md):
ymuxd[2265] crash:   #0 0x000000000129cd5c ymuxd+0x129cd5c (pc)
ymuxd[2265] crash:   #1 0x00000000007cdca8 ymuxd+0x7cdca8 (lr)
ymuxd[2265] crash:   #2 0x00000000007cdcb4 ymuxd+0x7cdcb4
…
ymuxd[2265] crash:   ... 131016 frames not shown ...
…
ymuxd[2265] crash:   #131113 0x0000000001ef308c ymuxd+0x1ef308c
ymuxd[2265] crash:   (131114 frames)
ymuxd[2265] crash: end of record; SIGSEGV goes on to end the process
```

- **Signal and address.** The signal, its `si_code` (for SIGSEGV, `SEGV_MAPERR` is an address nothing is mapped at, `SEGV_ACCERR` one the access isn't allowed to, such as a guard page or read-only memory), and the fault address. A signal that was sent (`SI_USER`, `SI_TKILL`) names the sender's pid instead; it has no fault address.
- **Thread.** Its id, `(main)` for the main thread, and its name as `/proc` has it (`DispatchWorker` for libdispatch's).
- **Where.** For a fault: `STACK OVERFLOW` when the address is in the inaccessible guard page(s) right below the faulting thread's stack (the readable mapping that holds its `sp`), or, for the main thread, in the unmapped gap below `[stack]` that the kernel couldn't grow it into; otherwise `not a stack overflow`, with what's at the address (no mapping, `near null` for a small address, or the mapping and its permissions, and whether that's another thread's stack guard). The check compares the address with the memory map read in the handler, so it needs nothing recorded per thread beforehand.
- **Backtrace.** The pc, then (arm64) `lr` when it isn't already the first saved return address (a leaf function, or one stopped in its prologue, as in an overflow), then the return addresses along the frame-pointer chain, which stays inside the thread's stack mapping. Swift and the static SDK's libraries keep frame pointers; a frame of a function that omits them (some of musl's) or a tail call is missing. The first 64 frames and the last 32 are written; a deep recursion's middle is counted. Each address is followed by `<module>+<address to symbolize>`, which for the static binary (not position-independent) is the address itself.

**Alternate stacks on every thread.** A thread whose stack overflowed can't run a handler on that stack: the kernel can't push the signal frame and ends the process silently. So each thread gets an alternate signal stack (64 KiB, with a guard page) that the handler runs on: the main thread when the handler is installed, every other thread when it starts. `ymuxd` links with `--wrap=pthread_create` on Linux (`Package.swift`), so every `pthread_create` in the binary goes through `__wrap_pthread_create`, which starts the thread in a function that sets up its alternate stack and frees it at thread exit (a `pthread_key` destructor). In the static release build that is every thread: libdispatch's workers (which run Swift concurrency's jobs), Foundation's `Thread`s and musl's own. In a glibc build that links Foundation and libdispatch dynamically (`scripts/linux-test.sh`), threads those libraries create get none, and an overflow on one ends the process without a record.

**Two crashes at once.** The first thread to crash writes its record; another one that crashes meanwhile waits up to 5 seconds for the first to end the process. A crash inside the handler (it shouldn't happen: it reads only memory it checked is mapped) ends the process with the signal, the record cut short.

**Symbolizing a record.** Release binaries are stripped, so the record holds addresses only. `scripts/build-ymuxd-linux.sh` keeps the unstripped binary of every build it makes ("Build" below): `dist/ymuxd-linux-x86_64.debug` for the last one, and `dist/ymuxd-debug/<build id>.debug` for the newest 10, on the Mac that built the release. The record's `build-id` names the file: `dist/ymuxd-debug/<that id>.debug`. If it isn't there (an older build, or one made elsewhere), any unstripped binary whose `readelf -n` `Build ID` is the record's will do; builds of ymuxd 0.293.0 and earlier were stripped while linking and have none. The build's own image `ymux-static-sdk:6.4.2-jammy` has `llvm-symbolizer` and `swift demangle` (on the Mac, `brew install llvm` gives `llvm-symbolizer`, and `xcrun swift-demangle` demangles). From the checkout:

```sh
pid=2265                                       # the crashed serve's pid, from the record's lines
id=b89264d854859fe407b6f785802f94eb37215864    # the record's build-id
grep "ymuxd\[$pid\] crash:   #" ymuxd.log | grep -oE 'ymuxd\+0x[0-9a-f]+' | cut -d+ -f2 > /tmp/addresses
docker run --rm -v "$PWD/dist/ymuxd-debug:/d:ro" -v /tmp/addresses:/a:ro ymux-static-sdk:6.4.2-jammy sh -c \
  "llvm-symbolizer --obj=/d/$id.debug --functions=linkage --no-inlines < /a | swift demangle --simplified"
```

A return address points just past its call, so its line number can be the next line; the function is right. On arm64 the `lr` frame can name the same function as the pc when that function had already called something.

**Cores.** `YMUXD_CORE_DIR=<absolute path>` (in the environment of `connect` or `ensure-running`, which the supervisor and `serve` inherit) raises the core size limit to its hard limit and makes the handler change to that directory just before the core is dumped. That only matters when the kernel's `core_pattern` names a file relative to the working directory (such as `core` or `core.%p`); a `core_pattern` that pipes to a program (`|/usr/share/apport/apport …`, `systemd-coredump`) or names an absolute path decides where the core goes, and the startup line says `YMUXD_CORE_DIR has no effect here`. `core_pattern` is the host kernel's setting, which a container can't change.

**Tests.** `YMUXD_TEST_CRASH=<kind>` makes `serve` crash `YMUXD_TEST_CRASH_DELAY` seconds (0.5) after it starts serving, for the tests (`CrashLogTests`): `wild`, `null`, `bus`, `raise`, `main-overflow`, `pthread-overflow`, `dispatch-overflow`, `swift-overflow`, `swift-trap`. Nothing sets it otherwise.

### Signals at shutdown

At a workspace stop, the Codex host may exit before ymuxd interrupts the turn, and the goal resumes after restart. At its own shutdown (`ymuxd stop`, or a SIGTERM to ymuxd alone) ymuxd interrupts turns, saves, stops terminals and then stops the host (`Coordinator.shutdownForServer`, `CodexHost.stop`: SIGTERM, then SIGHUP and SIGKILL if it doesn't stop).

## Build

```sh
scripts/build-ymuxd-linux.sh     # → dist/ymuxd-linux-x86_64
```

A static Linux x86_64 binary (about 74 MB, stripped) that runs on any x86_64 Linux. musl gives every thread except the main one a 128 KiB stack unless the binary asks for more, which ymuxd's dispatch and Swift concurrency threads can overflow: the server then dies of SIGSEGV with nothing in its log, the likely cause of #429; the `ymuxd` target links with `-z stack-size=8388608` on Linux (`Package.swift`), which sets musl's default to 8 MiB, glibc's. Check a built binary with `readelf -lW dist/ymuxd-linux-x86_64`: its `GNU_STACK` size should be `0x800000`. Docker runs the Swift toolchain image for this Mac's architecture (`swift:6.4.2-jammy`) with the Swift static Linux SDK (musl), so nothing is installed on the Mac (`scripts/linux/static/Dockerfile`, image `ymux-static-sdk:<version>`). The checkout is copied into the `ymuxd-static-build` Docker volume, where the build gets:

- the SQLite amalgamation, which the static SDK doesn't have: `sqlite-amalgamation-3540100.zip` from sqlite.org, pinned by its SHA-256 in the script and cached in the volume. `YMUX_VENDORED_SQLITE=1` makes `Package.swift` build `CSQLite` from it (`Vendor/sqlite`, gitignored) instead of the system library.
- this checkout's `VERSION` and commit in `Sources/ymuxd/BuildInfo.swift` (a `+changes` suffix for uncommitted changes).

It's linked with its symbols and stripped afterwards with `llvm-objcopy --strip-all`, which keeps the code, its addresses and the GNU build ID (stripping while linking, as builds of 0.293.0 and earlier did, gives the same code another build ID). The script keeps the unstripped binary, about 200 MB, for symbolizing crash records ("Crash records" above):

- `dist/ymuxd-linux-x86_64.debug`: the last build's.
- `dist/ymuxd-debug/<build id>.debug`: one per build, a hard link to the first where the file system allows, so no second copy; the newest 10 by modification time stay (`YMUXD_DEBUG_KEEP=<n>` keeps another number), about 2 GB.

The script checks that the stripped binary has the `.debug`'s build ID and prints it. Only `dist/ymuxd-linux-x86_64` is a release asset; the `.debug` files stay on the Mac.

The first build takes a few minutes; later ones reuse the volume's build directory. `swift build --product ymuxd` builds it for macOS too, which the tests and local checks use.

Each ymux release carries this binary as `ymuxd-linux-x86_64`, with its line in the release's `SHA256SUMS`: `scripts/release.sh` builds it before anything else, checks it reports the release's version and commit (running `ymuxd version` in a `linux/amd64` container), and verifies the uploaded copy before publishing (docs/development.md, "Publish a release").

## Deploy

```sh
scripts/deploy-ymuxd.sh <ssh-target>                        # ssh
YMUXD_SSH="coder ssh" scripts/deploy-ymuxd.sh <workspace>   # Coder
```

`YMUXD_BINARY` can instead be a release's binary, checked against that release's `SHA256SUMS`:

```sh
gh release download v0.9.0 --repo yixunx/ymux --dir /tmp/ymuxd-v0.9.0 --pattern ymuxd-linux-x86_64 --pattern SHA256SUMS
(cd /tmp/ymuxd-v0.9.0 && shasum -a 256 -c --ignore-missing SHA256SUMS)
YMUXD_BINARY=/tmp/ymuxd-v0.9.0/ymuxd-linux-x86_64 scripts/deploy-ymuxd.sh <ssh-target>
```

It checks the target is Linux x86_64, streams the binary to `~/.local/bin/ymuxd.new`, checks its SHA-256, renames it into place (a running ymuxd keeps the file it started from) and starts ymuxd if it isn't running. `--restart` always stops any old supervisor and server before starting the new version. The script prints the final status and fails if it cannot confirm the running version or a requested restart left the wrong version running. It then prints the startup hook and offers to add it to the target's `~/.profile` (`--install-hook` adds it without asking).

From the Mac app, `YmuxdInstaller` (YmuxMac) does the same for a remote host: the words of its connect command before `ymuxd connect` are the runner (`coder ssh ws --`, `ssh box`), every command goes through `/bin/zsh -lc "<runner> '<command>'"` (a login shell, so Homebrew's `coder` and `ssh` are found when ymux was opened from Finder), and the binary is the release's `ymuxd-linux-x86_64` for the app's version, checked against its `SHA256SUMS` before anything is copied, or a local file (`YMUX_YMUXD_BINARY`, for tests and pre-release checks). It always installs at `~/.local/bin/ymuxd`, and checks that a release binary reports the release's version before the rename. Only a server already reporting the installed version is left running. Otherwise the installer runs `stop && ensure-running` after the rename, even if the initial status showed no server. A supervisor can outlive a crashed server or start during the copy (#543). This restart ends any active turns. A final `status` must confirm the live server reports the installed version before the installer reports success. The app downloads release assets with `gh release download` (the user's own GitHub login, since the repository is private; `RemoteHostsSettings.ghDownload`); `YmuxdInstaller`'s default `URLSession` download is for public URLs and tests.

### Agent CLI update hook (#346)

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

### Startup hook

`ymuxd connect` starts the server whenever the Mac connects, so a hook is needed only for agents to carry on after the machine restarts while the Mac isn't connected. A Coder workspace like the one in #260 may have no systemd user bus and may stop after hours without activity, with no autostart, so the hook goes where the workspace runs things when it starts:

```sh
[ -x "$HOME/.local/bin/ymuxd" ] && ("$HOME/.local/bin/ymuxd" ensure-running >/dev/null 2>&1 &)
```

in order of preference: the dotfiles install script (Coder runs it at each start), the template's startup script, or failing those a login shell's `~/.profile` (which runs only when someone logs in). A process started there survives the SSH session ending, as `nohup` does (#260).

## Local Coder sim

`scripts/coder-sim/` runs a real Coder server in Docker with a workspace shaped like such a Coder workspace (#260), to test ymuxd end to end from the Mac.

| | Real workspace (#260) | Sim |
|---|---|---|
| Machine | x86_64 Ubuntu 22.04 | x86_64 Ubuntu 22.04.5 under emulation (`--platform linux/amd64`) |
| Home | persistent ext4 | a Docker volume per workspace |
| PID 1 | systemd, no user bus | `sim-init` (`image/sim-init`): reaps orphans and, on SIGTERM, sends every process SIGTERM and waits up to 30 s, as systemd does at shutdown. No systemd. |
| Stop | autostop TTL 12 h, no autostart | TTL `CODER_SIM_TTL` (default 12h; minutes to test autostop), no autostart; `coder stop` gives 60 s before SIGKILL |
| Startup | nine startup scripts plus dotfiles | one startup script: `~/.local/bin/ymuxd ensure-running` if it's installed |
| CLIs | Claude Code, Codex via the company proxy | Claude Code and Codex from npm, Node 22 |
| SSH | `coder ssh` through DERP, ~1.6 s, 23–41 ms | `coder ssh` to a local server |

Coder itself is `ghcr.io/coder/coder` with Postgres 16 (`docker-compose.yml`, project `ymux-coder-sim`, on `127.0.0.1:7080`); the template (`template/main.tf`) uses the Docker provider through the mounted Docker socket.

```sh
scripts/coder-sim/up.sh             # Coder, the image, the ymux-sim template and workspace "ws"; also starts a stopped one
scripts/coder-sim/e2e.sh            # build, deploy, the host API from the Mac, stop and start
scripts/coder-sim/e2e.sh --agents   # also a real Claude Haiku and Codex gpt-6-luna/low lead
scripts/coder-sim/down.sh           # stop it all; --delete removes the volumes too
```

`CODER_SIM_STATE` is where the sim's Coder CLI and its login go (default `~/.local/state/ymux-coder-sim`, not `$TMPDIR`, which macOS clears); `env.sh` lists the other settings. The sim's admin is a throwaway user of that local server only; when the CLI's state is new and the server already has that user, `up.sh` signs in through `/api/v2/users/login`. The TTL is set on the workspace as well as the template, because a template's TTL is only the default for new workspaces. With no activity for the TTL, autostop stops the workspace and its container is gone (`docker exec` fails with "No such container", and `docker exec` itself doesn't count as activity): run `up.sh` again, or `coder start ws`. `e2e.sh` starts a stopped workspace itself. To use the CLI yourself: `export CODER_CONFIG_DIR=$CODER_SIM_STATE/config` and run `$CODER_SIM_STATE/coder`.

`e2e.sh` checks, through `ymux-probe --remote-host "coder ssh ws -- .local/bin/ymuxd connect"` (the step 2 `HostClient`, as the Mac will use it): hello, `goals.list`, the subscription, a new goal and a reply, and the events for both. Then `coder stop` and `coder start`: ymuxd must log a clean stop on SIGTERM, the startup hook must start it again before anything connects, and the goals must still be there. With `--agents`, each lead first posts a token and ends its turn, and after the restart answers a reply with a second token.

### Logins

The real leads need Claude Code and Codex logged in inside the workspace. Credentials are never copied from the Mac; log in once in the workspace's own home volume, where they persist across stops. The workspace must be running (`up.sh` starts it):

```sh
scripts/coder-sim/up.sh
docker exec -it -u coder -w /home/coder coder-sim-ws claude                     # log in, then /exit
docker exec -it -u coder -w /home/coder coder-sim-ws codex login --device-auth  # code to enter in a browser
```

(`coder-sim-ws` is the container of workspace `ws`; `up.sh` prints it. `codex login` without `--device-auth` waits for a browser callback on the container's own localhost, which the Mac can't reach. If ChatGPT refuses the device code, turn on device code authorization for Codex in ChatGPT's security settings. Check with `docker exec -u coder coder-sim-ws codex login status`.)

## Pi (#344)

Install `@earendil-works/pi-coding-agent` 1.5.2 or newer and a compatible Node on the host; configure its credentials there. ymuxd discovers `pi` from its login-shell PATH or its own `piExecutable` setting, gates the version, and queries available models/thinking levels. No CLI or credential is copied from the Mac. Pi sessions run on PTYs through the shared loopback extension transport, on macOS and Linux including the static musl build. Pi's own permissions/extensions stay active; ymuxd adds no Pi approval rules.

Pi is disabled by default. In the Mac's Settings → Models → Pi, local opt-ins enable matching available host choices; a host-only row has an “on <host>” label and is enabled just there. Host API feature `harness.pi` protects this synchronization. Remote goal creation can select Pi, and the host's lead/manager can start Pi workers or change its own session model. Remote terminal attach works as for Claude. The Mac has no standalone remote create/change-model API for any harness. Goal moves carry Pi's native history, including cwd rewrite and visible-checkpoint fallback; see [goal-handover.md](goal-handover.md).
