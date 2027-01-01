# Moving a goal between hosts (#307)

A goal moves from this Mac to a remote `ymuxd` host, or from a remote host back to this Mac, as one handover: both hosts online, and only one host ever runs the goal. This is step 7 ("搬 goal") of the remote plan in the project note `023_remote_host_client.html`; the security rules for a move into the Mac are from `021_remote_architecture.html` ("迁移"). The host API itself is docs/host-api.md, ymuxd is docs/ymuxd.md.

## What moves

The whole goal tree: the goal, its subgoals, and every session linked to one of them (leads, workers, side chats; archived ones too, for the canvas and history). Subgoals can't move on their own: a move starts from a top-level goal.

| Moves | How |
|---|---|
| Goals | Whole rows, with their discussions, review state and pending review events, review guides, checks, artifacts. The same IDs. |
| Sessions | Whole rows with the same IDs and thread IDs; paths remapped (below). Live state (attention, terminals, Claude connections) is the source's and doesn't move. |
| Inbox | The pending messages to the moved sessions (`supervisorUpdates` whose recipient moves). |
| Order and pins | The goals' places among each other (a new host puts them at the bottom), the goals' pinned sessions. |
| Files beside the discussion | `assets/<goalID>/…` (pasted images) and `review-media/<goalID>/…` (guide pictures), into the target's ledger folder. |
| Antigravity | The source replays each confirmed conversation via ACP `session/load` into a visible checkpoint, including archived workers. The destination starts a new conversation with `ymux_read_handoff`. No files from `~/.gemini` move. If replay fails or the destination lacks Antigravity, fix that before handover. |
| Native conversations | For live sessions and the bound leads of done goals, ymux copies the other providers' transcripts, including Claude's `<thread>.jsonl` (and its `<thread>/` folder) into `~/.claude/projects/<target folder, encoded>/`; Codex's rollout file into the same place under the target's `$CODEX_HOME/sessions`; Pi's JSONL into its encoded destination-cwd sessions folder (pi 1.5.2+), rewriting only the header cwd. ymux's own checkpoints (`handoffs/<session>/`, earlier provider changes) move too, so `ymux_read_handoff` keeps working. A Claude or Pi session whose transcript can't be found or placed starts a new conversation that's told to read the goal's discussion (and its checkpoint, if it has one). |
| Code | Each Git checkout linked by a worktree artifact or a review guide. A temporary index keeps the source checkout intact while ymux records uncommitted changes in a WIP commit. The target uses a matching clone or clones from origin, then creates a worktree and restores the WIP as uncommitted changes. Only history and changes that origin lacks are bundled. A full bundle is the fallback if the target has no clone and cannot use origin. Ignored files stay on the source and are listed before the move. |
| Project notes | `AGENTS.md`, `CLAUDE.md`, `PROJECT.md`, `LOGS.md` of each project the goal uses. A project the target lacks is created with them. Where the target has the project and a file differs, the target's file is kept and the source's copy is saved in the move's folder; the lead is told which ones differ. Nothing is merged back. |

Not moved: drafts (each client's), the goal manager (each host has its own), attention (open approvals; the source must settle them first), Claude background tasks (they end with the stop), anything outside the linked checkouts and the project notes.

A lead's requests to the Mac for a local task (#313, docs/local-tasks.md) are part of the goal's row, so they move with it. One a Mac is running (`claimed`) blocks the move: the preflight lists it ("The local task “…” is running on …"), until its result is in or the user cancels it. A pending one moves; a host that doesn't serve local tasks (the Mac) withdraws it at the import, since the goal's lead is there now and can do the step itself, and the lead's move note says so.

## The protocol

Feature `goal.move`, protocol 2. Only `ymuxd` lists it (`HostService.acceptsMoves`): the Mac app never takes a goal over the network, so a remote host can't push one into the Mac, and a phone has nothing to call. The Mac drives every move, as source or as target, because it's the only side with a connection to the other. A Mac whose host doesn't list the feature disables **Move to …** with "Update ymuxd on <host> to move goals"; a call that still reaches an older host gets `unknown_method`, and nothing has changed on either side, because the Mac freezes nothing until the host has answered.

| Method | Remote host is | Params | Result |
|---|---|---|---|
| `move.preflight` | source | `{goalID}` | `MovePreflight`: what moves, running agents, checkouts (changes, ignored files, `hasOrigin`, `partialClone`, `hasBundleBase`), blockers |
| `move.probe` | target | `{repositories: [remoteURL], projects: [name], providers: [provider], origins?: [remoteURL]}` | existing clone paths, planned `clonePaths` for reachable missing origins, searched `repositoryFolders`, projects and providers |
| `move.begin` | source | `{moveID, goalID, peerHostID, peerName, interrupt, fullRepositories}` | `MoveStatus`: the remote stops the goal |
| `move.status` | either | `{moveID}` | `MoveStatus` `{moveID, role, stage, goalIDs, waitingFor, decision?, manifest?, error?}`; `stage: "none"` for a move it doesn't know |
| `move.decide` | source | `{moveID, proceed?, interrupt?}` | Move Anyway (`proceed`) or Cancel after a stop that found deliveries whose outcome is unknown; `interrupt` switches a waiting stop to interrupting |
| `move.read` | source | `{moveID, path, offset}` | 4 MB of a packed file, base64 |
| `move.commit` | source | `{moveID, digest}` | `committed`: the remote marks the goal moved and archives it |
| `move.offer` | target | `{moveID, manifest}` | `receiving` |
| `move.write` | target | `{moveID, path, offset, data}` | `{size}` |
| `move.import` | target | `{moveID}` | starts the import (files checked, checkouts made, then one transaction, nothing started); `move.status` says when it's `imported` |
| `move.activate` | target | `{moveID}` | `active`: the target starts the goal |
| `move.cancel` | either | `{moveID}` | `cancelled`, or `rejected` once the source has committed |

Every method is idempotent by `moveID`: a repeated request answers with the stage it reached, so the Mac retries anything whose answer it didn't get. A package is files on disk (`<data>/moves/<moveID>/`), sent in chunks, so its size isn't bounded by a line (64 MB). `manifest.json` lists every file with its size and SHA-256; the target checks each one before importing, and `digest` (the manifest's SHA-256) ties the commit to what was imported.

## The state machine

Each host keeps a record per move (`Snapshot.goalMoves`, `GoalMove`) and a mark on each goal of the tree (`Goal.move`, `GoalMoveMark` = `HostAPI.MoveMark`), which the views and the remote DTO (`WorkspaceGoal.move`) show. Records are written in the same transaction as what they describe. The code: `GoalMoves.swift` (records, the freeze, the source), `GoalMovePackage.swift` (the package, `GoalMoveGit`), `GoalMoveImport.swift` (the target), `GoalMover.swift` (the Mac's driver), `HostServiceMove.swift`; the UI is `GoalMoveViews.swift`.

Source: `stopping` → (`needsDecision` →) `packed` → `committed`, or `cancelled`.
Target: `receiving` → `imported` → `active`, or `discarded`.

1. **Start.** The user picks **Move to <host>** (a local goal) or **Move to This Mac** (a remote goal) in the goal's ⋯ menu or the sidebar's context menu. A sheet shows the preflight: what moves, the running agents (with Wait / Interrupt), the checkouts with their uncommitted changes and ignored files, the projects and repositories the target lacks, and why it can't move yet if it can't. A move into this Mac is only ever started here, by the user (021's rule).
2. **Stop.** The source records `stopping` and the goal tree is frozen: no new turn starts for any of its sessions (`send` and `steer` refuse, `goalIsEffectivelyActive` is false, so reviews, checks, owner creation and recovery skip it), the user's replies are refused with "This goal is moving to …", and agents waiting in `ymux_wait_for_updates` are released with a note to end their turn. With Interrupt, running turns are interrupted; otherwise the source waits for them to end. An open approval or question waits for the user (or Interrupt). When everything is idle, a delivery whose outcome is unknown (a session `Unknown`, a review or inbox message `sending`/`unknown`) stops the move at `needsDecision` and the sheet asks: Move Anyway keeps that state as it is (the target's lead checks it), Cancel unfreezes.
3. **Pack.** The source writes the package and records `packed` with the manifest's digest.
4. **Import.** The target receives the files, checks them, remaps paths, writes everything in one transaction (`goal.move_imported`), marks the goals `arriving` and the sessions archived, starts nothing, and answers `imported`.
5. **Hand over.** The source, and only the source, commits (`goal.move_committed`): its goals become done stubs marked `moved` (to the target), its sessions are archived, their terminals stopped, their inbox removed, a line added to each discussion. It answers (or, on the Mac, goes on to activate) only once those agents' processes have exited, so the target's agents never overlap with them. A digest that doesn't match what it packed, or a goal that changed after packing, refuses the commit.
6. **Continue.** The target activates (`goal.move_activated`): each session keeping its source archive status, the marks removed, a line added to the discussion ("Moved here from <host>"), each session's next conversation start carries a node note, and the lead gets a review: where it now is, which checkouts moved where and with what, which files didn't (ignored files, other folders, notes that differ), and to confirm what was finished before going on.

### Crashes and lost connections

Before the commit the source owns the goal: a crash or a lost connection leaves it frozen on the source and inert on the target, and the Mac's sheet offers Retry and Cancel. After the commit the target owns it: the Mac sends `activate` until the target answers. Only the source commits, and the target starts only after the commit, so the goal never runs on both. The Mac resumes every unfinished move when it starts and when the host reconnects, from both records:

| Mac's record | Remote's `move.status` | Mac does |
|---|---|---|
| source `stopping`/`packed` | none or `receiving` | offers and sends again |
| source `packed` | `imported` | commits, then activates |
| source `committed` | `imported` | activates |
| source `cancelled` | `imported` or `receiving` | cancels there (discards the inert copy) |
| target `receiving` | `stopping`/`packed` | reads the rest, imports |
| target `imported` | `packed` | commits there, then activates here |
| target `imported` | `committed` | activates here |
| target `imported` | `cancelled` or none | discards its inert copy |
| any | the host is offline | waits; the goal stays where its record says |

A Mac source that never reaches the target can always cancel: the target's copy is inert until activated, and the Mac discards it there on the next connection. A remote source that the Mac can't reach stays frozen until the Mac comes back: the Mac's sheet then resumes or cancels it (`move.cancel`). A Mac that imported a goal from a remote host cancels only once that host confirms, since the host might already have handed it over.

## Repository folders and bundles

Set **Settings → General → Repository folders** on the Mac or the [repository folders file](ymuxd.md#repository-folders-for-goal-moves) on ymuxd. You can also ask a goal manager or lead on that host to inspect or edit the list with `ymux_list_repository_folders` or `ymux_set_repository_folders`. Each target uses its own ordered list. For goal moves an empty list searches the target's exported `$GIT_ROOT` first, then `~/git`, `~/src`, `~/code`, `~/repos`, `~/projects`, `~/work`, `~/Developer` and `~`. Paths are deduplicated while keeping the earliest entry. A search uses the first matching clone in folder order, up to three levels below each root, within the existing visit limit. The Mac reads exported variables from its login shell even when launched from Finder. Exports made only in an already-open terminal are unavailable to the app.

New and resumed Antigravity sessions also add these directories to the workspace and shell sandbox (`--add-dir` and `trustedWorkspaces`). With an empty list, Antigravity adds only `$GIT_ROOT` if set. The standard home folders above are for clone searches only. Missing directories and `/` are skipped. This expands access without limiting projects, worktrees, sessions or commands to the listed folders.

The Move dialog shows the clone it expects to use. If it finds none, it shows the searched folders and whether the target can clone from origin or needs a full bundle. The target checks origin with its own Git and credentials. It starts a clone only during import, under its first repository folder. If origin becomes unavailable after preflight, the move reports the clone error and target path. Restore access or put a clone in a searched folder and retry, or cancel and start a new move with a fresh preflight.

A clean HEAD already in the source's origin-tracking refs sends no bundle. For an unpublished branch or uncommitted changes, the bundle excludes history based on those refs. A source with no shared remote-tracking commit should push the branch or update its refs before using this path. When the target needs a full bundle from a partial clone, preflight stops the move before the source pauses. Source bundle commands disable lazy fetching, so omitted objects cannot trigger a fetch from the source's promisor remote.

Update ymuxd for remote-to-Mac moves with Git checkouts and to use the new target-side search and origin clone planning on a remote host. An older ymuxd that receives a move keeps its previous clone search and full-bundle fallback.

## Paths

Project IDs are absolute paths on each host. A project moves by its folder name: `<target projects folder>/<name>`. Session folders under the source project map to the same place under the target project; a checkout maps to the target's new worktree; any other folder maps to the target project, and the move note names the folder it came from. Goal artifacts that are worktrees or `file:` URLs under a mapped folder are remapped; others are kept as they were (they open only where they exist). The ledger folder is the target project's `_ymux/goals` (or `<data>/goal-ledgers`).

Discussion archives (`<goalID>.md`) and their sidecar folders (`assets/`, `review-media/`) are written and relocated only by the host that owns the goal: a moved stub and an arriving copy skip both archive exports and project-change or startup ledger relocation, so a vault synced between the hosts (#276) never gets two writers.

## A move into this Mac

A remote host is untrusted (021, "Mac 不信任 server"). When a goal moves into the Mac:

- Inbox messages from "human" become agent evidence: the sender is the host (`host:<id>`), and the text starts with a line saying it was written on that host.
- Discussion entries by "human" are marked as from that host (author "You (on <host>)", `authorID` `host:<id>`), except entries this Mac already had, unchanged, from before the goal left (its moved stub).
- The move is started and confirmed by the user in this Mac's UI only.
- Requests for a local task still waiting for approval are withdrawn (#313): the lead, now on this Mac, does the step itself.

Review comments keep their authors; their delivery to the lead goes through the (downgraded) inbox.

## Checks

- `GoalMoveTests` (macOS and Linux): the freeze, the decision on unknown deliveries, a whole move with a real git checkout and Claude transcript, the way back with the downgrade, a lost acknowledgement resumed by a new driver, cancel before and not after the handover, damaged and out-of-order chunks, a lost connection after the commit, an older host and an older protocol.
- `ymux-probe --goal-move --root /private/tmp/<dir> --ymuxd <path> [--phase all|die|resume]`: a real Claude Haiku lead and worker moved from an isolated "Mac" to a local `ymuxd` and back, asked a secret word on each side (the Mac's copy of the transcript renamed away first), ymuxd killed mid-move, and the Mac killed after its import and restarted; a sampler checks the lead's conversation never runs in two Claude processes.

## Deferred

- Moves between two remote hosts, and a move started from the phone.
- Sidebar rows don't show that a goal is moving; its page does.
- Continuous file sync (Mutagen), merging project notes back.
- Codex: the rollout is copied and the session resumes by its thread ID with the new folder, but that hasn't been checked with a real Codex across machines (the end-to-end check uses Claude). If the target's Codex can't resume it, the session shows a failed resume as it would anywhere; there's no automatic switch to a new conversation from a checkpoint yet.
- Pi reconstructs a visible active-branch checkpoint at the move. If its native file cannot be placed, the new conversation reads that checkpoint through `ymux_read_handoff`; hidden thinking, system prompts and discarded branches are excluded. Other providers retain their existing missing-transcript behavior.
- Moving a goal whose lead is the goal manager (older goals without their own lead): the preflight refuses it.
