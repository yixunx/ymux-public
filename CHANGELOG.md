# Changelog

## 0.404.0

- **Fix slow goal switching and blank frames during long running Chat UI turns, and expand active tool groups by one level.**
  - Keeps active-turn work groups expanded one level so each tool call is visible as a summary row while leaving arguments and output collapsed until clicked (folding groups automatically when the turn ends, while preserving 1–3 surfaced edits, manual reopens, and search hit expansion).
  - Lazily mounts work group rows inside `LazyVStack` (keeping the continuous guide rail intact), restores scrolled-up reading position by row ID and in-row offset across session switches, and lets a resized discussion WebView reveal before the first feed layout mounts (reducing 78-tool switch-in main-thread CPU from 786 ms to 172.5 ms, switch-out from 345.9 ms to 78.9 ms, and discussion reveal after height changes from 798.4 ms to 45.8 ms).
- **Support interactive apps in goal Artifacts across Mac, remote hosts, and iPhone, and redesign the iOS Goal toolbar and Artifacts view.**
  - Extends `ymux_update_goal` (`add_artifacts` / `artifacts`, Codex tool revision 19) to accept interactive `.html` app entries (`app`), snapshotting into `assets/<goal>/...` and sharing snapshots and `state.json` with matching discussion `ymux-app` cards across Mac, remote hosts (`artifacts.apps` feature), iPhone, and Goal Manager `set_artifact` parity.
  - Adds an **Apps** section to Mac **Artifacts** (opening directly in the right-side Interactive App panel with live Reload) and a new iPhone **Artifacts** view (Pinned, Apps, Links & Notes, Files & Worktrees, and collapsible Finished) that launches interactive app artifacts full-screen with saved state and replies back to the goal discussion.
  - Moves **Mark as Done / Reopen** on iPhone into the `⋯` menu (preserving running-agent confirmation) and replaces the wide text pill with compact icon buttons for **Artifacts**, **Agents**, and **`⋯`**.

## 0.403.0

- **Allow pinning a specific usage limit to the Mac sidebar toolbar and replace the gauge icon with the provider's icon.**
  - Replaces the sidebar toolbar gauge icon with the displayed provider's `HarnessGlyph` (Codex, Claude Code, or Antigravity) for both pinned and lowest-remaining readings, falling back to the gauge only while no window reading is available yet, while keeping 220 pt narrow sidebar width compact with zero overflow.
  - Lets users click any window row in the usage popover (or right-click the toolbar button) to pin that host/provider/group/window to the toolbar while keeping all providers and windows accessible in the popover, with a **Use lowest** footer control and automatic fallback to lowest remaining whenever a pinned remote host is offline.
  - Exposes `appearance.usage_toolbar_limit` in `get_app_settings` and adds the Mac-only `set_usage_toolbar_limit` Goal Manager `ymux_app_action` with validation across local and connected remote hosts.

## 0.402.0

- **Move Mac usage limits from the sidebar footer into a single compact gauge in the sidebar toolbar.**
  - Removes the bottom sidebar usage bar (and its `workspaceBannerHeight` inset workaround) to return full vertical height to the goal list, placing a single compact gauge + lowest-remaining-percentage button in the sidebar's top toolbar beside **Remote Hosts** and **Group Goals** (with zero toolbar footprint when usage limits are off or the sidebar is collapsed, and shared compact padding at 220 pt minimum sidebar width).
  - Opens the usage details popover downward from the top bar with per-host **Refresh** and an inline host switcher when multiple hosts (this Mac and connected remote hosts) have usage limits enabled, using the theme's attention color when any provider errors or remaining usage is 10% or lower.

## 0.401.0

- **Keep all Chat UI tool calls expanded for the entire active turn and auto-collapse when the turn ends** ([#553](https://github.com/yixunx/ymux/issues/553)).
  - Keeps all tool calls and their work groups expanded throughout the current active turn (including completed tools and across interim assistant updates) and folds them automatically once the turn finishes or a new turn begins, while preserving manual collapse/reopen choices, thought collapsing, edit surfacing, and search/filter precedence.
  - Adds row-level `Equatable` reuse on `FeedWorkRowView` so unchanged completed tools in long active turns do not re-layout during streaming.
- **Expand Goal Manager `ymux_app_action` to 49 actions (adding local and remote usage-limit controls and UI action parity) and codify the standing parity principle.**
  - Exposes local and connected remote host `show_usage_limits` reading/toggling and `refresh_usage_limits` in `ymux_app_action`, plus 30 new safe actions covering sidebar goal groups, appearance, keyboard shortcuts, project settings / manager home / icon reset, goal renaming/projects/read/update, artifacts, reviews, conversations (`list_conversations`, `new_manager_conversation`, `new_quick_chat`, `rename_conversation`, `list_past_sessions`), `poll_watch`, per-host `refresh_model_capabilities`, and `phone_keep_awake` (keeping outer tool schema unchanged so existing Codex tool revision 18 conversations discover new actions immediately).
  - Documents the **Goal Manager App-Action Parity Principle** and security boundaries in `AGENTS.md` and `docs/architecture.md`, and replaces remaining `ISO8601DateFormatter` usages in `YmuxCore` with Linux-safe `HostISO8601`.

## 0.400.0

- **Hibernate idle Pi and Codex sessions (unloading Codex threads and per-thread stdio MCP servers) and optimize the hibernation scan** ([#549](https://github.com/yixunx/ymux/issues/549)).
  - Extends automatic and manual (`Hibernate Now`) idle hibernation to **Pi** (Terminal and Chat UI `--mode rpc` via `PiExtension.swift` quiesce/snapshot + verified `--session <piSessionFile>` resume, guarding unsent drafts, active turns/tools, and compaction) and **Codex** (Terminal and Chat UI via terminal park + `thread/unsubscribe`, keeping threads deferred across reconnects/restarts so `codex app-server` can unload them and exit per-thread stdio MCP servers, and resuming via single-flight `thread/resume` on wake).
  - Optimizes `hibernationTick` from per-session repeated lookups to a single pre-indexed O(N) pass with ancestor memoization and per-tick batched `hibernation.log` writes, and updates **Settings → Advanced → Memory** copy to cover all four providers.
- **Show opt-in per-host remaining usage limits for Codex, Claude Code, and Antigravity on Mac, iPhone, and `ymux_list_models`** ([#550](https://github.com/yixunx/ymux/issues/550)).
  - Adds **Settings → Models → Show usage limits** (off by default per host, toggleable per connected remote host from Mac without copying across model sync) with native zero-dependency probes: Codex `account/rateLimits/read`, Antigravity `agy usage --json`, and a built-in cross-platform Claude Code PTY `/usage` probe with graceful `/exit`, 60s manual cooldown, exponential failure backoff, and conservative folder-trust handling.
  - Syncs `HostAPI.UsageLimits` across v1 `goals.list` and v2 `workspace.get` (`usage.limits` feature, `usage.limits.refresh`, `settings.setUsageLimits`), embeds cached `usage_limits` in `ymux_list_models` when enabled, and displays remaining usage in a Mac sidebar footer pill/popover and iPhone Connection/Home summary and detail screens.
- **Archive settled goal lead sessions when their goals close and restore them on reopen** ([#551](https://github.com/yixunx/ymux/issues/551)).
  - Enqueues settled goal leads in `pendingTerminalParking` on goal close (both human and agent-closed background/subgoals), archives them once idle/safe, and runs a one-time idempotent startup migration (`archiveFinishedLeadsAtLaunch`) in a single batched SQLite save for historical done goals while preserving closed-goal history, latest output, and cross-host native conversation migration.
  - Restores the exact bound lead (conversation, thread ID, permissions, and model) on reopen while retaining existing fresh-lead rotation checks, reducing default `ymux_list_sessions` payload size and background review/scan work on large workspaces.
- **Add an on-demand `ymux_app_action` tool for the root Goal Manager covering 19 app actions** ([#552](https://github.com/yixunx/ymux/issues/552)).
  - Introduces a single root-Goal-Manager-only `ymux_app_action` (`list` / `describe` / `run`) tool with minimal prompt footprint and server-side role enforcement across Session (`switch_session_view` for Codex/Claude/Pi with default `skip` and explicit `interrupt`, `change_session_model`, `hibernate_session`, `resume_session`, `archive_session`, `unarchive_session`, `restart_goal_lead`, `set_session_pinned`), Settings (`get_app_settings`, `set_provider_default_view`, `set_default_model`, `set_model_allowed`, `refresh_model_capabilities`, allowlisted `set_app_preference`), and Goal status (`close_goal`, `reopen_goal`, `snooze_goal`, `unsnooze_goal`, `set_goal_background`).

## 0.399.0

- **Auto-expand currently running tools in Chat UI with a bounded live output tail** ([#547](https://github.com/yixunx/ymux/issues/547)).
  - Automatically expands active-turn running and pending tools (both standalone rows and surfaced rows under a collapsed work group, keeping the parent work group collapsed) and collapses them again once completed, failed, or cancelled.
  - Supports clicking a running tool to collapse it while it finishes (and clicking again to keep it open after completion), without interfering with search/filter auto-expansion or scroll position.
  - Computes bounded output previews off the main thread (`ToolOutputPresentation.Preview`), showing the latest 10 lines (capped at 4,096 chars on huge single lines with horizontal scroll) plus a **Show N earlier lines** / **Show full output** toggle while running, returning to the first 10 lines on completion.
- **Simplify Settings → Models and keep the Terminal / Chat UI picker aligned across providers** ([#548](https://github.com/yixunx/ymux/issues/548)).
  - Removes the redundant `"Chat UI shows the conversation in the agent panel..."` sentence, keeping only `"Switch views from the agent’s ••• menu."`.
  - Lays out `"New <Provider> agents open in"` on a single line beside a fixed right-aligned segmented picker so **Claude Code**, **Codex**, and **Pi** stay single-line with zero horizontal or vertical shift when switching tabs.
  - Unifies the **Allowed models and efforts** section footer across all four providers (including Antigravity).

## 0.398.0

- **Fix remote Pi Quick Chat sending, explain blocked/failed sends inline, and move remote Quick Chat switching into the Quick Chat composer** ([#545](https://github.com/yixunx/ymux/issues/545)).
  - Removes the stale `!isRemote` guard in `WorkspaceView.canStartWork(.pi)` so remote Pi sessions use the remote host's own `piInstalled` and busy status, allowing an updated Mac app to message existing remote Pi quick chats immediately without restarting the host or migrating SQLite.
  - Includes optional `quickChatState` summaries on protocol 2 `WorkspaceSession` payloads so `HostClient.quickChats` stays populated on initial fetch and incremental updates while remaining backward-compatible with older hosts.
  - Surfaces concrete inline reasons in the shared `DiscussionComposer` (Quick Chat, Goal Manager page, and Goal Manager panel) whenever typing with Send/Steer disabled, and preserves drafts while showing rejection errors clearly rather than failing silently.
  - Keeps the Mac sidebar local-only for Quick Chat and adds an **On This Mac** host/conversation picker chip beside the project and model chips in Quick Chat (hidden when no remote hosts are configured; lists offline hosts and all open remote conversations with Working / Unread / Needs you status labels).
- **Use `PROJECT.md` YAML frontmatter `status:` as the single source of truth for archived projects** ([#546](https://github.com/yixunx/ymux/issues/546)).
  - Reads top-level `status:` from `PROJECT.md` YAML frontmatter on catalog discovery, periodic refresh, `ymux_list_projects`, host `projects.list`, and opening **Tidy Up Projects** (`archived`, `done`, `completed`, and `retired` case-insensitively mark a project archived; missing frontmatter, missing `status`, or `active` remain live).
  - Writes `status: archived` / `status: active` in place when archiving or unarchiving (preserving BOM, line endings, quotes, inline comments, other frontmatter keys, and body; seeding `status: active` in newly created `PROJECT.md` files; rolling back batch edits on write/save failure; deferring Past Sessions restore writes until launch; never moving project folders).
  - Migrates legacy `state.archivedProjects` entries into `PROJECT.md` on discovery without overwriting existing archived aliases, preserving `#298` UX and the `HostAPI` `projects.archived` wire contract.

## 0.397.0

- **Keep discussion text motionless when opening and closing Find (`⌘F`).**
  - Generalizes `LedgerStack`'s top-edge viewport stabilization in goal and session discussions (Goal Discussion, Goal Manager, Quick Chat, and Past Sessions) so inserting or dismissing the full-width `DiscussionFindPane` find bar (or other top panels without an appended entry) holds the previous WebKit paint at its window position until the resized frame is presented.
  - Eliminates the ~28–30 pt downward-then-upward bounce when opening `⌘F` while pinned to the bottom, preserves reading position and text selection when toggling `⌘F` in history or pressing `Escape` right after jumping to a search match, handles rapid open/close toggles cleanly, and leaves short discussions, composer resizes, split/window resizes, and goal switches unaffected.

## 0.396.0

- **Replace the focused-pane top line with a subtle focused header tint, tone down the Chat UI composer focus border, and move focused-pane settings under Appearance** (follow-up to [#544](https://github.com/yixunx/ymux/issues/544)).
  - Replaces the `2 pt` full-width colored top line with a subtle header tint (`PaneHeaderTint`) on the focused column's title/toolbar strip (`4 L*` light / `5 L*` dark toward `textColor` from each pane's own background; `10 L*` with a `1 pt` muted bottom edge under Increased Contrast), painted independently per column (Sidebar, Main, and Right agent panel) so columns never bleed into one another and inactive windows show no tint.
  - Softens the focused Chat UI composer border from a `2 pt` focus-colored ring to a `1 pt` neutral border (`secondaryTextColor`) whenever **Outline** mode is off, keeping the `2 pt` focus outline when **Outline** is selected.
  - Moves focused-pane settings from **Settings → Keyboard Shortcuts** to **Settings → Appearance → Focused pane** with three configurable modes (**Subtle header tint** as default, **Outline**, and **Off**), automatically migrating previously enabled `Highlight the focused pane` preferences to **Outline** and updating Settings Search accordingly.

## 0.395.0

- **Route `⌘F` to the focused workspace pane in Chat UI mode and add a subtle top-edge focus line** ([#544](https://github.com/yixunx/ymux/issues/544)).
  - Removes the unconditional hidden `.keyboardShortcut("f", modifiers: .command)` button in `AgentSessionFeedView` and routes `Edit → Find…` (`⌘F`), `Find Next` (`⌘G`), and `Find Previous` (`⇧⌘G`) through the key window's `WorkspaceKeyboard` based on the live responder's pane, so `⌘F` opens the page's find bar when focused on the discussion, main reply box, artifacts, review, or sidebar, and opens or refocuses the Chat UI timeline filter (or terminal search) when focused in the right agent panel (including `GoalManagerPanel` and its reply box).
  - Moves window focus into the clicked pane when clicking non-focusable areas of the right panel (header, mode bar, tool groups, empty timeline) or clicking back out to another pane, and updates `⌘5` to prefer the mounted terminal or Chat UI composer.
  - Adds a low-key `2 pt` top-edge focus line (`PaneFocusLine`) below the toolbar of the focused column (Sidebar, Main content, or Right agent panel) in the key window whenever **Settings → Keyboard Shortcuts → Highlight the focused pane** is off.

## 0.394.0

- **Fix `ymuxd serve` `SIGILL` traps on Linux hosts without CoreFoundation timezone lookup and verify live updates** ([#543](https://github.com/yixunx/ymux/issues/543)).
  - Replaces legacy `DateFormatter` and `ISO8601DateFormatter` usages across `YmuxCore`, `YmuxProtocol`, and `ymuxd` with Swift `FoundationEssentials` format styles (`HostISO8601`, `GoalRepeat.format`, `FeedStampFormatter`, watchers, logs, and heartbeats), preventing `TimeZone._cfObject` / `CFTimeZoneCreateWithName` nil force-unwrap traps (`SIGILL`) on Linux hosts with missing or unreadable `/usr/share/zoneinfo` or `/etc/localtime` files while guarding projection and wire encoding against out-of-range persisted dates.
  - Updates **Update ymuxd** (`YmuxdInstaller`), `ymuxd status`/`stop`, and `scripts/deploy-ymuxd.sh` to stop any lingering or concurrently started old supervisor whenever the live server does not already match the installed version, and to verify the live `ymuxd status` version before reporting success.
- **Unify Goal Manager and Quick Chat new-conversation buttons and route `⌘T` by focus** ([#542](https://github.com/yixunx/ymux/issues/542)).
  - Uses the same icon-only `+` button in both Goal Manager and Quick Chat toolbars with consistent `New conversation (⌘T)` tooltips and accessibility labels, and routes `⌘T` (and the dynamic `Workspace` menu item) to open a Quick Chat conversation on the current host and project when on a Quick Chat page, or a Goal Manager conversation when focused in the Goal Manager panel or on any other page.
- **Use a single uniform color for right-panel Chat UI timestamps.**
  - Removes same-minute and same-second timestamp dimming in `FeedTimeColumn` and `FeedStampFormatter` so all right-column `HH:mm:ss` timestamps render in a single uniform color (`secondaryTextColor`), also eliminating mismatched dimming on collapsed group peeking rows.

## 0.393.0

- **Support multiple concurrent Quick Chat conversations on Mac, remote hosts, and iPhone** ([#541](https://github.com/yixunx/ymux/issues/541)).
  - Allows opening multiple concurrent Quick Chat conversations on Mac and remote hosts alongside Goal Manager, with per-conversation discussions, independent drafts, renaming, model/project selection, `⌘W` closing, unread/working/attention indicators, Past Sessions archiving and restore, and backwards-compatible persistence for existing single-conversation state.
  - Adds a `Quick chat` tab on iPhone sharing the conversation interface with Manager, supporting switching, creating, closing, and clearing conversations, text and image attachments, inline apps, and jumping directly from `Needs you` approval cards.
- **Restore horizontal padding on empty Chat UI feed placeholder.**
  - Aligns empty-state placeholder messages in `AgentSessionFeedView` with the `34 pt` feed text column (`16 pt` leading for gutter icons/indicators) and `18 pt` trailing margin so default text no longer sits flush against the left divider.

## 0.392.0

- **Add visual hierarchy and a collapsible guide rail for expanded work groups in the Chat UI feed.**
  - Indents child rows inside expanded or surfaced work groups (`18 pt`, or `12 pt` in panels narrower than `560 pt`) while leaving standalone work rows at the outer `16 / 34 pt` column, adds `6 pt` of trailing space after visible group rows, emphasizes expanded group summaries in `textColor` (`.medium`), and wraps open group headers onto two lines in narrow panels so summaries stay legible.
  - Draws a continuous `1 pt` vertical guide rail (`mutedTextColor` at 55% opacity, 100% under Increased Contrast; dashed `[2, 3]` when collapsed with surfaced rows) beneath the group chevron down to the last visible row. Hovering the rail thickens it to `2 pt` in `secondaryTextColor` and highlights the group chevron; clicking the rail expands a partial group or collapses an open group and scrolls the group header back near the top of the viewport if it had scrolled out of view.

## 0.391.0

- **Allow detaching side-goal drafts on the main New Goal page and refresh the header immediately.**
  - Always shows the `×` (`Not a side goal`) button beside `Side goal from …` in `NewGoalHostChooser` on both the main New Goal page and the Inbox side panel (even if the origin goal is no longer available), detaching the draft into an ordinary goal while keeping typed text and chosen projects.
  - Emits `objectWillChange` on structural draft changes (`startSideGoalDraft`, `detachSideGoalDraft`, `discardNewGoalDraft`, `recoverNewGoalDraft`, and `consumeNewGoalDraft`) without publishing per-keystroke edits, so clicking `×` or `⋯ → Discard draft…` removes the side-goal banner right away.

## 0.390.0

- **Align the Goal Manager side-panel composer horizontally with the utility/context bar above.**
  - Removes the redundant outer padding on `GoalManagerPanel`'s `DiscussionComposer` (which previously stacked `12 pt` horizontal and `10 pt` vertical padding on top of the composer's own `16 pt` / `10 pt` insets) and matches its horizontal padding to the `14 pt` margins of the `Auto · Context · Filter` bar and panel header above.

## 0.389.0

- **Remove duplicate stacked composer in the Goal Manager side panel under Chat UI mode.**
  - Hides the redundant inner Chat UI text box when `NextAgentInspector` is hosted inside `GoalManagerPanel` (which already provides `DiscussionComposer` with the Inbox `About …` link chip, attachments, Markdown preview, `/clear`, and shared Goal Manager draft), replacing it with a compact single-line `Auto · Context · Filter` utility strip while keeping the standalone right-panel Chat UI composer unchanged.

## 0.388.0

- **Use 24-hour `HH:mm:ss` timestamps consistently across the Chat UI right panel.**
  - Formats right-column row/group/reply clocks, turn prompt headers, group `→` end times, hover tooltips, and expanded `Started`/`Ended` diagnostics in 24-hour `HH:mm:ss` regardless of 12-hour system locale settings, eliminating mixed `AM`/`PM` suffixes and unnecessary midday `PM` divider headers while keeping explicit date-and-time headers across day boundaries.

## 0.387.0

- **Back-and-forth navigation between Chat UI Context/Calls inspection and tool calls** ([#539](https://github.com/yixunx/ymux/issues/539)).
  - Preserves each session's Inspection Drawer state (active tab, expanded tool batches, expanded call details and instruction documents, Calls paging, scroll position, and last visited tool) per `(host, session, thread)` across jumps and reopens via the bottom Context meter, while explicit links (`Cache drop`, `Compaction Summary`) still target their destination directly.
  - Supports Mouse Back/Forward, trackpad swipe, and `⌘←` / `⌘→` to return straight to the inspected group and jump forward again without disturbing workspace history; pressing Back a second time or leaving the goal/session falls through to normal page history.
  - Adds a compact top return and group-stepper strip (`← Context` / `← Calls`, `Turn · Call · i / N`, previous/next tool buttons in output-size order, and `×` dismiss) with single-shot jump scrolling and persistent row highlighting while stepping.
- **Explicit second-precision timestamps in the Chat UI right panel across all four providers** ([#540](https://github.com/yixunx/ymux/issues/540)).
  - Fixes provider timestamp data on history replay and live execution: merges outer `startedAtMs`/`completedAtMs` entries in Codex `thread/items/list` and live notifications, streams local Antigravity `transcript_full.jsonl` logs off-main to recover step start times (preserving in-process live clocks and durations on wake/hibernate), and updates Pi tool start times on `tool_execution_start` while leaving genuinely missing timestamps unknown instead of fabricating them.
  - Restores explicit timestamps to every work group, tool/thought row, assistant message, background task, status line, and compaction divider in a fixed-width right-aligned column (`HH:MM:SS`, dimming repeated minutes without hiding digits, showing `→` group end/last-step times, `Time not recorded` / `—` for missing clocks, and `Started`/`Ended`/duration details inside expanded tool and thought rows).
- **Streaming Claude Code transcript loading, startup prompt reconciliation, and Chat UI `Reload Feed`.**
  - Replaces the `6 MB` raw-byte tail cutoff in `SessionFeed.claudeHistory` and `2 MB` cutoff in `lastClaudeRow` with 128 KiB streaming line-by-line reading (`TranscriptRows`) that byte-filters ignored multi-megabyte `api-request-blob` rows before JSON decoding, preventing long or PDF-heavy turns from dropping the initial user prompt and early tool calls (and decouples Codex rollout usage backfill from the old 6 MB window).
  - Reconciles in-flight user prompts sent before the panel opens or before disk flush across Claude Code and Codex, deduplicates overlapping Pi history events, and adds **••• → Reload Feed** on local and remote hosts (`session.feed.reload`).
- **Avoid stale-frame prose layout when switching Chat UI sessions.**
  - Defers installing attributed text into recycled `FeedProseTextView` instances until `updateNSView` after SwiftUI mounts the view at its new host bounds, eliminating the stale previous-height layout window when switching from a taller prompt to a shorter one.

## 0.386.0

- **Right-panel Chat UI visual polish with 100% verbatim prompts** ([#537](https://github.com/yixunx/ymux/issues/537)).
  - Replaces the `2 pt` left vertical prompt line with a full-bleed, square-cornered tinted prompt band (`+6 L*` on dark themes, `-3.5 L*` on light themes) that preserves the `#532` distinction from center Goal Discussion bubbles while keeping every prompt character verbatim inside the band—including delivery instructions, `<user_reply>` tags, attachment path text, and `Copy prompt` for raw payload copying.
  - Adds a prompt-preserving Markdown mode (`FeedMarkdown`) so user/manager prompts render with theme-native semantic colors across all 41 built-in themes (removing boxy inline-code backgrounds, avoiding error/warning color collisions via CIEDE2000, dimming standalone ymux tag lines, keeping raw `[label](URL)` links and backslashes intact), paired with single-threshold folding (`> 1,600` display units or `> 16` paragraphs) and an opt-in collapsed **Show** toggle below the band for trailing `<ymux-application-context>` blocks.
  - Deduplicates timestamps to once per turn above the prompt band (or after `> 5 min` gaps), aligns body/prompt text to a unified `34 pt` left edge with `1.55×` line height and a `50em` max prose width, tucks `+N` and `exit` badges right beside tool targets with monospaced directories, and tints active `Thinking…` / `Responding…` dots with the theme's `working` color while keeping `0`-row idle/focus recomputation and faster initial layout on long prompts.
- **Restore partial text selection and copying in iPhone goal discussions** ([#538](https://github.com/yixunx/ymux/issues/538)).
  - Removes the outer `.contextMenu` that hijacked long-press gestures on iOS goal posts and moves **Copy Link** to a compact link icon button in the post header (with brief checkmark feedback, hidden on deleted posts).
  - Renders selectable Markdown prose in iPhone goal posts with a non-scrolling read-only `UITextView` (`SelectablePostText`) so native word selection handles and **Copy** work cleanly without resetting active selection on refreshes while preserving links and VoiceOver accessibility.
- **Goal Manager and Quick Chat discussion sync & quieter background wake-ups.**
  - Records background turns whose entire reply is `"Nothing new."` as quiet `status` lines without marking the conversation unread.
  - Records right-panel Chat UI (`promptSession`) input across all four providers (Codex, Antigravity, Claude Code, and Pi) before dispatch—with rollback on explicit refusal—eliminating orphan replies without duplicating user messages, and routes offline Codex turn recovery (`reconcileObservedThread` / `refresh`) through the shared `recordCompletion` path so recovered answers are recorded idempotently.

## 0.385.0

- **Model-call tool batch grouping, expandable breakdown, and Claude tool names in Chat UI inspection** ([#534](https://github.com/yixunx/ymux/issues/534)).
  - Clarifies in the **Context** tab's **Largest additions** section that each row groups the tool results sent together to one model call, replaces repeated tool names with order-preserving counts (e.g., `6× read_file, 4× call_mcp_tool`) or the single tool's human-readable title, and adds `Turn N · Call M` metadata across both **Context** and **Calls**.
  - Lets multi-tool rows expand to inspect every tool in the batch sorted by observed output bytes with direct per-tool timeline jumps, trims the redundant `"Parenthetical notes…"` sentence from cache-drop explanations, and preserves normalized Claude Code tool names (`read_file`, `run_command`, `call_mcp_tool`, etc.) in transcript replay and closed-feed turns instead of falling back to `"Tool"`.
- **Chat UI Markdown layout isolation and centered highlights.**
  - Isolates speculative SwiftUI width probes onto a separate TextKit 1 layout manager so probing another width cannot corrupt the displayed `NSTextContainer` or clip assistant replies, and invalidates intrinsic size and redraws cleanly on content updates.
  - Centers prose and table baselines within the line height, tightens text selection and search highlights vertically, and renders inline code with centered `3 pt` rounded pills without injecting extra leading/trailing spaces into copied text.
- **Strip macOS release executables and archive debug symbols before signing** ([#535](https://github.com/yixunx/ymux/issues/535)).
  - Saves flat dSYM files (`dsymutil --flat`, `.dwarf` suffix for `atos`) indexed by Mach-O UUID under `dist/ymux-debug/` and `dist/nophone/ymux-debug/` (retaining the latest 10 per variant) and runs `strip -x` on the signed release `.app`'s executable for both full and no-phone variants—cutting signed executable size by ~43% (~70 MB → ~40 MB) and release ZIPs by ~16% while keeping Dev/Preview unstripped, preserving Breakpad's `_catch_exception_raise` export, and verifying `check_variant`.

## 0.384.0

- **Chat UI context meter, per-call ledger, tool diagnostics, and on-demand inspection drawer** ([#529](https://github.com/yixunx/ymux/issues/529)).
  - Tracks bounded per-model-call usage across Claude Code, Codex, Antigravity (`agy`), and Pi (retaining the latest 200 calls per session) and surfaces a clickable composer **Context Meter** with auto-compaction/fresh-lead threshold ticks and amber warnings without bumping feed revisions.
  - Keeps collapsed tool rows quiet unless exceptional (`exit ≠ 0`, large context delta, or `≥ 10 s` duration), enriches expanded tool footers with exact argument/output sizes, truncation/cache state, Read line ranges, approximate diff flags, `BypassSandbox` requested state, and approval decisions, adds quiet turn receipts and cautious `Cache drop · ~Nk uncached` lines, and fixes Pi's `compaction_end` false-success reporting while exposing Pi compaction summaries on demand.
  - Adds the read-only `session.inspect` host RPC and a zero-relayout macOS overlay drawer with **Context** (including Claude native `get_context_usage` with separated deferred tools), paginated **Calls**, and **Instructions** (including reconstructed Pi system prompts).
- **Open discussion interactive apps in the resizable right panel on Mac** ([#530](https://github.com/yixunx/ymux/issues/530)).
  - Replaces narrow inline WebView overlays in macOS Goal Discussion, Goal Manager, Quick Chat, and Past Sessions with compact `Open in Panel` / `Showing in Panel` buttons that expand the right panel and render the app at full resizable panel width and height while preserving sandboxing, state persistence, live theme sync, `Reload`, `Stop`/`Run`, `ymux.sendMessage`, and `Esc` return to Agent.
- **Wait 10 idle minutes before replacing a goal lead** ([#531](https://github.com/yixunx/ymux/issues/531)).
  - Increases `freshLeadQuietPeriod` from 10 seconds to 10 minutes so active iteration keeps the lead's conversation and warm prompt cache intact, while keeping **Hibernate Now** at its independent 10-second settle wait and starting the idle clock cleanly when a missed turn completion is recovered.
- **Recessed Chat UI right panel theme & quieter unfocused state** ([#532](https://github.com/yixunx/ymux/issues/532)).
  - Adds an optional `roles.agentPanel` theme role with automatic CIE L* derivation (`3–5 L*` recessed off the discussion paper, lifting gently on near-black themes) and collision-free card, code, border, and contrast-calibrated ink across all 41 built-in themes.
  - Keeps the full right-panel composer and `#529` Context Meter visible with a softer quiet fill, replaces right-panel user bubbles with a `2 pt` left vertical bar, and rests the unfocused running indicator as a static `6 pt` dot.
- **Monochrome harness marks (Seal) in Chat UI and model controls.**
  - Adds distinct monochrome geometric glyphs for Codex, Claude Code, Antigravity, and Pi in the right-panel header (`32 pt` tile + full harness name), agent tabs (`12 pt` glyph + overflow labels), composer (`18 pt` leading glyph + `Steer <Provider>…` running placeholder, yielding optional shortcut hints at narrow widths so the Context Meter stays legible), and model pickers/badges.

## 0.383.0

- **Rename the non-terminal agent conversation view to Chat UI** ([#528](https://github.com/yixunx/ymux/issues/528)).
  - Renames the **Panel** option in **Settings → Models** to **Chat UI** (`Terminal` / `Chat UI`) and updates the agent `•••` menu action to **Switch to Chat UI** (keeping **Agent Panel** / **Show in Panel** for the right-side container pane).
  - Removes the `"as it does for Antigravity"` phrasing so Chat UI is described neutrally as a conversation view for any harness, adds **Settings** search indexing for `chat ui`, `terminal`, and `panel` (selecting a supported provider when Antigravity is active), and updates related remote-host/terminal error messages and documentation while keeping all protocol and storage keys compatible.

## 0.382.0

- **Claude Code, Codex and Pi agents can use the panel instead of a terminal.** They show in the native panel that Antigravity agents already use, and the terminal stays the default. ymux doesn't read a hidden terminal: Claude Code runs as `claude -p` with stream-json in both directions, Pi as `pi --mode rpc`, and Codex stays on the app server ymux already talks to.
  - **Switching:** choose **••• → Switch to Panel** (or **Switch to Claude Code Terminal**) for one agent, in the same conversation. Claude Code and Pi start again for it, so they must be idle; Codex can switch any time. **Settings → Models → New … agents open in: Terminal / Panel** sets the default for new agents of each provider. A goal's fresh lead takes over the mode of the one it replaces.
  - **In the panel:** streamed text, tool calls folded with their diffs and output, the agent's steps, approvals and questions as cards, messages into a running turn, Stop, model changes, `/clear`, and hibernation for Claude Code, which reports its own schedules. If the CLI ends by itself, the panel says why, and your next message continues the conversation.
  - **Questions that needed a terminal:** dialogs of Pi's extensions are cards on the Mac and the iPhone. In a folder Claude Code doesn't trust yet, a card lists the commands the project's settings allow and offers **Trust folder** or **Continue without**.
  - **Limits:** Pi can't ask about a project's `.pi` folder without its terminal, and leaves its extensions and settings out until you've answered that there once. The panel was tested with Claude Code 2.1.358.
- **The panel on remote hosts.** Agents on a remote host switch and follow the Mac's default in the same way, once `ymuxd` there is updated. A feed, Antigravity's included, now sends only what changed instead of the whole conversation each time.
- **An agent's conversation on the iPhone.** Opening an agent that's in the panel, Antigravity's included, shows its conversation, with tool calls folded as on the Mac, its open requests, and a box to write to it. Agents in a terminal keep the prompt page. This needs the new iPhone app.
- **Tables in the panel.** Markdown tables in an agent's answer are drawn as tables, with columns sized to their content.

## 0.381.0

- **One-click approval of missing segments in chained Antigravity commands and stat-cached `permissions.allow` matching.**
  - Reads `permissions.allow` from `~/.gemini/antigravity-cli/settings.json` through a stat-cached reader (`AgyAllowRulesCache`, validating regular files up to 2 MiB and degrading safely on missing or invalid JSON) and includes those rules in `AgyApprovalRule.matchesAny` and cascading approval checks after read-only and explicit `permissions.deny` guards.
  - Extends **Allow similar** for safely splittable chained commands (`&&`, `||`, `;`, `|`) with an **Allow missing segment(s)** suggestion (`patterns: [String]`) listing only the uncovered segment prefix rules, alongside **Exact command**. Approving for the session or forever validates the full batch before mutating state, saves each new rule (syncing forever rules to `settings.json`), and cascades auto-approval across queued requests.
- **iPhone approval UI parity with Mac across Needs you, Manager, and Goal views.**
  - Surfaces all pending agent approvals and questions directly inside the iOS **Needs you** tab—covering goal leads, workers, side chats, and open **Goal manager** conversations—so requests can be inspected and approved in place without opening each goal, with accurate tab and goal row badge counts and legacy fallback only when no structured cards exist.
  - Wires `pendingRequests` on `HostAPI.ManagerState` (broadcast on attention changes) and displays active Goal Manager approval cards inside the iOS **Manager** tab above the composer.
  - Aligns `PhoneApprovalCard` with Mac's `ApprovalCardView`: tool-kind icons, inline **Unsandboxed** badge, `target` rows, diff line highlighting and file counts, question option `preview` blocks, and the full segmented-scope **Allow similar** rule builder with missing-segment batch approval and validated custom rule editing.

## 0.380.0

- **Trim ymux MCP tool responses, role-specific catalogs, and prompt definitions** ([#526](https://github.com/yixunx/ymux/issues/526)).
  - **Minimal write receipts:** Routine `ymux_update_goal` calls now return only `goal_id`, `revision`, `status`, `work_state`, and `owner_replacement_pending` when applicable, echoing optional fields (artifact diffs, human actions, external checks, project changes, warnings) only when modified or created. `ymux_set_goal_parent` and `ymux_reuse_worker` likewise return compact confirmation payloads instead of full goal/session snapshots.
  - **Compact reads and model listings:** `ymux_read_goal` keeps all 40 worker-evidence index entries with compact previews (400-char head/tail for the 3 newest, 100-char previews for older entries, full text on demand via `evidence_id`) and omits archived workers by default unless `include_archived_workers=true` is passed; `ymux_read_inbox`, `ymux_send_message`, `ymux_read_goal_ledger`, and `ymux_list_models` (grouped by provider/model with ordered efforts) are also tightened while preserving compatibility.
  - **Role-scoped catalogs and deduplicated guidance:** Removes 6 unauthorized manager-only tools and `parent_goal_id` from the goal-lead tool catalog, trims unused parameters from subordinate manager and worker catalogs, deduplicates tool descriptions and shared prompt rules, and regenerates `prompts/rendered/`.
- **Link to specific messages in Goal Discussion on Mac and iPhone** ([#527](https://github.com/yixunx/ymux/issues/527)).
  - **Message-level `ymux://` links:** Extends `ymux://goal?id=<goal-UUID>` with `&entry=<entry-UUID>` across `YmuxProtocol`, `YmuxCore`, macOS, and iOS while preserving cross-host resolution by goal ID. Rendered pills show the live goal title with `· message`, status, and host indicators.
  - **Hover Copy link & navigation:** Adds a hover **Copy link** button to macOS Goal Discussion rows (messages, opening description, and events, alongside Edit/Delete where applicable) with a brief `Copied` confirmation, and long-press **Copy Link** on iPhone. Opening a link navigates to the goal (same goal, another local goal, or remote goal), pages older history as needed, scrolls the target post into view, and briefly highlights it, falling back cleanly to the goal if the post was deleted.
  - **macOS `ymux://` URL scheme registration:** Registers the `ymux` URL scheme in `Info.plist` for macOS release builds only (excluding Dev and Preview) and handles incoming links in `YmuxApp`.

## 0.379.0

- **Antigravity (`agy`) auto-approve setting and chained command rule matching.**
  - Adds **Auto-approve Antigravity tool calls** in Settings → Advanced → **Antigravity approvals** (indexed in Settings search, default off). When enabled, non-read-only Antigravity sessions automatically approve ACP `session/request_permission` calls—including unsandboxed commands—and immediately drain queued approvals, while strictly enforcing read-only sessions and stat-cached explicit `permissions.deny` rules from `~/.gemini/antigravity-cli/settings.json`.
  - Upgrades `AgyApprovalRule` with safe top-level chained command splitting (`&&`, `||`, `;`, `|`, plus `2>&1`/`1>&2`) and multi-rule matching (`matchesAny`) so chained commands auto-approve when every segment matches an allowed rule, while rejecting command/process substitutions, subshells, background `&`, newlines, and file-write redirections.
- **Add "Reveal in Finder" for local files, artifacts, discussions, and reviews** ([#524](https://github.com/yixunx/ymux/issues/524)). Adds a consistent **Reveal in Finder** menu action (`FinderReveal`) across Artifacts (context menu and `⋯` menu), Goal Discussion and Markdown previews (file/Obsidian/attachment links and embedded media via an isolated WebKit listener), the Antigravity native panel (attachments, Markdown file links, read/edit/write tool rows, and output file footers), Guided Reviews (local checkouts, diff file headers, file editor, and sidebar menus), and theme README. Missing paths, web URLs, and remote host paths are excluded without triggering downloads.
- **Defer Antigravity right-panel feed rendering until after goal discussion switches** ([#525](https://github.com/yixunx/ymux/issues/525)). Moves `FeedPresentation.build`, diff generation, and visible Markdown segment parsing onto a per-session `AgentFeedBuilder` actor and defers initial native timeline mounting past the Goal Discussion flip transaction (`AgentFeedRenderer`), with generation-guarded cancellation across rapid switches, coalesced streaming updates, and stale scroll-attachment rejection (`AgentFeedScrollController.detachTimeline`).
- **Fix overflowing agent tabs expanding vertically in the right-panel inspector.** Restores `HStack` inside `NextAgentInspector.overflowAgentTabs`'s horizontal `ScrollView` (fixing a `v0.374.0` `LazyHStack` regression where goals with overflowing or >5 agent tabs expanded the tab bar to half the window height and squeezed the feed and composer).

## 0.378.0

- **Move goal ledgers under the primary project directory when routed or reassigned** ([#523](https://github.com/yixunx/ymux/issues/523)). When automatic goal routing selects a primary project or project reassignment changes it (across `updateGoal`, `setGoalProjects`, and goal creation/routing flows), ymux now stages and moves the goal's Markdown archive (`<goal-id>.md`, preserving user-authored outside notes), `assets/<goal-id>/` (attachments, draft attachments, inline-app snapshots and `state.json`), draft asset namespaces, and `review-media/<goal-id>/` into `<primary-project>/_ymux/goals/`. Old copies are removed only after SQLite persistence succeeds and the new export is written, with full rollback on staging or persistence failure, strict moved/remote single-writer enforcement, `lstat` symlink and unrelated-file overwrite guards, and idempotent startup migration for pre-existing locally owned goals still stored under `<data>/goal-ledgers`.
- **Sync project templates, skills, and docs with the retired `LOGS.md` workflow.** Updates new-project `PROJECT.md` templates, coordinator guidance, repository skills, and developer documentation to reflect living `PROJECT.md` cards without `LOGS.md`.

## 0.377.0

- **Fix Antigravity (`agy`) right-panel feed unable to load or scroll to earlier messages in tall windows.** Fixes a `v0.374.0` regression where sessions with ≤3 turns and >9 blocks hid the **Load earlier messages** button (because `hasMoreOlder` checked only `skippedEarlierTurnCount` and missed blocks truncated inside the earliest visible turn) and where upward trackpad or mouse-wheel scrolling did nothing when the initial 9 blocks did not fill a tall viewport (`scrollableHeight <= detachThreshold`). `FeedBuildResult` now tracks `skippedEarlierBlockCount` and `hasSkippedEarlierContent` (ignoring empty non-renderable leading turns) for accurate button visibility and counts; `AgentFeedScrollController` monitors scoped upward scroll-wheel events when the viewport cannot scroll further upward and steps cleanly above bottom when prepending from a bottom-pinned state so newly loaded messages stay visible without snapping back, while keeping `v0.374.0`'s O(1) initial windowing and switching performance intact.

## 0.376.0

- **Keep the goal lead first in right-panel agent tabs and agent lists.** Fixes an ordering bug where replacing a goal's lead (such as `fresh_lead` or **Start New Lead**) or reusing an older archived worker placed workers ahead of `Lead agent` in the right panel and discussion `To:` menu. `WorkspaceView.goalCanvasSessions` now pins the goal's current owner first while preserving creation order for remaining sessions, and `AgentActions.tabSessions` explicitly deduplicates and prepends the active owner ahead of workers and side chats.

## 0.375.0

- **Clearer selection highlight in Everforest Light.** Replaces Everforest Light's low-contrast `#eaedc8` selection fill (1.003:1 against the `#efebd4` sidebar) with a soft sage `#cfdcb9` highlight and slightly darker ink (`#364045` primary text/foreground, `#4d5b62` secondary text), making selected sidebar rows, navigation buttons, and agent tabs stand out cleanly while preserving >7:1 primary and ≥4.5:1 secondary text contrast.

## 0.374.0

- **Faster O(1) goal switching for active Antigravity (`agy`) goals and long discussions.** Keeps goal-switch latency flat as discussion history and `agy` session length grow.
  - **Bounded `agy` feed tail window and pre-slice building.** Reduces `FeedWindowState.defaultMaxBlocks` from 40 to 9 (loading 16 more blocks on scroll-up) and pre-slices tail turns/blocks in `FeedPresentation.build` before building earlier blocks or computing line diffs.
  - **Persistent window-level feed store and layout cleanup.** Moves `AgentFeedSessionStore` onto `WorkspaceWindow` with a 32-session LRU cap so caches and scroll anchors survive `agy ↔ Codex/Claude` switches (resetting bottom-pinned sessions back to the compact window on revisit), eliminates the double layout pass on mount, avoids redundant `NSTextView` AutoLayout invalidation and `AttributedString` allocation when not filtering, and guards `AgyACPSessions` from firing redundant `Coordinator` refreshes when switching to an already-connected session.
  - **O(1) long-discussion and inspector paths.** Scans only `discussion.visibleEntries` for inline apps and author names using a fast ASCII UTF-8 prefilter in `InlineApp.mayContainBlock`, caches `ActionChoiceHistory` and `MergedSidebar.peers`, indexes `WorkspaceView.goalCanvasSessions`, avoids copying full history arrays in `GoalDiscussion`, and skips `ViewThatFits` double-layout for multi-worker agent tabs.

## 0.373.0

- **Antigravity (`agy`) right-panel UI improvements** ([#521](https://github.com/yixunx/ymux/issues/521)).
  - **Step timestamps when known.** Displays subtle monospaced-digit timestamps across user messages, assistant replies, work group headers, individual expanded/surfaced tool and thought rows, background/status rows, and compaction dividers (with second-precision hover tooltips). Timestamp-less ACP `session/load` history replays are marked with `AgentFeedItem.timestampKnown = false` so synthetic replay timestamps are never shown.
  - **Full-width right panel.** Removes the 720 pt text width cap so prose, user cards, tool rows, diffs, and code blocks fill the entire right panel like TUI agent panels, and invalidates TextKit prose height when the panel width changes.
  - **Tool call arguments.** Records bounded, formatted tool call arguments in `AgentFeedItem.arguments` (preserving them across follow-up `tool_call_update` payloads that omit input and summarizing large edit/write file bodies when a diff is shown), displays them with a **Copy** action and line folding above diffs/outputs in expanded rows, and indexes them in `⌘F` filtering with automatic expansion.
  - **`⌘↩` composer send.** Replaces the right-panel `TextField` with a dedicated multiline TextKit 1 composer where plain `Return` inserts a newline (preserving IME composition) and `⌘↩` (or the configured Send shortcut, including keypad Enter) submits strictly within the right panel without leaking to Goal Discussion.
  - **Single compaction divider on manual `/compact`.** Tracks pending manual compaction and updates its `"Context compacted"` subtitle in place when the delayed post-compaction `usage_update` arrives on the next turn (e.g., `94k → 27k tokens`), preventing duplicate compaction dividers.
- **Keep stable application context in system/developer prompts across all providers** ([#522](https://github.com/yixunx/ymux/issues/522)).
  - **Antigravity (`agy` ACP):** Continues sending stable instructions via `_meta.antigravity.systemPrompt.append`, refreshes in place via `session/load` at idle turn boundaries when instructions change (falling back to a fresh ACP subprocess on error), removes stable-policy fallback from `wireText`, and stops marking system-prompt context as lost on compaction.
  - **Codex (`app-server`):** Removes per-turn `ymux.session-policy.*` injection and `viaTurn` fallback; refreshes changed or unconfirmed `developerInstructions` at idle turn boundaries via `thread/unsubscribe` followed by `thread/resume`.
  - **Pi:** Injects and updates stable context through `before_agent_start` structured `systemPromptOptions.sections.ymux` (with `systemPrompt` fallback for older Pi), keeping user prompts limited to transient per-turn context and preserving stable context across compaction.
  - **Claude Code:** Passes stable context via `--append-system-prompt-file` (stored `0600` in the session's private `0700` connection directory, falling back to `--append-system-prompt` when unsupported) with `--system-prompt-snapshot off`, removes stable-context injection from the plugin, and refreshes changed instructions at idle turn boundaries via a `#390`-safe `SIGHUP` graceful restart preserving permission mode and `ownWork` schedules.
  - **Transient context & accounting:** Keeps truly per-turn context (`managerInboxPrompt`, `otherManagerContext`, `<unseen_entries>`, and legacy pre-#464 routing) per-turn to preserve prompt prefix caching, and updates `ApplicationContextHistory` while keeping `state.json` backward-compatible.
- **Answer the questions Codex doesn't wait for.** Codex can ask something and go on working. Until now only its terminal showed that, folded away after 30 seconds and gone when the turn ended, so it was easy to miss. The question now has the same card as approvals and other questions, in **Needs you**, Inbox and the iPhone app.
  - **It stays until you answer or Dismiss it**, also after the turn, a reconnect or a restart of ymux. Your answer goes to the agent as a message; **Dismiss** closes the card without telling the agent. A question answered in Codex's terminal closes here too.
  - **It holds nothing else up.** The agent stays Running, and messages still reach it. Its lead gets an "Asked the user" note.

## 0.372.0

- **Redesigned Antigravity (`agy`) right-panel feed and faster session switching/streaming** ([#520](https://github.com/yixunx/ymux/issues/520)).
  - **Prose-first timeline layout.** Removes tool card borders and green success dots so assistant responses stand out full-width (max 720 pt) with complete Markdown rendering (headings, hanging-indent lists, inline code, horizontally scrollable fenced code blocks, and clickable links) powered by TextKit 1 (`NSTextView`). User messages—including automatic ymux prompts—share a unified `surface`-tinted rounded card without the `You` header label, stripping generated attachment path footers and displaying local image thumbnails and file chips.
  - **Folded tool groups and surfaced exceptions.** Adjacent tool calls and thoughts collapse into single-line summaries (e.g., `Read 7 files, called 2 tools`). Failed tools surface as a red `· N failed` badge on the group header; up to 3 file edits surface with real line-level Myers diffs (`+N −M`, `addedLine`/`removedLine` backgrounds); active in-progress/waiting tools remain visible. Large outputs (`output.txt` / truncated inline results) fold into the group while retaining size/`truncated` badges, 10-line expandable previews without inner scroll traps, verified full-output cache actions, and remote-safe file handling.
  - **Unified bottom dock, `⌘F` filter, and `New reply` pill.** Moves approval strips / height-capped standalone approval cards (`requestPlace`) and the default-collapsed segmented Steps bar above a single rounded composer with inline metadata (`Auto`/`Read-only`, token count, `Filter`, neutral Stop, Send). `⌘F` filters all raw timeline items, auto-expands matching groups and hidden fields with highlights, and restores prior fold state on close. Scrolling up shows a centered **↓ Latest** pill that updates to **↓ New reply** when a new assistant reply arrives.
  - **Switching and streaming performance.** Adds per-session `SessionFeedChannel` publishing in `LiveOutput`, stable `AgentFeedActionRouter` references, pure `YmuxCore` `FeedPresentation`/`FeedMarkdown` models with per-item caching, tail-turn windowing on a standard `VStack` with viewport-preserving prepend and `AgentFeedScrollController`, and removes `.id(s.id)` destruction in `NextInspector` and `RemotePanels` while isolating per-session drafts, expansions, filter state, and scroll anchors.
- **Answer Codex and Claude Code approvals and questions in ymux.** Their requests now have the card Antigravity's have, in **Needs you**, Inbox, the Goal manager and Quick chat pages and the iPhone app, so you no longer open the agent's terminal to answer. The terminal still asks too: the first answer counts and the other side closes.
  - **See what you approve.** The card shows the command and its folder, a file edit's diff or an MCP tool's arguments, and the agent's reason. **Allow for session** and **Always allow** say what they save before you press them. **Deny** refuses one call and lets the agent go on.
  - **Questions.** Claude Code's `AskUserQuestion`, with one or several questions, answers and previews, or an answer of your own; also Codex's blocking questions.
  - **Managed computers.** Where a managed plugin keeps personal plugins from approving, the card shows the request and its reason with **Answer in terminal**. Before, such an approval never reached ymux ([#272](https://github.com/yixunx/ymux/issues/272)). Questions are still answered in ymux there.
  - **Fixes.** A side chat's Antigravity approval said "Waiting for approval in Needs you" although Needs you didn't list it. Inbox called every approval a question. On iPhone, tapping the status bar to reach the requests at the top and answering one threw the page back to the newest post.

## 0.371.0

- **Smooth bottom-pinned scrolling and user-scroll auto-follow in the right-panel Antigravity feed.**
  - Replaces SwiftUI `ScrollViewReader` and its animated inner bottom anchor in `AgentSessionFeedView` with a dedicated `NSScrollView` controller (`AgentFeedScrollController`) that tracks flipped/unflipped document geometry and content insets directly.
  - Fixes three scroll and spacing glitches: `Thinking…` landing flush against the bottom divider with hidden scrollable space below when a turn starts, the latest message jumping upward with extra blank space when `Thinking…` disappears at turn end, and the bottom gap changing size after scrolling up and back down.
  - Implements real auto-follow pause/resume: scrolling up pauses auto-follow and shows the **↓ Latest** pill so incoming stream updates never yank you away from history, while scrolling back to the bottom, clicking **Latest**, or sending a message re-pins cleanly to the true bottom.
- **Show Antigravity tool results, clickable output file links, and full-output actions in the native feed.**
  - Extracts all ACP tool result shapes across both live streaming and `session/load` replay—including `resource_link`, embedded `resource`, string/object/array `rawOutput`, and `call_mcp_tool` results—while preserving tool titles across incremental updates.
  - Safely reads bounded UTF-8 previews (`O_NOFOLLOW | O_NONBLOCK`, regular files under Antigravity's `.system_generated/steps/` or `.system_generated/tasks/` only) for file-backed tool results and retains full untruncated inline outputs in a bounded per-session cache (30 items / 4 MiB).
  - Adds collapsed size/`truncated` badges and expanded footer controls (**Open `<filename>`**, **Open full output**, **Open in editor**, and **Copy** / **Copy path**), keeping remote host sessions safe from local filesystem probes while offering **Copy path**, **Open in VS Code** (when configured), and **Open preview**.

## 0.370.0

- **Direct Antigravity (`agy`) ACP integration, native discussion approvals, and developer activity feed.** Replaces the 7-channel external TUI helper (`ymux-agy`, global hooks/MCP, `statusLine`, PTY grid scraping, and bracketed paste) with a direct stdio `agy acp` client in `YmuxCore`.
  - **Direct ACP & per-session HTTP MCP.** Manages Antigravity sessions over `agy acp` (`initialize`, `session/new`, `session/load`, `session/prompt`, `session/cancel`, `session/set_config_option`) with a per-session Streamable HTTP MCP endpoint (`/agy-mcp/<sessionID>`) that auto-approves ymux's own tools without touching global `~/.gemini/config/` files. Supports live steering, zero-restart model/effort switching, read-only `plan` mode (with hard write-tool denial), compaction token-drop detection, background tasks/subagents, hibernation with `session/load` history replay, and opening idle sessions in the Antigravity TUI. Production releases safely clean up legacy `$YMUX_AGY_HELPER` entries from `~/.gemini/config/` on startup while preserving user-owned hooks and MCP servers.
  - **Native protocol approval cards in goal discussions.** Tool approval requests from Antigravity leads and workers now appear natively in the goal discussion's **Needs you** panel (and in Inbox, Goal manager, Quick chat, Standalone, and iPhone) with **Allow once**, **Allow similar** (**This session** or **Forever**, with smart rule suggestions and shell-chaining safeguards), **Deny**, and **View agent**. Saved permanent rules sync atomically to `~/.gemini/antigravity-cli/settings.json` and can be managed in **Settings → Advanced → Antigravity approval rules**.
  - **Compact developer feed in the right panel.** Displays streaming thoughts, Markdown messages, single-line collapsible tool cards (auto-expanding while running or failed, with `+N -M` inline diff badges), a pinned `update_steps` / plan progress bar (auto-collapsing when all steps finish and clearing stale checklists when work moves on), a live steer composer, and a one-line approval status strip when an approval is already surfaced in **Needs you**. Typography scales live with **Settings → Appearance → Terminal font size**.
  - **HostAPI & iPhone support.** Adds `session.feed`, `session.interrupt`, and `attention.answer` over HostAPI so remote `ymuxd` hosts stream Antigravity activity feeds and approvals to Mac and iPhone. Removes the retired `ymux-agy` helper binary from Mac and Linux builds.
- **Allow Quick chat and Goal manager setup with any connected provider.** Quick chat, **Set Up the Goal Manager…**, **New manager…**, **New worker…**, and **Ask aside** now work whenever their chosen or any enabled provider (such as Antigravity) is ready, even while Codex is disconnected, and `NewSessionView` preselects a ready provider instead of defaulting to an offline one.
- **Quiet recovery for missing Claude Code conversations.** Startup restoration and terminal attachment now detect persisted Claude Code conversations whose native transcript is gone (or whose CLI exits with `No conversation found with session ID`) without showing a repeating global `Session recovery` modal alert or retrying every 30 seconds. Finished goals clear any stale `activeTurn` and settle quietly as `Idle`; active goals mark the conversation unavailable and offer **Start New Lead** directly in the inspector, goal banner, and Inbox.

## 0.369.0

- **Redesigned Settings window and configurable keyboard shortcuts** ([#519](https://github.com/yixunx/ymux/issues/519)).
  - **System Settings–style sidebar and search.** Replaces the top tab bar with a searchable, grouped left sidebar (`General`, `Appearance`, `Keyboard Shortcuts`, `Notifications`, `Dictation`; `Models`, `Phone`, `Remote Hosts`; `Advanced`) with tinted SF Symbol badges and a wider default window. Searching finds pages, individual settings, and shortcuts, and jumps straight to them.
  - **Keyboard Shortcuts page.** Lists the global hotkey, all in-app menu/navigation/Inbox/Goal/Agent/View/Window shortcuts, and Review single-key shortcuts as configurable—plus fixed macOS, editing, list, and dialog shortcuts as read-only searchable entries. Search by action name, typed key text (e.g. `cmd+k`), or live key-combination capture; click any shortcut pill to record (`Esc` cancels, `Delete` clears), resolve same-scope conflicts inline with **Replace** or **Cancel**, and reset individual rows or all shortcuts to defaults. Changes take effect immediately across menus, `prefersMainMenu`, tooltips, hints, and Review single-key handlers, and persist as overrides so existing configs keep their defaults. `Help → Keyboard Shortcuts` (`⌘/`) now opens this page directly.
  - **Per-pane polish.** `Notifications` and `Dictation` now have dedicated sidebar pages; `Models` uses grouped cards with provider counts, wrapping effort chips, and an inline model filter; `Appearance` uses an adaptive 2–4 column theme grid; `Phone` uses consistent section footers; `Remote Hosts` integrates host actions and `Add Remote Host…` cleanly into grouped cards; `Advanced` adds `Choose…` pickers and found/missing indicators for CLI tool paths.
- **Recognize wrapped Antigravity mode hints and retry as soon as the editor clears.**
  - Tightens `AgyInput.hasDraft` (on both Ghostty and `ymuxd` PTY grids) to match column-zero editor border rules of equal width, check wrapped rows against known mode hints (including wrapped `...` abbreviations), preserve leading indentation so separator lines inside a draft can't look like an empty box, and fail closed on unrecognized panels.
  - When goal delivery is backing off solely because of an Antigravity draft refusal and the session is idle with no pending approval or paste, the next maintenance pass checks whether the editor is now empty and retries immediately instead of waiting out the remaining backoff window (while still re-checking the active grid before pasting).

## 0.368.0

- **Isolate nested Antigravity (`agy`) CLI invocations from their parent session.** When an agent inside a managed Antigravity session runs a nested `agy` command in its shell, inherited `YMUX_AGY_*` variables no longer route the child CLI's hooks, `statusLine`, or MCP server back to the parent session or trigger a false `Antigravity opened a different conversation` lockout.
  - Both Ghostty and headless PTY launches (`ymuxd`) export `YMUX_AGY_TUI_PID=$$` before `exec`, and the shared `ymux-agy` helper checks `getppid()` against `YMUX_AGY_TUI_PID` before opening `connection.json` (returning `{}` for nested hooks and exiting immediately for nested `agy-status` and `mcp` servers).
  - Strips stale `YMUX_AGY_*` variables from login-shell discovery, Codex host, and non-Antigravity terminal launches while preserving first-conversation adoption, native subagent filtering, and genuine in-TUI conversation-switch detection.
- **Surface Antigravity connection failures immediately and clear stale turns.** If an Antigravity launch fails or switches to another conversation mid-turn, ymux now immediately invalidates that launch's binding, ends the lost turn as interrupted and returns unconfirmed deliveries, stops accepting heartbeats/callbacks from the failed process, marks the session `Unknown` (`not connected`), and surfaces a single actionable **Antigravity disconnected** notice under **Needs you** with **Open terminal** and (for local leads) **Restart lead**.
  - Clarifies the top-right service status label to **Codex connected** so it is not mistaken for an Antigravity session's connection, refines Antigravity approval notices on the goal page (**needs tool approval** / **Open terminal**), and reminds Antigravity agents to invoke eager `mcp_ymux_…` tools directly by full name rather than `call_mcp_tool`.

## 0.367.0

- **Close a Goal manager conversation with ⌘W.** When a workspace window is key without an attached sheet, showing a Goal manager conversation, and more than one conversation is open, **⌘W** (`Workspace → Close Goal Manager Conversation`) now closes the current conversation—including the oldest one—instead of closing the window. On other pages, with only one conversation left, or in auxiliary panels (Settings, Keyboard Shortcuts, Quick Switcher), **⌘W** keeps its usual `Window → Close` behavior. Also allows **⌘W** to pass through the read-only discussion web view and closes the borderless Quick Switcher panel cleanly.
- **Step through the sidebar with ⌘J / ⌘K and move Needs You & Ask Aside shortcuts.**
  - **⌘J / ⌘K** (`Go → Next / Previous Sidebar Item`) now step down and up through visible selectable sidebar items from anywhere in the workspace (matching `↑` / `↓` order across the top navigation pages, Goal manager, Quick chat, goals, and reviews, skipping section headers and collapsed children, without stealing focus; disabled while Inbox mode replaces the sidebar).
  - **⇧⌘J / ⇧⌘K** replace `⌘J` / `⇧⌘J` for **Next / Previous Thing That Needs You** (and keep working as aliases alongside `⌘N` / `⌘B` in Inbox mode).
  - **⌥⌘K** replaces `⇧⌘K` for **Goal → Ask Aside**, avoiding the conflict with `⇧⌘K`. Menu items, **Help → Keyboard Shortcuts** (`⌘/`), tooltips, archive notices, and documentation are updated to match.

## 0.366.0

- **Goal manager running status stays on the sidebar icon** ([#518](https://github.com/yixunx/ymux/issues/518)). When multiple Goal manager conversations are open, running rows now use the left icon's working color and `play.fill` badge—matching single Goal manager and goal rows—instead of showing an extra trailing spinner next to the title.
- **Cancel session recovery when a conversation closes during startup.** Closing a Goal manager conversation while ymux is still restoring sessions after startup no longer triggers a spurious `Session recovery ("Goal manager"): Choose an active Antigravity session.` alert or recreates closed terminal bindings. The same cancellation guards now cover Antigravity, Pi, Claude Code, and Codex startup and supervision recovery paths while preserving real failure notices and archived worker reuse.
- **Repository folders extend Antigravity workspaces and can be configured by agents.** New and resumed Antigravity sessions on Mac and `ymuxd` now include the host's **Repository folders** in `--add-dir` and `trustedWorkspaces` (falling back only to `$GIT_ROOT` when the list is empty, never `~` or guessed folders). These folders expand access without restricting agents to them. Goal managers and leads can now read and update them on request via `ymux_list_repository_folders` and `ymux_set_repository_folders` (persisting to Mac Settings or `ymuxd`'s `repository-folders.json`).

## 0.365.0

- **Antigravity background tasks stay tracked across turns and wakeups.** When an Antigravity (`agy`) lead or worker runs a long command in the background and ends its reply to wait for completion, ymux no longer treats the non-final `Stop` as an interrupted turn or queues a spurious "No active work or next step is recorded" reconciliation.
  - **Background work tracking.** ymux now records Antigravity's running background task count from `statusLine` (`task_count`) and non-final `Stop` hooks in the shared background-task state, so goal reconciliation, sidebar status, fresh-lead checks, hibernation, restart warnings, `ymux_inspect_session` (`ownWork` / `backgroundTasks`), and remote/phone summaries all reflect the ongoing work.
  - **Input box detection and clearer paste refusals.** While background tasks are running, `agy` 1.6.4 renders a ruled task list below the input box. Both Mac and Linux PTY backends now recognize those timestamped task rows so new messages can be sent during the wait instead of failing with "Antigravity's prompt box isn't ready". Delivery refusals now report the specific reason (tool approval pending, previous paste unacknowledged, terminal not idle, screen unavailable, input box unrecognized, or draft present).
  - **Background wakeups don't overwrite session intent.** When a finished background task wakes `agy`, ymux checks the transcript's latest step against `initialNumSteps` (falling back to the last input digest) so the repeated `lastUserInput` is no longer recorded as a new interactive terminal prompt.
- **Clear settled goal delivery warnings.** The yellow "ymux hasn't been able to send the lead agent its latest update" banner is now hidden for goals with no remaining unsent review or feedback, and manager delivery backoff is cleared once none of that manager's goals have pending updates.

## 0.364.0

- **Antigravity from iPhone, on remote hosts and in goal moves** ([#515](https://github.com/yixunx/ymux/issues/515), the last step of [#506](https://github.com/yixunx/ymux/issues/506)).
  - **iPhone.** You can now send prompts to agy sessions, reply to goals that agy leads and complete their actions. The phone's model menus and default model offer agy too. The sessions still run on the Mac.
  - **Remote hosts.** ymuxd on Linux now ships the `ymux-agy` helper and can run agy sessions in its terminals. A host discovers its own agy (1.6.4 or newer, installed and signed in by you) and lists its models. As with Pi, you turn on a host's agy models on the Mac. This was tested with a stand-in agy, not a real one on Linux.
  - **Goal moves.** Goals with agy sessions or agy leads can now move between hosts. Before the move, ymux reads each agy conversation with `agy acp`'s `session/load` and packs the visible messages. On the destination, each session starts a new agy conversation and reads the previous one with `ymux_read_handoff`. Nothing in `~/.gemini` is copied. If the destination lacks agy or a needed model, ymux refuses the move before anything changes.
  - **Read-only sessions are still refused.** agy can't enforce read-only access.

## 0.363.0

- **Close an extra goal manager conversation in one click** ([#517](https://github.com/yixunx/ymux/issues/517)). In a conversation you started with **New Conversation**, the toolbar's Clear button is now **Close conversation**. It closes the conversation in one click instead of through the ⋯ menu. A conversation with messages moves to Past Sessions, and an empty one is removed. The main goal manager conversation keeps Clear. The iPhone Manager tab works the same way. **Clear** in the ⋯ menu and `/clear` work as before.

## 0.362.0

- **Antigravity sessions work outside their folder, and say what they're waiting for** ([#514](https://github.com/yixunx/ymux/issues/514)). These fixes come from a first real trial of agy leads and workers.
  - **Files outside the session folder.** Writable agy sessions now edit files outside their session folder without asking, because ymux passes `allowNonWorkspaceAccess` for each session. Your `settings.json` isn't changed.
  - **Shell commands outside the session folder.** The project's registered workspaces and ymux's attachment folders are added with `--add-dir`. agy's Auto mode keeps its shell sandbox, so agents are told to run commands in their other assigned folders outside the sandbox from the first attempt, instead of failing first.
  - **Approval notices say what is waiting,** for example "Create file …/.git/info/exclude (outside workspace)" or "Run python3 -m unittest (outside sandbox)". They never include command lines, file contents or names that look like secrets.
  - **Final reports arrive whole.** A worker's final reply no longer loses its middle (`<truncated N bytes>`): ymux now reads agy's full transcript.
  - **Session details.** `ymux_inspect_session` reports an agy session's approval, pending steer, pending paste and running tools.

## 0.361.0

- **Copy a goal's link** ([#512](https://github.com/yixunx/ymux/issues/512)). A goal's right-click menu in the sidebar, and its ⋯ menu on the goal page, now have **Copy Link** under Rename…. It copies `[title](ymux://goal?id=…)`, which a discussion shows as a link with the goal's current title and status, so you no longer copy the name through Rename to refer to a goal elsewhere. On iPhone the goal page's **More** menu has the same item. Agents' `goal_link` uses the same format.
- **Agents may use inline apps more widely** ([#513](https://github.com/yixunx/ymux/issues/513)). The instructions used to suggest an inline app only when you had to decide many items one by one. Now they suggest one whenever it makes an explanation clearer or a reply easier, for example to compare designs side by side, explore a chart or tune parameters, but not for something a sentence or a yes/no choice answers. The `inline_apps` guide, the `ledger_message` description and docs/inline-apps.md say the same.

## 0.360.0

- **Antigravity can run every kind of session on the Mac** ([#511](https://github.com/yixunx/ymux/issues/511)). Step 1 (0.359.0) allowed only workers. Now agy can also be a goal's lead (including a replacement or fresh lead), the goal manager (including additional conversations), Quick chat, a side chat or a standalone session. Messages you send to a busy agy manager or lead arrive before its next model call, without stopping its turn.
  - **Hibernation.** Idle agy agents hibernate like Claude Code agents and resume the same conversation.
  - **Model and provider changes.** **Change model** switches an agy session to another agy model or effort on the same conversation. It also hands a session over to or from Codex, Claude Code or Pi. ymux reads agy's conversation for the handoff with `agy acp`'s `session/load`, which sends nothing to the model.
  - **Pickers.** The New goal, Quick chat, scheduled goal and local task menus now offer agy models.
  - **Still refused.** Read-only sessions are refused because agy can't enforce read-only: its Auto mode approved writes outside the workspace. Remote hosts (ymuxd), goal moves and iPhone messages to agy sessions are also refused (step 3, [#506](https://github.com/yixunx/ymux/issues/506)), each with a reason.

## 0.359.0

- **Antigravity CLI workers on the Mac** ([#506](https://github.com/yixunx/ymux/issues/506)). ymux can now run [agy](https://antigravity.google) (Antigravity CLI 1.6.4 or newer) as a writable worker on this Mac. The worker runs agy's own terminal UI in its ymux terminal, and it uses ymux's tools through an MCP server. Messages reach it while it's idle, and also while it's working: a steer arrives before its next model call. Its turn ends, context use, approvals and Esc show in ymux as for other workers, and it resumes its conversation after ymux restarts.
  - **Turn models on first.** agy's models appear in **Settings → Models → Antigravity**, all turned off until you enable them.
  - **What the first worker changes.** It adds a ymux hook entry and a `ymux` MCP server to `~/.gemini/config` and keeps one backup of each original file. These entries do nothing outside ymux. Workspace trust and the status line apply only to the worker's own process, so `settings.json` isn't changed.
  - **Sign-in.** ymux never reads agy's credentials. If agy is signed out, run `agy login` in a terminal.
  - **Not supported yet.** agy can't yet run read-only sessions, goal leads, the goal manager, Quick chat or side chats. It also can't yet switch models or hand off, run on remote hosts (ymuxd), move with a goal, or take messages from iPhone. Each of these is refused with a reason.

## 0.358.0

- **Settings no longer redraws while agents work** ([#510](https://github.com/yixunx/ymux/issues/510)). With Settings open, every context update from a running session made the Settings window recompute its tabs and re-read the model list. Under heavy load, this could make the app stall. Settings now updates only when something it shows changes. In a test with one session updating every 200 ms, the main thread's work with Settings open dropped by about 95%.

## 0.357.0

- **Archived Claude and Pi workers can be reused** ([#509](https://github.com/yixunx/ymux/issues/509)). `ymux_reuse_worker` always failed for a Claude or Pi worker with "Choose an active terminal-hosted session", so leads had to start a new worker and lose its context. ymux now checks the worker's saved record. If its last turn ended, the worker is unarchived, and the next instruction continues its old conversation. A worker whose last turn isn't confirmed is still refused, with an error that says what to do.
- **Clearer instructions for agents** ([#508](https://github.com/yixunx/ymux/issues/508)). Following up on #507, the prompts in `prompts/` are easier to read and more consistent. A goal's agent is always called its lead. Subagents are described the same way for every provider. The goal manager's longest paragraph is split up. Sentences about instructions a new conversation never saw, and repeated rules, are gone. Managers started with `ymux_start_manager` now get their own text (`prompts/sessions/subordinate-manager.md`), without the goal manager's on-demand rules. The manager text and the docs also now say correctly what wakes a goal's lead while the goal waits on you: worker results, subgoal changes, local task results, due checks and watch changes still do.

## 0.356.0

- **Talk to the goal manager about two things at once.** While the goal manager is busy, press **⌘T** (or **+ New conversation** in the toolbar, or ＋ on iPhone) to start another conversation with it. Each conversation has the same tools and sees the same goals, but keeps its own messages and draft. The sidebar lists them side by side as **Goal manager (…)**, named after your first message; right-click one to rename, show it in the agent panel, clear or close it. With one conversation, everything looks as before. **Close** keeps the conversation in Past Sessions and hands its goals, lead agents and unread mail to the oldest open one. **Restore** opens a past conversation next to the others, and replaces the current one only when it's the only one and still empty. Messages that don't name a conversation (from older iPhone versions, `ymux --message-manager` or an agent) go to the oldest open one. On iPhone, tap the title to switch.
- **Send to Claude while it's working without stopping it.** In the goal manager, Quick chat and side chats, a message you send while Claude is mid-turn used to interrupt the turn. Claude now reads it when its current tool returns, or with the next turn if this one ends first.

## 0.355.0

- **What ymux tells agents is now readable Markdown** ([#507](https://github.com/yixunx/ymux/issues/507)). The instructions each kind of session gets (goal manager, goal lead, worker, Quick chat, Ask aside), the `ymux_guide` topics, the guided-review writing guide and the notes for remote hosts and Pi used to be string literals spread across the Swift code. They're now Markdown files in [`prompts/`](https://github.com/yixunx/ymux/tree/main/prompts), compiled into the app and `ymuxd`, so the files are exactly what agents get. [`prompts/README.md`](https://github.com/yixunx/ymux/blob/main/prompts/README.md) says which session gets which file and when, and `prompts/rendered/` has the complete text for each role, plus every tool's description in `tools.md`. Nothing agents receive changed: the text is the same, byte for byte.

## 0.354.0

- **Inbox lets you read before you reply** ([#505](https://github.com/yixunx/ymux/issues/505)). Opening Inbox, or moving to another item or request, used to put the cursor in the reply box and expand it, which took room from the goal's discussion. The discussion now has the focus, and the reply box stays compact. If you have an unsent draft, the box shows **Draft** and its first line. Click the box, click **Reply** or press **⌘R** to start typing.

## 0.353.0

- **Clearer notices when a provider drops a model or effort** ([#504](https://github.com/yixunx/ymux/issues/504)). After a model refresh, ymux said an enabled model "is no longer offered" even when only one of its efforts went away, and always asked you to enable another. Now it says whether the model is still available and which efforts remain, or that the whole model is gone. It also says whether you need to do anything: it names the default, Quick chat, Ask aside, scheduled goal or open goal that used the lost choice and what to change, or says no action is needed.

## 0.352.0

- **Claude models in use survive a Claude Code release** ([#503](https://github.com/yixunx/ymux/issues/503)). Claude Code lists its models by alias, so when it moved `opus` and `sonnet` to newer models, the older IDs left ymux's model list, and the default model, Quick chat and leads that used them stopped working. ymux now keeps a model that your settings, goals or agents still use, marked "older model" in Settings. If a model or effort in your settings can't be used any more, ymux says so when it refreshes the models. It no longer waits for a lead to fail.
- **A new lead starts even if the old lead's model is gone.** When ymux replaces a lead and the old lead's model can't run any more, the new lead uses the default model. The goal's discussion says which model it replaced. Goals already left without a lead this way recover on their own, and "Ask for an update" starts one too.
- **Claude API errors are shown.** When a Claude turn fails with an API error, for example a gateway that doesn't serve a model yet, the goal shows the error instead of only "Claude Code ended with error".

## 0.351.0

- **Leads aren't told about the same missing discussion over and over** ([#502](https://github.com/yixunx/ymux/issues/502)). When a lead's conversation lacked older discussion entries, every reply prompt said so again. ymux now says it once per conversation, and again only when the missing entries change, for example after another compaction. The recent entries ymux sends after a compaction now say why they are there, and leave out empty fields.

## 0.350.0

- **A `claude` or `pi` that quits at once can't take ymux down with it.** ymux asks both which models they offer. If the program ended before it read the question, for example because its installation is broken, ymux could be closed by the system. The model refresh now reports an error instead.
- **`pi` is recognized reliably.** On a busy computer, ymux could miss the version `pi` had just printed and say it couldn't read it.
- **Stopping the control socket no longer risks closing another file.** ymux closed the socket's descriptor twice, and by the second time its number could belong to something else.

## 0.349.0

- **Your choice on a remote host's local task request shows at once.** If you chose what to do with a local task request, such as declining it, just as ymux was updating that host's page, the page could show the request as still waiting until the host next changed. ymux now updates the page again with your choice.
- **Faster builds and releases.** Both versions of the app now share almost everything they compile, the tests run in several processes at once, and the release is compiled while the tests run. No test or release check was removed.

## 0.348.0

- **Theme changes repaint the whole window at once** ([#496](https://github.com/yixunx/ymux/issues/496)). Switching themes used to change the discussion a moment after the rest of the window, so the message cards and text visibly jumped after the sidebar and the terminal. ymux now draws the discussion in the new colors first, then changes the whole window, the terminals and the discussion together, also between light and dark themes. The window's own light or dark appearance changes in the same update, which also removes a brief flicker when switching between light and dark. The fades from 0.345.0 are gone. This works on goal pages, Goal manager and Quick chat; if you switch very quickly, ymux changes the theme directly.

## 0.347.0

- **More room below the sidebar buttons** ([#501](https://github.com/yixunx/ymux/issues/501)). The gap between the top sidebar buttons and Goal manager now matches the spacing between goal groups, so Goal manager and Quick chat sit clearly apart from the buttons at every sidebar width.

## 0.346.0

- **A new request no longer pushes the discussion down.** When a lead posted a message together with a new Needs you request while you had the goal open, the request bar appeared first and pushed the whole discussion down, and only then did the new message appear. Now the discussion stays in place as the bar opens and goes straight to the new message. If you were reading earlier messages, you keep your place.

## 0.345.0

- **Theme changes fade the whole window** ([#496](https://github.com/yixunx/ymux/issues/496)). The fade added in 0.342.0 only touched the discussion's text and cards, while the sidebar, the discussion background and the terminal still snapped, so it was hard to see. Switching between two dark themes or two light themes now fades the workspace, the discussion and the terminal together over 140 ms. Switching between light and dark, and Reduce Motion, still change instantly.

## 0.344.0

- **Typing an answer to a request no longer makes the discussion jump.** When you typed a reply to a Needs you request and sent it, the line above the reply box disappeared first, so the discussion slid down a little, and only then did the request close and your reply appear. Now the reply box, the Needs you panel, the sidebar and the discussion update together and the discussion goes straight to your reply.

## 0.343.0

- **⌥⌘G opens the Goal manager page** ([#498](https://github.com/yixunx/ymux/issues/498)). **Workspace → Open Goal manager** (⌥⌘G) now shows the full Goal manager page and selects it in the sidebar, the same as clicking it there, from any page including Quick chat and Inbox. ⇧⌘M is now labeled **Show Goal manager in panel** and still opens the manager beside the current page. ⌥⌘G also works while a terminal or its find bar has focus; ⌘G and ⇧⌘G still find the next and previous match.
- **The Inbox scope menu's caret lines up with its title** ([#499](https://github.com/yixunx/ymux/issues/499)). The caret after "All goals" sat below the text and disappeared when a long group name was truncated. It's now centered beside the title and stays visible.
- **Goal manager and Quick chat are sidebar rows again** ([#500](https://github.com/yixunx/ymux/issues/500)). Inbox, Overview, New goal and Scheduled stay as bordered buttons, two by two at the default width. Goal manager and Quick chat are back to plain rows below them, above your goals, so they look like the goal discussions they are. Quick chat's icon no longer touches its title.

## 0.342.0

- **Long pastes become an attachment** ([#497](https://github.com/yixunx/ymux/issues/497)). On Mac, pasting 8,000 characters or more into a reply box, or enough to take the message past its 32,000-character limit, now adds the text as a `Pasted.txt` attachment instead, so the message can still be sent. Shorter pastes are inserted as text as before. To paste the text itself, undo and choose **Edit → Paste as Text** (⌥⇧⌘V). This works in goal discussions, direct messages, Quick chat, the Goal manager and guided review comments.
- **The toolbar title fits after switching pages** ([#495](https://github.com/yixunx/ymux/issues/495)). Switching between pages could leave the title cut short, such as "Goal m…", with plenty of room, or sitting too far from the sidebar. The title is now measured for each page.
- **Theme changes ease in** ([#496](https://github.com/yixunx/ymux/issues/496)). When you switch themes, the discussion's messages now fade into the new colors over 180 ms instead of snapping a few frames after the rest of the window. Switches between light and dark, and Reduce Motion, still change instantly.

## 0.341.0

- **Sidebar rows keep their height** ([#493](https://github.com/yixunx/ymux/issues/493)). A goal with a one-line title could suddenly become as tall as a two-line title after switching groups or adding a review, until you scrolled it out of view and back. Rows are now measured at the width they're actually shown at; titles that really wrap still get two lines.
- **Click a compact Needs you request to expand it** ([#494](https://github.com/yixunx/ymux/issues/494)). In the compact Needs you panel on smaller windows, clicking a truncated request's text now expands it, the same as its chevron, and clicking again collapses it. Before, clicking the text left it on one line, and expanding it afterwards showed empty space instead of the wrapped text. Right-click a request to copy it or to jump to where it was asked.

## 0.340.0

- **Choosing an option shows the reply you sent** ([#492](https://github.com/yixunx/ymux/issues/492)). After a quick reply, whether a single choice, a multi-choice Send or a button in the Needs You panel, the discussion now scrolls to the bottom and shows your reply, the same as sending a typed reply. Before, it stayed where the question was, with the new reply out of view. This applies on Mac and iPhone, and the Needs You panel still closes without a jump (#491).

## 0.339.0

- **Answering a request with a quick reply no longer makes the discussion jump** ([#491](https://github.com/yixunx/ymux/issues/491)). When a quick reply, Done or a typed reply answered the last open request, the Needs You panel closed and the discussion jumped up by the panel's height for a frame before snapping back. Now the message you answered stays in place while the panel closes, and your selection and unsent draft are kept.

## 0.338.0

- **Changing the theme no longer flickers** ([#487](https://github.com/yixunx/ymux/issues/487)). A theme change used to reload the discussion, which showed its top for a moment before scrolling back. Now only the colors change, and your place, selection and reply draft stay where they were. This also applies to the goal manager and quick chat. The toolbar no longer shows the goal's title twice after a theme change.
- **The focused-pane outline is off by default** ([#488](https://github.com/yixunx/ymux/issues/488)). The accent outline around the focused pane, and the reply box's accent border, now only show when you turn on **Settings → Appearance → Highlight the focused pane**. ⌘1–⌘5 and ⌘R move focus as before.
- **The sidebar's top buttons fit in less space** ([#489](https://github.com/yixunx/ymux/issues/489)). Inbox, Overview, Goal manager, New goal, Quick chat and Scheduled are bordered buttons, two to a row wherever both fit. At the default sidebar width they take 3 rows instead of 6, and a narrow sidebar puts the ones that don't fit on rows of their own. The Scheduled goals button now reads "Scheduled".
- **The Needs you panel is compact on laptop screens** ([#490](https://github.com/yixunx/ymux/issues/490)). On a goal page shorter than 1,100 pt, each request takes one line (two when it's the only one), a chevron shows a cut-off request in full, and "Show N more" sits in the panel's header. With three long requests in an 850 pt window, the panel takes 112 pt instead of 222 pt. Taller windows look as before.

## 0.337.0

- **Changing the theme no longer freezes ymux with a remote host** ([#486](https://github.com/yixunx/ymux/issues/486)). With a remote host connected, every theme or text-size change rebuilt the remote view and checked this Mac's file system for each worktree on the host. Paths under `/home` go through macOS's automounter, so with 36 remote worktrees this took about half a second each time. ymux now uses the host's links as they are. Rebuilding the remote view took about 0.2 ms instead of 400 ms in a test with 36 remote worktrees.

## 0.336.0

- **Typing no longer stalls in a large workspace** ([#485](https://github.com/yixunx/ymux/issues/485)). With many Claude agents and hundreds of goals, typing could pause for a tenth of a second or more every few seconds. On a test workspace of 500 goals, 1,600 sessions and 30 agents, a key now waits at most about 5 ms, down from about 100 ms. ymux's regular check for agents with waiting work takes about 0.5 ms instead of about 100 ms, goals in Background no longer rebuild the sidebar after every agent change while you type, and the agents' connections to ymux are served off the main thread. While you type, a Background goal's status can show up to 2 seconds later.
- **A log of short stalls** ([#485](https://github.com/yixunx/ymux/issues/485)). ymux now writes main-thread stalls of 100 ms or more to `main-thread-stalls.log` in its data folder (`~/Library/Application Support/ymux/`), with whether ymux was in front and whether you were typing. At most once every 30 seconds it adds the functions the main thread was in. The log has no prompts, terminal text or file paths.
- **Show earlier messages keeps your place** ([#483](https://github.com/yixunx/ymux/issues/483)). After you load earlier messages, by clicking or with Return, the post you were reading stays where it was and the loaded messages appear above it, so you can keep scrolling up. This works in goal discussions, the goal manager and quick chat on the Mac, and in goal discussions and the Manager on iPhone.
- **An app can answer a request** ([#484](https://github.com/yixunx/ymux/issues/484)). A lead can link an interactive app in its post to one of its requests. When you send from that app, your message is the reply to that request, and the request leaves your list, as if you had typed the reply there. The confirmation on the Mac and on iPhone names the request. If the request was already answered or changed, Send posts an ordinary reply.

## 0.335.0

- **Folder links open in Finder** ([#482](https://github.com/yixunx/ymux/issues/482)). A link to a folder on this Mac in a goal's discussion, a request, an artifact or a guided review did nothing when clicked. It now opens the folder in Finder, also for folders inside an Obsidian vault. File links open as before.

## 0.334.0

- **A stalled GPU no longer hangs ymux** ([#481](https://github.com/yixunx/ymux/issues/481)). With the screen locked, the GPU can stop finishing work. If ymux then closed a terminal, for example when a goal's lead was replaced, the whole app could hang until you force quit it. Closing a terminal now ends its process right away and releases the terminal later, once nothing waits on the GPU. A terminal whose GPU work is stuck only stops drawing, also while you resize its window. Everything else keeps running.
- **A log for the next hang** ([#481](https://github.com/yixunx/ymux/issues/481)). If ymux's main thread is blocked for 30 seconds or more, ymux writes when it started, how long it lasted and every thread's stack to `main-thread.log` in its data folder (`~/Library/Application Support/ymux/`), and notes when it recovers. Time asleep doesn't count. The log has no prompts, terminal text or file paths.
- **No busy thread after a remote host disconnects** ([#481](https://github.com/yixunx/ymux/issues/481)). When a remote host's connect command had ended, a background thread could keep one CPU core busy until ymux let go of the connection.

## 0.333.0

- **Past sessions for the goal manager and quick chat** ([#479](https://github.com/yixunx/ymux/issues/479)). Both pages have a Past Sessions tab with your earlier conversations. Search their messages, read one, or restore it: the agent continues the same Claude Code, Codex or pi conversation, and the one you were in is kept. Conversations you cleared before this version are listed when the agent still has their transcript.
- **Clear keeps the conversation.** Clear conversation now moves it to Past Sessions with its attachments instead of deleting it, also from the iPhone. Nothing expires by itself. You can delete one conversation, or all older than a month, three months or a year.
- **Links to other goals** ([#478](https://github.com/yixunx/ymux/issues/478)). When an agent mentions another goal, ymux shows that goal's current title and status, and its host when it's on another one. Click it to open the goal. This works in discussions, requests, Inbox, reviews, artifacts, the goal manager and on iPhone, and for bare goal IDs in messages you already have. On iPhone, a goal on one of your Mac's remote hosts keeps the agent's own words and opens only on the Mac. Goal links whose titles contain parentheses or brackets are no longer shown as math.
- **Allow a denied action on a remote host too** ([#477](https://github.com/yixunx/ymux/issues/477)). When Claude Code's auto mode or Codex's automatic reviewer denies something an agent wants to do on a remote host, the request in the goal and in Inbox now has Allow, Allow Similar Too and Don't Allow, as for agents on this Mac. The host sends your message straight to the agent that was denied. If the connection drops as you click, the request says what is known once it's back, and nothing is sent twice. Update ymuxd on the host in Settings → Remote hosts first.
- **Agents on a remote host can't use ymuxd as you** ([#477](https://github.com/yixunx/ymux/issues/477)). A program that an agent started there can still read goals through `ymuxd connect`, but can't send messages, type in terminals or approve anything.
- **Leads can reopen a side goal** ([#480](https://github.com/yixunx/ymux/issues/480)). A goal's lead can reopen a completed side goal that its goal started on the same host and send a follow-up in one step. Both discussions link to each other, and the side goal keeps its history and usual closing rules. Ordinary messages still leave completed goals closed.

## 0.332.0

- **Allow a denied action from the goal** ([#477](https://github.com/yixunx/ymux/issues/477)). When Claude Code's auto mode or Codex's automatic reviewer denies something an agent wants to do, the lead now asks you in the goal, and the request has Allow, Allow Similar Too and Don't Allow. You see the exact message first. Allow sends it as yours, straight to the agent that was denied, once its current turn ends. Auto mode still decides about the next try. If it says no again, the request says so and opens that agent's terminal. This works for agents on this Mac. Commands that are too long or have hidden characters, and Codex file changes and MCP calls, can only be answered in the terminal.
- **Fewer needless reminders to a goal's lead.** While an agent waited for you at a question or a permission dialog, its lead could be told "No active work or next step is recorded", again for each new dialog. Waiting for your answer now counts as the goal's next step.
- **Requests from remote hosts show 0 and 1 correctly.** In an agent's request from a remote host, the numbers 0 and 1 could appear as `false` and `true`.

## 0.331.0

- **The approval card from 0.330.0 is gone** ([#477](https://github.com/yixunx/ymux/issues/477)). When Claude Code's auto mode blocks an agent's action, ymux no longer holds the call or offers Approve Once, and Settings → Advanced → Blocked actions is removed. The agent sees the denial right away and continues or asks you, as in 0.329.0. A simpler way to tell an agent to go ahead, from the goal's discussion, is being worked out in the issue.

## 0.330.0

- **Approve a blocked action from ymux** ([#477](https://github.com/yixunx/ymux/issues/477), first phase). When Claude Code's auto mode blocks an action of an agent on your Mac, a card now shows the exact call on the goal's page, in Inbox and above the agent's terminal. Approve Once runs that one call without another review and the agent carries on with its result; Decline can include a note. Your deny and ask rules still apply, and nothing else is allowed. The agent waits 10 minutes by default (Settings → Advanced → Blocked actions), and you can decide for 30 minutes. Where an organization allows only its own hooks, the card says that ymux can only tell the agent you agreed, and auto mode reviews the call again. Agents on remote hosts, Codex and pi work as before.

## 0.329.0

- **Mark as Done stays visible in a narrow window** ([#476](https://github.com/yixunx/ymux/issues/476)). When a goal's toolbar buttons don't all fit, the side chat button now moves into the » menu first, and Mark as Done (or Reopen) stays, as an icon when space is tight. On a review's page, Hide gives way to Mark as Done the same way. Wide windows look the same as before.
- **Less text under a goal's title** ([#475](https://github.com/yixunx/ymux/issues/475)). The line no longer repeats the goal's status, such as "Needs you · Agent working". It shows the lead's model and the project, plus the host for a remote goal.

## 0.328.0

- **Right-click anywhere on a sidebar row** ([#474](https://github.com/yixunx/ymux/issues/474)). Since the sidebar's move to a native outline in 0.316.0, a row's menu only opened on its text and icon. Now the whole row opens it, including the space after a short title and the row's margins, for goals, reviews, project headers and group headers. Control-click works the same way.

## 0.327.0

- **Scrolled text no longer shows behind the top bar** ([#473](https://github.com/yixunx/ymux/issues/473)). On pages that start with a scrolling list, such as Scheduled goals, Triggers, New goal, project pages, and Artifacts or Reviews with nothing pinned above them, text could scroll under the window title and tabs. Every page now stops at the bottom edge of the toolbar.

## 0.326.0

- **Guided reviews open without jumping** ([#472](https://github.com/yixunx/ymux/issues/472)). Reopening a review no longer flashes a "Showing the checkout as read at…" banner that pushed the page down and back. Read progress now shows as one line in the review's header, and only when a read takes more than a second. Each step's circle shows from the first frame instead of appearing once the diff loads.

## 0.325.0

- **Background goals leave Needs you once their last trigger approval is decided** ([#471](https://github.com/yixunx/ymux/issues/471)). Approving or rejecting a goal's only open script trigger request used to leave it in Needs you with no pending actions. Now the goal goes back to waiting on its existing checks, keeping their fallback times, or wakes its lead when it has no check yet. Rejections and revocations reach idle leads right away, and a host repairs goals an earlier version left stuck.

## 0.324.0

- **Sidebar rows keep their spacing after scrolling** ([#470](https://github.com/yixunx/ymux/issues/470)). When a goal title re-wrapped and its row then scrolled out of view, the reused row could carry a few points of offset into the next one, for example squeezing Quick chat into New goal. Row heights now update without animation, and each row lays out from its own size.

## 0.323.0

- **Change a goal's fresh-lead threshold after it starts** ([#468](https://github.com/yixunx/ymux/issues/468)). The goal menu's Start a Fresh Lead When Idle now has a threshold choice (100k–300k) next to the lead's last measured context, and the goal's lead or the goal manager can change it with `ymux_update_goal`. A new Settings default (200k) applies to new background goals.
- **Script triggers can use named host environment variables** ([#469](https://github.com/yixunx/ymux/issues/469)). A proposal lists the variable names it needs, for example an API token; the approval card shows the names, a changed list needs approval again, and the values stay on the host, out of logs, the database and prompts.
- **A background ymux Dev no longer takes focus when it quits or opens Settings.** In `YMUX_STAY_BEHIND` mode, automatic quit confirmations are logged instead of shown, and Settings and helper panels can't become the key window.

## 0.322.0

- **Guided reviews open at once** ([#466](https://github.com/yixunx/ymux/issues/466)). The saved summary, steps, diagrams and comments show while the checkout is read, and the diff fills in without moving your scroll position, comment draft or selection. On a large checkout the first content went from about 3.0 s to about 0.5 s.
- **Clearer goal description edits for agents** ([#467](https://github.com/yixunx/ymux/issues/467)). `ymux_update_goal` now names the edit `replace_description`, so a Codex lead can tell from the signature that it replaces the goal's request; `detail` still works for existing sessions.
- **ymux Dev can launch in the background.** `./scripts/dev.sh --launch --background` (or `YMUX_STAY_BEHIND=1`) keeps Dev's windows behind and off the keyboard, so agent checks don't take your focus.

## 0.321.0

- **Faster typing in the reply and goal context boxes, also in long drafts.** These boxes now use TextKit 1. A typed key takes about half the work (about 3.9 → 1.7 ms), and long drafts no longer stall: in a long Chinese or emoji draft a key went from about 200 ms to about 8 ms. Apple's Writing Tools now open in their own panel in these boxes instead of rewriting inline.

## 0.320.0

- **Typing in the New Goal page's context no longer re-renders the page for each key.** This cuts about 3 ms of work per key press.

## 0.319.0

- **Typing in a reply box no longer re-renders the window for each key.** This cuts about 1.2 ms of work per key press, in goal discussions, session chats, the goal manager and Quick chat.

## 0.318.0

- **Faster typing.** The menu bar no longer checks every command on each key you type, and the pointer is hidden once per run of typing instead of on every key, which waited for the window server each time.
- **Agent posts redraw less of the agent panel.** Its Pin menu now updates only when that agent's pin changes.

## 0.317.0

- **Typing stays smoother while agents work.** A change to the open goal, such as its agents' status, no longer redraws the whole window, and saves under load take about a quarter less time.

## 0.316.0

- **Smoother typing while agents are busy.** Each part of the window now redraws only when the goal data it shows changes, instead of the whole window redrawing on every update, and the sidebar counts its Inbox and Scheduled goals without rescanning every goal. In a test with 12 busy agents, the slowest keystrokes (p99) dropped from about 80 ms to about 25 ms.
- **The sidebar is drawn with a native AppKit outline view.** The **Filter goals** field above it is gone; use ⌘P to find a goal.

## 0.315.0

- **Discussion posts keep the model they were written with.** Changing a lead's or the goal manager's model used to relabel all of its earlier posts with the new model. Each post now records the model its agent had when it posted, and the discussion and the goal manager thread show that. Posts from before this version show no model.

## 0.314.0

- **Switch Quick chat's provider right after Clear.** After you cleared a Claude Code Quick chat, switching it to another provider failed with a checkpoint error until you had sent one more message. ymux now follows Claude's new conversation as soon as Clear finishes, from the button or a typed `/clear`. You can switch immediately, and the handoff no longer carries over the cleared question and answer.

## 0.313.0

- **Five warm workspace themes ([#465](https://github.com/yixunx/ymux/issues/465)).** Settings → Appearance adds Ayu Mirage, Melange Dark and VS Code Red (dark), and Gruvbox Material Light and Melange Light (light), with amber, copper, red and burnt-orange primary actions and orange or gold Needs you badges. Each has its own terminal palette and review code colors. They are adapted from MIT-licensed palettes, whose license texts ship with the app.

## 0.312.0

- **Agents get their ymux instructions once ([#464](https://github.com/yixunx/ymux/issues/464)).** ymux no longer sends a lead or the goal manager its full instructions again when a goal gets its first guided review, moves into or out of the background or gets a project, or when you add a schedule or a remote host, change the default model or receive inbox messages. Agents read the details of these cases when they need them. Editing your routing instructions sends them again only to the goal manager; leads always read the current ones. After this update, each existing conversation gets its instructions once more.

## 0.311.0

- **Claude gets ymux's instructions back after every compaction ([#463](https://github.com/yixunx/ymux/issues/463)).** On a Mac with a managed Claude Code plugin, ymux could miss that Claude had compacted a conversation, so the agent went on without ymux's application context. ymux now also looks for compactions in Claude's own transcript and sends the context once with the next prompt. This covers automatic compactions, ones in the middle of a turn, and ones that happened while ymux was closed. ymux also stops assuming that the agent still has the discussion entries and review messages from before the compaction.

## 0.310.0

- **Codex restarts no longer wait for a stopped agent's subagents ([#462](https://github.com/yixunx/ymux/issues/462)).** Codex keeps a native subagent running after the turn that started it is interrupted, and waits for it before restarting. Interrupting an agent, quitting ymux or stopping ymuxd now stops its running subagents too, at any depth. Other agents' work and other Codex clients' turns aren't touched.
- **See what Codex is waiting for ([#462](https://github.com/yixunx/ymux/issues/462)).** The **Codex stopping** popover lists the turns Codex reports as running, with the subagent's path and last activity, and **Interrupt** stops that turn. Another client's turn is listed without Interrupt, because ymux can't stop it. `ymux_interrupt_worker` also works on a worker whose own turn has ended, and answers what it stopped.
- **An interrupted worker is reported right away ([#462](https://github.com/yixunx/ymux/issues/462)).** ymux records how a worker's turn ended when it quits, or as soon as the next ymux connects, instead of leaving it unknown until the old Codex exits. If a subagent keeps working after its agent's turn ended normally, ymux leaves it alone, and the quit question counts that agent.

## 0.309.0

- **Links and list numbers survive a paste from the Slack composer ([#461](https://github.com/yixunx/ymux/issues/461)).** Copying a draft you haven't sent in Slack and pasting it into a Mac composer or a guided review comment used to keep only the link text. Links now arrive as `[text](url)`, as they already did for sent messages, and numbered and bulleted lines get their `1.` or `-` back. Mentions keep their label, and other formatting isn't converted. Paste and Match Style (⌥⇧⌘V) still pastes plain text.

## 0.308.0

- **See why ymux sent the application context again ([#459](https://github.com/yixunx/ymux/issues/459)).** A lead's post in a goal's discussion shows a small ↻ next to Edit when ymux sent its application context again in that turn. Hover over it or focus it to see why, when, and roughly how much: the conversation was compacted, the text changed (and which part, such as a ymux update, the default model or the routing instructions), or ymux or the agent restarted without a record of what the conversation held. When ymux can't tell, it says so. A conversation's first send isn't marked, and a re-send in a turn without a post shows on the lead's next post as "Earlier turn". The goal manager's discussion shows it too; the iPhone doesn't. A remote host's goals show it once that host runs this version. When the context is sent hasn't changed.
- **The lead decides whether a done review comes back ([#460](https://github.com/yixunx/ymux/issues/460)).** A new version of a guided review you marked done now leaves it done unless the lead chooses to reopen it, so a rebase that only changes lock files no longer brings it back. ymux used to decide by comparing the changed lines. A question the lead asks in a comment thread still brings the review back, and a hidden review stays hidden. An existing Codex lead can't reopen a review this way until you replace it with a new one; until then it links the review in a request when you need to look again.

## 0.307.0

- **Leads stop saying things twice ([#458](https://github.com/yixunx/ymux/issues/458)).** After posting in a goal's discussion or a review thread, a lead used to write much of the same text again as its final reply in the terminal. It now ends with one short line, which saves output tokens each time it posts. The post stays in the lead's context just as a reply would, so follow-ups work as before, and after a compaction the lead rereads the discussion when it no longer has the details. A message you type straight into a lead's terminal still gets a full answer, and workers' reports are unchanged. A lead's canvas card and inspector preview often show just "Posted." now; the substance is in the discussion. Running leads pick this up on their next turn after you update and restart ymux.

## 0.306.0

- **Leads can delete guided reviews you no longer need ([#456](https://github.com/yixunx/ymux/issues/456)).** On a long-running goal, the lead can permanently delete a review once its pull request is merged or closed, or when you drop the work. The review's comments and pictures go with it; the checkout, branch and pull request aren't touched. A review stays while an open request links it, you have it open, or you have unsent text in it. It also stays while you have comments waiting to be posted or answered, unless you ask the lead to delete that review. Old links, on the Mac and the iPhone, say the review was deleted or is no longer available. Claude leads can do this after ymux restarts; an existing Codex lead has to be replaced with a new one first.
- **About no longer says "no phone" ([#457](https://github.com/yixunx/ymux/issues/457)).** The About window of the build without phone access shows just the version, build, channel and commit. `ymux --version` still names the build.

## 0.305.0

- **The PR description in reviews of your own PRs ([#454](https://github.com/yixunx/ymux/issues/454)).** A guided review of any open pull request, including your own, can now start with a **PR description** step. `ymux_review_diff` tells the lead when the checkout's branch has an open PR; the lead adds the step, and ymux fills it with the description exactly as GitHub has it, read with the `gh` login of the goal's host. Each new version of the guide reads it again, and you can comment on its lines. If the lead leaves the step out, saving the guide warns about it. If GitHub can't be read, the guide is still saved and the lead is told what to fix. Your own checkout stays editable. HTML comments and pictures in a description show as text.
- **No more jump to the top while reviewing ([#455](https://github.com/yixunx/ymux/issues/455)).** Opening a reply box, posting a comment or getting the lead's reply loaded the whole review page again, so it could flash its top before returning to your place. Changes to the page you're on are now made in place: the line you're reading stays put, also when a thread or picture above it grows, and the text you're typing, its selection and undo, and an input method's unfinished text are kept.

## 0.304.0

- **Post review comments from the review page ([#452](https://github.com/yixunx/ymux/issues/452)).** The review's step list ends with a **To post** panel: how many comments wait to be posted and the pull request they go to. **Post…** shows every comment, where it lands (file and line, or the review body), the PR, your `gh` account and the commit; once you confirm, the goal's host posts them as one review with its own `gh` login and marks them posted with the review's link. Multi-line, removed-line and moved-line comments are placed by the PR's diff, and comments that can't be placed go in the review body with the reason. A retry never posts twice, and ymux stores no token. A remote host posts with that machine's `gh` once it runs this version.
- **Proofread comments before posting ([#452](https://github.com/yixunx/ymux/issues/452)).** **Proofread**, in the panel or on one comment, asks the goal's lead to check your comments to post. The lead replies with suggestions in each comment's thread without changing it; reply, or edit the comment yourself. Only the comment is posted, never the replies.

## 0.303.0

- **No drag grip on reviews ([#450](https://github.com/yixunx/ymux/issues/450)).** Reviews under a goal in the Mac sidebar are back to plain indented rows, so it's clear again which reviews belong to which goal. Drag a review from the blank space to the left of its name; a click there still opens it. In a goal's Reviews tab, drag a review by its review icon.
- **The sidebar stays put when you drop a review ([#451](https://github.com/yixunx/ymux/issues/451)).** Dropping a review in a new position rebuilt the whole sidebar, so it scrolled to the top and back. The review rows now change in place and the scroll position doesn't move.

## 0.302.0

- **Drag reviews into order ([#447](https://github.com/yixunx/ymux/issues/447)).** When a goal has two or more guided reviews, drag one by its grip in the Mac sidebar or the goal's Reviews tab to reorder them. The order is saved on the goal's host and used in Inbox too; a remote host's reviews can be reordered once that host runs this version. Hidden and done reviews keep their places, a review can't be dragged to another goal, and if the lead reorders the reviews while you drag, the drop is refused with a message and the list shows the saved order.
- **Code and test lines apart in guided reviews ([#448](https://github.com/yixunx/ymux/issues/448)).** The review's header, Summary and All files show `code +124 −22 · tests +60 −4` instead of one total (still just `+184 −26` when no test changed), with the total and how tests are recognized on hover; All files marks files that are tests. ymux recognizes test files by common path conventions (`Tests/`, `__tests__/`, `*_test.go`, `*.test.ts`, `FooTests.swift`, …) and Rust code under `#[cfg(test)]`. The lead can correct it when saving a guide with `test_code`, and corrections carry to later versions.
- **PR watches can ignore checks that aren't CI ([#449](https://github.com/yixunx/ymux/issues/449)).** A changelog or approval-policy status that stays pending until a person acts kept GitHub's combined CI state pending, so a watch with `ci` never woke its lead when CI passed. `pr_watch` and the `github.pr` trigger now take `ignore_checks` (check names or shell-style patterns, with `rearm: true` to change them): ymux then works out the CI state from the other checks of the head commit. Watches without it are unchanged. While CI is pending, `ymux_read_goal` lists the checks keeping it pending.

## 0.301.0

- **A Codex session with a huge turn no longer takes Codex down ([#445](https://github.com/yixunx/ymux/issues/445)).** Restoring a session read its latest turns in full, and one long turn with many commands (for example a scale test that ran for hours) could be larger than the 64 MiB message limit. That dropped the Codex connection for every session, and ymux reconnected and failed again every few seconds. ymux now restores a session from its turns' summaries and reads a turn's items a page at a time, without saved command output.
- **One session that can't be restored no longer blocks the others ([#445](https://github.com/yixunx/ymux/issues/445)).** When the connection drops while sessions are restoring, ymux restores the other sessions first next time and the suspect afterwards, alone, and waits longer between reconnects (2 s, doubling up to 30 s). After repeated failures it stops restoring that session and names it in the Codex popover under **Not restored**, with the reason and **Try Again**. You can archive it, and its manager can retire it with `ymux_archive_worker`; `ymux_inspect_session` shows its failed restores in `restore`.
- **Idle and archive agree ([#445](https://github.com/yixunx/ymux/issues/445)).** A Codex session whose last turn ymux saw start but never saw end now shows as Unknown, not Idle, until a refresh reads how the turn ended. `ymux_inspect_session` reports `turnRunning`.
- **See what Codex waits for while it stops ([#445](https://github.com/yixunx/ymux/issues/445)).** While Codex is stopping for a restart, its popover shows how long it has been stopping and lists the agents whose running turns it waits for, each with **Interrupt**.
- **Watch updates reach an idle lead at once ([#446](https://github.com/yixunx/ymux/issues/446)).** When a pull request watch, an issue watch or a script trigger queues an update, ymux now starts delivering it to the goal's lead right away, also while maintenance is busy; before, an idle lead could get it only after the maintenance loop's next delivery step. **Poll now** retries an update that is still queued. A queued update that hasn't reached the lead shows as "Changed at … · not delivered yet" on the Mac goal page and in iPhone Triggers, and `ymux_read_goal` flags one that has waited three minutes with `watch_wake_stale`.

## 0.300.0

- **Goal watches keep polling ([#444](https://github.com/yixunx/ymux/issues/444)).** Pull request watches, issue watches and triggers now poll on their own schedule. Before, they polled only between other maintenance steps, so after a relaunch a slow session restore could stop every watch for hours. When a lead rearms a watch, ymux now polls at once and takes the baseline from that poll, so a change that arrives right after the rearm can't become part of the baseline.
- **Stale watches are shown ([#444](https://github.com/yixunx/ymux/issues/444)).** When a watch hasn't polled for more than three intervals, the goal's checks panel shows an orange note, and `ymux_read_goal` gives the lead `watch_stale` and a `watch_note` telling it to check the source itself. A maintenance step that waits more than a minute is now logged in `maintenance.log`.

## 0.299.0

- **Sidebar drag and drop works again after moving a goal between groups ([#443](https://github.com/yixunx/ymux/issues/443)).** Dropping a goal into another group, such as Starred, saved the move, but while another goal was selected the sidebar then hid the moved goal and showed the selected one twice, so later drags missed their rows. The sidebar now rebuilds its list when group membership or group order changes (keeping the scroll position), as it already did when switching the grouping; reordering within a group is unchanged.

## 0.298.0

- **Goal leads can read and message other goals ([#440](https://github.com/yixunx/ymux/issues/440), [#441](https://github.com/yixunx/ymux/issues/441)).** A goal's lead can read every goal on this Mac with `ymux_list_goals`, `ymux_read_goal` and `ymux_read_goal_ledger`, and message another goal's current lead by goal ID with `ymux_message_goal` (optional `reply_to`), so two goals can coordinate without the goal manager relaying each message. The recipient sees which goal the message came from and how to answer. What another goal says is agent evidence, and only a goal's own lead can change it. Done, snoozed and paused goals aren't woken, and goals on remote hosts aren't reached.
- **Forward a message by its ID ([#442](https://github.com/yixunx/ymux/issues/442)).** The new `ymux_forward_message`, for the goal manager and leads, forwards a message from the inbox with its original sender and an optional note, instead of copying its text.
- **One length limit for agent messages ([#442](https://github.com/yixunx/ymux/issues/442)).** `ymux_message_goal` now allows agents 8,000 characters, the same as `ymux_send_message` (it allowed 4,000).
- **Messages to an idle goal lead ([#442](https://github.com/yixunx/ymux/issues/442)).** A message to an idle lead starts its turn like one to an idle worker, instead of saying it is "idle without a goal"; `ymux_inspect_session` and `ymux_list_sessions` show a lead's goal, with `goal_role`.

## 0.297.0

- **Pasted links stay links ([#439](https://github.com/yixunx/ymux/issues/439)).** Pasting text with hyperlinks, such as a Slack message where a word links somewhere, used to keep only the link's text. Now each link becomes a Markdown link, `[text](url)`, and the rest of the text is the same as a plain-text paste. A link whose text is its URL stays a bare URL. This works in every reply and context box and in guided review comments and replies. Files and pictures still paste as attachments, and Paste and Match Style (⌥⇧⌘V) still pastes plain text.

## 0.296.0

- **Revising a guided review sends only what changed ([#438](https://github.com/yixunx/ymux/issues/438)).** In a revision (`revises` set), an agent can now leave out `summary`, `least_certain` and `not_verified` to keep the previous version's; an explicit empty text still clears one. Unchanged steps were already just `{"previous_step": k}`; the tool description, `ymux_review_diff`'s `next` hint, the writing guide and the lead's instructions now say so, and the reply tool's result is shorter. In a measured round of three comments and a reply, the agent wrote about 68% fewer tokens. A continued step that adds units also keeps its context now instead of dropping it.

## 0.295.0

- **A goal's tabs stay in the toolbar in a narrow window ([#436](https://github.com/yixunx/ymux/issues/436)).** A long goal title could push Discussion | Canvas | Artifacts | Reviews into the toolbar's » menu. The title now takes only the room left beside the tabs and ends with an ellipsis (hover it for the full title and subtitle); in the narrowest middle pane the tabs get smaller and the Artifacts and Reviews counts move to their tooltip. Items that still go into » show their names.

## 0.294.0

- **A crash of the Linux ymuxd says where it happened ([#429](https://github.com/yixunx/ymux/issues/429)).** When `serve` or its supervisor crashes (SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE, SIGABRT), it now writes a crash record to `ymuxd.log` before the signal ends it: the signal, fault address, thread, build ID, registers, whether the address is in a thread stack's guard page (a stack overflow), and a backtrace. The supervisor still logs the signal and restarts the server. Every thread has an alternate signal stack, so a stack overflow is recorded too. `YMUXD_CORE_DIR` sets where a core goes when the system's `core_pattern` names a file. Update ymuxd from Settings → Remote hosts to get it; the update ends agents' turns in progress.
- **Two possible causes of ymuxd crashes are gone ([#429](https://github.com/yixunx/ymux/issues/429)).** A terminal's PTY was closed while libdispatch still watched it, and concurrent GitHub polls called the thread-unsafe `getpwuid`; both could corrupt memory in a long-running server.
- **Release builds keep ymuxd's symbols ([#429](https://github.com/yixunx/ymux/issues/429)).** The released `ymuxd-linux-x86_64` is now stripped after linking, so it has the same code and build ID as an unstripped copy that the release machine keeps to turn a crash record's addresses into function names (`docs/ymuxd.md`, "Crash records").

## 0.293.0

- **Typing and pasting don't wait on work that grows with your data ([#432](https://github.com/yixunx/ymux/issues/432)).** Four pieces of main-thread work that could stretch to tens of milliseconds, or seconds on a busy Mac, are gone from the keystroke path: the Go menu's ⌘J items no longer build and sort the whole Needs-you list on every key; a text paste in a goal's reply box no longer checks every goal's discussion archive; the goal manager and Quick chat save their draft shortly after typing rather than on every key (and at once when you leave the page or quit); and review comment boxes no longer ask the clipboard for files on every key. There was no single regression: earlier versions measured the same.
- **Switching to a goal shows its discussion where it stays ([#433](https://github.com/yixunx/ymux/issues/433)).** The discussion appears once its size has settled with the new goal's Needs-you panel and reply box, so it no longer shows one position for a few frames and then scrolls. A request chosen in the Inbox is placed in the first frame.
- **A long new reply opens at its start ([#434](https://github.com/yixunx/ymux/issues/434)).** While you're following the end of a discussion, a new agent reply taller than the view now shows its first line at the top instead of jumping to its end. Shorter replies still show to the end, and reading earlier messages keeps your place.
- **Codex sessions keep Codex's own client identity ([#435](https://github.com/yixunx/ymux/issues/435)).** ymux used to introduce itself to Codex as `ymux`, so model providers and usage reports saw `ymux` instead of Codex. New threads now use Codex's default originator, `codex_cli_rs`. Settings → Advanced → Codex → Client identity can choose Codex default, `ymux` or a custom name; it applies to new threads after **Restart Codex with the installed version** on that page (needed once after this update). A remote ymuxd reads its own `~/.config/ymux/codex-client-identity.json`.

## 0.292.0

- **Dictation sends without touching the reply box ([#431](https://github.com/yixunx/ymux/issues/431)).** When a dictation app pastes and no text box has focus, ymux sends the text straight to the reply box's target (the goal discussion, the agent the target menu points at, the goal manager, also from its Routing tab, or Quick chat) without focusing or expanding the box, so it no longer expands and collapses. An empty box's reply still answers the goal's first open request; a draft in the box stays as it is and only the dictated text is sent. If the text can't be sent, it goes in the reply box with the reason. This replaces 0.291.0's collapse after sending.

## 0.291.0

- **A collapsed reply box stays collapsed after dictation ([#430](https://github.com/yixunx/ymux/issues/430)).** When a dictation app's paste goes into a reply box that wasn't expanded, the box collapses again once the text is sent. A box that was already expanded stays expanded, and one whose message couldn't be sent stays open with the draft and the reason.

## 0.290.0

- **A remote host's ymuxd starts again by itself after it stops unexpectedly ([#429](https://github.com/yixunx/ymux/issues/429)).** `ymuxd connect` and `ensure-running` now start a small supervisor (`ymuxd supervise`) that runs the server, logs how it ended (its exit status, or the signal that stopped it, such as SIGKILL or SIGSEGV) and starts it again, waiting longer after each quick failure and giving up after ten in a row. It doesn't restart a server that was stopped on purpose (`ymuxd stop`, an update). Update ymuxd from Settings → Remote hosts to get it; the update ends agents' turns in progress.
- **The Linux ymuxd no longer runs its threads on 128 KiB stacks ([#429](https://github.com/yixunx/ymux/issues/429)).** The static build gave every thread but the main one musl's small default stack, which a deep call could overflow, ending the server without a word in its log; threads now get 8 MiB, as on other Linux builds. This is the likely cause of #429.
- **ymuxd's log says more ([#429](https://github.com/yixunx/ymux/issues/429)).** Every way the server ends is logged with its reason; `connect`, `ensure-running` and `stop` log what they start or stop and who asked; the server rewrites `ymuxd.heartbeat` every minute and logs an `alive` line every hour; `ymuxd status` shows the supervisor and the last heartbeat.

## 0.289.0

- **Dictation sends from the reply box ([#428](https://github.com/yixunx/ymux/issues/428)).** When a dictation app such as Handy pastes what you said, the text goes in the reply box and is sent, so you only press the dictation shortcut. In the reply box the paste is sent with any draft; with focus in the discussion, sidebar, canvas or artifacts list, the reply box takes focus as with ⌘R (an empty box answers the goal's first open request), the text goes in at the cursor and is sent. Other text boxes, pages without a reply box, the keyboard's own ⌘V and other apps' pastes are unchanged. A message that can't be sent stays in the box with the reason. Settings › General › Dictation has **Send dictated text** (on by default) and the list of dictation apps (default: Handy, `com.pais.handy`).

## 0.288.0

- **Claude Code terminals no longer flash after a resume ([#427](https://github.com/yixunx/ymux/issues/427)).** When ymux started a Claude Code agent's process again (resuming a hibernated agent, waking it for a message, reconnecting), its terminal redrew the conversation's earlier ymux tool calls over and over for a few seconds while ymux's tools were registered one by one. ymux now registers them all at once, so the terminal redraws once.

## 0.287.0

- **A goal's description card shows its current description ([#425](https://github.com/yixunx/ymux/issues/425)).** When a goal's description changes, the card at the top of its discussion updates on the Mac and the iPhone and shows when it was edited. The Markdown archive keeps the original text and records the edit. Cards that were already out of date update at the goal's next description edit.

## 0.286.0

- **Creating a goal takes a description ([#423](https://github.com/yixunx/ymux/issues/423)).** `ymux_update_goal` without `goal_id` now accepts `description`, like `ymux_create_host_goal` and New goal: it becomes the discussion's first entry, which the lead reads first. Before, the argument was dropped and the goal started with only its title.
- **ymux tools refuse arguments they don't have ([#423](https://github.com/yixunx/ymux/issues/423)).** An agent's tool call with an unknown argument now fails before anything is saved, and the error lists the arguments the tool takes, instead of the argument being ignored. The host API for remote hosts and the iPhone still ignores fields it doesn't know.

## 0.285.0

- **Guided review sidebar rows are clickable across their whole row ([#422](https://github.com/yixunx/ymux/issues/422)).** Clicks at a row's edges or between rows no longer do nothing, and step rows are a little taller. Comment rows and the file list under All files work the same way. The viewed circle still only toggles viewed.

## 0.284.0

- **New guided review comments start in Send to agent ([#419](https://github.com/yixunx/ymux/issues/419)).** ⌘⇧P switches a comment box between Send to agent and Keep to post; the box's hint and the page's key list (`?`) show it. ymux no longer remembers the last choice per guide.
- **A new comment's box opens above the existing comments ([#420](https://github.com/yixunx/ymux/issues/420))** on a diff line, a context excerpt, the summary, a step, or lines of a content step. Reply boxes stay in their threads.
- **Review comments keep what you type ([#421](https://github.com/yixunx/ymux/issues/421)).** The guided review page turns off macOS smart quotes, smart dashes and text replacements, so straight quotes and `--` stay as typed. These boxes no longer show live spelling underlines.

## 0.283.0

- **The Inbox shows which goals run on a remote host ([#418](https://github.com/yixunx/ymux/issues/418)).** The goal line in the Inbox rail has the sidebar's small cloud for a goal on a remote host, struck through while that host is offline, with the host's name on hover.

## 0.282.0

- **Guided reviews can hold content that isn't code ([#417](https://github.com/yixunx/ymux/issues/417)).** The summary, least certain and not verified fields show pictures and videos, like step explanations. A media reference in a field ymux doesn't copy, or a remote picture, is now a warning in the save result instead of being dropped or refused, and shows as text.
- **Content steps.** A step with no units or context shows only its text, pictures and videos, for an explainer video or a PR's description. It takes part in step order, viewed marks, comments and revisions like any step.
- **Comment on lines of a content step.** Hover a block for its "+", or select text and press C. The lead gets the step, the source lines and the quoted text, and `ymux_review_comments_to_post` lists them with the same place. When reviewing someone else's PR, the lead now pastes the PR's description as it is into a first "PR description" step, so you can comment on its lines.

## 0.281.0

- **An Inbox for one group ([#416](https://github.com/yixunx/ymux/issues/416)).** A menu next to the Inbox title chooses All goals (as before) or one group: Starred, a custom group, a status or a project. The queue, its count, ⌘N / ⌘B and the empty state then cover only that group, and the Inbox reopens with your last choice.

## 0.280.0

- **The Scheduled goals page's tabs match a goal's ([#415](https://github.com/yixunx/ymux/issues/415)).** "Scheduled goals | Triggers" sits in the window toolbar as the same compact capsule as "Discussion | Canvas | Artifacts".

## 0.279.0

- **Triggers: goals can wait on approved scripts.** A check's wait is now a *trigger*. Pull requests (`github.pr`, the same as `pr_watch`) and repository issues (`github.issues`, the same as `issue_watch`) are built in. A lead or the goal manager can propose a script trigger with `ymux_propose_trigger`: a single read-only script that gets its arguments as JSON on stdin and prints the current facts one per line. ymux compares the lines and wakes the lead only when they change, exactly as for a pull request. A script runs only after you approve that exact version (a hash of the script and its settings); an edited script needs a new approval, and checks keep the approved version until then. `ymux_list_triggers` lists them, and checks name one with `external_checks[].trigger`.
- **A Triggers tab under Scheduled goals,** with the proposals waiting for you first: the full script, what changed since the approved version, its params and the checks that wait on it, with Approve, Reject (with an optional reason), Run once and, later, Revoke. The sidebar counts the proposals, and a proposal's request links to its card.
- **Approve triggers on the iPhone.** Scheduled has a Triggers segment with the same cards; the host API has `trigger.list`, `trigger.decide` and `trigger.runOnce`, and remote Macs use them too. Update ymux on the iPhone.
- Existing pull request and issue watches move to the new form with their baselines, pending wake-ups and failures, and are still saved the old way too, so an older ymux can read them.

## 0.278.0

- **A file over 16 MB goes in as its path ([#414](https://github.com/yixunx/ymux/issues/414)).** Dropping, pasting or attaching a file too large to attach inserts its absolute path at the cursor instead of failing; smaller files are still attached. Attach files now also inserts at the cursor rather than at the end.

## 0.277.0

- **Esc asks before it throws away a review comment ([#413](https://github.com/yixunx/ymux/issues/413)).** In a guided review, Esc in a comment box with text shows "Discard this comment?" with Discard and Keep editing; Esc again discards. This works for a new comment, a reply and an edit. An empty box still closes at once.

## 0.276.0

- **Nothing is sent to an agent while the Mac is in a maintenance wake (DarkWake) ([#412](https://github.com/yixunx/ymux/issues/412)),** where the model API may be unreachable. A due check, a reply or other work waits for the full wake. A check ask held then, or one that failed before the Mac woke or got its network back, goes out at once instead of after its backoff. A reply sent from the iPhone during a DarkWake also arrives at the full wake.
- **Only a full wake ends a DarkWake ([#412](https://github.com/yixunx/ymux/issues/412)).** ymux no longer takes 3 minutes without graphics as a full wake: on AC power a DarkWake can last hours.
- **"The lead agent's last turn failed" says when ymux asks again ([#412](https://github.com/yixunx/ymux/issues/412)),** and goes away as soon as the lead works on the goal again, including the check's own retry. If that turn fails too, the warning shows its failure.

## 0.275.0

- **Answer fixed choices in a goal's discussion ([#409](https://github.com/yixunx/ymux/issues/409)).** A Needs you post with fixed answers shows them as buttons, on the Mac and the iPhone: tap one to reply at once, or check several and tap Send. The post then marks what you chose, and the discussion stays where it was. Update ymux on the iPhone too.
- **⌘B and ⌘N move between goals in Inbox ([#410](https://github.com/yixunx/ymux/issues/410)).** ⌘B goes to the previous goal and ⌘N to the next; ⌘J and ⇧⌘J still work. In Inbox, New goal moves to ⌥⌘N; elsewhere it stays ⌘N.
- **Each Inbox request has its own card ([#411](https://github.com/yixunx/ymux/issues/411)).** One card is expanded at a time and the others fold to a line. The goal's title sits above the cards; "✓ N done", Snooze goal and the shortcut hint sit below them.

## 0.274.0

- **A review marked done shows as done on its Inbox card ([#408](https://github.com/yixunx/ymux/issues/408)).** In a request with several reviews, Mark as Done on a review's page checks it in the card's list at once and counts it as approved; the request is still yours to complete.

## 0.273.0

- **ymux no longer stops when it can't tell whether a message reached an agent ([#406](https://github.com/yixunx/ymux/issues/406)).** It takes the message as not delivered: what it carried goes out again with the next delivery, which tells the agent it may repeat something, so the agent skips what it already handled. Nothing waits behind it, and the goal no longer asks you to Resend or Mark as received; both buttons are gone. The same content goes out at most three times on its own.
- **An agent with work waiting that isn't connected is restarted by itself, every three minutes, until it connects ([#405](https://github.com/yixunx/ymux/issues/405), [#406](https://github.com/yixunx/ymux/issues/406)).** Only time the Mac is fully awake counts. Each restart waits for the earlier process to exit, so there's never a second one. Its status says "Reconnecting (attempt N)"; the goal asks you for nothing unless Claude Code shows its trust or login question, or isn't installed, and then offers Open terminal and Restart lead.

## 0.272.0

- **Handled requests fold on an Inbox card ([#407](https://github.com/yixunx/ymux/issues/407)).** A goal card lists the requests you handled as one line, "✓ N done", that opens to show each and what became of it. ⌘1 then ↑ ↓ skip it while it's folded. Return on a request with a single review opens it again from the keyboard.

## 0.271.0

- **A hibernated agent isn't resumed during a maintenance wake ([#405](https://github.com/yixunx/ymux/issues/405)).** When a sleeping Mac wakes briefly (DarkWake), ymux waits for a full wake; after 3 minutes without graphics, longer than a DarkWake lasts, it resumes anyway. `hibernation.log` says which happened.
- **A resumed agent counts as connected at its plugin's first heartbeat ([#405](https://github.com/yixunx/ymux/issues/405)),** not when ymux receives its `ready`, so the log no longer says "connected" for a process whose handshake was lost, and nothing is sent to it until then.
- **A lead that started but didn't connect shows only Restart lead ([#405](https://github.com/yixunx/ymux/issues/405)),** which now ends that process and starts it again. Login or workspace trust is mentioned only when the terminal shows that dialog.

## 0.270.0

- **Inbox skips goals completed while you were away ([#402](https://github.com/yixunx/ymux/issues/402)).** Coming back, Inbox opens the next goal that needs you, or shows the empty queue. Next and Previous skip done goals.
- **The Inbox position matches what Previous can reach ([#403](https://github.com/yixunx/ymux/issues/403)).** Goals that left the queue before you visited them, or that you can no longer revisit, aren't counted.
- **Snoozing a goal in Inbox moves on at once ([#404](https://github.com/yixunx/ymux/issues/404)).** It used to take about a second. If the save fails, Inbox says so and the goal's requests come back.

## 0.269.0

- **A tapped answer is sent at once ([#400](https://github.com/yixunx/ymux/issues/400)).** Tapping a request's answer replies right away, as typing it and pressing Send would; the 6-second wait, Undo and Add a Note are gone, on the Mac and the iPhone. A request that takes several answers keeps its check boxes, and Send sends them at once. Update ymux on the iPhone too.

## 0.268.0

- **Answer a request with a tap ([#400](https://github.com/yixunx/ymux/issues/400)).** A lead can give a request a few fixed answers (A, B or C; yes or no). They show as buttons in the goal's Needs you panel, on the Inbox card and on the iPhone (the goal page and each row of Needs you). A tap replies with that answer after 6 seconds, in which Undo takes it back and Add a Note adds a sentence; the lead gets the same reply as if you had typed it, and your draft in the reply box stays. A request that takes several answers has check boxes and Send. In Inbox a tap answers like Done, going on to the goal's next request; ⌘1, then 1–9, answers from the keyboard. Typing a reply works as before. The discussion lists a request's answers and marks the one you chose. Leads use `action_choices` on `ymux_update_goal`; a Codex lead started before this version gets it with its next conversation. Update ymux on the iPhone to see the buttons there.
- **The reply box's "replying to" line shows the request as text,** not its Markdown marks.

## 0.267.0

- **A discussion's highlight goes away ([#401](https://github.com/yixunx/ymux/issues/401)).** A message the Inbox or a notification opens is highlighted, then the highlight fades after about three seconds. A click in the discussion, Escape there, or replying to or completing its request clears it at once. The ←/→ highlight stays while you step through messages, and new messages no longer bring back a cleared highlight or drop the ←/→ one.

## 0.266.0

- **Leads waiting for you hibernate too ([#390](https://github.com/yixunx/ymux/issues/390)).** A Claude lead whose goal waits for your answer, and that goal's idle workers, are now hibernated after 15 minutes like those waiting for a check. Your answer resumes the lead before ymux sends it: a reply, Done, a review comment, the same from your phone, or a prompt to it from your phone. Starting to type a reply already resumes it, so it's usually ready by the time you send; otherwise its turn begins a few seconds after you send. It says "Your reply resumes it." while it's hibernated. One whose goal has an agent asking you something in its terminal stays awake. The setting is now called "Hibernate idle agents".

## 0.265.0

- **Idle agents no longer stay awake for reasons that don't clear ([#390](https://github.com/yixunx/ymux/issues/390)).** Where a managed plugin passes over ymux's hooks, Claude Code queues a notice that it did so, once per process; ymux took it for a queued message, so an agent woken for a check, or any agent after ymux restarted, stayed awake until its next turn. A turn that Claude Code ended with an API error (a 401, say) now counts as ended. `ymux_inspect_session`'s `why_not` now also says what the conversation's history or plugin said, and that is checked again as soon as the history changes or a turn ends, not only every 5 minutes. A lead that hasn't taken a turn yet stays awake and says so.

## 0.264.0

- **Inbox goes goal by goal ([#399](https://github.com/yixunx/ymux/issues/399)).** An Inbox item is now a goal, with everything it asks of you. A goal with several requests lists them all on the card, in the goal's order: the chosen one is open with Done and Reply, the others are a line each, and a click or ⌘1 then ↑ ↓ chooses one; the page goes to its message. Done moves on to the goal's next open request and only then to the next goal. ⌘J passes over the whole goal and keeps your choice and approvals for when it comes around; ⇧⌘J goes back by goal, and the count is goals ("Goal 2 of 4"). Snooze is at the card's foot, for the goal. A goal with one request looks as before, and questions of an agent outside any goal are one item per agent.

## 0.263.0

- **Inbox keeps your place ([#398](https://github.com/yixunx/ymux/issues/398)).** Leaving Inbox and coming back returns you to the item you were on, with the ones you passed over still later, Previous, and approvals that still hold, until the window closes or ymux quits. **Start over** begins from the top.
- **New goal and Goal manager beside an Inbox item ([#398](https://github.com/yixunx/ymux/issues/398)).** A block under the card opens them in the agent panel, so the item stays on screen and its buttons still act on it. A new goal starts as a side goal of the item's goal (× makes it ordinary), and Create keeps you on the item with **Open ⌥⌘O**. A message to the goal manager says which item it's about. ⇧⌘M shows the goal manager in the panel from any page.
- **iPhone: Agents in a goal's ⋯ menu ([#397](https://github.com/yixunx/ymux/issues/397)),** so the list opens from anywhere in a long discussion.

## 0.262.0

- **Send a goal's agent a prompt from the iPhone ([#396](https://github.com/yixunx/ymux/issues/396)).** A goal page lists its lead and workers with what each is doing, kept current. Tap one to send it exactly what you type, as if typed at its terminal on the Mac, with nothing of ymux's added. While it works, Claude Code holds the text for its next turn and Codex and pi take it into the turn. A hibernated agent is resumed first. Agents started before this version need a restart on the Mac first.

## 0.261.0

- **A Claude lead can open a side goal ([#395](https://github.com/yixunx/ymux/issues/395)).** Its calls were always refused, because the plugin sent Claude Code's own event keys with the tool's arguments. It now sends only the arguments, and ymux strips those keys from agents still running the earlier plugin.

## 0.260.0

- **The goal manager reads its inbox by itself ([#393](https://github.com/yixunx/ymux/issues/393)).** When it's idle, ymux starts a turn for new messages from other agents, shown in its discussion as an answer to "A message from …". It waits while you're writing to it (its reply box, Claude Code's prompt box, typing in the last 30 seconds) or a question waits for you, and each message starts at most one turn.
- **A lead can hand work to a new project ([#393](https://github.com/yixunx/ymux/issues/393)).** `ymux_update_goal` without `goal_id` takes `new_project: true`, an empty `goal_id` counts as none, and a refused side goal says what to change.
- **Agents get less fixed text on every turn ([#394](https://github.com/yixunx/ymux/issues/394)).** The inline app spec and the steps for reviewing someone else's pull request come from the new `ymux_guide` tool when needed, and parts that apply only in some state are sent only while they do. A lead's per-turn text is about a fifth smaller.

## 0.259.0

- **Idle background agents hibernate ([#390](https://github.com/yixunx/ymux/issues/390)).** A Claude lead whose goal waits for a check or runs in the background, and that goal's idle workers, are stopped after 15 minutes of nothing to do, to free their memory, and resumed with `--resume` before ymux sends them anything. Nothing is lost or sent twice: one isn't stopped while anything about it is unknown, including a draft, background work, its own scheduled prompts, a question, a message on its way or its permission mode, and it never comes back in a wider permission mode. Hibernated agents are dimmed, with Resume; Agent → Hibernate Now; turn it off in Settings → Advanced. Showing a hibernated agent doesn't start it. Where a managed plugin skips Claude Code's `Stop` hook, ymux reads the permission mode from the conversation's history and asks Claude Code for its scheduled prompts. A Claude session's resume after a ymux restart also keeps a Manual or plan mode it was in.
- **A message whose delivery to a Claude lead was unknown no longer blocks everything after it ([#391](https://github.com/yixunx/ymux/issues/391)).** ymux finds out from the plugin, or from the conversation's history once the process is replaced, whether it arrived; one that didn't is sent again with what queued behind it. While it can't tell, the goal says why messages wait and offers Restart lead.
- **Reorder a goal's guided reviews ([#392](https://github.com/yixunx/ymux/issues/392)).** Ask the goal's lead: it can set the order the sidebar, the Reviews tab and the Inbox use.

## 0.258.0

- **Agents aren't started twice ([#390](https://github.com/yixunx/ymux/issues/390)).** When a Claude Code or pi agent is stopped and started again right away (Reconnect, archive and reuse, a finished goal, a goal move, restarting ymux), ymux waits until its earlier process has exited. If that takes over 10 seconds, it says which process and doesn't start another.
- **A resumed Claude session doesn't come back in a wider permission mode ([#390](https://github.com/yixunx/ymux/issues/390)).** A session whose last turn ended in Manual or plan mode comes back in it, not in a wider `defaultMode`. Claude Code restores the other modes itself. Where a managed plugin skips Claude Code's `Stop` hook, the mode isn't known and nothing changes.
- **`ymux_inspect_session` shows what a Claude session scheduled for itself ([#390](https://github.com/yixunx/ymux/issues/390)),** as `ownWork`: cron jobs, wakeups and background tasks, `none`, or why it isn't known. Nothing is hibernated yet.

## 0.257.0

- **Inbox: the buttons act on the goal on screen ([#388](https://github.com/yixunx/ymux/issues/388)).** Clicking a notification takes you to that goal's request, with the one you were on next. Going elsewhere any other way pauses the item, with **Back to the Inbox item** (⌘J) and, if that goal needs you, **Handle this one**.
- **Inbox: a request with several reviews is one item ([#389](https://github.com/yixunx/ymux/issues/389)).** Its card lists the reviews with their progress and opens on the discussion the first time. **Approve this one** (⌘D) is for the review on the page, and the request is done when all are approved.

## 0.256.0

- **A finished Claude turn isn't recorded as interrupted ([#384](https://github.com/yixunx/ymux/issues/384)).** A turn that finished while ymux wasn't answering, for example just before the Mac restarted, is recorded with its real outcome and reply when the agent reconnects, and its report is sent once. A background goal whose interrupted lead left it waiting for a future check, a watch or you stays in Background. Update `ymuxd` on remote hosts.
- **Dismiss a background goal's problem ([#385](https://github.com/yixunx/ymux/issues/385)).** A failed check, a failed or interrupted agent and a skipped scheduled run can be dismissed on the goal page and in the Inbox; a new failure shows again. A failed check's warning is hidden while the lead works on something else, and clears when the lead records a result or a new check time. Update `ymuxd` to dismiss on remote goals.
- **The Inbox collapses the agent panel on reviews ([#386](https://github.com/yixunx/ymux/issues/386)),** as elsewhere, and restores it when you leave the review or go back out of the Inbox.

## 0.255.0

- **Back leaves the Inbox ([#383](https://github.com/yixunx/ymux/issues/383)).** Going back (the mouse side button, ⌘[, ⌘← outside text, a swipe or Go → Back) right after opening the Inbox closes it and restores the page, tab, sidebar and selection you had. After a few items, Back goes through the visited pages with their cards first, without changing any request; Forward retraces them while the Inbox is open. A Done still within its undo is saved when Back leaves the Inbox, as with Exit.

## 0.254.0

- **Twelve themes: black for VA displays, and dim light ones ([#379](https://github.com/yixunx/ymux/issues/379)).** Everforest Black, Catppuccin Mocha Black, Kanagawa Dragon Black, Rosé Pine Black, Nord Black and Lantern have black or near-black backgrounds; Everforest Light Dim, Dimmer and Dusk, Flexoki Light Dim, Catppuccin Latte Dim and Overcast are light themes that aren't as bright. Needs you and the Inbox card are easier to see on very dark backgrounds, also in Pure Black and Midnight. The MIT licenses of the schemes these themes are adapted from are bundled with the app.
- **Subagent reports and notifications are no longer shown as your messages ([#381](https://github.com/yixunx/ymux/issues/381)).** When Claude Code gave the goal manager or quick chat a subagent's report or a background task's notification, ymux recorded it as a message from you, and made it the agent's current instruction, also for leads and workers. ymux now goes by where Claude Code says a prompt came from, not its text: only what you submit is yours. Entries already saved this way become a status line once, with the original kept. A notification that arrived while ymux was sending the agent something could also be lost; it no longer is. Update `ymuxd` on remote hosts.
- **Links open on the first click while the reply box is open ([#382](https://github.com/yixunx/ymux/issues/382)).** Pressing a link made an empty reply box collapse, which moved the link away before the mouse came up. The box now keeps its size until the click is over, also in the goal manager and quick chat, and the draft and selected request stay.

## 0.253.0

- **Inbox mode goes back too ([#380](https://github.com/yixunx/ymux/issues/380)).** Previous (⇧⌘J) goes back through what you've looked at. Something you passed over can be handled then, something handled shows what became of it (a Done can still be undone there), and Next goes forward again to where you were.
- **Inbox mode goes on when you finish a goal ([#380](https://github.com/yixunx/ymux/issues/380)).** Marking the current item's goal done, or its request done on the goal's page, goes on to the next item, on this Mac or a remote host. It stays when the lead closes the goal or takes the request back, and after a reply; a review leaves by itself only when you close or snooze its whole goal.
- **Inbox mode's buttons line up ([#380](https://github.com/yixunx/ymux/issues/380)).** Done, Reply and Snooze are in the item's card, and Previous and Next stay at the column's bottom. Titles aren't cut off in a narrow sidebar, and shortcuts are easier to read.

## 0.252.0

- **Inbox mode ([#376](https://github.com/yixunx/ymux/issues/376)).** ⇧⌘I (or the sidebar's Inbox row, or Go → Inbox) replaces the left sidebar with one thing that needs you at a time, next to its goal page and agent panel: its whole text and links, an agent's question with its choices, a local task's buttons or a review with its progress, plus Done (⌘D, with Undo for 6 seconds), Next (⌘J), Snooze (⇧⌘S) and "2 of 6". Nothing else is listed, and the goal page's Needs-you panel leaves out the item on the card. A reply keeps you on the goal until ⌘J. You leave a review only with ⌘J or ⌘D, however much you comment; after comments, ⌘J parks it until the lead answers or stops working. A request that links several reviews is done when you've approved each. ⌃⌘S collapses the card to a bar over the page.
- **Guided reviews reopen where you left off ([#376](https://github.com/yixunx/ymux/issues/376)),** also after restarting ymux.

## 0.251.0

- **A goal no longer looks stalled while its Claude lead starts a turn by itself ([#378](https://github.com/yixunx/ymux/issues/378)).** When a background shell ended, Claude Code started a turn for its notification while ymux queued a "goal reconciliation" review in the same moment. The goal then showed "No active work or next step is recorded", and after a minute "Outcome unknown", although the lead was working. ymux now counts a turn Claude Code is about to start as work, waits for it before sending the lead anything, and the plugin refuses a prompt that would only queue behind it; a refused review is sent after the turn. A send whose outcome is unknown no longer hides a running turn, and a heartbeat restores one shown as Unknown. A delivered notification also no longer counts as queued, which could end the lead's next inbox wait early or keep a fresh lead from starting.

## 0.250.0

- **Guided reviews show the PR link for a remote checkout too ([#377](https://github.com/yixunx/ymux/issues/377)).** For a checkout on a remote host, the review page now asks the host to look up the pull request for the branch with the host's own git credentials, the way it already did for a checkout on this Mac, so `PR: #N` shows without the lead passing `pull_request`. The link is display-only: editing and Fetch still treat the branch as your own. Update `ymuxd` on the remote host; an older one shows no link, as before.

## 0.249.0

- **Pin artifacts and remove them in one click ([#374](https://github.com/yixunx/ymux/issues/374)).** Hover over a row in a goal's Artifacts tab to pin it, or use Pin / Unpin in its menu; pinned artifacts sit in a Pinned section at the top, most recently pinned first, including finished ones. Ask the goal's lead to pin something and it uses the new `pin_artifacts` / `unpin_artifacts`. The × on a row removes the entry from the list without asking, and Undo at the bottom puts it back in the same place with its pin for 8 seconds. For a worktree, × only removes it from the list and keeps the folder; Delete Worktree… still asks before deleting the folder. Update `ymuxd` to use these on remote goals.
- **Drag goals within and between sidebar groups ([#375](https://github.com/yixunx/ymux/issues/375)).** Reorder goals inside a group, drop a goal between rows of another group, drag an ungrouped goal into a group at a given position, or drag a grouped goal into the status sections or the blank space below to take it out of its group. A blue line shows where it will land. Remote goals work the same way, and Move Up / Move Down follow the order shown in a group.

## 0.248.0

- **Leads can open side goals ([#373](https://github.com/yixunx/ymux/issues/373)).** When you ask a goal's lead for a side goal in its discussion or a review, it opens a top-level goal with its own lead on the same host, instead of leaving a message for the goal manager. The side goal takes the goal's primary project unless the lead routes it, and both discussions link to each other. **⋯ → New Side Goal…** starts one yourself with the projects prefilled. Update `ymuxd` for side goals on remote hosts.
- **Sidebar groups replace Starred ([#373](https://github.com/yixunx/ymux/issues/373)).** Make your own groups at the top of the sidebar with **Move to Group ▸** in a goal's menu (or New Group…), or drag a goal onto a group; collapse a group by clicking its header, drag headers to reorder, and right-click to rename or delete. Groups only organize the sidebar: a goal keeps its requests, notifications and status. Goals on remote hosts can go in groups too, and a side goal joins its source goal's group. Starred becomes a group named Starred, in the same order. On iPhone, the Goals tab shows the groups and a goal's More menu has Move to Group; reinstall the iPhone app (an older one shows grouped goals under Starred).

## 0.247.0

- **Expanding hidden lines in a guided review keeps your place ([#372](https://github.com/yixunx/ymux/issues/372)).** Showing a long gap of unchanged lines above the code you were reading pushed that code off the screen. The page now scrolls by the height it added, so the code stays where it was; expanding a gap below the screen doesn't scroll.

## 0.246.0

- **Bold Chinese and Japanese text no longer shows literal `**` ([#371](https://github.com/yixunx/ymux/issues/371)).** Markdown's emphasis rules expect a space after closing punctuation, so `**对，就是这个意思。**按建议的改法` or `**结论：**这是` showed the markers instead of bold. A pre-pass now lets bold, italics and strikethrough open or close next to CJK punctuation when a CJK character is on the other side, following the markdown-cjk-friendly rules, in discussions, guided reviews, quick chat and the goal manager on the Mac and on iPhone. English text, code, links and math are unchanged. Reinstall the iPhone app for the iPhone part.

## 0.245.0

- **Review feedback reaches a working lead at once ([#369](https://github.com/yixunx/ymux/issues/369)).** Comments, thread replies, guide update requests and the notice after you edit files in a guided review waited in the lead's inbox until its turn ended. They now take the same path as a discussion reply, also on remote hosts: a working Codex or Pi lead gets them in its current turn, and a Claude lead is interrupted and continues in the same conversation. If the provider refuses, the feedback stays queued for the next turn.
- **A review marked done stays done after a reply that doesn't ask you anything ([#370](https://github.com/yixunx/ymux/issues/370)).** Only a reply that asks you something, or a new version with different changes or an agent question, brings it back to the sidebar. A version with the same changes, such as a rebase, keeps it done, and an informational reply shows as unread on the review's row in the goal's Reviews tab without marking the goal.

## 0.244.0

- **Session listings no longer pass on raw internal tags ([#368](https://github.com/yixunx/ymux/issues/368)).** `ymux_list_sessions` returned each session's intent and last outcome as raw text, so Claude Code's `<agent-message>` and `<task-notification>` blocks and ymux's own prompt tags went straight into an agent's tool results. They're now shown as readable previews such as `message from <sender>: …` and `task notification: <summary>`; `ymux_inspect_session` still returns the full text.

## 0.243.0

- **Smaller agent context: managers no longer get the whole model list ([#366](https://github.com/yixunx/ymux/issues/366)).** The goal manager and goal leads used to get every enabled provider/model/effort combination in their context (about 4 KB with pi), resent whenever their context changed. They now get one line naming the default model and pointing to `ymux_list_models`, which still returns every enabled choice. Codex workers, which can't start sessions, no longer get the list at all.

## 0.242.0

- **Edit review diffs in place ([#365](https://github.com/yixunx/ymux/issues/365)).** In a guided review on the Mac, the pencil beside a line (changed or context) opens that part of the working file right in the diff, with the cursor on that line, instead of the whole file. ⌘S saves only those lines and the step shows your uncommitted change without moving the page; if the lines changed on disk, **Reload Diff** is offered instead of overwriting. **Open Whole File** opens the full editor at the same line, and the file header's **Edit** still edits the whole file.
- **Open remote goals' files in VS Code ([#364](https://github.com/yixunx/ymux/issues/364)).** A remote goal's worktree, a guided review of a remote checkout (its top, each file and each change, at that line) and a discussion file link that fails to open offer **Open in VS Code**, over Remote - SSH. ymux works out the target from the host's connect command (`ssh <target>`, or `coder.<workspace>` for `coder ssh`); **Settings › Remote hosts › Edit…** can override it with an SSH alias or a `vscode://` template, with a preview. Needs VS Code's Remote - SSH extension, and `coder config-ssh` once for Coder.

## 0.241.0

- **Goal moves find each host's own clones and don't bundle full history from partial clones ([#363](https://github.com/yixunx/ymux/issues/363)).** A move only searched a fixed set of home folders, so a target with its clones elsewhere (such as `/Volumes/git`) asked for a full bundle, which a `blob:none` partial clone can't make without fetching every blob from origin. Each host now searches its own repository folders: **Settings › General › Repository folders** on the Mac, `${XDG_CONFIG_HOME:-$HOME/.config}/ymux/repository-folders.json` on ymuxd, and when those are empty, the login shell's `$GIT_ROOT` before the usual folders. A target with no clone clones from origin with its own credentials; a clean, pushed checkout transfers no bundle and unpushed commits go in a thin one. When a full bundle is still needed from a partial clone, the preflight says so before the goal stops, and `git bundle` no longer lazy-fetches. The move dialog shows the clone each checkout will use, or the folders searched. Update `ymuxd` for moves from a remote host.

## 0.240.0

- **Trusted remote goals can start local tasks without approval ([#362](https://github.com/yixunx/ymux/issues/362)).** Choose **Trust Local Tasks from This Goal** in a remote goal's ⋯ menu, or **Run and Trust…** on one of its requests, and after a confirmation that goal's later requests start on this Mac the way **Run on This Mac** starts them. At most 2 run at once; requests over the limit, and the ones it already had, wait for you as before. Automatic runs don't go under Needs you or notify, and are marked "Started automatically (trusted goal)". Trust is kept only on this Mac (the host and its agents can't set or see it) and ends when the goal is done, leaves its host, or the host is removed. The goal's page shows **Trusted** with **Stop Trusting**, and Settings › Remote hosts lists trusted goals.

## 0.239.0

- **⌘F searches the goal manager and quick chat ([#361](https://github.com/yixunx/ymux/issues/361)).** ⌘F did nothing on these pages. It now opens the same find bar as a goal's discussion, also while you're typing a reply (your draft stays): matches are highlighted and counted by message, ⌘G and ⇧⌘G move between them, including into older collapsed messages, and Esc closes it. Inline apps are left out of the search and keep working.

## 0.238.0

- **Edit files directly in guided review on the Mac ([#358](https://github.com/yixunx/ymux/issues/358)).** Choose **Edit** in a file header or click the pencil beside a changed block. Save with ⌘S to leave the edits in your working tree and ask the lead to include them in its next commit and refresh the guide. If the file changed on disk, you can reload or confirm an overwrite. Editing is available for local checkouts apart from someone else's pull request.
- **Clear a conversation from the reply box ([#359](https://github.com/yixunx/ymux/issues/359)).** Send `/clear` by itself in the goal manager or quick chat on the Mac, or in the goal manager on iPhone, to clear it as the toolbar's Clear does; leading and trailing whitespace is fine. If clearing is blocked, nothing is sent and the reply box keeps the draft and shows why. With an attachment, or in a goal's discussion, `/clear` is sent as text.
- **Inline apps open full screen on iPhone ([#357](https://github.com/yixunx/ymux/issues/357)).** In a discussion, an app is a compact card with its title and **Open** (or **Continue** when it has saved choices), so scrolling the conversation is never captured. Tap it to open the app full screen, and go back or swipe back to the same place. **Send** and **Put in Reply Box** return to the discussion. The Mac still shows apps inline.
- **The Option-key hints are gone ([#360](https://github.com/yixunx/ymux/issues/360)).** Pressing Option no longer shows labels on sidebar rows and clickable controls. Shortcuts that include Option, such as ⌥⌘I and ⌥⌘4, still work.

Reinstall the iPhone app for the iPhone parts of #357 and #359.

## 0.237.0

- **Agents can show a small interactive app in a reply ([#356](https://github.com/yixunx/ymux/issues/356)).** When you have to decide about many items (keep or archive a list, pick findings to fix, approve PRs, choose options), a goal's lead, the goal manager or quick chat can put an app in its message instead of asking for a typed list. ymux saves a copy of the app with the message and runs it inline on the Mac and the iPhone, in a sandbox with no network and no access to your files or to ymux. Your choices are saved as you go and stay after a restart, on every device. Its Send asks you first, then posts your answer as an ordinary reply with the data attached. **Reload app source** reads the agent's file again. Update `ymuxd` in Settings → Remote hosts to use apps on remote goals; until then the app shows a note to update. See `docs/inline-apps.md`.

## 0.236.0

- **File links on remote goals open on the Mac ([#355](https://github.com/yixunx/ymux/issues/355)).** A `file:` link on a remote goal pointed to a path that exists only on the host, so clicking it only beeped. Now a link in the goal's description, its discussion or an open request fetches a fresh read-only copy from the host on each click: a document opens in its app and any other file is shown in Finder. The host serves only files the goal's text links, by their exact path, and refuses folders, `..` and symbolic links. Links to files in the host's vault still open in your synced vault. When a link can't open (host offline, older `ymuxd`, missing file, folder), ymux names the host and path and offers **Copy path** instead of beeping; a missing file on a local goal shows the same message. Update `ymuxd` in Settings → Remote hosts to open these links.

## 0.235.0

- **Clear the goal manager or quick chat in one click ([#354](https://github.com/yixunx/ymux/issues/354)).** The goal manager and quick chat on the Mac, and the goal manager on iPhone, have an eraser button in the top bar, to the left of the ⋯ menu, that clears the conversation at once; **Clear** in the ⋯ menu no longer asks for confirmation either. Both are disabled in the same cases as before, such as while a turn is running. Clearing still starts a new conversation and removes ymux's discussion and its attachments; the previous conversation stays in the provider's transcript on disk.

## 0.234.0

- **Scheduled checks keep retrying through a network outage ([#353](https://github.com/yixunx/ymux/issues/353)).** ymux asks a goal's lead about a due check at most three times when the lead's turns leave it unanswered (#250), and a turn that failed because the model couldn't be reached counted as one of those asks, so an outage of about an hour left a monitoring goal stopped until you stepped in. Now each ask is tied to the turn started for it: a turn that ymux sees fail doesn't count, and ymux asks again after 5, 10, 20 and 40 minutes, then hourly while failures continue. Asks whose turn completed, was interrupted, or whose outcome is unknown still count toward the three. While ymux retries, the goal shows that the lead's last turn failed (and a background goal stays surfaced) instead of "Manager check overdue"; the lead's next completed turn clears it.

## 0.233.0

- **Notifications only for requests ([#351](https://github.com/yixunx/ymux/issues/351)).** Settings → General → Notifications has a new option, **Only notify me about requests and problems**. With it on, ordinary agent replies and discussion updates no longer notify; new human actions, local task approvals from a remote lead, and alerts for a background goal that needs you still do. It applies to goals on this Mac and on remote hosts and is off by default. Remote goals also now notify for local task requests, and no longer miss new replies once their discussion reaches its recent-entries limit.
- **Codex agents can be archived after a safety refusal ([#352](https://github.com/yixunx/ymux/issues/352)).** When Codex refused a request, ymux could keep the turn marked as running (if the completion notification was missed) or read the thread's `systemError` status as unknown, and Archive refused with a generic message. A refused turn now ends as failed with a note that the provider declined it, its pending requests are cleared, and Interrupt settles a turn that Codex confirms has stopped. When archiving is blocked, the alert lists each blocker and what to do about it.

## 0.232.0

- **A goal no longer stalls silently when its lead stops at a token limit or goes idle ([#350](https://github.com/yixunx/ymux/issues/350)).** A pi turn that ended because the model reached its output token limit counted as a normal finish with no answer, so nothing showed that the lead had stopped. It now counts as a failed turn: the goal says the lead stopped (a background goal comes out of Background) and, when there's no answer, that the model reached `maxTokens` and that replying continues it. Separately, completion evidence from an earlier round kept a goal looking covered after you replied with new work; now only evidence recorded after your latest reply counts, so a lead that goes idle gets one prompt to record its next step and the goal shows that none is recorded. Goals saved before this version that are idle after a reply of yours get that prompt once.

## 0.231.0

- **The goal manager no longer misses messages from leads ([#349](https://github.com/yixunx/ymux/issues/349)).** A lead's message to the goal manager waited in its inbox, unread and unannounced, until you happened to ask it to check, sometimes for weeks. Now, when you talk to the goal manager and messages are waiting, it's told how many and from whom, reads and acknowledges them, and tells you about the ones that need you. The sidebar's Goal manager row shows how many are waiting until then. Messages from a closed goal or a lead that was replaced, archived or deleted stop counting as waiting (they're kept, with the reason). A lead sending to the goal manager is told it's read when you next talk to it, and to add a human action to its own goal if you need to act soon. No turn starts for the goal manager by itself.

## 0.230.0

- **Replies to remote goals take files ([#348](https://github.com/yixunx/ymux/issues/348)).** A reply to a remote goal (or to a request) with a file other than a PNG was refused by the host, because the Mac labelled every attachment as a PNG, and the reply seemed to vanish; a later reply could show a leftover PNG warning. Replies to remote goals now accept files and images as on this Mac: drag, paste or pick, up to 20 files and 11 MB, stored on the host for its lead to read. A refused reply returns to the reply box with a clear message, and a host whose `ymuxd` is too old for files (or for any attachment) says so before sending instead of dropping them. Update `ymuxd` to send files.
- **Refresh capabilities also refreshes connected hosts ([#347](https://github.com/yixunx/ymux/issues/347)).** Settings → Models → Refresh capabilities now refreshes this Mac's models and then every connected host's, at the same time, with a line per host (refreshed, offline, needs a newer `ymuxd`, failed). A host's sheet in Settings → Remote hosts has Refresh models, which refreshes only that host, without updating `ymuxd` or running its agent update hook. A CLI whose model query fails on a host is now reported instead of the refresh claiming success.
- **Releases notarize with the screen locked.** When the notary profile is stored in the login keychain file, the release script uses it, so a release started while the Mac is locked no longer stops with "No Keychain password item found"; otherwise the script says the screen is locked and how to store the profile.

## 0.229.0

- **Update ymuxd can also update the host's agent CLIs ([#346](https://github.com/yixunx/ymux/issues/346)).** Settings → Remote hosts → Update ymuxd, and `scripts/deploy-ymuxd.sh`, now run the host's own agent update hook, `${XDG_CONFIG_HOME:-$HOME/.config}/ymux/update-agents`, after the new `ymuxd` is in place and before it starts or restarts, and show its output in the install log. The host decides how its Codex, Claude Code and Pi are installed and updated; ymux only runs the hook. A hook that fails or runs past 10 minutes doesn't stop the update: the log says so and `ymuxd` still starts. Without a hook, the log names the hook path and lists the versions of the CLIs `ymuxd` uses. When the host already runs this `ymuxd`, the button still runs the hook (asking first if agents are working there) and then refreshes the host's models. See "Deploy" in `docs/ymuxd.md` for an example hook.

## 0.228.0

- **ymux now requires pi 1.5.2 or newer.** Support for pi 0.84.3 is removed: its dialog workaround is gone, and an older pi is refused with a note to run `pi update`. Waiting-for-you dialogs come from pi's own `ui_prompt_start` / `ui_prompt_end` events.

## 0.227.0

- **Pi on remote hosts and iPhone ([#344](https://github.com/yixunx/ymux/issues/344)).** Linux/macOS ymuxd discovers and runs its own Pi in every agent role. Enable matching host models from the existing Models settings; host-only Pi choices carry a host label and start disabled. Remote Pi terminals attach like Claude's. Goal moves preserve Pi's native history with its destination cwd, falling back to a visible conversation checkpoint if needed. The iPhone groups Pi goal models by vendor and names Pi in Clear; reinstall the phone app for these presentation changes.

## 0.226.0

- **⌘R works on quick chat ([#345](https://github.com/yixunx/ymux/issues/345)).** Go → Reply was enabled only on a goal's page and the goal manager, so on quick chat the shortcut did nothing. It now focuses quick chat's reply box, also before its first session. On the goal manager's Routing tab, which has no reply box, ⌘R now switches to Discussion and focuses its reply box.

## 0.225.0

- **Pi can lead goals and discussions on the Mac ([#342](https://github.com/yixunx/ymux/issues/342)).** Use pi for goal leads, scheduled and delegated goals, the goal manager, quick chat and side chats. A lead interrupted by an app restart resumes once; manager and quick chat Clear start a new pi conversation. Change model switches pi in place, or carries the visible conversation between pi and Codex/Claude through a checkpoint. Pi still runs on the Mac; the phone can reply to existing pi goals and message or clear a pi manager, but cannot select pi or attach its terminal.

## 0.224.0

- **A closed Settings window no longer slows the main window ([#341](https://github.com/yixunx/ymux/issues/341)).** Once Settings had been opened, its window stayed alive after closing and kept redrawing its tab on every change in the workspace; on the Models tab, with pi's large catalog, that redraw recomputed the list of available models hundreds of times, so typing and switching tabs stuttered. Closing Settings now drops its content (reopening keeps the tab, the Models provider and the window size), the available models are worked out once per change instead of on every call, and the Models tab and the model menus read them once per redraw. On a catalog like the reported one (74 models, 324 choices) the same work went from about 1.2 s to 5 ms.

## 0.223.0

- **Pi models start disabled ([#340](https://github.com/yixunx/ymux/issues/340)).** Enable the models and efforts you want in Settings → Models. Pi's `enabledModels` no longer turns choices on in ymux. Your existing model selections, app default and session choices stay as they are.
- **The model list fills Settings ([#340](https://github.com/yixunx/ymux/issues/340)).** Settings opens taller and can be resized. The model list uses the remaining height, while the other tabs retain their form width and switching tabs keeps the window's size.

## 0.222.0

- **Workers can run on pi ([#339](https://github.com/yixunx/ymux/issues/339)).** [pi](https://github.com/earendil-works/pi) (`@earendil-works/pi-coding-agent`, 0.84.3 or newer) is a third harness next to Codex and Claude Code, so a worker or standalone session can use any model pi is set up for, such as Gemini, DeepSeek or Kimi. Model settings and pickers have a Pi tab, grouped by pi's provider (`moonshotai/kimi-k2.6`, …), with pi's thinking levels as efforts. ymux lists the models pi has credentials for; the first time it finds pi, the models in pi's `enabledModels` (`/scoped-models`) are turned on. pi runs in the agent's terminal with a ymux extension that gives it the ymux tools, delivers messages (steering a busy agent without stopping it), interrupts, follows `/new` and resumes the same conversation after a restart. Changing the model or thinking level in pi's own terminal is kept for that session. Permissions stay with pi and your own pi extensions; when one of them asks you to confirm, the goal shows Approval needed. Set pi's path in Settings → Advanced if ymux doesn't find it. Not yet: pi as a goal lead, goal manager or quick chat, switching a session to or from pi, remote hosts and the iPhone; ymux says so instead of starting one.

## 0.221.0

- **The goal manager connects again with Claude Code 2.1.326 ([#338](https://github.com/yixunx/ymux/issues/338)).** Claude Code 2.1.326 asks on every launch whether to trust a folder given with `--add-dir`, so the goal manager (and a Claude quick chat), which ymux started with `--add-dir` for its attachment folder, waited at that question after every restart until ymux gave up with "Claude has not connected". ymux now passes that folder in `--settings` as `permissions.additionalDirectories`, which asks nothing, and the session can still read its attachments without asking. When a Claude session doesn't connect, the note and the alert now say which session it is.

## 0.220.0

- **Remote Claude terminals follow this Mac's theme ([#337](https://github.com/yixunx/ymux/issues/337)).** Claude Code's Auto theme follows its terminal's background, which on this Mac Ghostty reports. A remote Claude ran in a terminal on `ymuxd` that nobody answered while you weren't viewing it, so it could stay in the old colors. The Mac now tells `ymuxd` its terminal background when it connects and whenever the theme changes, and `ymuxd` answers Claude's color queries and sends the change notifications, so remote Claude sessions switch with this Mac even when no one is viewing them, and new ones start in the current theme. With several Macs, the latest connection or theme change wins. Update `ymuxd` to use it; Codex sessions are unchanged.

## 0.219.0

- **New goal keeps your draft when you change hosts ([#336](https://github.com/yixunx/ymux/issues/336)).** The New goal draft now belongs to this Mac, not to each host: switching between This Mac and a remote host, or between remote hosts, keeps the title, context, attachments and first action, also after a restart. Project and model choices carry over where the new host has them; the others are cleared with a note to review them. A remote goal clears the draft only once its host confirms it, so a failure or anything typed meanwhile is kept. Drafts kept per host by earlier versions are imported once and can be recovered from the ⋯ menu. A remote host can't receive attachments with a new goal yet, so a draft with attachments says so and can't be created there, instead of losing them.

## 0.218.0

- **Snooze in fewer clicks ([#331](https://github.com/yixunx/ymux/issues/331)).** Snooze in a goal's sidebar menu, its ⋯ menu and the menu bar's Goal menu is now a submenu of common times, each naming the time it snoozes until in your time zone: In 1 Hour, This Morning (before 8 AM), This Evening (before 5 PM), Tomorrow at 9 AM and Next Monday at 9 AM. Choosing one snoozes the goal at once, on this Mac or a remote host. Custom… opens a sheet with the calendar and time already showing, starting at tomorrow 9 AM; Return snoozes and Esc cancels.
- **Local task requests take one line each ([#332](https://github.com/yixunx/ymux/issues/332)).** A remote goal's requests for a local task used to be full cards above the discussion, so two of them took most of the page. They are now one small box with a row per request: its title, who asks or where it is, and its one-click buttons (Review, Open Local Goal, Cancel, Retry), with what waits for you first. Review, the row's disclosure or ⌘J opens a request to show its text with Run on This Mac, I'll Do It Myself and Decline, one at a time; Run on This Mac is still shown only under the request's text. Many requests scroll inside the box, so the discussion keeps most of the page.
- **A declined local task goes, even while its host is away ([#333](https://github.com/yixunx/ymux/issues/333)).** Declining (or doing it yourself, or cancelling) while the remote host couldn't be reached left the goal under Needs you, with "Waiting for you to approve a local task", until the host came back; your answer now counts at once and is sent when the host is back. An answer the host will never accept (the request is gone there, or another Mac took it) ends the request instead of a Retry that keeps failing, and a failed decline can be dismissed. The lead's "Asked the Mac for a local task" line in the discussion now says where the request is (waiting for you, running, done, declined, cancelled), and a lead asking again for the same open step no longer adds a second request.
- **Sidebar controls hide with the sidebar ([#334](https://github.com/yixunx/ymux/issues/334)).** Group Goals and Remote Hosts now leave the toolbar, including its overflow, when the sidebar is collapsed, and come back in the same place when it opens. View → Group Goals By opens the sidebar before applying the grouping.
- **Start a Fresh Lead When Idle can be turned off and on again ([#335](https://github.com/yixunx/ymux/issues/335)).** The goal menu kept reading an old copy of the goal, so another click saved the same choice and its checkmark went stale. The ⋯ and sidebar menus now read the current setting on the goal's own host, background and remote goals included, and the choice survives restarts.
- **A remote goal's lead can withdraw its own local task request ([#333](https://github.com/yixunx/ymux/issues/333)).** A new tool, `ymux_cancel_local_task`, lets the lead that asked for a step take the request back when it changes approach or no longer needs it, so it doesn't wait under Needs you. A pending request leaves this Mac's page at once; one already running here stops its local goal and sends no result. The discussion's request line says "withdrawn by the lead". Older Macs see it as a cancellation and stop the same way.

## 0.217.0

- **The quit question says the sessions it counts are on this Mac ([#328](https://github.com/yixunx/ymux/issues/328)).** Quitting never counted or interrupted a remote host's agents: it only closes the connection to `ymuxd`, and their turns keep running there. The question now reads "N sessions on this Mac are still working", says so when remote hosts are set up, and names the sessions doing a step a remote goal asked this Mac for (a local task): those are this Mac's, so they stop with it, and their remote goal waits for the result.
- **⌘R and the Goal menu work on a remote host's goal ([#329](https://github.com/yixunx/ymux/issues/329)).** The menu bar looked for the current goal only among this Mac's goals, so on a remote host's goal Go → Reply (⌘R), Mark Goal as Done (⇧⌘D), Mark Request Done (⌘D), Artifacts (⌘4) and most of the Goal menu were disabled and their keys did nothing. They now act on the goal on its own host, as its ⋯ menu does. The Agent menu no longer offers actions for an agent of this Mac's that isn't shown.
- **A finished local task leaves the remote goal's page ([#330](https://github.com/yixunx/ymux/issues/330)).** Once a remote goal's request for a local task has ended (its result sent, done by hand, declined or cancelled), its card no longer stays above the discussion for a day saying "Local task … Result sent". The discussion's line ("Result from …", "Declined on …", "Cancelled …") is the record, and the local goal stays under Closed runs. The card still shows while the request waits for you, while it runs on this Mac, and while this Mac still has a result or answer to send.

## 0.216.0

- **Sidebar rows line up with the section titles again ([#327](https://github.com/yixunx/ymux/issues/327)).** Since v0.198.0, once a background run had closed, every sidebar row sat 9 pt right of the section titles: Background's "Closed runs" was a disclosure row, and one such row makes the sidebar leave room for a triangle before every row. Closed runs is now a section of its own right under Background (shown while Background is open), with the same header as the other sections; it lists the same runs and still starts collapsed. A goal with subgoals still shifts the rows, as before v0.198.0.

## 0.215.0

- **Review names start with the repository's name ([#326](https://github.com/yixunx/ymux/issues/326)).** A guided review is now called "<repository>: <title>" in the sidebar, the window title and menus, as in "ymux: Attachments in the manager chat". The repository is the one a checkout belongs to, so a review of a linked worktree such as `ymux_attachments-325` shows `ymux: …`; the row's tooltip and the page's header still show the checkout's folder and branch. Reviews saved earlier get the prefix the next time ymux starts, as long as their checkout still exists. A name you gave with Rename… is shown exactly as you typed it, and Reset Name brings back the prefixed name. Leads no longer need to put the repository in their titles: ymux adds it, and doesn't repeat it if a title already starts with it.

## 0.214.0

- **A Claude goal manager or quick chat reads its attachments without asking ([#325](https://github.com/yixunx/ymux/issues/325)).** Their attached files are kept in ymux's data folder, outside their project, so Claude Code could stop to ask before reading one. A Claude goal manager and quick chat now start with `--add-dir` for their own attachment folder only.

## 0.213.0

- **Attachments in more boxes ([#325](https://github.com/yixunx/ymux/issues/325)).** The goal manager's and quick chat's reply boxes take pasted, dropped and attached files and images, shown in their threads; the iPhone's Manager tab sends photos to the goal manager (with a Mac or ymuxd that has this release). A message to an agent directly from a goal page, and replies in a goal's discussion, give the agent each attached file's absolute path, so it can open them. Every reply box takes files dragged from Finder or images from other apps (they used to insert the file's path as text), and the Edit comment sheet can add attachments too. Clearing the goal manager or quick chat removes the files its messages attached.

## 0.212.0

- **The Reviews tab counts the reviews not done ([#324](https://github.com/yixunx/ymux/issues/324)).** A goal's tab reads "Reviews (2)" for its reviews not marked done, hidden ones included, and plain "Reviews" when every one is done; on a remote host's goal the tab counts now change as soon as a review is marked done or brought back.

## 0.211.0

- **Hide a review from the sidebar, with a Reviews tab ([#323](https://github.com/yixunx/ymux/issues/323)).** Hide from Sidebar on a review's row (or the eye button and Goal → Hide Review from Sidebar on its page) puts it away until you bring it back; unlike Mark as Done, a new version or reply from the lead leaves it hidden, and its unread mark shows only in the goal's new Reviews tab, which lists every review with an In sidebar switch. A remote host's reviews can be hidden once it runs this version.

## 0.210.0

- **No more crash when switching quickly between a goal and its review ([#322](https://github.com/yixunx/ymux/issues/322)).** Clicking back and forth between a goal and a review in the sidebar could quit ymux while the agent panel was still opening or closing.
- **Moving between pages changes the agent panel at once ([#321](https://github.com/yixunx/ymux/issues/321)).** When switching to or from a review shows or hides the agent panel, it now changes instantly instead of sliding; the Agent button and ⌥⌘I still animate it.

## 0.209.0

- **A remote goal can ask this Mac for one step ([#313](https://github.com/yixunx/ymux/issues/313)).** When a goal on a remote host needs something only this Mac can do (a portal its environment can't reach, say), its lead asks for it and the goal shows under **Needs you** with a card saying what it wants and why: **Run on This Mac** starts a background goal here that does it and sends its result back to the remote lead when it closes, **I'll Do It Myself** sends your own result, and **Decline** tells the lead. Nothing runs without your click, and the request's text is treated as the remote agent's, not yours. The remote host needs a ymuxd from this version.
- **A long-running goal gets a fresh lead when it goes idle ([#314](https://github.com/yixunx/ymux/issues/314)).** When a goal's lead has gathered more than 200k tokens of context and the goal is waiting on a check or on you, or runs in the background with nothing to do, ymux starts a new lead conversation. The new lead picks up from the goal, its discussion and the previous lead's last reply, and the next event (an issue, a PR change, your reply) goes to it. This is on by default for background goals; turn it on or off with **Start a Fresh Lead When Idle** in the goal's ⋯ menu. Each agent's **Details…** shows its context size, and with **Show archived agents** the goal's canvas shows earlier leads and why they were replaced. Nothing is posted to the discussion.
- **Updating a goal's artifacts echoes only what changed ([#315](https://github.com/yixunx/ymux/issues/315)).** `ymux_update_goal` no longer sends a goal's whole artifact list back after every change: it returns the entries that are new or different, the ones removed, names that matched nothing, and the counts. A goal with dozens of links no longer fills its lead's context with them on each update.
- **Finished artifacts fold away ([#316](https://github.com/yixunx/ymux/issues/316)).** An artifact can be marked finished, by you (**Mark as Finished** on the Artifacts tab) or by the lead. Finished entries move to a collapsed **Finished** section at the bottom of the tab, the tab's count shows only current ones, and `ymux_read_goal` lists only current entries unless asked for the finished ones. **Mark as Unfinished** brings one back.
- **Math in replies is typeset ([#317](https://github.com/yixunx/ymux/issues/317)).** LaTeX math in the goal discussion, the goal manager, quick chat and guided review explanations and comments now renders as math: `\(…\)` or `$…$` inline, `\[…\]` or `$$…$$` for display, following the theme and the discussion text size. A `$` counts only when it reads as math, so prices like "$5 and $10" and `$HOME` stay as written, and code is never touched. ymux bundles KaTeX 0.19.1 for this and loads nothing from the network. The iPhone app still shows math as its TeX source.
- **Readable review names, and rename ([#320](https://github.com/yixunx/ymux/issues/320)).** A review in the sidebar is now named after what the change does: the lead gives it a short title, and a review without one is named after its first step instead of its checkout's folder and branch. **Rename…** in the review's menu (or Goal → **Rename Review…** on its page) gives it your own name until you choose **Reset Name**; the tooltip and the review page's header still show the checkout and branch. A remote host's reviews can be renamed once its ymuxd is on this version.

## 0.208.0

- **Reviews open with the agent panel collapsed ([#318](https://github.com/yixunx/ymux/issues/318)).** Switching to a review collapses the agent panel; show it there with ⌥⌘I or the Agent button and it stays until you switch to a review again. Goals and other pages keep the panel as you last left it there.
- **Reviews in the sidebar without an icon ([#319](https://github.com/yixunx/ymux/issues/319)).** A review's name now starts under its goal's title, in the same smaller gray type, so the sidebar has fewer different left edges.

## 0.207.0

- **Sidebar marks line up without taking space from titles ([#312](https://github.com/yixunx/ymux/issues/312)).** Counts, unread dots and a waiting goal's clock (when it's the row's only mark) share one column at the right edge, and warnings line up in the column to its left. A row now leaves room only for the marks it shows, so titles wrap as they did in v0.204.0.

## 0.206.0

- **Releases come with and without phone access ([#310](https://github.com/yixunx/ymux/issues/310)).** `ymux-macos-arm64.zip` is now ymux without phone access: no Settings → Phone, nothing listening for the iPhone app, and none of that code in the app. The full app is `ymux-full-macos-arm64.zip`. Both are `ymux.app` with the same identity, so either replaces the other in place and keeps your data and privacy permissions; phone settings saved by the full app stay as they were. A Mac that pairs with the iPhone app and is installed by hand should download `ymux-full-macos-arm64.zip` from now on.
- **Sidebar as before v0.205.0, with quieter reviews ([#312](https://github.com/yixunx/ymux/issues/312)).** Reviews under a goal are always shown, with no disclosure triangle of their own, in smaller gray type; goals with subgoals start collapsed again; the dots, counts and warnings at the right line up in columns; typing in Filter goals keeps the focus again.
- **Quitting counts every working session ([#311](https://github.com/yixunx/ymux/issues/311)).** The quit question now says "1 session is still working" or "3 sessions are still working" instead of "Codex session(s)", since it counts Claude Code sessions too. With Codex disconnected, working Claude Code sessions are still interrupted when you quit (they used to be left running) and the question names only the Codex sessions it can't interrupt.

## 0.205.0

- **Move a goal between this Mac and a remote host ([#307](https://github.com/yixunx/ymux/issues/307)).** A top-level goal's menu has **Move to <host>…**, and a remote goal's **Move to This Mac…**. A preflight sheet shows what moves first. The goal, its subgoals, discussion, agents with their conversations, each linked git checkout with its uncommitted changes, and the project notes move; the goal stops on one host before it starts on the other, and a crash or lost connection at any step picks up where it was. Messages you wrote on a remote host arrive marked as written there. The remote host needs ymuxd from this version ([details](https://github.com/yixunx/ymux/blob/main/docs/goal-handover.md)).
- **Reviews are sidebar items under their goal ([#309](https://github.com/yixunx/ymux/issues/309)).** Each guided review (one per checkout) is now a row under its goal instead of the goal's Review tab: click it to open the review, ↑/↓ go through goals and reviews alike, and dragging a goal brings its reviews along. Mark a review as done (its toolbar, its context menu or ⇧⌘D) to take it off the sidebar until the lead saves a new version or replies; the goal's menu brings it back. A review's own dot shows new replies and versions, and the goal's dot is now only for its discussion. ⌥⌘4 opens a goal's first review. Switching the sidebar's grouping no longer leaves rows drawn wrong.
- **Review tab: side-by-side diffs ([#308](https://github.com/yixunx/ymux/issues/308)).** Check **Side-by-side diff** at the bottom of a review's step list (or press **s**) to see old code on the left and new code on the right, in every review on this Mac, including remote goals. Line numbers, comments, selections with **C**, other steps' dimmed lines, folds and keys work as in the unified view. A page too narrow for two columns shows the unified diff and says so. Unified stays the default.

## 0.204.0

- **Remote goals follow your theme at once ([#305](https://github.com/yixunx/ymux/issues/305)).** Switching the theme (or the text size or discussion width) now recolors a remote host's goal pages right away (the discussion, Review tab and reply box), as it does for this Mac's goals. They used to keep the old colors until the host next changed, which could leave dark text on a dark page, and kept them for good while the host was offline.
- **Review tab: Tab types a tab in a comment box ([#306](https://github.com/yixunx/ymux/issues/306)).** Pressing Tab while writing a comment, reply or edit on the Review tab now inserts a tab where you're typing instead of moving the cursor to the goal's message box. ⇧Tab still leaves the box.

## 0.203.0

- **Review tab: a comment on another step's lines lands on that step ([#304](https://github.com/yixunx/ymux/issues/304)).** A step's page also shows other steps' changed lines near its own, labelled **step N**. A comment on one of them is now saved on that step and shows there, wherever you opened or sent its box (the box says "Comment on step N"); a comment on unchanged lines goes to the step whose page you send it from. Comments saved before keep their step.

## 0.202.0

- **Quick chat gets a discussion page ([#303](https://github.com/yixunx/ymux/issues/303)).** Quick chat's page now works like the goal manager's: a discussion of what you asked and its answers with a reply box (⌘Return sends, or steers while it works), the sidebar row's working and unread marks, and **Clear Quick Chat…** in the ⋯ menu to start over in the same project and model. Its project and model are chips under the reply box: a new model applies from the next answer and is noted in the discussion; a new project starts a new quick chat there, after asking if the current one has a discussion.
- **iPhone: goal pages show when an agent is working ([#302](https://github.com/yixunx/ymux/issues/302)).** While a goal's lead, a worker or a subgoal's agent works (the green ring on its dot), its page ends with "Agent working…", as the Manager tab does. It shows in view at the newest post and doesn't move what you're reading when you've scrolled up. Rebuild the iPhone app.
- **iPhone: a table shows every row ([#301](https://github.com/yixunx/ymux/issues/301)).** A Markdown table whose cells wrap to different numbers of lines shows each row at its own height, the last one too, instead of stretching short rows and cutting off the bottom. Rebuild the iPhone app.

## 0.201.0

- **iPhone: rules between posts line up with the text ([#300](https://github.com/yixunx/ymux/issues/300)).** Consecutive posts by the same agent are split by the same rule as different agents, spanning the text from margin to margin instead of starting at the author's name; your reply stays the edge-to-edge band. Rebuild the iPhone app.

## 0.200.0

- **Archive projects you're done with ([#298](https://github.com/yixunx/ymux/issues/298)).** Archive a project from its page, its heading's menu with goals grouped by project, or by asking the goal manager. ymux then leaves it out of New goal, quick chat and the goal manager's project list, without touching its folder; its goals keep working, and giving a goal work there brings the project back. Settings → General → Tidy Up Projects suggests projects with no open goals and no activity for 30 days. The goal manager now sees each project's goal, last activity and open goals when routing. The iPhone and remote hosts follow it (remote hosts need this ymuxd version).
- **iPhone: your reply is the clearest break in a discussion ([#297](https://github.com/yixunx/ymux/issues/297)).** Your posts are a full-width tinted band aligned with the agents' text, consecutive posts by the same agent are split by a lighter inset rule, and different agents by a full-width one. Rebuild the iPhone app.
- **Faster fixes and releases ([#299](https://github.com/yixunx/ymux/issues/299)).** The iOS UI suite runs green and in about half the time, `swift test` is faster, and `scripts/verify.sh` records a tested commit so a release of it doesn't run the suites again. The issue runner's runbook describes the standing-goal workflow and lighter, tiered verification.

## 0.199.0

- **iPhone: discussion posts are easier to tell apart ([#296](https://github.com/yixunx/ymux/issues/296)).** Each post opens with its author (an avatar, the name, then the time), neighbouring agent posts are separated by a rule, and a lead's posts read "Lead agent" as on the Mac instead of "Goal · <goal title>". Your posts keep their card, ymux's lines stay quiet, and the Manager tab uses the same layout. Rebuild the iPhone app.

## 0.198.0

- **Background goals work quietly and surface on problems ([#295](https://github.com/yixunx/ymux/issues/295)).** A background goal stays in Background while it works, with its row's running mark and "Background · N running" in the section header (collapsed or not). It comes out only when it needs you or has a problem: an agent stopped with an error or interruption nothing will resume, its lead couldn't start, a delivery couldn't be confirmed, or its schedule skipped a run because this run is still open. Its page says why once, with the actions, you're notified once, and it goes back when that's resolved. Runs their lead closed with nothing for you are under Background → Closed runs instead of Done. ymux's own discussion lines are quiet event lines. On the iPhone too (rebuild it); remote hosts need this ymuxd version.

## 0.197.0

- **Remote hosts and grouping moved to the sidebar's top right ([#290](https://github.com/yixunx/ymux/issues/290)).** The two bottom-left items are gone. **Remote Hosts** (shown only when hosts are configured) is a cloud summarizing every host at a glance: gray when connected, with an arrow while connecting, orange with an exclamation mark when some are offline, crossed out when all are. Click it for each host's state, last update, offline reason, Retry and Remote Host Settings. **Group Goals** chooses Status or Project grouping, also under View → Group Goals By. A host retrying after a failure now stays "offline" instead of flickering.
- **Review tab: faster in large checkouts ([#291](https://github.com/yixunx/ymux/issues/291)).** The steps and diff show before ymux finishes scanning the working tree for uncommitted changes ("Checking for uncommitted changes…"), and returning to the tab shows the last read at once while it reads the checkout again. Remote hosts need this ymuxd version for the two-phase read.
- **Obsidian follows remote goals ([#292](https://github.com/yixunx/ymux/issues/292)).** Selecting a remote host's goal switches Obsidian to its project's copy in this Mac's synced vault, like a local goal (nothing happens while the sync hasn't brought it over), and Goal → Open in Obsidian in the menu bar works for remote goals.
- **iPhone: "needs you" and "working" together ([#293](https://github.com/yixunx/ymux/issues/293)).** A goal that needs you while an agent works on it shows a green ring around its orange dot and "Needs you · Agent working" on its row and page; its requests in Needs you say "Agent working". Rebuild the iPhone app.

## 0.196.0

- **Restart ymux on your Mac from the iPhone ([#289](https://github.com/yixunx/ymux/issues/289)).** The phone's connection sheet shows the Mac's running version and any newer installed one, with **Restart ymux…**. It asks first (the version it starts and the agents it interrupts), then ymux quits normally and reopens itself from its installed location, behind your other windows, and the phone reconnects to the new version. Interrupted turns are kept, and leads pick up again after the restart. The Mac's update banner gets a Restart ymux button too. The Mac must already run this version: restart it by hand once after installing. Rebuild the iPhone app.
- **iPhone: Mark as Done looks right on iOS 26 ([#288](https://github.com/yixunx/ymux/issues/288)).** It's now its own tinted button at the trailing edge of a goal's bar, apart from the More menu, instead of sharing one capsule with it (with an odd gap and the words against the edge). Reopen stays plain, and ⋯ menus use the plain ellipsis inside the glass. Rebuild the iPhone app.

## 0.195.0

- **Edit and delete review comments kept to post ([#285](https://github.com/yixunx/ymux/issues/285), [#286](https://github.com/yixunx/ymux/issues/286)).** In a guided review, a comment you kept to post can be edited in place (**Edit**) and deleted (**Delete**, which asks first and replaces "Don't post"). An agent comment you adopted gets **Edit for posting**: the agent's text stays as it wrote it, and your wording is shown under it and is what gets posted. Comments sent to the lead or already posted stay as they are; Un-adopt takes an adopted comment off the list. Remote hosts need this ymuxd version for it.
- **`issue_watch` wakes the lead right away ([#287](https://github.com/yixunx/ymux/issues/287)).** The first poll that sees a new issue or comment wakes the lead, instead of waiting 3 minutes for changes to settle, and changes seen while an earlier wake-up is still waiting are queued at once (replacing it if it hasn't been sent) rather than held until it's consumed. `pr_watch` keeps its debounce.

## 0.194.0

- **Background goals stay visible while their agents are busy ([#284](https://github.com/yixunx/ymux/issues/284)).** A background goal now stays out of the Background section while any of its agents (or its subgoals' agents) is in a turn, still has background tasks such as a test run or a watcher, or has a report or message that hasn't reached it yet. It goes back by itself once none of these holds. The iPhone's and remote Macs' view of the goal follows the same rule.
- **iPhone: the keyboard can always be put away ([#283](https://github.com/yixunx/ymux/issues/283)).** A swipe down over the discussion (Manager tab, goal page) or a form hides the keyboard, keeping what you typed, and sending from the Manager tab or a goal page hides it too, so the tab bar is reachable again. Rebuild the iPhone app to get it.

## 0.193.0

- **Background goals ([#279](https://github.com/yixunx/ymux/issues/279)).** A goal or scheduled goal can now run in the background: it waits in a collapsed **Background** section of the sidebar and appears in the usual sections only while it's working or needs you, then goes back by itself once nothing is left for you. Its lead may close a finished run that needs nothing from you, and you're notified (and see it as unread) only when it asks you for something. Turn it on with "Run in the background" on a scheduled goal, or Move to Background in a goal's menu (also on the iPhone); leads can't move goals into the background themselves. A scheduled background run is skipped while the previous run is still open. Goals can also wait on new GitHub issues: an `issue_watch` check polls a repository (your issues and your comments only, every 5 minutes by default, without model calls) and wakes the lead when one opens or gets a comment. Rebuild the iPhone app for its Background section, and update ymuxd on remote hosts for their goals to support it.
- **A discussion for the goal manager ([#280](https://github.com/yixunx/ymux/issues/280)).** The Goal manager page now shows a discussion like a goal's: what you send from the page, the iPhone or its terminal, and its answer at the end of each turn; answers to things ymux sent it (a goal changed, a worker reported) appear as quieter updates saying what they respond to. Send or steer with ⌘↩. **Clear Goal Manager…** in the ⋯ menu (or `/clear` in its terminal) empties the discussion and starts a new conversation; the provider's transcript stays on disk. Routing instructions moved to a **Routing** tab. The sidebar row shows when the manager is working or has a new answer. The iPhone app has a **Manager** tab, first in the bar, to message it and clear it (needs this Mac version; rebuild the iPhone app).
- **The goal manager can create goals on remote hosts ([#282](https://github.com/yixunx/ymux/issues/282)).** New tools let it list your remote hosts, create a goal on one (projects, model, "you go first") the same way New goal does, queueing it while the host is offline, and read that host's goals. New goal's "You go first" now reaches a remote host instead of being silently dropped; **update ymuxd on each host** to use it (an older host shows the option disabled with the reason).
- **The New goal host selector fits in ([#281](https://github.com/yixunx/ymux/issues/281)).** It's now a quiet chip above the title ("On This Mac" / "On Work Coder") instead of a labeled pop-up button. ⇧Tab from the title focuses it, ←/→ switch host, Space/↓/↩ open its menu, and Tab or Esc return to the title.

## 0.192.0

- **Reorder remote goals like local ones ([#278](https://github.com/yixunx/ymux/issues/278)).** The sidebar order is now kept on this Mac for every goal, so remote goals mix with local goals in each section and can be dragged and moved up/down. A remote goal seen for the first time, or one that starts needing you, goes to the bottom like a local goal. An offline host's goals keep their places. Remote hosts and the iPhone don't see this order.
- **A remote goal's canvas switches agents ([#275](https://github.com/yixunx/ymux/issues/275)).** Clicking a worker on a remote goal's canvas now shows that worker's terminal, with the same header and agent tabs as a local goal, instead of a list of every agent above the lead's terminal. The pane's title strip shows the remote host's state rather than this Mac's Codex status, double-clicking a card reopens a hidden pane, and a failed attach shows the host's reason.
- **Done remote goals stay detached ([#277](https://github.com/yixunx/ymux/issues/277)).** Opening a done remote goal no longer starts its agent on the host; the pane says the goal is done and offers Attach, as for a local goal.
- **Open in Obsidian for remote goals ([#276](https://github.com/yixunx/ymux/issues/276)).** For a remote goal, ymux opens the synced copy of its project in your local vault, matching by the path inside the vault. If it hasn't synced yet, the alert names the folder it expected. Obsidian links that name a vault this Mac doesn't have open the same file in a local vault. Goal → Open in Obsidian in the menu bar is still unavailable for remote goals.
- **Claude sessions stuck on a dialog show as needing you.** When a Claude lead or worker waits on a dialog in its terminal that isn't a regular approval prompt, such as Computer Use's "wants to control these apps" or a question from an MCP server, ymux now shows it in Needs you (Approval needed or Input needed) and tells its manager; it clears once answered. Long-running commands aren't flagged.

## 0.191.0

- **Remote goals in the same sidebar sections ([#274](https://github.com/yixunx/ymux/issues/274)).** Goals on remote `ymuxd` hosts now appear in Starred, Needs you, Working, Waiting, Idle, Snoozed and Done alongside local goals, instead of in a separate section per host. A small cloud on the goal's icon marks it as remote; hover for the host's name. In each section local goals come first, then each host's in Settings order; Done is sorted by completion time across hosts. ⌘J and the goal page's "N of M" follow the merged list. When a host is disconnected, its goals stay where they were with the last copy this Mac saved, the cloud gets a slash, and each host's status and Retry are a line at the bottom of the sidebar. Remote goals can't be dragged or moved up/down yet.
- **Remote hosts use your model settings ([#273](https://github.com/yixunx/ymux/issues/273)).** Models you turn off in Settings → Models and your default model now apply on remote hosts too: in New Goal, and for the host's own leads and workers. **Update ymuxd on each host** (Settings → Remote hosts) to get this; an older host keeps its own settings.
- **Claude leads no longer look idle while background work runs ([#272](https://github.com/yixunx/ymux/issues/272)).** ymux now learns about a Claude session's background shells, subagents, monitors and workflows from the tool calls that start them and the notifications that end them, instead of only from Claude Code's Stop hook, which a managed plugin can skip. `ymux_inspect_session` lists any ymux hooks Claude Code reported skipping as `skippedClaudeHooks`. A skipped `PermissionRequest` hook still means a Claude approval prompt doesn't show as needing you.
- **Star/Unstar first in the goal menu ([#271](https://github.com/yixunx/ymux/issues/271))**, in the sidebar's right-click menu and the goal page's Goal menu.

## 0.190.0

- **Needs you works as a queue.** A goal that starts needing you now goes to the bottom of **Needs you** instead of back to its old place in the list, so going from the top gives every goal a turn. Another request on a goal already waiting doesn't move it, starred goals keep their place in **Starred** (star the goals you're iterating on to keep them at the top), and you can still drag goals anywhere.
  - The count badge's color now says how long the goal has waited, from its oldest open request: bright orange under an hour, darker under a day, muted after that. Hover for when it started waiting.
  - ⌘J goes down the sidebar one goal at a time, Starred first, then Needs you from the top, so the selected row shows where you are; ⇧⌘J goes up. After you answer a goal and it leaves the list, ⌘J continues with the one that was below it. (It used to step through every request, oldest first, which could jump between goals.)
  - The goal page's Needs you panel shows how long the goal has waited and its place in the list, e.g. "waiting 3h · 4 of 20".
  - Mac only; the iPhone keeps its own order.

## 0.189.0

- **Switching goals shows the new discussion in the same frame ([#270](https://github.com/yixunx/ymux/issues/270)).** When you pick a goal in the sidebar (click or arrow keys), its discussion is prepared out of sight, already scrolled to the latest messages, and appears together with the goal's title, with no blank frames and no frame of the previous goal. In 16-switch recordings, every switch was free of blank and previous-goal frames. When the two goals' top panels differ in height, the new discussion can sit a little off for 1–5 frames. ⌘P, links, back/forward and remote goals switch without blank frames but may show the previous discussion for one frame. In one 0.188.0 run of about 290 switches the discussion's web process grew from 74 MB to 240 MB; with this change it showed no growth over the same runs.

## 0.188.0

- **Faster goal switching ([#268](https://github.com/yixunx/ymux/issues/268)).** The goal page and its discussion view now stay across switches instead of being rebuilt, so switching back to a goal takes about half as long as before (about 350 ms → 160 ms on a long discussion in a release build). Each goal still opens with its own reply draft, search and Show earlier state. The discussion stays hidden until it has scrolled to the latest messages, so it no longer flashes its top first. The first switch after launch is unchanged.
- **Marking a goal done with agents running ([#269](https://github.com/yixunx/ymux/issues/269)).** If the goal's lead or workers (including its subgoals') are still running, Mark as Done lists them and asks: **Let Them Finish** (as before), **Stop Them Too** (interrupts them, then retires them as usual) or **Cancel**. Nothing running → no question. The iPhone asks the same question when the Mac has this version. A Claude background task still running at Mark done now keeps its terminal until it finishes, unless you choose Stop Them Too.
- **iPhone app ([#266](https://github.com/yixunx/ymux/issues/266)).** Tabs at the bottom for **Needs you**, **Goals** and **Scheduled**; the connection status is an icon on the Mac button (tap it for details, Try again and Unpair); the Scheduled tab lists scheduled goals and has **Run Now**. Needs this Mac version; rebuild the iPhone app to get it.
- **Pane widths survive display changes ([#264](https://github.com/yixunx/ymux/issues/264)).** Only widths you set by dragging a divider or the window edge are remembered. A display disconnecting or reconnecting, zoom or launch no longer replaces them, and widths saved for windows narrower than the panes' minimums are dropped.
- **Solarized Dark and Solarized Light themes ([#265](https://github.com/yixunx/ymux/issues/265)),** with text colors adjusted just enough to meet ymux's contrast rules.
- **Goal owners keep the links you give them ([#263](https://github.com/yixunx/ymux/issues/263)).** Owners now register relevant links from the goal description, replies, review comments and attachments as artifacts, and keep them after the work is done.
- **Fewer rejected goal updates ([#267](https://github.com/yixunx/ymux/issues/267)).** `ymux_update_goal` now tells agents up front that `work_state=human` needs `human_actions` (and `external` needs `external_checks`) in the same call, and the errors say exactly what to send.

## 0.187.0

- **Remote goals now have terminals, review and files.** With a remote `ymuxd` host attached (Settings → Remote hosts), a remote goal works like a local one in more places:
  - **Terminals:** the agent panel shows the remote agent's live terminal, Claude Code or Codex, and you can type into it. The output streams over the same connection and never passes through the main thread, so typing elsewhere stays smooth. It detaches when you switch goals and re-attaches when you come back or after a reconnect. If the host drops, it says so, with an **Attach again** button. On Linux, Codex terminals now work through a new relay.
  - **Guided review:** a guide written on the host for a checkout on the host opens in the Review page. Comments and replies go back to the host.
  - **Files:** images in a remote discussion load from the host; images you paste into a reply are sent with it; file artifacts open as read-only copies. All of these are limited to files the goal itself links or lists.
  - **⌘J, ⌘P and history** cover remote goals too; ⌘P shows "on <host>".
  - Not yet: pasting an image into a remote terminal, and attachments on review comments for remote goals.
- **`docs/remote-setup.md`:** setting up a Coder workspace as a remote host, step by step, with a checklist and troubleshooting.
- `ymuxd`: when a workspace stops, its Codex host may exit before the turn is interrupted; the goal resumes after the restart, as before.
- Checked against a local Coder: Claude and Codex terminals typed into, switching away and back, stopping and starting the workspace while attached, a remote guided review commented on from the Mac, a remote artifact and an image reply, ⌘J and ⌘P across hosts, and a Codex lead interrupted mid-turn that answered its reply exactly once after the restart. Typing and switching measured the same as 0.186.0 on clean builds; typing while a remote terminal streams costs the same as with a local one.

## 0.186.0

- **Theme picker with previews ([#262](https://github.com/yixunx/ymux/issues/262)).** Settings → Appearance → Colors shows every theme as a grid of live previews, grouped into Dark and Light; click a tile or use the arrow keys to switch. Custom themes and theme files appear in it too.
  - New built-in variants: Catppuccin Latte, Frappé and Macchiato; Everforest Light; Flexoki Dark; Kanagawa Lotus; Rosé Pine (main) and Moon.
  - The preview's Send label picks a readable color on light accents.
- **iPhone app ([#261](https://github.com/yixunx/ymux/issues/261)).** Needs this Mac version; rebuild the iPhone app to get it.
  - Markdown tables render as a grid; wide ones scroll sideways.
  - Opening a long goal no longer shows a blank page until you scroll, and the newest post isn't hidden behind the reply box.
  - Its own goal order: Needs you, Starred, then Recent (unread first, then newest activity); Snoozed and Done collapsed. Subgoals are their own rows.
  - Mark as Done and Reopen, with the Mac's rules.
  - Attach or paste screenshots; images in the discussion show as thumbnails that open full screen.
  - A "Replying to: …" line stays above the reply box while you type, to pick which request you're answering.
  - The paper ymux icon.
  - Host API: `goal.setStatus`, reply `attachments` and the new `goal.attachment` work on protocol 1 and are listed in `hello`'s `features` (`docs/host-api.md`). An older Mac hides these on the phone.

## 0.185.0

- **The Mac can show and drive goals on a remote `ymuxd`.** Add a host in **Settings → Remote hosts** with a name and a connect command (default `coder ssh <workspace> -- '~/.local/bin/ymuxd' connect`). Its goals appear in their own sidebar group under your local goals, with the connection state in the group header. Goal pages, discussions, Needs-you items and the agent panel work for remote goals; **New goal** has a host picker; notifications fire for remote posts.
  - **Offline:** each host's goals are cached on the Mac, so they stay visible as "Offline · updated …", also after the app restarts. Replies and new goals written offline show as "Waiting to send", stay editable and deletable, and are sent once when the host is back.
  - **Install or update `ymuxd` from the Mac:** releases now carry `ymuxd-linux-x86_64`, listed in `SHA256SUMS`. The settings button downloads the version that matches the app (with `gh`), verifies it, installs it over the connect command and restarts `ymuxd` when the version changed. It also shows the startup-hook line. A version mismatch turns the button into an update offer.
  - Not yet for remote goals: terminals, review, and artifacts that need files on the server (read-only for now), and ⌘J, ⌘P and history, which still cover only local goals.
  - Agents started by `ymuxd` get the login shell's environment, so proxy settings in `~/.profile` reach them (`docs/ymuxd.md`).
  - Host API protocol 2 (`workspace.get` and its change events) sits next to version 1; the iPhone app is unchanged.
- **Faster sidebar:** a new post on an open goal no longer re-diffs the whole sidebar list (about 40 ms at a busy workspace's size); only that goal's row updates. A remote host's changes wait for a pause in typing (0.25 s), and your own sent reply shows as soon as the host confirms it.
- Checked against a local Coder: adding the host, a reply that a real Claude lead answered, a goal created from the Mac, going offline, a queued reply sent once after reconnecting, and a relaunch showing the cache. Typing and switching measured the same as 0.184.0 on clean builds; with a streaming remote host attached, there were no hitches from app work over 50 ms.

## 0.184.0

- **`ymuxd`: ymux without a window, for a Linux server such as a Coder workspace.** Nothing in the Mac app changes yet. `ymuxd` runs goals and their Claude and Codex agents on the server, keeps working when your Mac is closed, and serves the host API to a client over one long-lived `ssh … ymuxd connect`. It's built as a static Linux x86_64 binary on the Mac (`scripts/build-ymuxd-linux.sh`) and installed with `scripts/deploy-ymuxd.sh`; `docs/ymuxd.md` explains the startup hook that brings it back when the workspace restarts.
  - Agents on the server are told which machine they're on, that Mac paths don't exist there, and that progress belongs in the goal's discussion. Before starting an agent, `ymuxd` marks the project folders it manages as trusted in that server's Claude and Codex settings, so an agent nobody is watching doesn't stop at a trust prompt.
  - On Linux, Claude agents now connect to ymux.
  - Checked in a local Coder (Ubuntu 22.04, x86_64) set up like a real workspace: a Claude Haiku lead and a Codex lead each posted and finished a turn, the workspace was stopped and started, `ymuxd` came back by itself, and both leads answered again in the same conversations.
  - `scripts/coder-sim/` sets up that local Coder for testing.

## 0.183.0

- **Groundwork for the Mac working with goals on a remote host: pages now talk to a workspace host, not to ymux's core directly.** Nothing in the app changes. Each page gets its data, change notifications and capabilities (whether work can start, which models are available) from one host interface, and performs its actions through it. The Mac's own ymux is the only host for now. A remote host can later plug into the same pages. Local actions behave exactly as before: for example, a sent reply clears its draft in the same moment.
  - Typing and sidebar switching measured the same as 0.182.0 over 14 typing and 10 switching rounds, and the per-change cost is unchanged.
  - In the app, replying to a Claude lead's request with ⌘↩ and marking it done with ⌘D behave as in 0.182.0, and so do the rest of the earlier checks.

## 0.182.0

- **Groundwork for the Mac showing goals from a remote host: every page now reads from one workspace view instead of from ymux's core.** Nothing in the app changes. The view holds the goals, agents, discussions and live status that pages show, and about 90 queries moved onto it. A remote host's goals can later come into the same pages over the network. The view is built at most once per change and shares its indexes, so updates got slightly cheaper: about 1.4–1.7 ms of main-thread time per change at the size of a busy workspace (141 goals, 3,100 discussion entries), down from 1.8–2.1 ms.
  - Typing and sidebar switching measured the same as 0.181.0 over 6 rounds each.
  - In the app, windows, ⌘J, drafts, a 3,100-entry discussion and a live Claude terminal behave as in 0.181.0.

## 0.181.0

- **Groundwork for the Mac showing goals from a remote host: what each window has selected now belongs to that window, not to ymux's core.** Nothing in the app changes. The selected goal and agent, ⌘J and the other "open" requests, which goal's discussion or Review page you're looking at, and each window's own selection (#166) moved out of the core into per-window state. The core still decides what counts as unread: it's told which goals are being viewed, so a phone or a remote client can report viewing the same way later. Drafts are stored as before.
  - Typing and sidebar switching measured the same as 0.180.0, over 10 typing rounds and 4 switching rounds each. Changing the selection no longer rebuilds the sidebar's data.
  - In the app, two windows with different selections, ⌘J in each, switching between them, and a draft surviving quit and relaunch behave as in 0.180.0.

## 0.180.0

- **Groundwork for agents on a remote Linux host: ymux can now run Claude and Codex agents without its window.** Nothing in the app changes: on the Mac, Claude still runs in its terminal panel as before.
  - **Claude:** the process that runs a Claude agent no longer belongs to the window's terminal. It belongs to a terminal backend the host controls. On the Mac that backend is the same Ghostty terminal; a new pseudo-terminal backend runs Claude with no window at all. That backend also works on Linux, and it remembers the terminal's modes so a terminal opened later can show the agent correctly.
  - **Codex:** on Linux, ymux now has its own WebSocket client for Codex, because the system's networking library there doesn't support WebSocket. The Mac keeps the current client.
  - **Checked for real:**
    - Without a window, a Claude Haiku lead and a Codex lead each started, posted to their goal, finished the turn, and resumed the same conversation after a restart.
    - In the app, a Claude lead's start, terminal switching, parking when its goal is done, resuming, quitting and relaunching behave exactly as in 0.179.0.
  - Typing and sidebar switching measured the same as 0.179.0.

## 0.179.0

- **The iPhone app connects even when your tailnet's MagicDNS names don't resolve.** It tried the Mac's MagicDNS name and then its Tailscale IP, but iOS blocked the IP, so with MagicDNS off the phone only ever showed "Offline". The app now connects by IP too. Its traffic stays inside your tailnet's encrypted WireGuard tunnel, and only the Mac you paired with is ever contacted. When the app can't connect, it says why under "Offline", for each address it tried.
- **Settings → Phone shows the last connection that reached the Mac:** where it came from, when, and whether it was let in. "No phone has reached this Mac" means the connection never arrived.
- **ymux and ymux Dev can have Phone turned on at the same time.** Each now uses its own port (47815 for ymux, 47816 for Dev). When the port is taken, Settings says so plainly instead of showing a network error.

## 0.178.0

- **Follow and answer your goals from your iPhone.** Settings → Phone lets the ymux iPhone app (in `ios/`; build and install steps are in `docs/ios.md`) connect to this Mac. It's off by default.
  - **What the app does:** it opens on what's waiting for you, then your goals grouped as in the sidebar. A goal's page shows its discussion, and you can reply (typed or dictated), reply to or complete its actions, and start new goals.
  - **Offline:** everything you've seen stays readable without a connection. A reply written offline shows as "Waiting to send", can be edited or deleted until it goes, and is sent once when the phone reconnects.
  - **Connection:** ymux listens only on this Mac's Tailscale addresses, so the connection is encrypted by your tailnet. You pair the phone by scanning a QR code in Settings. **Reset pairing** issues a new code and disconnects every phone.
  - **Keeping the Mac reachable:** an option keeps the Mac awake while it's on power. Closing the lid still puts it to sleep, and the phone then shows what it saw last.
  - Approvals and push notifications aren't in this version.

## 0.177.0

- **Groundwork for the iOS app: a host API that other devices can use to follow and answer goals.** Nothing in the app changes yet. A client can list goals as the sidebar shows them, read a goal and its discussion, list projects and models, and send replies, answer or complete actions, create goals and mark goals seen. Every command carries a request ID, so a retried send never posts twice, even after ymux restarts. A reply to an action that was closed in the meantime arrives as an ordinary message quoting it, so nothing you wrote is lost. Changes reach a connected client in batches of at most ten a second, and nothing runs while no client is connected. The protocol lives in a small new `YmuxProtocol` module that also builds for iOS. It's documented in `docs/host-api.md`. Typing and sidebar switching measured the same as 0.176.0, also with a client connected.

## 0.176.0

- **Groundwork for remote hosts: ymux's core now builds and passes its tests on Linux.** This is the first step of running agents on a Linux server (a Coder workspace) and following goals from your phone. Nothing in the app changes. Mac-only parts (the pasteboard and image import, Obsidian switching, the review page's web view, the keystroke tracking that keeps typing smooth) moved out of the core into a new Mac-only module. Typing and sidebar-switching speed measured the same as 0.175.0. `scripts/linux-test.sh` runs the core tests in a Linux container.

## 0.175.0

- **Posting a review comment no longer scrolls the Review page to the top** ([#259](https://github.com/yixunx/ymux/issues/259)). Sending a step comment, a line comment or a thread reply with ⌘↩ or the box's send button jumped to the top of a long step, so you had to scroll back to find your comment and where you were reading. The page now stays where it was, with the comment you posted in view. Comments kept to post later and comments on the summary behave the same way.

## 0.174.0

- **The Review page's code now uses the whole width of a wide window** ([#258](https://github.com/yixunx/ymux/issues/258)). The whole page stopped at 1,100 px, so on a wide monitor, even with the agent panel closed, the diff stayed narrow, long lines wrapped and the rest of the window was empty. File sections, their diffs and diagrams now take the full width, so long lines stay on one line. The step's explanation, the summary, comments and comment boxes keep their 1,100 px reading width, also inside the diff.

## 0.173.0

- **ymux watches GitHub pull requests itself and wakes the lead only when one changes** ([#257](https://github.com/yixunx/ymux/issues/257)). A lead waiting on a PR used to be woken at a time it chose to look, and most of those turns found nothing new, so leads checked hours or days apart and you often saw a review before the lead did. A lead can now give a check a `pr_watch` with the PR's link. ymux reads the PR with `gh` every 2 minutes (no model, no tokens) and starts a lead turn only for a new review, comment, resolved thread, push or state change, after it has been quiet for 3 minutes, with what changed. Your own pushes and comments don't count, since agents push and comment as you, and CI counts only if the lead asks. The check panel shows the PR, when ymux last read it, whether it changed, and a **Poll now** button. If `gh` keeps failing (for example, its login expired), the lead hears about it once. The lead's own check time stays as a fallback.
- **Paste pictures and files into review comments and replies** ([#256](https://github.com/yixunx/ymux/issues/256)). They worked only in the discussion's reply box. Every comment and reply box on the Review tab now takes them the same way: ⌘V with a picture or a file copied in Finder, or the box's Attach files link. Pictures show in the thread, files are links you can open, and the lead gets each file's path so it can look at them.
- **A wide table or code block in a line comment's thread no longer gets cut off on the Review page** ([#255](https://github.com/yixunx/ymux/issues/255)). The thread sits in a row of the file's diff table, and wide content made that table wider than the file section, so the right side of the thread, including its text, was hidden and couldn't be scrolled. The thread now keeps to the file section's width, its text wraps there, and a wide table or code block scrolls sideways in its own box, as in the goal discussion.
- **Stopping a Claude agent's background task in `/tasks` no longer leaves its goal Working** ([#253](https://github.com/yixunx/ymux/issues/253)). Claude Code doesn't resume the agent after a task you stop, so ymux kept the task listed until the agent's next turn. ymux now drops a task as soon as Claude Code reports that it ended. Checked live for the other cases in #253: an agent waiting on its own background shell, on a background subagent, on a subagent that is running a shell, and on a shell a subagent left behind all stay Working until that work ends.
- **Agents choose a project's icon when they create it.** The automatic icon guesses from keywords in the project's name and goal, so a goal that says "long-running" got a running figure, and one with no keyword got a folder. `ymux_create_project` now takes an `icon`, picked from the new `ymux_list_project_icons`, and leads are told to pass the best fit. For projects you already have, `ymux_list_projects` shows each icon and whether it's only a guess (`icon_chosen: false`); ask any lead to set better ones with the new `ymux_set_project_icon`. An icon you picked yourself stays unless you ask to change it.

## 0.172.0

- **Catppuccin Mocha and Nord come in one version each.** 0.171.0 had a GPT and an Opus version of each; the Opus ones stay, named without the suffix, since they color Working blue and Done green. If you chose either version, ymux switches you to the one that's left.

## 0.171.0

- **New sessions no longer get `ymux_wait_for_updates`.** Agents wait by ending their turn, and ymux starts a new one when something arrives. In real runs with the tool gone, no lead handed a goal over early. Older Codex conversations keep their tool list, so ymux still answers the tool for them.
- **Ten new built-in themes:** Catppuccin Mocha and Nord (two versions each), Everforest Dark, Kanagawa Dragon, Kanagawa Wave, Switchboard, Flexoki Light and Rosé Pine Dawn.
- **Themes can set the review's code colors.** A new optional `syntax` map sets them by token, in theme files and the custom theme editor.
- **Clearer theme colors.** Monokai's unread dot was the same pink as its errors, and that pink was too dark for error text: unread is now cyan and errors a lighter pink. Graphite and Midnight's muted text is easier to read on headers. Links in Needs-you actions use the link color, and the canvas's unread dot uses the unread color, as the sidebar does.

## 0.170.0

- **A lead waiting in `ymux_wait_for_updates` now hears about subgoals and due checks.** These reach a lead with no inbox message, so a lead heard about a subgoal only when the wait timed out, and a due check never fired while it kept waiting. The wait now ends within seconds.
- **Agents wait by ending their turn.** Leads and workers are told to end their turn instead of holding it open in `ymux_wait_for_updates`, and ymux starts a new turn when something arrives. A worker says in its final reply what it's still waiting for, and its manager judges from that. Reports now say "Turn ended" instead of "Turn completed". This costs some extra lead turns: up to about 25% more input on Claude in short tests, and about the same on Codex.
- **A worker's report now wakes a subordinate manager**, and the manager of a worker with no goal. Before, it sat unread until that manager next ran.
- **A worker stopped on a background command no longer sets off a request for the next step.** The lead used to go and chase a worker that was about to resume.
- **Quitting no longer warns about sessions that are only waiting.**

## 0.169.0

- **Short table columns keep their words whole in discussions** ([#251](https://github.com/yixunx/ymux/issues/251)). A column beside one with long text could shrink to one character wide, breaking after every letter. A token too long for the thread, such as a long URL, now makes the table scroll sideways instead of breaking inside its cell.

## 0.168.0

- **ymux asks again about a scheduled check nobody answered** ([#250](https://github.com/yixunx/ymux/issues/250)). A check was only ever asked about once, so if the computer went off during the lead's turn, or the lead stopped without recording anything, the goal stayed on "A scheduled check is overdue" until you pressed **Ask for an update**. While the lead is free, ymux now asks again at least 5 minutes after the last ask, up to 3 asks in all, and tells the lead what's missing. The warning appears only once ymux will not ask again, and says what's missing.

## 0.167.0

- **The sidebar's right edge now shows only what's for you** ([#249](https://github.com/yixunx/ymux/issues/249)). It has the count of requests, otherwise a dot for unread posts and replies, plus the clock on a waiting goal. A running goal with nothing new has an empty right edge.
- **A running goal shows a green icon with a small play mark**, in place of the pulsing green dot ([#249](https://github.com/yixunx/ymux/issues/249)). The icon no longer changes colour for unread; the title stays bold.
- **Unread has its own theme colour** ([#249](https://github.com/yixunx/ymux/issues/249)). It defaults to the accent. GitHub Light uses blue, because its accent and working colours were nearly the same green. A GitHub Light theme file needs `"unread": "#0969da"` in its `roles` to get the blue.

## 0.166.0

- **The Review tab remembers your worktree across restarts** ([#248](https://github.com/yixunx/ymux/issues/248)). It used to go back to the goal's first worktree.
- **Remove worktrees you're done with from the Review list** ([#248](https://github.com/yixunx/ymux/issues/248)). The worktree menu has **Remove … from the list**, and **Bring back a removed worktree** to undo it. The guide and its comments stay. A removed worktree comes back by itself when you open a link to it, or when the lead saves a new version or replies in one of its threads. The list keeps at least one worktree.

## 0.165.0

- **Fewer goal discussion posts while you review** ([#246](https://github.com/yixunx/ymux/issues/246)). When an agent changed code for a review comment and reworded its review request for the new version, the discussion got an "Actions awaiting your response" post each time. Those posts are gone, and Needs you still shows the new text. Agents are also told to keep answers, commits and new versions on the review page. They can still post in the discussion when you reply there, when you ask for a guide update, or when something goes beyond the comments.

## 0.164.0

- **Agent replies in a review are easier to find** ([#247](https://github.com/yixunx/ymux/issues/247)). An agent's reply to a review comment highlights the goal in the sidebar until you've looked at its Review tab. **Comments** is now the first row of the step list and counts replied threads. It opens with questions for you, then replied threads with the latest reply first. Each thread shows the lines it's on, and its place opens it in the code; Back returns to Comments.

## 0.163.0

- **A lead keeps working while it waits for you.** A lead that asked you something stopped hearing from its workers until you answered, so its question could go stale and a worker's problem could go unseen. Workers' messages and results, subgoal changes and due checks now reach it. It can update what it's asking you, or answer what it can, and it stays quiet if nothing changed. This costs tokens when workers send many messages, and nothing limits it for now.
- **Messages to an idle agent arrive in seconds.** They used to wait 15 seconds before starting a turn; now it's 2.
- **Claude agents can wait without Codex.** On a Mac without a Codex connection, a Claude lead's `ymux_wait_for_updates` returned at once, and each wait cost a model request.
- **Waiting uses less context.** Inbox results repeat less text around the messages.

## 0.162.0

- **Agents' messages to each other arrive sooner** ([#245](https://github.com/yixunx/ymux/issues/245)). A message from a peer or a report used to wait until the recipient read its inbox or ended its turn. It now reaches a running agent when its current tool call finishes, without stopping it, as a manager's message does. Only a manager can interrupt, and your front conversation still reads its messages when you next talk to it.

## 0.161.0

- **A manager's message always reaches its worker** ([#244](https://github.com/yixunx/ymux/issues/244)). A note sent to a worker with `delivery=queue` could stay unread for good if the worker finished its turn without reading its inbox. By default a message now reaches a running worker when its current tool call finishes, without stopping it, and if the turn ends first ymux starts a turn to deliver it. `delivery=now` still interrupts. The `queue` option is gone.
- **Guided reviews use much less of the lead's context on large changes** ([#243](https://github.com/yixunx/ymux/issues/243)). `ymux_review_diff` now returns a map of the change units and the git command to read them, not every changed line, and doesn't resend the writing guide on revisions. In a comparison on an 80-file change, peak context fell from 249k to 140k tokens, though that lead read less of the code and wrote shorter explanations. On a 15-file change, the cost was about the same.

## 0.160.0

- **Files linked in a discussion open when clicked** ([#242](https://github.com/yixunx/ymux/issues/242)). Clicking a link to a local file in a discussion post or a review page did nothing and showed no error. Documents now open in their default app; scripts and other runnable or unknown files are still only shown in Finder.

## 0.159.0

- **A stray space in a tool path no longer looks like a missing install** ([#240](https://github.com/yixunx/ymux/issues/240)). A Codex or Claude Code path in Settings → Advanced that started with a space made ymux say the tool wasn't installed. ymux now ignores whitespace and newlines around these paths, including in values already saved, and removes them from the field when you leave it.
- **The model chip reads better on light themes** ([#241](https://github.com/yixunx/ymux/issues/241)). It was a heavy grey blob with low-contrast text. Light themes now use a much lighter fill, and dark themes look the same as before.

## 0.158.0

Review tab:

- **Code outside ASCII reads correctly.** Syntax highlighting garbled every non-ASCII character, so `Delete…` showed as `Deleteâ ¦` and Chinese comments and strings turned into noise.
- **Wrapped lines keep their indentation.** A long line used to continue from the left edge of the code. It now continues past its own indent, tab-indented files included, and narrow pages limit the indent so there's room for code.

Themes:

- **GitHub Light.** A built-in light theme with Primer's interface colors and GitHub Light Default's terminal palette. Review code on a light background keeps GitHub's syntax colors.
- **The Needs-you badge fades cleanly on GitHub Light.** Older badges only turned olive, because the badge faded the theme's attention color toward muted text. Themes can now set the newest and oldest badge colors; themes that don't keep their old fade.
- **Reopen Codex after a theme switch.** Codex reads the terminal's colors once at startup, so switching between light and dark left its blocks in the old colors. The agent panel offers **Reopen Codex** only while they differ, and switching back removes the offer. Reopening keeps the thread but loses unsent text in Codex's composer.

## 0.157.0

- **Fewer "couldn't confirm the lead agent received its last update" warnings** ([#238](https://github.com/yixunx/ymux/issues/238)). Replying to a running Claude lead showed this warning even though the reply arrived, and later replies waited in the queue. That no longer happens. An update whose turn started counts as received, however the turn ended. A refused update stays queued and goes out again, and the goal says why if refusals continue. The warning remains for a send that may have arrived (a timeout, a dropped connection, or an app restart during the send), and ymux never resends those automatically. If you stop a lead while other updates are queued, they now go out on the next delivery pass, which starts a new turn.
- **A worker waiting for its lead no longer holds a due check** ([#239](https://github.com/yixunx/ymux/issues/239)). On an external wait, a worker inside `ymux_wait_for_updates` counted as active work, so an overdue check never woke the lead that worker was waiting for. Running workers still hold a due check, and the scheduled-check panel now names who it's waiting for.

## 0.156.0

ymux no longer assumes the setup it was built on. To start, someone needs one logged-in agent CLI and an empty folder:

- **ymux asks for a projects folder.** A new install starts with no folder and a banner to choose or create one, instead of assuming a path in an Obsidian vault. A goal with a missing folder says so, and starts once a folder is chosen.
- **Claude agents work without Codex.** Starting leads, delivering updates and restoring sessions used to wait for Codex even for Claude agents, so without Codex a goal sat with no lead and no error. If Codex drops, Claude goals now keep going too.
- **Goals say what's wrong.** A goal now shows when Codex or Claude Code isn't installed, when Codex isn't logged in or connecting, when a lead's turn failed, and when Claude Code is waiting in its terminal for you to trust a folder or log in. It continues by itself once you answer Claude.
- **Local files outside a vault work.** Agents can link any local file in a discussion or request and record it as an artifact, in a new **Files** section. Documents open in their default app. Anything else, such as a script or an app, is only shown in Finder, because agents write these links.
- **Simpler Settings.** The Projects tab, Git root and the second Claude Code path are gone. Code folders registered earlier keep working, but new ones can't be added: agents edit files outside their project without them. With no projects, the goal manager's dialog can create a home project.

## 0.155.0

Long-running goals ([#237](https://github.com/yixunx/ymux/issues/237)):

- **Leads read long discussions from the newest entry.** `ymux_read_goal_ledger` with no cursor returns the newest entries and `before_id` pages back, and leads are told they can search the Markdown archive with `rg` or `tail`. Prompts carry the newest unseen entries and no longer demand reading the whole discussion before answering.
- **⌘F works on very long discussions.** It searches the saved entries and shows only the matching message and its neighbours: at 50,000 entries it opens in 0.06 s instead of 86 s and uses 40 MB of web memory instead of 4.1 GB. The bar now counts matching messages, and ⌘G steps through a message's matches, then moves to the next message.
- **Saved tool results no longer grow forever.** ymux keeps the newest 500 and every pending call. They were the largest part of the workspace, and the extra rows go on the first launch.
- **A very long Codex thread no longer drops the connection.** ymux's own resumes fetch only the latest turns instead of the whole history, which could pass the 64 MiB message limit and disconnect every Codex session.

## 0.154.0

- **Finishing a goal now stops its Codex threads and their MCP servers** ([#235](https://github.com/yixunx/ymux/issues/235)). Closing a Codex terminal used to leave the thread loaded, with its MCP servers running, until the Codex host restarted. Now, once a done goal's agents are idle, Codex unloads their threads about a minute later. The same happens to archived agents and to the old conversation after `/clear`, a fork or a switch to Claude. Conversations stay on disk, and sending work or pressing **Attach** resumes them.
- **The Review step list links the pull request** ([#236](https://github.com/yixunx/ymux/issues/236)). Below Comments, **PR: repo#N** opens the pull request of the checkout being reviewed, on GitHub or GitHub Enterprise. ymux finds it with `git ls-remote` and your git credentials, so it doesn't need `gh`. The row shows only when there is a pull request.

## 0.153.0

- **Guide steps say Before and After** ([#234](https://github.com/yixunx/ymux/issues/234)). Leads now write each step's explanation in four labelled parts, Before, After, Why and Check, with Before and After describing the same case, so you see what the step changes without working it out from the diff. Labels follow the guide's language; a mechanical step still gets one sentence.
- **Leads show pictures in guides where they help** ([#234](https://github.com/yixunx/ymux/issues/234)). The writing guide now asks for Before and After screenshots of visible changes, a GIF or video of interactions, and charts, timelines or sketches the lead makes when they explain better than text. Leads are told to capture the Before pictures before changing the code, and to say under "not verified" when they couldn't.

## 0.152.0

- **The Review tab opens the latest guide version when you come back** ([#233](https://github.com/yixunx/ymux/issues/233)). Switching to another goal or tab and back now opens the newest version on the step you were on, at the same scroll position; while you stay on the page, a new version still waits behind **Show vN**. An unsent comment box on the version you're viewing keeps you there.
- **Leads update the guide after addressing your comments** ([#233](https://github.com/yixunx/ymux/issues/233)). After answering a round of comments with code changes, the lead saves one new version for them all, so you no longer need **Update guide** for that (it's still there). Replies without code changes, and reviews of someone else's PR, don't create versions.

## 0.151.0

- **Overview hides done goals** ([#232](https://github.com/yixunx/ymux/issues/232)). Overview now leaves out the agents of finished goals, so it no longer keeps growing as you finish work. Choose **Show done goals** from the canvas ⋯ menu to see them; reopening a goal brings its agents back, and a done goal's own Canvas still shows them.

## 0.150.0

- **Mouse side buttons under Logi Options+ go back and forward** ([#231](https://github.com/yixunx/ymux/issues/231)). Logi Options+ sends a back/forward swipe for an MX Master's side buttons instead of mouse buttons 4 and 5, and ymux now follows it like Safari and Finder do: one press moves one step, wherever focus is. A three-finger trackpad swipe does the same when System Settings uses three fingers to swipe between pages.

## 0.149.0

- **⌘R chooses which request a reply answers** ([#228](https://github.com/yixunx/ymux/issues/228)). An empty reply box now opens answering the goal's first open request. **⌘R again** in the box moves the reply to the next request, then to no request (an ordinary reply), then back to the first, keeping what you've typed. ⇧⌘R is gone; Goal → Reply to a Request… stays in the menu, without a shortcut, for subgoals' requests.
- **Each goal keeps its own tab** ([#229](https://github.com/yixunx/ymux/issues/229)). Switching goals brings each one back on the tab you left it on (Discussion, Canvas, Artifacts or Review), so a review on one goal and a discussion on another no longer swap tabs as you move between them. A goal you haven't opened yet in the window starts on Discussion.

## 0.148.0

- **Run Now** for scheduled goals ([#227](https://github.com/yixunx/ymux/issues/227)). Each row on the Scheduled goals page has a Run Now button that creates its goal right away, outside the schedule, even while it's paused. The schedule's next run and on/off switch don't change, and the row's last run links to the new goal. The goal manager can do the same with `run_now` (a Codex goal manager started before this release needs `/clear` first).

## 0.147.0

- **Scheduled goals** ([#225](https://github.com/yixunx/ymux/issues/225)). A new sidebar page below Quick chat lists goals ymux creates on a schedule. Each one has a title, description, project, model, and a schedule: once, every day, every week on chosen weekdays, or at an interval of at least 5 minutes. `{{timestamp}}` in the title becomes the run's local time (`yyyy-mm-dd hh:mm:ss`). Add, edit, pause or delete them on the page, or ask the goal manager, which can now list and change them. ymux creates each goal like New goal does, and its lead starts work. While ymux is closed, missed runs collapse into one run when it opens. A Codex goal manager started before this release doesn't have the new tools: type `/clear` in its terminal to start a fresh conversation that does.
- **IDEA** in a review opens the file in that checkout's own project ([#224](https://github.com/yixunx/ymux/issues/224)). IDEA opens the checkout as a project, or brings its window forward if it's already open, so a file from one worktree no longer lands in another worktree's window.
- The Review tab fits a narrow middle column ([#226](https://github.com/yixunx/ymux/issues/226)). After the window got narrower, for example when moved from a wide monitor to a laptop screen, the review could be cut off on the right. The step list and page now shrink to fit.

## 0.146.0

- Goals created with **New goal → Any project** follow your routing instructions ([#215](https://github.com/yixunx/ymux/issues/215)). Such a goal is routed by its own lead, which now receives the goal manager's **Routing instructions** until the goal has a project: it chooses the project by them and, when they name a provider, model or effort for that kind of work, the lead that takes over in the chosen project starts with that model. Leads of goals that already have a project don't receive them.

## 0.145.0

- Other tools can message the goal manager ([#218](https://github.com/yixunx/ymux/issues/218)). `/Applications/ymux.app/Contents/MacOS/ymux --message-manager "text"` (or text piped in with `-`) sends the text to the running ymux's goal manager without bringing ymux forward, as **Send** on its page does: a new turn when it's idle, a steer while it works. It goes through an owner-only socket in ymux's data folder, so an Alfred workflow or a script can use it; the README has an Alfred recipe.
- Light and custom themes keep their colors readable ([#216](https://github.com/yixunx/ymux/issues/216)). **Answer**, **Done** and **Save** in Needs you are filled with the theme's attention color, with a white or dark label chosen by contrast (Monokai's orange gets a dark label), and stay colored while ymux is in the background. The Needs-you count badge uses the same rule. The model badge's text uses the theme's secondary text color, warnings and errors in the workspace use its attention and danger colors, and outlines and tiles that assumed a dark background follow the theme.
- Every sidebar section collapses from its whole header ([#217](https://github.com/yixunx/ymux/issues/217)). **Starred**, **Needs you**, **Working**, **Waiting**, **Idle** and **Questions from agents** now toggle when you click anywhere on their header row, like Snoozed, Done and project headers, and stay collapsed across launches.
- In reviews, each file's header starts with **▾**/**▸**, which collapses or shows that file from the same place in both states ([#219](https://github.com/yixunx/ymux/issues/219)), and any file can be collapsed, not only lock and generated files ([#221](https://github.com/yixunx/ymux/issues/221)). While you scroll through a file, its header stays at the top of the page, so you can always tell which file you're in ([#220](https://github.com/yixunx/ymux/issues/220)).
- Java in reviews is colored more fully ([#222](https://github.com/yixunx/ymux/issues/222)): type names, method calls and ALL_CAPS constants are colored in code, besides keywords, strings and comments.

## 0.144.0

- Light themes work ([#213](https://github.com/yixunx/ymux/issues/213)). A theme with a light background now gets the light system appearance, so native controls, scroll bars, button and toolbar labels, the ⌘P switcher, the Keyboard Shortcuts panel and Markdown previews are light, with dark text; dark themes look as before. The reply box and the New goal context box show the theme's card color instead of the system text background, sidebar icons and section headers use the theme's text colors, and the selected sidebar row uses the theme's selection color whether or not the sidebar has focus. The themes folder's README describes light themes.
- Goals can be starred ([#214](https://github.com/yixunx/ymux/issues/214)). Right-click a goal and choose **Star** to follow it closely: starred goals, with their subgoals, sit in a **Starred** section at the top of the sidebar and stay there while their status changes, with their dots, request counts and wait icons still updating. The section shows only while something is starred; **Unstar** returns a goal to its status section. Snoozing or finishing a starred goal still moves it to Snoozed or Done.

## 0.143.0

- Review comments can be kept to post later instead of going to the lead ([#212](https://github.com/yixunx/ymux/issues/212)). A comment box has a **Send to agent** / **Keep to post** switch; a kept comment is saved on the page, marked **To post**, and isn't sent to the lead. Its thread has **Send to agent**, if you change your mind, and **Don't post**. New boxes start on the choice you made last in that guide. When you're done reviewing, ask an agent to post them: it lists your kept comments and the agent comments you adopted, with their files, lines and commit, posts them the way your setup does (ymux posts nothing itself), and marks them posted. They then fold as **Posted**, linked to where they went.

## 0.142.0

- Markdown tables with an empty cell at the start or end of a row keep that cell in its column ([#211](https://github.com/yixunx/ymux/issues/211)). Before, a table whose top-left header was empty showed its other headers one column to the left. Rows with fewer or more cells than the header are now padded or cut to match, as on GitHub, and `\|` writes a literal pipe inside a cell.

## 0.141.0

- Quitting ymux no longer hangs until you force quit ([#208](https://github.com/yixunx/ymux/issues/208)). Closing all the terminals at quit could deadlock inside the terminal library when other terminals were producing output at the same time. ymux now saves first and leaves the terminals to close when the app exits, which ends their agents as before, and it exits on its own if anything else holds up quitting for more than a few seconds after saving. The same fix also stops closing a single terminal from freezing the app.
- After a restart, the agents of finished goals stay stopped ([#210](https://github.com/yixunx/ymux/issues/210)). Before, ymux started a Claude Code process for each Claude lead of a done goal about half a minute after launch, and loaded every Codex thread of a done goal with its own MCP servers, which on a busy machine added up to many gigabytes. They now start only when you send them work or open their terminal.
- Embedded terminals no longer leave a background `zsh` process behind each time an agent starts ([#209](https://github.com/yixunx/ymux/issues/209)). Terminals now start without running your shell startup files; ymux reads your login environment once (and again when you reconnect Codex) and gives it to each terminal, so agents see the same variables as before. Processes already left over from earlier versions aren't removed; see the issue for a command that lists them.

## 0.140.0

- Comments on a review step's context excerpts open and stay in that excerpt ([#205](https://github.com/yixunx/ymux/issues/205)). Click a line number in a **Context** block (or select its lines and press C) and the comment box opens right there; the sent thread shows there too. Before, a file that was only context in the step showed no box at all, and a file that also had changes in the step put the box under its diff. The step's comment list in the sidebar includes these threads.
- Monokai has more contrast ([#206](https://github.com/yixunx/ymux/issues/206)). Code comments in the review are a lighter olive grey that stays readable on added lines (4.75:1, up from 2.05:1), added and removed lines are darker, and cards and headers sit closer to the background so the workspace no longer looks washed out. Themes have three new colors you can set in a duplicated theme: added lines, removed lines and comments in code. Other themes look the same.
- Agents can make and revise ymux themes as files ([#207](https://github.com/yixunx/ymux/issues/207)). ymux loads each `.json` file in the data folder's `themes` folder as a theme and reloads it within about a second of a save, so a theme you've chosen changes as the agent edits it; a save with a mistake keeps the last version that loaded. The folder's `README.md`, which ymux writes, tells an agent the format, the built-in themes as examples, how to check `status.txt`, and how to propose the theme as a built-in in an issue. Settings → Appearance → Colors has **Copy README Path** to hand it to an agent.

## 0.139.0

- Goals with agent posts you haven't read are marked in the sidebar and on Overview ([#200](https://github.com/yixunx/ymux/issues/200)): the goal's icon turns the accent colour with a dot on its corner, and its title turns semibold. The mark clears when you open the goal's Discussion with ymux in front, or when you choose **Mark as Read** from the goal's context menu. It counts the same posts that send notifications, and works with notifications off.
- Resolved and dismissed threads on the Review page fold to one line, as on GitHub ([#201](https://github.com/yixunx/ymux/issues/201)): the outcome, who started the thread, its opening line and how many replies follow. Click the line to open the thread. An opened thread has **Collapse**, and resolving or dismissing a thread folds it.
- The Review tab no longer lists the goal's next actions at the top ([#202](https://github.com/yixunx/ymux/issues/202)); Discussion still has them. An agent's question for you and the goal's warning still show there.
- You can comment on a guided review's summary, about the change as a whole ([#203](https://github.com/yixunx/ymux/issues/203)). Use **Comment on the summary** on the Summary page. The lead receives these comments marked as being on the summary, and the Summary row counts the open ones.
- With a step shown, the review sidebar lists that step's comment threads, resolved ones dimmed with a check, between the steps and All files ([#204](https://github.com/yixunx/ymux/issues/204)). Click one to scroll to it on the page; a folded thread, a collapsed file or the Outdated section opens to show it. The Summary page lists its comments the same way.

## 0.138.0

- A goal you leave on the Review tab opens on Review again when you come back to it, even if the window showed a goal without a guided review in between ([#197](https://github.com/yixunx/ymux/issues/197)). This works from the sidebar, the ⌥ labels, ⌘P and notifications; back/forward still shows the tab you were on at that point, and Reply from Needs you opens Discussion.
- The Review page's keys (`?`, `[`, `]`, `v`, `j`/`k` and the rest) now work right after you open the tab with the mouse or pick a step in the list ([#198](https://github.com/yixunx/ymux/issues/198)). Before, the page only took keys once it had focus, which only ⌥⌘4 or a click into the page gave it.
- The text cursor in the goal manager's message box and the other multi-line boxes stays in the text colour while you type, instead of switching to the theme's accent at the first keystroke ([#199](https://github.com/yixunx/ymux/issues/199)).

## 0.137.0

- Guided reviews of other people's pull requests ([#195](https://github.com/yixunx/ymux/issues/195)). Give a goal a PR link and the lead fetches it into its own worktree, reviews the whole change, and writes the guide against the PR's target branch with its own findings as comments on lines or steps, marked **Question**, **Issue** or **Nit**. They sit in the same threads as yours, under **From the agent**: reply to discuss one, **Adopt** it as your own, or **Dismiss** it. The lead doesn't change the PR's code or push, and treats the PR's content as material to review, not instructions. The header links **PR #N**, and **Fetch** moves the worktree to the PR's new commits (only when nothing can be lost), so the banner counts them, including after a force-push. Nothing is posted to GitHub.
- macOS's input-source icon (for example Sogou's S) no longer stays at the reply box's left edge by the sidebar after you click into the box ([#193](https://github.com/yixunx/ymux/issues/193)): the box grows after it takes focus, and ymux now tells macOS the caret moved.
- ymux no longer quits silently when a process it started crashes, such as a test or probe a Codex worker runs ([#196](https://github.com/yixunx/ymux/issues/196)). The crash handler ymux embeds needed a function that release builds had stripped.

## 0.136.0

- The guided review page now stays on the version you're reading ([#194](https://github.com/yixunx/ymux/issues/194)). When the lead fixes something you commented on, it commits and replies with the commit, and no longer writes a new version right away. The page shows the code as the guide was written. A banner counts the commits made since ("1 commit since guide v1"), with **Update guide** to ask the lead for a new version when you're ready. A new version doesn't replace the page either: **Show v2** opens it, on the same step if that step is still there. In a new version, a step you marked viewed stays viewed if its code didn't change, even when the lead reworded it or rewrote the guide.

## 0.135.0

- ⌘← and ⌘→ go back and forward, like ⌘[ and ⌘], so mouse side buttons mapped to them work as back/forward; the mouse's own back and forward buttons do too ([#190](https://github.com/yixunx/ymux/issues/190)). History now remembers the goal tab and, on the Review tab, each guide and step you looked at. While you type in a text box, the reply box, a terminal or a Review comment, ⌘←/⌘→ still move the cursor.
- A lone ⌥ tap no longer shows click hints while focus is in a text box, the reply box, a terminal that takes input or a Review comment box, so releasing ⌥ early on a ⌥-arrow word move doesn't bring up labels ([#189](https://github.com/yixunx/ymux/issues/189)). Press Esc or move focus out of the text to use hints.
- The new-goal context box has a drag corner at its bottom right to make it taller; the height is remembered and a double-click restores it ([#191](https://github.com/yixunx/ymux/issues/191)).
- With always-visible scroll bars, a long code block's horizontal scroll bar no longer covers the text below it in the discussion or in Review threads ([#192](https://github.com/yixunx/ymux/issues/192)).

## 0.134.0

- Guided reviews: before a goal's lead asks you to review code, it writes a step-by-step walk through the change, and the goal gets a **Review** tab (⌥⌘4) to read it ([#188](https://github.com/yixunx/ymux/issues/188)). Steps follow the order a person would build the change and are grouped by intent, not by file. ymux runs `git diff` itself and rejects a guide that leaves out a changed line or puts one line in two steps. **All files** shows the plain diff. Lock files, generated files and vendored files start folded.
  - The Review page has syntax highlighting, a ⌘F find bar, keyboard shortcuts (`]`/`[` step, `v` mark viewed, `j`/`k` block, `o` open in the editor, `c` comment, `?` help), and remembers each goal's place and scroll position.
  - Comment on a line, a selection or a whole step in an inline box. The comment reaches the lead in its next prompt, with the file and lines to read but no copy of the code. A busy lead isn't interrupted. The lead answers in the thread, and questions about a comment stay in the thread. A reply links code as `path:line` and shows the diff of any commit it made.
  - A guide can include a diagram of the changed components and per-step pictures, with clickable nodes that open the matching step. When the code changes, unchanged lines keep their step, new lines are listed as unassigned, and **Ask agent to update guide** asks the lead to revise. Earlier versions stay available.
- Claude leads no longer inherit the Claude Code session of the terminal that started ymux. Before, a lead started that way didn't save its conversation and couldn't resume after a restart ("No conversation found with session ID").

## 0.133.0

- Links in a goal's "Needs you" actions are now clickable ([#187](https://github.com/yixunx/ymux/issues/187)). Web and Obsidian links open on click; other links show as text. When an agent links a file inside an Obsidian vault by its path, ymux saves it as an Obsidian link, and agents are now asked to link the file, PR or page each request is about.

## 0.132.0

- A lead agent now reads a worker's whole final reply, up to 24,000 characters ([#186](https://github.com/yixunx/ymux/issues/186)). The inbox report, the goal's worker evidence and session inspection each kept only the last 8,000 characters, so long reports lost their opening ideas. A longer reply keeps its beginning and end with a note of how much was cut, and shortened evidence previews now say how to read the whole entry (`evidence_id`).

## 0.131.0

- A goal's scheduled checks, the reminders ymux gives its lead agent, are now listed above the discussion ([#185](https://github.com/yixunx/ymux/issues/185)). Each shows what to check, how, and when, and whether ymux has already asked the lead. **Ask to change** starts a reply to the lead about that check. Checks were already saved with the goal; a new test confirms they survive a restart without repeating a reminder.

## 0.130.0

- A Claude lead's `ymux_wait_for_updates` now returns at once when one of its background tasks finished just before the wait started ([#184](https://github.com/yixunx/ymux/issues/184)). Before, a notification that Claude Code queued while the model was writing the wait call was missed, and the wait blocked until other input arrived or it timed out. ymux now remembers a queued notification until Claude Code delivers it.

## 0.129.0

- A Claude session whose terminal had started but never received a prompt no longer fails to restore with "Session ID … is already in use". ymux now reads Claude's own transcript: one with messages resumes, and one with only startup metadata gets a fresh conversation ID.

## 0.128.0

- Right-click on an artifact (or its ⋯ button) has **Copy Link** and **Copy Path** ([#183](https://github.com/yixunx/ymux/issues/183)). Copy Link copies a link's, pull request's or Obsidian note's full URL. Copy Path copies a worktree's folder, or an Obsidian note's file when Obsidian's vault list has a vault of that name containing it. The whole row now opens the menu, including the space beside a worktree's name.

## 0.127.0

- Claude no longer warns that the `ymux_update_goal` description reaches the model only up to its first 4,096 characters ([#182](https://github.com/yixunx/ymux/issues/182)). The description had grown one character past Claude Code's limit; it now summarizes the goal completion rules that every lead already has in its instructions, and a test keeps every ymux tool description well under the limit.

## 0.126.0

- Themes have interface colors, and the accent is kept for primary actions ([#181](https://github.com/yixunx/ymux/issues/181)). Each theme now sets its own sidebar background, selected row, keyboard focus, text levels, borders, links and Needs you / Working / Done / error colors. A vivid accent no longer fills the selected sidebar row, focus outlines, icons and status labels. **Monokai** is rebuilt from Sublime Text's interface: a darker sidebar, a grey-olive selection, orange Needs you, green Working, blue links and pink only on Send. The other built-in themes get a tuned sidebar and selection. Settings → Appearance shows a preview, and the custom theme editor lists the new colors; ones you haven't set follow the base colors, so existing custom themes keep working.

## 0.125.0

- Goal tools no longer fill a long-running lead's context ([#180](https://github.com/yixunx/ymux/issues/180)). `ymux_update_goal` now replies with the goal's revision and state instead of the whole goal, which on a large goal was about 30,000 characters per short post. It also accepts `acknowledge_ids`, so the lead doesn't need an extra inbox read first. `ymux_read_goal` shortens long artifact descriptions (`full_artifact_descriptions` returns them whole) and can show one session's worker results. A Claude tool call, such as a long inbox wait, now survives a single slow reply from ymux instead of failing with a 30-second timeout.

## 0.124.0

- The terminal no longer shows a hint tooltip ("Shift-drag to select · ⌘C to copy · ⌘F to find") when the pointer rests on it ([#179](https://github.com/yixunx/ymux/issues/179)), so it stays out of your terminal screenshots. Holding ⌘ over a link still shows the link's destination.

## 0.123.0

- Embedded terminals now run on upstream **Ghostty v1.4.0** ([#178](https://github.com/yixunx/ymux/issues/178)), replacing an April 2026 build of the cmux fork. Copy, paste and click-to-clear selection work as before; a terminal's clipboard read that you decline is now refused rather than answered with empty text. Building from source needs Zig 0.17.0 and the Xcode Metal Toolchain.

## 0.122.0

- A Claude agent no longer sits in `ymux_wait_for_updates` after its own background command finishes ([#177](https://github.com/yixunx/ymux/issues/177)). Claude Code only delivers a finished background task's notification once the running tool call returns, so the wait used to hold it until the timeout or until you typed something. ymux now ends the wait as soon as Claude Code queues the notification, and the agent continues in the same turn.

## 0.121.0

- New **Monokai** theme in Settings → Appearance, modeled on Sublime Text's ([#176](https://github.com/yixunx/ymux/issues/176)): #272822 background, #f8f8f2 text and a pink accent. Embedded terminals also get Monokai's 16 ANSI colors, so Codex and Claude output shows its pink, green, yellow, blue and purple. Duplicating Monokai keeps the terminal colors.

## 0.120.0

- In **Group by project**, clicking anywhere on a project's sidebar header collapses or expands it, not only the small hover arrow ([#175](https://github.com/yixunx/ymux/issues/175)). Collapsed projects are remembered, and **No project** works the same way. The project page opens from the arrow after the goal count, from the header's right-click menu, or from its ⌥ letter.

## 0.119.0

- **Show earlier messages** in a long discussion now reveals the newest hidden messages, just above the ones already shown, instead of the oldest ones after the goal description ([#174](https://github.com/yixunx/ymux/issues/174)). With the keyboard, Return on it highlights the newest message it loaded, so ← continues upward.

## 0.118.0

- Side chats stay reachable in goals with many agents ([#173](https://github.com/yixunx/ymux/issues/173)). When the agent panel's tabs don't fit, side chats stay pinned at the end of the row, a menu lists every agent and side chat, and the selected tab scrolls into view. Before, side chats sat past the right edge of a row a mouse wheel couldn't scroll. The Ask aside button's tooltip now says it reopens the goal's side chat.

## 0.117.0

- Unread messages from workers always reach an idle lead ([#172](https://github.com/yixunx/ymux/issues/172)). ymux used to start at most six delivery turns per agent per hour, so a lead with several reporting workers could leave later reports unread for up to an hour while the workers waited on it. The Inbox sheet now says why any unread mail is being held, and marks messages already delivered in a turn but not yet acknowledged.

## 0.116.0

- The Artifacts tab is split into sections: Worktrees, Pull requests, Links and Obsidian notes ([#171](https://github.com/yixunx/ymux/issues/171)). Each section lists the most recently added entries first, and rows show when an entry was added. When a recorded pull request was made from a recorded worktree on GitHub or GitHub Enterprise, the worktree row gets **Open PR** and the pull request row gets the worktree's IDEA, VS Code and Copy Path buttons.

## 0.115.0

- Agents add and remove a goal's artifacts one at a time ([#170](https://github.com/yixunx/ymux/issues/170)) instead of resending the whole list, so they can no longer drop existing entries by accident. The 20-artifact limit is gone: an agent adding a link never has its update rejected for having too many. Leads created before this version keep the old way of updating artifacts, which also no longer has a limit.

## 0.114.0

- **⌘F** works on a goal's Artifacts tab ([#169](https://github.com/yixunx/ymux/issues/169)). It opens a filter above the list that keeps the artifacts whose name, link or worktree path, or description contains every word you type, ignoring case and accents. Escape or Done closes it.

## 0.113.0

- Your reply in a goal's discussion always reaches the lead in its prompt ([#168](https://github.com/yixunx/ymux/issues/168)), even when a worker report or a subgoal update is waiting too. Previously an idle lead got only a "goal reconciliation" notice and had to find your reply in its inbox. When other work is waiting, the prompt names it and tells the lead to read its inbox before updating the goal, so that work isn't skipped.

## 0.112.0

- A lead no longer hears that discussion entries it has already read are "new to you" ([#167](https://github.com/yixunx/ymux/issues/167)). Your replies that reached it through its inbox, and the goal's description, now count as seen, so the "N other discussion entries are new to you" line no longer repeats the same count after every reply. Comments you deleted aren't counted either.

## 0.111.0

- You can open more than one window ([#166](https://github.com/yixunx/ymux/issues/166)): right-click the Dock icon and choose **New Window**, or use **Window → New Window** (⇧⌘N), for example to keep two goals side by side. Each window has its own goal, tab, selected agent and panels; menus and shortcuts act on the window in front. Only the first window (the primary one) switches Obsidian workspaces as you move between goals. An agent's terminal shows in the window that opened that agent last; the other window offers **Show Here**. After a restart only the primary window comes back.

## 0.110.0

- **Open in IDEA** and **Open in VS Code** work when the `idea` or `code` command exists only in your shell ([#163](https://github.com/yixunx/ymux/issues/163)), for example `alias code=surf`, or a launcher folder added to PATH in `.zshrc`. If no launcher file is found, ymux runs the command through your login shell, as Terminal would. If that fails too, the error says it also looked there.
- A bare link in the discussion ends at full-width or CJK punctuation ([#164](https://github.com/yixunx/ymux/issues/164)). `https://example.com，blahblah` now links only `https://example.com`; the same goes for `。`, `、`, `）`, `」`, `“”` and the like. Chinese characters inside a URL's path are kept.
- With no model chosen, the New Goal page's model chip names the default the lead will use ([#165](https://github.com/yixunx/ymux/issues/165)), e.g. **Default model (gpt-6.1-sol · high)**. The **App default** menu items show it too.

## 0.109.0

- When the window's width changes, for example when you move it from a wide monitor to the MacBook screen, the panes now follow it ([#161](https://github.com/yixunx/ymux/issues/161)). A width you've arranged before gets that arrangement back. A new width keeps the sidebar and splits the rest between the middle and the agent panel in the proportion they had, so the middle no longer absorbs the whole change. Divider moves are remembered per window width.

## 0.108.0

- The goal manager page has an editable **Routing instructions** box ([#157](https://github.com/yixunx/ymux/issues/157)) for standing guidance such as "use the CVE project for CVE questions, and use xhigh effort for PR reviews". It's saved as you type, and the goal manager gets it whenever its conversation starts, including after `/clear`. The message box below it now has a label.
- Finished goals no longer keep their agents' terminals running ([#158](https://github.com/yixunx/ymux/issues/158)). Each terminal is a running Codex or Claude process. When a goal is marked done, ymux closes the terminals of its lead and side chats once they're idle, and doesn't start Claude for them at launch. Conversations are kept: opening a finished goal shows the agent's latest output and an **Attach** button, and reopening the goal brings the agents back as usual.
- You can edit an action in a goal's **Needs you** panel ([#159](https://github.com/yixunx/ymux/issues/159)) with the pencil button, for when you've done part of it and the next step changed. The edit is recorded in the discussion and doesn't message the lead, which sees the new wording the next time it reads the goal. An update the lead makes from the old list is refused until it re-reads the goal, so your edit isn't overwritten.
- The Artifacts tab lists git worktrees first ([#160](https://github.com/yixunx/ymux/issues/160)), then the other artifacts, each group in recorded order.
- The text cursor in ymux's text boxes (reply composer, goal manager boxes, search and filter fields) is now drawn in the text colour, near-white on the dark themes, instead of the system blue that was hard to see ([#162](https://github.com/yixunx/ymux/issues/162)).

## 0.107.0

- Goals' "Needs you" count badges are now shaded by how recently each goal got its newest request ([#156](https://github.com/yixunx/ymux/issues/156)), so you can tell which goals just asked for something. The goal with the newest request has the brightest orange, the next two are progressively more muted, and every older goal shares one muted shade. A request counts from when the agent added it (or, for an agent's live question, when it arrived); a parent goal's badge follows its newest subgoal request. The badge's tooltip also shows when the newest request arrived. Applies to the sidebar and the canvas.

## 0.106.0

- After you restart ymux, a goal's lead no longer gets told to re-read the whole discussion when you reply ([#155](https://github.com/yixunx/ymux/issues/155)). ymux used to keep track of which discussion entries each lead conversation had already seen only while the app was running, so the first reply after a restart said "You haven't read this goal's discussion in this conversation". That record is now saved with the lead and kept across restarts. It still starts over when the conversation is compacted, rolled back or replaced. Records start building from the first reply or read after updating.

## 0.105.0

- The goal manager's inbox no longer collects a "Turn completed" report every time a goal's lead finishes a turn ([#153](https://github.com/yixunx/ymux/issues/153)). Leads report through their goal (discussion, latest output and notifications), and the goal manager never read those reports, so one per lead piled up, including leads archived long ago. ymux also removes inbox records nobody can read: anything addressed to an archived session, and finished-turn reports from archived sessions. The output stays on each session and goal. Existing records are cleared the first time this version runs.

## 0.104.0

- The goal manager can replace a goal's lead with a fresh conversation ([#152](https://github.com/yixunx/ymux/issues/152)), for example so changed agent setup instructions take effect. The new lead starts after the old one finishes its turn, keeps its model unless the manager chooses another, and takes over its workers, inbox and discussion; the old lead is archived with its history. Work state and your actions are unchanged, and nothing is posted to the discussion. Leads whose Claude terminal disconnected between turns can now be replaced too (including after a primary project change), instead of waiting indefinitely.

## 0.103.0

- The prompt that carries your reply to the lead is shorter and separates your words from ymux's ([#151](https://github.com/yixunx/ymux/issues/151)). Your text now sits in a `<user_reply>` block (with the request it answers as an attribute), and unseen discussion entries in an `<unseen_entries>` block. The standing rules it used to repeat every time (the reply is already acknowledged, pass the revision, answer in the discussion, nothing else is new) moved into the lead's setup instructions; the prompt mentions other entries only when the lead hasn't seen them. Claude prompts sent by ymux also drop the "Assignment from ymux:" line, since Claude Code already says the ymux plugin sent them. Existing leads keep their old instructions until replaced.

## 0.102.0

- A goal notification now says "Needs you: a new action is waiting" when the agent's post adds an action for you, instead of the generic "Received an update" ([#150](https://github.com/yixunx/ymux/issues/150)). Posts that only repeat existing actions still read as an update.

## 0.101.0

- Your replies now reach the lead agent in its prompt ([#149](https://github.com/yixunx/ymux/issues/149)). The prompt includes your text, the request it answers, the goal's current revision and any discussion entries the lead hasn't seen, so the lead can answer without first reading its inbox, goal and discussion (three tool calls before; usually none now). ymux tracks which entries each lead conversation already holds and starts over after a restart, a compaction or a new lead. If a delivery's outcome is uncertain, the reply stays in the inbox as before. Other events (worker results, due checks) keep the existing review prompt.

## 0.100.0

- **Artifacts** is now a goal tab beside Discussion and Canvas ([#148](https://github.com/yixunx/ymux/issues/148)), replacing the toolbar's Artifacts menu. Each entry shows its name, link, an optional description and when it was last updated (older artifacts have neither). Clicking a link opens it in the browser, or in Obsidian for an Obsidian link. Lead agents now also register the linked git worktrees they create; a worktree row has **Open in IDEA**, **Open in VS Code** and **Copy Path**. Every entry can be edited or deleted from its ⋯ menu; deleting a worktree deletes its folder (after a confirmation), keeping its branch. Shortcuts: ⌘4 / ⌥⌘3 Artifacts, and the agent terminal moves to ⌘5.

## 0.99.0

- Clicking anywhere on the sidebar's **Snoozed** or **Done** header shows or hides that section ([#146](https://github.com/yixunx/ymux/issues/146)). Previously only the small arrow that appears on hover did.

## 0.98.0

- After you change a goal's primary project, Obsidian follows the new project ([#143](https://github.com/yixunx/ymux/issues/143)). The goal's lead agent stays in the old project until agent work resumes and replaces it, and selecting or showing that lead used to switch Obsidian back to the old project. Agent → Open Project Notes follows the same rule.
- **Open in Obsidian** in a goal's context menu and the Goal menu opens the goal's project workspace in Obsidian again, for when Obsidian no longer shows it ([#144](https://github.com/yixunx/ymux/issues/144)).
- Every project selector can be filtered by typing, like ⌘P and New goal ([#142](https://github.com/yixunx/ymux/issues/142)): the primary and additional projects in a goal's **Projects…**, New goal's **Also uses…**, the project for a new agent, and Settings (goal manager's home, code folders). In multi-project lists, Return checks or unchecks the highlighted project and the list stays open.
- New goal: after you create a goal, the New Goal page starts empty again ([#141](https://github.com/yixunx/ymux/issues/141)). Previously, when the cursor was in a text field (for example "What do you need to do first?") as you pressed Create, that field saved the finished draft again as the page closed, so the next New Goal showed it.

## 0.97.1

- New goal: choosing **I'll do something first** now puts the cursor in its "What do you need to do first?" field, by keyboard or mouse. That field is also reachable from the keyboard: Tab on the Next-action chip moves into it, ⇧Tab goes back to the chip, and ⌃Tab or Esc from the chips returns to it.

## 0.97.0

- **⇧⌘R** (Goal → Reply to a Request…) makes the reply you're writing answer one of the goal's requests ([#140](https://github.com/yixunx/ymux/issues/140)). A numbered menu of the open requests opens at the reply box: press 1–9 (or ↑/↓ and Return), or 0 to go back to an ordinary reply. What you've typed stays, and focus stays in the box. Previously this took the ⌥ click-hints or the mouse.
- A configurable global hotkey brings ymux to the front from any app ([#139](https://github.com/yixunx/ymux/issues/139)), as in xmux: pressing it with ymux already in front hides ymux. Turn it on in Settings › General › Global hotkey; the default is ⌃⇧Y and **Record Shortcut** sets another. No extra macOS permission is needed.
- Holding ↑ or ↓ in the sidebar moves through goals without loading each one ([#138](https://github.com/yixunx/ymux/issues/138)). Previously every goal you passed opened its discussion and attached its lead agent's terminal, so the highlight stalled on the way. A single step still opens its goal at once; when the steps come quickly, only the goal you stop on opens, shortly after the last key.

## 0.96.0

- The New Goal page's options can be reached from the keyboard. **⌃Tab** moves from the title or context to the Project, Model and Next-action chips (and Also uses…, once a project is set), and back again. Tab and the arrow keys still work as usual while you type. On the chips, Tab/⇧Tab or ←/→ move between them, ↩, Space or ↓ opens the picker or menu, and Esc goes back to the text. The key is listed under **Go → New Goal Options** and in ⌘/. Previously only tapping ⌥ for click-hints reached them.

## 0.95.0

- Goal notifications are shorter: they name the goal and say it received an update, without the agent's name or the text of its post. Clicking one still opens the goal's Discussion, where the post is.

## 0.94.0

- ymux remembers its window across restarts: it reopens at the same position and size, with the sidebar and agent panel at the widths you dragged them to and the sidebar shown or hidden as you left it. Previously every launch started at the default size in the middle of the screen. A window saved on a display that's no longer connected is moved back on screen.

## 0.93.0

- **Click-hints** (phase 2 of keyboard-only ymux): tapping ⌥ now labels every clickable control in the window, not just the sidebar rows. Sidebar rows keep their single letters; everything else gets a two-letter label starting with Z, X, C, V, B, N or M: toolbar buttons and menus, **Reply** and **Done** on requests and the request rows, links in posts and the Edit/Delete tools on your own posts, agent tabs, the agent ⋯ menu and Interrupt, the reply box, its To: menu and attach button, the terminal, and canvas cards and Overview goal frames.
  - Typing a label clicks that control; a label on a text field or the terminal moves focus there. A menu opened by its label works with ↓ and ↩.
  - After the first letter, labels that don't match fade out. Backspace undoes the letter; Esc, tapping ⌥ again or a click cancels.
  - With a sheet or popover open, only its controls get labels.
  - Labels are collected only when you tap ⌥, so typing does no extra work. ⌘/ lists the click-hint keys.

## 0.92.0

- ymux shows a Mac notification when an agent posts in a goal's discussion ([#137](https://github.com/yixunx/ymux/issues/137)). The notification names the goal and the agent and starts with the post's text (or the action the agent asked you to take). Clicking it opens that goal's Discussion. It isn't shown while you're already reading that goal's discussion, and Settings › General › Notifications turns it off. macOS asks for permission the first time.

## 0.91.0

- Lead agents no longer hit "Goal changed; read it and use its current revision" after you reply in a goal's discussion ([#136](https://github.com/yixunx/ymux/issues/136)). Each reply moves the goal to a new revision, but the inbox that delivered it didn't say which, so the lead's next update used the revision from before your reply and was refused. Inbox results now include the goal's current revision and the events it hasn't handled yet, and the error says which revision is current and what changed.
- A Claude lead that ends its turn while a background subagent or shell command is still running no longer makes its goal look Idle with "The lead agent hasn't recorded a next step" ([#135](https://github.com/yixunx/ymux/issues/135)). Claude Code reports that background work when the turn ends and resumes by itself when it finishes, so ymux now shows the lead as Running and the goal as Working until then. `ymux_inspect_session` lists the background work as `backgroundTasks`.

## 0.90.0

- **ymux works from the keyboard** (phase 1 of the keyboard-only design):
  - **⌘1–⌘4** focus the sidebar, Discussion, Canvas and the selected agent's terminal, and **⌘R** focuses the reply box. They also work from inside a terminal, and the focused area gets an accent outline.
  - **Tap ⌥** to put a letter on every visible sidebar row, then press the letter to open that goal with focus in its Discussion. Snoozed and Done have letters that expand them, ⇧ plus a letter expands subgoals, and ↑/↓/Page Up/Page Down scroll while the letters show. ⌥ held with another key (including ⌥B/⌥F in a terminal) never shows them.
  - **⌘J / ⇧⌘J** cycle through what needs you. A request opens in the reply box with that request as the target, and an agent's question or approval gets focus on its first option. **⌘D** marks the targeted request done.
  - **⌘[ / ⌘]** go back and forward through goals and pages you visited.
  - **⌘P** lists recent goals first with their status, also finds agents and the Overview, Goal manager and Quick chat pages, and moves focus into what you pick.
  - In the Discussion, **← / →** jump to the previous or next message. "Show earlier messages" is one of the stops, and **↩** on it loads the earlier messages.
  - New **Go, Goal, Agent, View and Help** menus hold every toolbar and ⋯ action: for example ⇧⌘D marks a goal done, ⌘. interrupts the agent, ⇧⌘[ / ⇧⌘] switch agent tabs and ⌃⌘S toggles the sidebar. **⇧⌘/** searches all menu items by name, and **⌘/** lists the shortcuts. Redo (⇧⌘Z) is in the Edit menu.
  - Esc closes every sheet.
  - Clicking **Reply** on a request now puts the cursor in the reply box. Before, it only armed ⌘↩ and your typing went elsewhere.
- Installing a new ymux while the old one is running no longer makes the Obsidian vault unreadable for its agents. Previously the installer deleted the running app's files, after which macOS refused every agent and terminal ymux hosted access to `~/Documents` ("Operation not permitted") until you restarted. The installer now keeps the old copy until it stops running and removes it automatically at the next launch or install. A banner at the bottom of the window says when a newer version is installed; quit and reopen ymux to use it.

## 0.89.0

- Obsidian workspace switching now works with the renamed **Project Workspaces** plugin (formerly `xmux-workspaces`), which moved to [yixunx/obsidian-plugins](https://github.com/yixunx/obsidian-plugins). ymux uses it when installed and still falls back to `xmux-workspaces`, so selecting a session keeps switching Obsidian to that project's workspace with either plugin.

## 0.88.0

- Numbered lists with blank lines between items now count up (1. 2. 3.) instead of showing every item as 1. ([#133](https://github.com/yixunx/ymux/issues/133)). A list resumed after a paragraph keeps the number you wrote, as on GitHub.
- When ymux couldn't confirm the lead agent received its last update, you can now dismiss the warning with **Mark as received** after checking its conversation ([#134](https://github.com/yixunx/ymux/issues/134)). Nothing is resent, a confirmation line is added to the discussion, updates queued since then are still delivered, and the lead agent receives automatic updates again.

## 0.87.0

- In **New goal**, Shift-Tab in the context editor moves back to the title ([#132](https://github.com/yixunx/ymux/issues/132)). Tab still inserts a tab character there for Markdown indentation. The goal page's reply editor also hands focus back on Shift-Tab.

## 0.86.0

- The classic interface is gone ([#131](https://github.com/yixunx/ymux/issues/131)). **View → Classic Interface** and the View menu are removed, and ymux always opens the goal-centred workspace, even if you'd switched to classic before. Every classic Settings option is already in the Settings window. Saved data is unchanged.

## 0.85.0

- Choose the app icon in **Settings → Appearance → App icon**: **Paper** (A, the default) or **Monogram** (B), with previews. The choice changes the running Dock icon immediately and persists across launches. Finder and the stopped app use Paper.
- Paper now uses the refined artwork with a larger crayon y, quieter border and smaller fold; Monogram uses an ivory y on a blue tile. Dev and Preview retain orange variants of both designs.
- Classic Settings scrolls to keep the added icon previews and existing controls accessible.

## 0.84.0

- Claude agents no longer receive the full ymux instructions block again after every ymux or Claude Code restart. ymux remembers which instructions each conversation already has, and resends them only when they change, after compaction, or after `/clear`.
- After `/clear` in a Claude terminal, the next prompt ymux sends (for example a goal update) now completes normally. ymux had kept the conversation from before the clear, so it ignored that turn's completion and would have resumed the old conversation after a restart.

## 0.83.0

- **New goal** is a sidebar tab like the others ([#129](https://github.com/yixunx/ymux/issues/129)). It stays highlighted while open, the whole row selects it, and there's no Cancel button: switching away keeps the draft, and **Discard draft…** clears it in place.
- Right-click a goal, or open its ⋯ menu, and choose **New goal in this project** to start a fresh goal with that project already chosen ([#130](https://github.com/yixunx/ymux/issues/130)). Any unfinished draft is discarded.
- ymux has an app icon: a crayon "y" on ruled paper, blue for ymux and orange for ymux Dev and Preview.

## 0.82.0

- Long ymux tools no longer fail in Claude with "Tool handling failed" ([#125](https://github.com/yixunx/ymux/issues/125)). Claude Code limits how long a plugin hook may spend sleeping, and ymux's plugin slept while waiting for results, so any tool over about 10 seconds (a long inbox wait, a worker start) failed while ymux kept running it.
  - A Claude CLI that exits before connecting now fails right away with its last terminal output, instead of waiting a minute with no reason.
  - Nothing is recorded as delivered: the session keeps its previous instruction, and `ymux_start_worker` archives the worker it just created.
  - Lead agents can send to a Claude worker whose terminal disconnected; ymux reconnects it first.
- `ymux_list_sessions` returns short summaries of live sessions and counts archived ones, instead of every session's full instruction and output (about 240k tokens down to a few thousand on a large workspace) ([#126](https://github.com/yixunx/ymux/issues/126)). `include_archived`, `goal_id` and `project_id` are optional; `ymux_inspect_session` still returns everything.
- Sessions restore six at a time after a restart, starting with the one you have open, then running sessions and goal leads ([#127](https://github.com/yixunx/ymux/issues/127)). You can start new sessions while the rest restore. Claude sessions restore about three times faster; Codex restores keep their total time because Codex loads conversations one at a time.
- Archiving the side chat you have open switches the panel to the goal's lead agent ([#128](https://github.com/yixunx/ymux/issues/128)).
- The issue runner skips issues labeled `parked`.

## 0.81.0

- Keep typing responsive in large, busy workspaces ([#121](https://github.com/yixunx/ymux/issues/121)). In a stress test with a 10,000-entry discussion and 50 active agents, 95% of keystrokes are handled within 14 ms and none took over 45 ms (previously from a tenth of a second to minutes):
  - Discussions update in place instead of reloading, and the reply box no longer redraws for agent activity.
  - While you type, redraws for agent activity wait for a short pause (at most 2 s); changes are still applied and saved immediately.
  - The sidebar redraws only the rows that changed, and the pulsing "working" dot runs in Core Animation instead of redrawing the window every frame.
  - The vault copy of each discussion is written in the background, and only for discussions that changed. Finding existing entries in a long discussion's file no longer slows down quadratically.
- Save the workspace one row per goal, session, discussion entry, receipt and tool result, so a save writes only what changed (a few milliseconds instead of re-encoding several megabytes) ([#121](https://github.com/yixunx/ymux/issues/121)). Saves waiting to be written are merged, which also fixes a case where a newer save could be dropped until the next one.
  - On first launch, ymux converts existing data once: it copies the database to `ymux.sqlite.pre-rows`, converts it, and keeps the result only if it reads back identical. Older releases cannot open converted data; to go back, quit ymux and restore the `.pre-rows` copy.
- The issue runner no longer has a time limit.

## 0.80.0

- Show **x/y sessions restored** while reconnecting, counting successful restores and reporting failures separately. Progress clears correctly if Codex disconnects or begins draining.
- Automatically archive replaced quick chats once idle, including existing **Earlier quick chat** sessions, while retaining conversation history and protecting running work and pending input. Add **Archive/Unarchive** to canvas card menus; manually unarchived chats remain available.

## 0.79.0

- Center goal discussions within their pane and add **Settings → Appearance → Discussion layout** to choose their maximum width (480–1600 points; default 860). Changes apply immediately, persist across restarts, and fit narrower panes ([#124](https://github.com/yixunx/ymux/issues/124)).

## 0.78.0

- Make discussion and terminal font sizes independently configurable in **Settings → Appearance** (10–28), with larger defaults of 15 and 14. Discussion text, code, tables, editors and previews scale together, and existing terminals resize immediately without reconnecting. Preferences persist across restarts ([#122](https://github.com/yixunx/ymux/issues/122)).
- Let the goal sidebar and agent panel widen to the available window space instead of stopping at 420 and 760 points. Minimum pane widths keep the central content usable when the window shrinks ([#123](https://github.com/yixunx/ymux/issues/123)).

## 0.77.0

- Show when agents are still working on a goal that needs you. A goal with open requests stays under **Needs you**, but while an agent on it or one of its subgoals is working, a pulsing green dot appears beside the request count in the sidebar and on the canvas, and the goal's subtitle reads "Needs you · Agent working" ([#119](https://github.com/yixunx/ymux/issues/119), [8185cdd](https://github.com/yixunx/ymux/commit/8185cdda70cd7bcb4465e5aa99cb7e43511c2dd5)).
- Choose the quick chat project with the same type-to-filter picker New goal uses, instead of a plain menu ([#120](https://github.com/yixunx/ymux/issues/120), [6ecf322](https://github.com/yixunx/ymux/commit/6ecf32286454cf8959a2d506f086513b17843942)).

## 0.76.0

- Stop showing "The last update to the lead agent may not have arrived" when it did arrive. If a goal's lead agent read an update and finished its turn without changing the goal (for example, after archiving a finished worker), ymux treated the update as possibly lost and stopped sending that lead any further updates until you clicked the banner. A turn that runs to completion now counts as received. Sends that were lost, or that reached a turn which was interrupted or failed, are still flagged ([0014493](https://github.com/yixunx/ymux/commit/0014493010d05dd3d1a43f7be5f825307bfe8826)).
- Make the remaining warning say what to do. It now reads "ymux couldn't confirm the lead agent received its last update", tells you to check the lead agent's conversation for a reply, and offers **Show lead agent** and **Resend update** instead of "I checked — ask again". The goal label is now **Update unconfirmed**.

## 0.75.0

- Keep each goal's worker results. A goal now records what its workers report, and the lead reads the latest results in `ymux_read_goal` (paging back through up to 40). Before, a report disappeared from the lead's inbox once acknowledged, so a replaced or repeatedly compacted lead lost earlier findings ([#118](https://github.com/yixunx/ymux/issues/118)).
- Use less of an agent's context on ymux's own bookkeeping. Goal, discussion and inbox reads no longer repeat content the same conversation already received since its last compaction; they mark it unchanged instead, until a compaction drops it from the conversation. The role policy is no longer sent a second time with each turn when the conversation already has it ([#118](https://github.com/yixunx/ymux/issues/118)).

## 0.74.0

- Keep a session's latest result when its conversation is compacted on its own (`/compact` in its terminal). Before, the compaction erased the result, woke the goal's lead for nothing, and replaced the session's unread report in its manager's inbox with an empty one. Compaction during an ordinary turn, which is what automatic compaction does, is unchanged ([#118](https://github.com/yixunx/ymux/issues/118)).
- Add `ymux-probe --context-retention`, a repeatable benchmark of what goal leads and workers still know after long sessions, compaction, restarts and lead handoffs. See `docs/context-retention.md` for the method and current results ([#118](https://github.com/yixunx/ymux/issues/118)).

## 0.73.0

- Search a goal's discussion with ⌘F (Edit → Find…). A find bar above the thread highlights every match across the whole discussion, including collapsed earlier messages, shows the match count, and steps with Return/⌘G and ⇧Return/⇧⌘G. A focused terminal keeps its own ⌘F search ([#117](https://github.com/yixunx/ymux/issues/117)).

## 0.72.0

- Fix the typing delays that remained after 0.68.0 while workers run. Saving the workspace used to happen on the main thread, about 30–40 ms per save for a large workspace, and running workers trigger saves many times a minute through status changes, tool calls and session checks. Saves now run in the background, and repeated status updates and empty inbox reads no longer redraw the window ([#116](https://github.com/yixunx/ymux/issues/116)).

## 0.71.0

- Switch between a goal's lead, workers and side chats in one click: a row of tabs under the agent panel's header replaces the switcher menu.

## 0.70.0

- Add **side chats** for quick questions beside a goal. **Ask aside** (⇧⌘K, the speech-bubble button in the goal's toolbar) opens the goal's side chat in the agent panel while the discussion stays in view. It can read this goal when a question needs it, but the goal's agents never see it and it doesn't change the goal's status. **Post to discussion** has it draft a note that you edit and post (the lead isn't notified), and **Hand to lead** sends its summary to the lead as your message. One side chat per goal is reused; **New side chat** starts another, and returning to a goal reopens the side chat you were using ([#114](https://github.com/yixunx/ymux/issues/114)).
- Render indented list items in goal discussions as nested lists instead of flattening them into one level ([#115](https://github.com/yixunx/ymux/issues/115)).

## 0.69.0

- Drag a goal by its project icon to reorder the sidebar again. This stopped working when the new interface became the default. A line between rows now shows where the goal will land, and dropping it there places it above or below that row ([#113](https://github.com/yixunx/ymux/issues/113)).

## 0.68.0

- Fix periodic typing delays in goal replies and agent terminals while agents are running. Streaming agent output used to re-render the whole window several dozen times a second; it now updates only the views that show it, a few times a second. Goal sidebar rows are also cheaper to redraw ([#112](https://github.com/yixunx/ymux/issues/112)).

## 0.67.0

- Deliver unread messages between agents. When a worker messages another worker or its owner and the recipient isn't running, ymux now starts a turn for the recipient after about 15 seconds so the message is read, instead of leaving it in the inbox. Each message is delivered once, at most six such turns per agent per hour. Your main goal-manager conversation and `delivery: "queue"` notes are left for the agent to read later ([#111](https://github.com/yixunx/ymux/issues/111)).

## 0.66.0

- When a goal owner or manager messages one of its own workers, the worker now acts on it right away: a busy worker is steered with the message and an idle worker on an active goal starts a turn, instead of the message waiting until the worker chose to read its inbox. Managers can still send a quiet note with `delivery: "queue"` ([#110](https://github.com/yixunx/ymux/issues/110)).
- Keep the goal's **Needs you** panel from pushing the discussion off the page: with many questions or expanded actions it stops at about a third of the page and scrolls ([#109](https://github.com/yixunx/ymux/issues/109)).
- Move **Artifacts**, **Mark as Done** and the ⋯ menu to the right edge of the goal's top bar; **Discussion**/**Canvas** stay centred ([#108](https://github.com/yixunx/ymux/issues/108)).
- Even out the spacing of **Overview**, **Goal manager**, **New goal** and **Quick chat** in the sidebar ([#107](https://github.com/yixunx/ymux/issues/107)).

## 0.65.0

- Add **Quick chat** below **New goal** in the sidebar: a goal-free agent for quick questions in a project you choose on its page. Its model choice is remembered, `/clear` keeps it working, and asking it to hand off (or pressing **Hand off to goal manager**) sends a self-contained summary to the goal manager so it can create a goal ([#106](https://github.com/yixunx/ymux/issues/106)).

## 0.64.0

- Let the goal reply box be made taller: drag the grip above it while it's open (double-click the grip to reset). The size is remembered across goals and restarts ([#105](https://github.com/yixunx/ymux/issues/105)).

## 0.63.0

- Give the agent panel its own title bar row: the Codex connection status sits on the left and the collapse button on the right, matching the sidebar's toggle on the left. The separate status row below the empty title bar is gone. While the panel is hidden, its button is in the main toolbar; ⌥⌘I works either way ([#104](https://github.com/yixunx/ymux/issues/104)).

## 0.62.0

- Make typing in the goal reply box responsive. Draft autosave no longer rewrites the whole workspace on the main thread twice a second; it saves only the drafts. The discussion also reuses rendered messages instead of re-rendering Markdown on every streamed agent token ([#99](https://github.com/yixunx/ymux/issues/99)).
- Fix the agent-panel toolbar button (and ⌥⌘I), which did nothing; the panel's visibility is now remembered. Remove the toolbar's Find button (⌘P remains), move **New goal** into the sidebar under Goal manager, and show the Codex connection status at the top of the agent panel ([#100](https://github.com/yixunx/ymux/issues/100)).
- Add **New project** to the New goal project picker: the lead agent names and creates a project for the goal instead of choosing an existing one ([#101](https://github.com/yixunx/ymux/issues/101)).
- Start new goals with **Any project** (the lead agent chooses) instead of the selected session's project ([#102](https://github.com/yixunx/ymux/issues/102)).
- Drop dragged canvas cards, frames and notes where the pointer stops; they were landing about twice as far as dragged ([#103](https://github.com/yixunx/ymux/issues/103)).

## 0.61.0

- Fix the **New goal** project list showing rows from an earlier search: typing `ym` now shows `48_ymux` instead of stale entries. Rows are tied to the project they show, not their position ([#97](https://github.com/yixunx/ymux/issues/97)).
- Add a one-click **Mark as Done** button to the goal toolbar, beside the ⋯ menu; it becomes **Reopen** once the goal is done ([#98](https://github.com/yixunx/ymux/issues/98)).

## 0.60.0

- Show each goal artifact's link under its title in the **Artifacts** toolbar menu (for example `github.com/owner/repo/pull/12` or `Obsidian · vault/file`), so pull requests, notes and websites are distinguishable before opening ([#95](https://github.com/yixunx/ymux/issues/95)).
- Type to choose the project in **New goal**. The project chip opens a searchable list that matches like ⌘P; ↑/↓ move, Return chooses and Escape closes ([#96](https://github.com/yixunx/ymux/issues/96)).

## 0.59.0

- **New interface, on by default.** A native three-column window: goals grouped by what they need in the sidebar, the selected goal in the middle with Discussion and Canvas tabs, and the selected agent's terminal on the right. One status vocabulary and color scheme; a pinned **Needs you** panel as the single place to answer requests; one message box with an explicit **To:** target; a timeline discussion; a new New goal form and a separate Settings window. The workspace theme colors every surface and the accent. **View → Classic Interface** keeps the previous layout for this release.
- **Arrangeable canvas.** Drag cards to place them (remembered per goal and on Overview), **Tidy up**, frames that carry their contents, sticky notes, goals as frames on Overview, and zoom levels that show less detail instead of smaller text. Pin to Goal stays on cards and the agent panel.
- Add a fixed **ymux Preview** app identity (`scripts/preview.sh`, `dev.yixunx.ymux.preview`) for trying long-lived interface branches without replacing ymux Dev, and `ymux-probe --preview-snapshot` to prepare an agents-off copy of real data.

## 0.58.0

- Resume an interrupted Claude Code goal owner after restarting ymux. When quitting interrupts an active, agent-owned goal's Claude owner (mid-turn or after Escape), the owner now gets exactly one continuation on its existing conversation once its terminal reconnects, as Codex owners already did. Recovery is event-driven; no periodic reconciliation was added ([#94](https://github.com/yixunx/ymux/issues/94)).

## 0.57.0

- Show a compact, collapsible Open actions list below every goal discussion whenever actions are open. Each row has Reply and Complete. Clicking a row scrolls to, and highlights, the message that posted the action, expanding collapsed history as needed. Actions whose source was deleted stay listed. It replaces the old section that listed only actions from collapsed or deleted messages ([#93](https://github.com/yixunx/ymux/issues/93)).

## 0.56.0

- Send Control-Return to the terminal program instead of opening the terminal's context menu, so Claude Code's "ctrl+enter to send now" works. macOS binds Control-Return to "Show contextual menu"; the terminal now claims it first, as upstream Ghostty does ([#91](https://github.com/yixunx/ymux/issues/91)).
- Send Claude goal owners and managers their ymux application context only when the conversation does not already hold its current text: the first prompt, after it changes, and after `/clear`, compaction or reconnecting. Routine reconciliation and feedback prompts now contain just their message ([#92](https://github.com/yixunx/ymux/issues/92)).

## 0.55.0

- Open goal discussions at the bottom on selection and reopening, keeping Markdown previews at the top and existing in-place reading-position behavior ([#89](https://github.com/yixunx/ymux/issues/89)).
- Load `.zshrc` as well as `.zprofile` exports for new and resumed Claude terminals, fixing missing environment-based authentication from GUI launches. Finish active work and restart normally to load the updated launcher; existing processes keep their environment ([#90](https://github.com/yixunx/ymux/issues/90)).

## 0.54.0

- Retire the remaining migration commands/reports and temporary goal-hold/resume flow after all goals were resumed on every installation. Preserve saved history and current goal owners; still-held backups fail with historical recovery instructions ([#87](https://github.com/yixunx/ymux/issues/87)).
- Fix reopening stores containing goal owners or managed sessions created by v0.53.0: accept its omitted false standalone flag and write that flag explicitly for new sessions. Session/thread identity and discussion remain intact.
- Already-resumed installations need no further migration. Open a goal’s owner from its ⋯ menu → Open coordinator. Unsupported migration options now exit before opening app data.

## 0.53.0

- Complete compatibility cleanup after the owner deployed the migration bridge on both computers: remove obsolete migration/conversion, goal inference and old JSON tool-dispatch paths and their probes ([#87](https://github.com/yixunx/ymux/issues/87)).
- Require current storage and executable catalogs. Keep saved history, goal discussions, backups and explicit goal resumption; `--migration-check` continues to verify current records and archives. Already-migrated installations need no further migration. Unmigrated stores and old backups must first use the signed [v0.52.0 bridge](https://github.com/yixunx/ymux/releases/tag/v0.52.0).

## 0.52.0

- Add `--confirm-retire-unresolved-receipts` to completed-work migration check/apply for historical Requested, Outcome unknown and terminal Unknown receipts. Keep every receipt unchanged in the snapshot/backup and export unresolved originals to verified history; never retry requests or fabricate success. Active-work and integrity checks remain ([#87](https://github.com/yixunx/ymux/issues/87)).
- Replace the unsupported “reconcile” instruction with receipt/session/state details and the explicit retirement path. Apply still requires `--confirm-completed-sessions`; already-migrated installations need no repeat migration. See the [deployment guide](https://github.com/yixunx/ymux/blob/main/docs/development.md#completed-session-migration-bridge).

## 0.51.0

- Correct completed-work migration for disconnected sessions and pending coordination: preserve messages, goal reviews and unacknowledged replies with original states in verified history/backup, then remove them from live queues without delivery, acknowledgement or replay. Reconnecting old sessions is unnecessary; active or unresolved execution still blocks ([#87](https://github.com/yixunx/ymux/issues/87)).
- Report coordination retirement counts, retain unfinished goal holds, and preserve compatibility with already-migrated v0.50 data. Installation does not apply migration. Run the [offline deployment commands](https://github.com/yixunx/ymux/blob/main/docs/development.md#completed-session-migration-bridge); obsolete code removal still awaits owner deployment verification.

## 0.50.0

- Add an explicit offline completed-session migration bridge: preflight blockers, consistent verified backups, schema/goal normalization, history-only old sessions and held unfinished goals. Preserve settings, themes, drafts, ledgers, attachments and settled records; start fresh sessions as needed ([#87](https://github.com/yixunx/ymux/issues/87)).
- Expose saved history and explicit goal resumption. Run `--migration-check`, `--migration-apply --confirm-completed-sessions`, then `--migration-check` after finishing all work and quitting managed/external clients. Installation does not migrate data. Compatibility removal follows owner verification of every installation; see [deployment and recovery](https://github.com/yixunx/ymux/blob/main/docs/development.md#completed-session-migration-bridge).

## 0.49.0

- Duplicate themes and edit their names and eight colors with hex fields, RGB controls and a preview. Save custom palettes across restarts, update existing terminals live and confirm deletion ([#88](https://github.com/yixunx/ymux/issues/88)).
- Place New goal beside Discussion/Canvas/Full canvas and preserve matching goal/project filters when navigating with ⌘P; reveal excluded destinations when needed ([#86](https://github.com/yixunx/ymux/issues/86)).
- Document and test Claude session identity across clear/reconnect, including the limits of native history and future CLI upgrades ([#85](https://github.com/yixunx/ymux/issues/85)).
- Document a staged compatibility migration and removal gate. Migration implementation and owner deployment remain pending; this release does not migrate production state or remove compatibility handling ([#87](https://github.com/yixunx/ymux/issues/87)).

## 0.48.0

- Open New goal as a full middle-pane composer with Write/Preview, native undo and image/file attachments. Preserve drafts across navigation and restart; copy portable attachments and clear the draft atomically on creation, with confirmation before discard ([#84](https://github.com/yixunx/ymux/issues/84)).

## 0.47.0

- Add Classic, Graphite, Pure Black and Midnight in Settings → Theme. Apply the saved palette immediately to the workspace, canvas, discussion/previews and existing/new embedded terminals; Pure Black removes the green background tint with a #000000 canvas and terminal ([#83](https://github.com/yixunx/ymux/issues/83)).

## 0.46.0

- Expand project icons from 24 to 100 choices, including individual instruments, outdoor activities, databases, security and languages. Search by topic or symbol name in a scrolling picker that keeps the selection and Save/Cancel visible.
- Prefer specific icon topics over broad categories while preserving project-name priority, local cached suggestions and existing saved choices.

## 0.45.0

- Paste screenshots and copied files directly into goal replies using Command-V, Edit → Paste or the context menu. Keep portable local attachments through draft saves, preview, restart and sending; the paperclip picker accepts files too ([#81](https://github.com/yixunx/ymux/issues/81)).
- Clarify completed-goal resource behavior: eligible idle workers retire, while goal owners, host subscriptions/relays and saved history can remain. This documents existing cleanup limits; it does not add runtime eviction ([#82](https://github.com/yixunx/ymux/issues/82)).

## 0.44.0

- Stop the short freeze when clicking from a goal Discussion into the reply editor with Sogou Pinyin. The read-only discussion and previews no longer open an input-method session that Sogou could block on; reply typing and Chinese composition are unchanged ([#65](https://github.com/yixunx/ymux/issues/65)).

## 0.43.0

- Keep finished Claude workers responsive when conversation checkpoint saving fails. Transfer large checkpoints in bounded chunks, retry completion notifications independently, and preserve native conversation resume after checkpoint failures.

## 0.42.0

- Enable or disable a whole model with one click in Settings, while retaining individual effort controls. Disabling the default model clears that default; existing sessions keep their choices ([#80](https://github.com/yixunx/ymux/issues/80)).

## 0.41.0

- Allow embedded-terminal clipboard writes without repeated prompts, including Claude’s native copy-on-select, and explicitly copy local terminal selections to the system clipboard. Keep clipboard-read confirmation ([#79](https://github.com/yixunx/ymux/issues/79)).

- Add **Change model…** to canvas session right-click menus. Target the clicked card while preserving current selection and goal Pin/Unpin ([#77](https://github.com/yixunx/ymux/issues/77)).
- Show Codex and Claude Code model/effort combinations in separate provider tabs with model counts, making Claude’s choices directly discoverable ([#78](https://github.com/yixunx/ymux/issues/78)).

## 0.40.0

- Support the installed interactive Claude Code CLI alongside Codex, using existing login and native permission settings. Add runtime-derived model/effort allowlists, app defaults, per-session and goal-owner choices, agent-selected worker models, and visible provider badges ([#76](https://github.com/yixunx/ymux/issues/76)).
- Change a session’s model or provider while retaining its identity and visible conversation checkpoints. Reconcile interruption before continuing active work, preserve native histories, and recover blank handoffs after restart. Claude tools, direct terminal input, questions and role-preserving clear integrate with ymux’s existing lifecycle ([#76](https://github.com/yixunx/ymux/issues/76)).

## 0.39.0

- Hide deleted Discussion entries, collapse the middle of long threads behind an inline expansion control, and allow deletion of action-only, completion and lifecycle entries. Keep open actions usable when their source message is hidden or deleted ([#74](https://github.com/yixunx/ymux/issues/74)).
- Let the Goal manager apply a requested recommendation to sidebar ordering, including from resumed conversations. Preserve parent/priority groups and execution state, and reject stale order changes ([#75](https://github.com/yixunx/ymux/issues/75)).

## 0.38.0

- Vertically center compact goal titles, parent context, project icons and action menus. Preserve wrapped titles, selection, subgoal navigation and icon dragging ([#73](https://github.com/yixunx/ymux/issues/73)).

## 0.37.0

- Keep repeated goal-review guidance in persistent agent instructions, including after `/clear`, and use compact scoped triggers. Deliver a reply that wakes an idle owner once while preserving later steering and inbox acknowledgement ([#71](https://github.com/yixunx/ymux/issues/71)).
- Restore Command-C, Edit Copy and context Copy for Codex text-aware selections. Preserve local terminal selection and the #67 drag behavior; use a copy-only shortcut so an empty selection never interrupts work ([#72](https://github.com/yixunx/ymux/issues/72)).

## 0.36.0

- Right-click a session in a goal’s Canvas to pin or unpin it. Returning to the goal opens its saved pinned terminal, with a visible card indicator, per-goal persistence across restart, and owner fallback for unavailable sessions ([#70](https://github.com/yixunx/ymux/issues/70)).

## 0.35.0

- Support clipboard images in embedded Codex terminals through Command-V, Edit → Paste and right-click Paste. Use Codex’s native image attachment flow while preserving ordinary text paste and ended-session input guards ([#69](https://github.com/yixunx/ymux/issues/69)).

## 0.34.0

- Let Codex handle ordinary terminal mouse selection so copied responses omit terminal decorations. Preserve local terminal selection for Shift/Command gestures and ended sessions, and document the applicable copy shortcuts ([#67](https://github.com/yixunx/ymux/issues/67)).
- Verify that Goal manager and goal owners retain their roles, authority and durable goal ledger after `/clear`. Add reset/restart regression coverage, a live private-host probe and recovery documentation ([#68](https://github.com/yixunx/ymux/issues/68)).

## 0.33.0

- Keep goals marked Your action quiet until a user reply, action completion or explicit Review goal. Retain worker/subgoal evidence without automatic owner turns, hold older queued reviews, and run scheduled checks only for idle External waits. Preserve event/status recovery without periodic model prompts ([#66](https://github.com/yixunx/ymux/issues/66)).

## 0.32.0

- Preserve the current sidebar status, hierarchy, owner and search filters when creating a goal, while opening its discussion. Explicit navigation still reveals the target goal when needed ([#63](https://github.com/yixunx/ymux/issues/63)).
- Reorder unfinished sidebar goals by dragging their left project icon onto another goal in the same group. Save the order on drop, preserve row clicks and hierarchy, and retain menu movement for off-page destinations ([#64](https://github.com/yixunx/ymux/issues/64)).

## 0.31.0

- Require human closure of top-level goals. Agents return results and evidence for review under Your action; only Mark done closes these goals. Enforce the rule for current and older conversations and preserve it through reorganization, while allowing agents to finish their sub-goals ([#62](https://github.com/yixunx/ymux/issues/62)).

## 0.30.0

- Resume active agent-owned goals after reconnect when Codex confirms their latest turn was interrupted and the existing owner is idle. Continue once on the same thread while retaining unresolved-delivery and quiet-reconciliation guards ([#60](https://github.com/yixunx/ymux/issues/60)).
- Add Edit/Delete controls for user and agent Discussion comments, with Markdown preview, cancel/confirmation, revision protection and persistent edit/deletion markers. Keep saved-history changes separate from agent instructions and append archive corrections without discarding earlier history ([#61](https://github.com/yixunx/ymux/issues/61)).

## 0.29.0

- Preserve the workspace window size and full-height panes when opening Goal manager from a goal discussion, including normal zoom and inspector navigation ([#58](https://github.com/yixunx/ymux/issues/58)).
- Stop missing-next-step reviews from resetting their own repair limit, and suppress redundant repairs while a review is pending or unresolved. Keep unchanged active/waiting reconciliation out of Discussion while preserving real user answers, material progress and completed results ([#59](https://github.com/yixunx/ymux/issues/59)).

## 0.28.0

- Make the entire goal card clickable, including its padding and border, while preserving independent menus and subgoal controls ([#54](https://github.com/yixunx/ymux/issues/54)).
- Allow goals without a selected project, with a routing owner that can choose or create one. Replace the owner conversation safely when the primary project changes; retain the goal, discussion, drafts and archived owner history. Wait for running or uncertain work to settle, and keep the same owner for additional-project changes ([#55](https://github.com/yixunx/ymux/issues/55)).
- Switch directly between Active, Snoozed, Done and All goal statuses with one click ([#56](https://github.com/yixunx/ymux/issues/56)).
- Reclaim sidebar space with counted, collapsible state sections and combined hierarchy/owner filters. Move Goal manager beside the inspector tabs and archived-session visibility into the canvas toolbar, preserving navigation and paging ([#57](https://github.com/yixunx/ymux/issues/57)).

## 0.27.0

- Make the goal owner the primary agent for authorized work and discussion replies. Give owners a separate execution policy instead of inherited manager instructions that encouraged relaying file work to workers. Continue the same owner conversation for general replies, action replies and steering; retain optional delegation for distinct tasks or useful worker context ([#53](https://github.com/yixunx/ymux/issues/53)).

## 0.26.0

- Remove the sidebar's 400-point width cap and keep goal rows compact, without redundant manager/unfiled labels or detail blocks. Move artifacts into a collapsible discussion section with independent scrolling, including on completed goals; preserve subgoal navigation and menus ([#51](https://github.com/yixunx/ymux/issues/51)).
- Add ⌘N for New goal using the existing creation form, including from discussion editors, quick search and embedded terminals ([#52](https://github.com/yixunx/ymux/issues/52)).

## 0.25.0

- Make bare Obsidian URLs clickable in discussions and reply previews while preserving underscores and encoded paths. Support documented vault/file, absolute-path and shorthand open links; keep code and mutation/callback commands inactive ([#48](https://github.com/yixunx/ymux/issues/48)).
- Seed new projects with AGENTS.md copied from the root or parent PROJECT_AGENTS_MD_TEMPLATE.md, plus a CLAUDE.md import. Provide portable instructions when no template exists and fail cleanly for invalid templates; preserve existing projects ([#49](https://github.com/yixunx/ymux/issues/49)).
- Suggest project icons from names and goals, with a 24-symbol picker and persistent choices or Automatic reset. Show the primary project icon on goal cards and discussions, project rows and quick-search results ([#50](https://github.com/yixunx/ymux/issues/50)).

## 0.24.0

- Center work on goal discussions: create goals directly with one or more projects, track agent-owned/human-waiting/external-waiting work, and let ymux provision one scoped owner when needed. Owners may work themselves or start workers; discussion replies wake or steer them immediately, and external checks resume them when due. Preserve existing goal history, threads and permissions during safe ownership transfer ([#47](https://github.com/yixunx/ymux/issues/47)).
- Make the goal manager an on-demand contact for cross-goal questions, project creation and routing. Open Discussion from a goal, use Canvas for its related sessions, or Full canvas for all agents ([#47](https://github.com/yixunx/ymux/issues/47)).

## 0.23.0

- Keep direct terminal/composer conversations available when a linked goal or ancestor is snoozed or done, without reopening the goal or resuming its automation. Preserve the conversation when Codex requests a hidden title-generation helper, so subsequent messages stay on the original thread. Optional Codex auto-titles are disabled through the session relay; existing ymux titles and explicit clear/fork remain available ([#46](https://github.com/yixunx/ymux/issues/46)).

## 0.22.0

- Open the ⌘P project/goal switcher without a fade or sheet animation, focus search immediately, preserve an existing query on repeated ⌘P, and restore editor/terminal focus on dismissal ([#44](https://github.com/yixunx/ymux/issues/44)).
- Start blank standalone conversations from a project's New session button or the canvas compose control. These conversations retain normal project/Codex permissions without a ymux assignment, role prompt, management tools or manager adoption. Keep new blank conversations usable in the native terminal and through detach, clear and restart, while retaining established conversation history ([#45](https://github.com/yixunx/ymux/issues/45)).

## 0.21.0

- Add a Projects sidebar with project sessions, linked goals and expandable completed goals. Press ⌘P to quickly find projects and goals using local case/accent-insensitive, multiword and fuzzy matching; use arrows/Return or click to open. Search includes all goal statuses and nested goals, reveals the correct sidebar page, and preserves discussion drafts across navigation ([#43](https://github.com/yixunx/ymux/issues/43)).

## 0.20.0

- Fix severe typing lag in the goal Discussion editor by keeping keystrokes local and avoiding per-character workspace redraws and full snapshot writes. Drafts save in bounded half-second batches and flush on navigation or normal quit; sending saves the reply and clears its draft together. Preserve quoted actions, attachments, focus-specific shortcuts and existing draft data, with visible save failures ([#42](https://github.com/yixunx/ymux/issues/42)).

## 0.19.0

- Keep an unchanged goal action completable after unrelated goal renames or background review updates. Validate the exact current action, while rejecting removed actions and duplicate clicks ([#40](https://github.com/yixunx/ymux/issues/40)).
- Add a goal Discussion view alongside Canvas, with persistent description/manager/user posts, Markdown Write/Preview, links, image attachments, saved drafts, source-scoped Reply/Complete and focus-correct send shortcuts. Managers read/respond through current or legacy tool catalogs; inbox acknowledgement preserves discussion history ([#41](https://github.com/yixunx/ymux/issues/41)).
- Export each discussion to the original manager project's `_ymux/goals/<goal-id>.md` with portable image assets. SQLite remains the durable source and file failures can be retried. Retained older history is imported; previously discarded messages cannot be recovered. External file annotations stay in the archive without syncing back. Markdown supports common formatting rather than full GFM/Obsidian embeds ([#41](https://github.com/yixunx/ymux/issues/41)).

## 0.18.0

- Add opt-in resumable coordinators for independent goals, preserving goal and conversation identity, with direct goal messages, visible results, durable review events and scoped ownership. Uncertain delivery requires reconciliation; this is a direct-worker pilot, without automatic migration, context rotation or global budgets ([#31](https://github.com/yixunx/ymux/issues/31)).
- Add explicit parent-goal relationships, a default top-level view with expandable children, source-linked descendant actions and live requests, and guarded organization/promotion. Parent snooze pauses new descendant work; unfinished subgoals prevent parent completion. Legacy relationships remain visible for explicit classification. Cache hierarchy lookups to keep the sidebar responsive ([#35](https://github.com/yixunx/ymux/issues/35)).
- Remove the redundant Org chart, Sidebar and Session view captions while retaining accessible picker names ([#38](https://github.com/yixunx/ymux/issues/38)).

## 0.17.0

- Associate goals with their actual projects and navigate primary/secondary project notes independently of the manager’s home ([#23](https://github.com/yixunx/ymux/issues/23)).
- Send action replies and completion reports as contextual user-origin inbox messages; replying removes the quoted open action without claiming the underlying work is finished ([#24](https://github.com/yixunx/ymux/issues/24), [#29](https://github.com/yixunx/ymux/issues/29)).
- Let managers close fully achieved goals with evidence and reconciled feedback; show completed goals newest first ([#25](https://github.com/yixunx/ymux/issues/25)).
- Prioritize goals needing human action, then active work and waits; use specific bookkeeping diagnostics and “Evidence recorded” instead of misleading broad completion labels ([#26](https://github.com/yixunx/ymux/issues/26), [#28](https://github.com/yixunx/ymux/issues/28)).
- Simplify the workspace around the org chart, native menus and selected-session inbox; remove redundant controls and labels ([#27](https://github.com/yixunx/ymux/issues/27)).
- Support multiline manager messages and steering: Return inserts a newline and Command-Return sends ([#30](https://github.com/yixunx/ymux/issues/30)).
- Add local terminal search with Command-F, highlights, match counts and forward/backward navigation over rendered retained output ([#32](https://github.com/yixunx/ymux/issues/32)).
- Scope visible-team routing to managers so workers can follow authorized skill workflows using native Codex subagents when available ([#33](https://github.com/yixunx/ymux/issues/33)).
- Document automatic goal-review triggers, inbox delivery, acknowledgements and lifecycle limits in a concise standalone guide ([#34](https://github.com/yixunx/ymux/issues/34)).
- Update worker titles when assigning a changed task or reusing an archived worker, preserving conversation identity, workspace and permissions, including older manager catalogs ([#36](https://github.com/yixunx/ymux/issues/36)).
- Focus manager updates on outcomes and decisions, acknowledge routine progress before long waits, and deliver complete upgraded role guidance in bounded application-context entries ([#37](https://github.com/yixunx/ymux/issues/37)).
- Publish discussion proposals for concurrent per-goal coordinators and top-level goals with descendant action rollups. These are design documents awaiting owner feedback; the scheduler and goal hierarchy are not implemented in this release ([#31](https://github.com/yixunx/ymux/issues/31), [#35](https://github.com/yixunx/ymux/issues/35)).

## 0.16.0

- Reply directly to individual human actions with durable goal/action context. Managers receive scoped feedback, acknowledge it and continue authorized work ([#16](https://github.com/yixunx/ymux/issues/16)).
- Hide archived sessions in both canvases until Include archived sessions is explicitly enabled, including goal associations and org-chart ancestors ([#17](https://github.com/yixunx/ymux/issues/17)).
- Record labeled artifacts on goals and open their web or Obsidian links from goal views, with support for existing manager tool catalogs ([#18](https://github.com/yixunx/ymux/issues/18)).
- Remove the visible app name from the title bar and redundant goal-selection, canvas-gesture and terminal labels ([#19](https://github.com/yixunx/ymux/issues/19), [#21](https://github.com/yixunx/ymux/issues/21)).
- Verify and document scheduled external-condition checks and in-app results. Checks require ymux to remain open and available; this does not add macOS notifications ([#20](https://github.com/yixunx/ymux/issues/20)).
- Make canvas cards compact, display complete wrapped titles and projects, and encode status with color. Variable-height layout supports group resizing, connectors, Fit/reveal and Free canvas Arrange ([#22](https://github.com/yixunx/ymux/issues/22)).
- Remove the issue runner’s issue-count limit under direct owner authorization; retain its four-hour limit.

## 0.15.0

- Preserve ymux manager/worker identity, tools, workspace, permissions and goals after terminal `/clear`, `/new` and `/fork`, including reconnect and blank-thread recovery. Existing terminals must reattach to use the new relay; keep ymux open ([#14](https://github.com/yixunx/ymux/issues/14)).
- Show compact goals across managers in the default sidebar, with full-row disclosures, search/manager/status filters, blocked grouping, distinct related-session canvas highlights, persistent ordering and direct renaming ([#15](https://github.com/yixunx/ymux/issues/15)).
- Add orange human-action labels, action-only filters and priority within goal groups. Complete individual actions to record durable user-reported evidence and queue a scoped manager review, preserving snooze and uncertain-delivery guards ([#15](https://github.com/yixunx/ymux/issues/15)).

## 0.14.0

- Recover from Codex’s “Server is draining” response: show shutdown progress, let existing work finish, then reconnect and restore the same conversations once the owned host exits. Do not force-stop the host or replay instructions ([#13](https://github.com/yixunx/ymux/issues/13)).
- Check thread readiness before launching embedded or external terminals, pause new work/attachments during draining, and refresh embedded terminals when the host changes ([#13](https://github.com/yixunx/ymux/issues/13)).

## 0.13.0

- Group workers into compact, resizable boxes in the org chart, with saved per-manager dimensions, nested manager branches and reliable Fit behavior ([#10](https://github.com/yixunx/ymux/issues/10)).
- Make Command/Control-scroll down zoom out and scroll up zoom in in both Org chart and Free canvas ([#11](https://github.com/yixunx/ymux/issues/11)).
- Add persisted manager goals with combined agent work, human actions, scheduled external checks and completion evidence; scoped paginated tools and bounded event-driven reviews keep the responsible manager informed ([#12](https://github.com/yixunx/ymux/issues/12)).
- Add human Mark done, snooze/resume and reopen controls, safe deferred worker cleanup, and archived-worker reuse that preserves conversation and permissions across host restart. Goal checks run while ymux is open; already-running turns can finish after snooze/done, and uncertain delivery requires explicit reconciliation ([#12](https://github.com/yixunx/ymux/issues/12)).

## 0.12.0

- Put the reporting hierarchy on an org-chart canvas with connecting lines, side-by-side branches, folding, filtering and pan/zoom. Preserve the free canvas and saved positions ([#9](https://github.com/yixunx/ymux/issues/9)).
- Replace automatic review prompts with agent-directed coordination: durable inboxes, peer messages, explicit acknowledgements and asynchronous waits that accept human steering. Preserve existing manager conversations and worker reporting ([#9](https://github.com/yixunx/ymux/issues/9)).

## 0.11.0

- Add automatic manager supervision with persistent, coalesced completion, input and throttled progress reports; keep human input available and preserve unknown delivery outcomes ([#8](https://github.com/yixunx/ymux/issues/8)).
- Make hierarchy the default view, with project/status grouping, middle managers, reporting reassignment, and tools to retire idle workers while retaining their history. Preserve existing manager conversations and keep Canvas available ([#8](https://github.com/yixunx/ymux/issues/8)).
- Connect/reconnect to Codex automatically, open Project notes in Obsidian, distinguish running/idle sessions, and remove the redundant top-left label ([#8](https://github.com/yixunx/ymux/issues/8)).
- Synchronize terminal backing scale and display geometry when switching screens. Physical transitions between differently scaled monitors remain to be validated on the affected setup ([#8](https://github.com/yixunx/ymux/issues/8)).

## 0.10.0

- Fix Command-click opening for detected URLs and named hyperlinks across terminal mouse-capture modes; add native link opening and destination hover feedback ([#6](https://github.com/yixunx/ymux/issues/6)).
- Switch Obsidian to the selected session’s notes-project workspace using the existing xmux plugin and background CLI, with coalesced selections and focus-safe fallback ([#7](https://github.com/yixunx/ymux/issues/7)).

## 0.9.0

- Make new and resumed managers delegate substantive project work by default, including after project creation; return promptly after dispatch and keep direct execution for explicit user requests ([#4](https://github.com/yixunx/ymux/issues/4)).
- Accept Codex WebSocket messages up to a bounded 64 MiB so larger session recovery and tool-output messages do not hit the framework’s default 1 MiB limit ([#5](https://github.com/yixunx/ymux/issues/5)).
- Bound quit-time interruption to three seconds, offer Quit anyway after disconnect or shutdown failure, and retain uncertain session identities/outcomes for recovery without signalling unverified hosts ([#5](https://github.com/yixunx/ymux/issues/5)).

## 0.8.0

- Fix embedded terminal selections remaining anchored to an earlier drag: ordinary clicks clear the old selection and new drags start fresh; real Shift-click still extends a selection ([#3](https://github.com/yixunx/ymux/issues/3)).

## 0.7.0

- Load login-shell exports for GUI-launched Codex hosts and terminal clients, including provider keys and custom runtime paths, with bounded host startup and no saved environment values ([#2](https://github.com/yixunx/ymux/issues/2)).
- Fix embedded terminal selection and copying; add right-click Copy/Paste/Select All and Command-A support ([#2](https://github.com/yixunx/ymux/issues/2)).
- Document manager project creation, minimal meta-project setup and authentication troubleshooting ([#2](https://github.com/yixunx/ymux/issues/2)).

## 0.6.0

- Fix setup feedback and Home project selection: show the selected root, loading/count/empty/error states and folder chooser; refresh and recover stale selections, including linked project folders ([#1](https://github.com/yixunx/ymux/issues/1)).
- Remove the worker-count cap and exclusive writable-workspace restriction ([#1](https://github.com/yixunx/ymux/issues/1)).
- Default new sessions and manager-created workers to writable workspaces. Keep read-only optional, preserve existing session permissions, and retain normal Codex approval prompts ([#1](https://github.com/yixunx/ymux/issues/1)).

## 0.5.0

- Let humans and the manager share workers without takeover or handback; existing human-controlled workers unlock automatically.
- Allow typing immediately in the selected live terminal, and manager follow-up while that terminal stays open.
- Observe directly typed instructions and preserve current-revision, busy-session, duplicate-dispatch and Codex approval safeguards.
- Refresh resumed managers with the shared-interaction policy.

## 0.4.0

- Fix oscillating session drags with stationary viewport coordinates and local drag previews; save positions only when the drag finishes.
- Replace the fixed scroll area with an unbounded native canvas, background/Space/hand-tool panning, trackpad scrolling and pointer-centered pinch or Command-scroll zoom.
- Add Fit, 100% reset, Focus selected, and automatic reveal when choosing a session from the sidebar; preserve existing session positions.

## 0.3.0

- Stable Developer ID signing for development and production, preserving each app's macOS privacy identity across rebuilds and upgrades.
- A fixed ymux Dev app with separate session data, plus verified installation to `/Applications/ymux.app`.
- Reproducible, resumable notarization and GitHub release publication with signed ZIP and SHA-256 checksum assets.
- About ymux shows version, build, source commit, and build channel; `--version` reports the same metadata.
- A repository-owned ymux GitHub issue-runner skill and command, following the established xmux workflow.
- Includes the verified manager-to-xmux-worker workflow and embedded terminal environment/reconnection fixes from 0.2.3.
