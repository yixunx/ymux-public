# Host API

The host API is how clients see and act on a host's goals: the iPhone app (talking to the personal Mac, protocol 1) and the Mac app talking to a remote `ymuxd` (protocol 2, "Workspace (v2)" below; docs/ymuxd.md). The design is in the project note `023_remote_host_client.html` ("Host and client"). The Mac app's own UI keeps calling its local `Coordinator` directly.

The rules it follows:

- Each goal lives on one host. Clients never edit host data locally: every change is a command the host runs, and the result comes back through reads and events.
- On every (re)connect a client fetches the full goal list and replaces its cache. There is no incremental sync.
- While connected, a subscribed client gets change events.
- Clients queue commands written offline and send them automatically, so every command is idempotent through its `requestID`.

`models.refresh` (feature `models.refresh`, #346; no parameters) runs the host's own capability discovery, returns `Models` as `models.list` does, and publishes the updated workspace catalog. It makes no agent turn. Clients allow 180 seconds for CLI discovery and re-read the workspace afterwards. Older hosts do not advertise it. `Models.warnings` is an optional array of discovery problems (#347), unresolved model settings and notices about enabled choices lost in this refresh (#504). A notice distinguishes a removed effort from a removed model and names affected settings or leads, or says no action is needed. Missing CLIs and Pi's successfully queried empty registry (no configured provider) produce no warning; a failed query keeps that provider's previous catalog and does not prevent other providers from refreshing. The RPC still succeeds with the resulting models, so older clients ignore the additive field; new clients display each warning with the host's name.

## Usage limits

Feature `usage.limits` (#550) indicates support on both versions. Each host starts with checks off. A Mac can explicitly change that host’s setting with `settings.setUsageLimits` (v2, `{enabled: Bool}` → `CommandResult`, outcome `updated`). It is independent of automatic `settings.setModels` synchronization.

When enabled, `goals.list` (v1) and `workspace.get` (v2) include `usageLimits: {providers: [{id, name, refreshing, windows: [{group?, label, remainingPercent, resetsAt?}], updatedAt?, error?}]}`. IDs are strings, currently `codex`, `claude` and `agy`. Each window reports the remaining integer percentage. A group distinguishes model families. Dates use the normal wire format. A failure retains the last successful windows and `updatedAt`, attaching a short error. Before any success the windows are empty and the date is absent.

`goals.changed` and `workspace.changed` replace that whole object when it changes. They can carry this change alone. Turning checks off sends `usageLimitsCleared: true` once. Neither field on an event means no change. An absent field on a full snapshot clears any prior reading, including after a downgrade. Clients without this feature ignore the additions.

`usage.limits.refresh` (v1 and v2, no parameters) returns `CommandResult` with outcome `requested` immediately. Results arrive independently through subscriptions. Concurrent checks coalesce. Claude Code checks wait at least a minute after success and 15, 30, 60, 120 or 240 minutes after consecutive failures. An off host returns `rejected`. Both operations are for human callers only and sent live, never queued.

The agent tool `ymux_list_models` reads only the current host’s cache. When enabled it adds `usage_limits` keyed by provider ID. Each value contains `windows` with `label`, optional `group`, `remaining_percent` and optional `resets_at`, plus provider-level `updated_at`, `refreshing` and `error` when applicable. Times are ISO 8601 UTC. No raw CLI output is included.

## Code

- `YmuxProtocol` (Foundation only; macOS, iOS and Linux): the wire types (`HostAPI`), JSON coding (`HostJSON`), the `HostConnection` protocol, `MemoryPipe` (an in-memory connection that can drop, delay, duplicate, reorder and cut lines) and `HostClient`, the client library.
- `YmuxCore`: `HostService`, the `@MainActor` dispatcher over `Coordinator`, and `HostOutbox`.
- `YmuxPairing` (Foundation only; macOS, iOS and Linux): the phone's side of "Phone access": the pairing link (`HostPairing`), the handshake (`HostAuth`) and `WebSocketHostConnection`.
- `YmuxPhone` (macOS): the phone listener (see "Phone access"). A build without phone access has neither module (#310; docs/development.md). SSH stdio comes with `ymuxd`. A transport calls `HostService.serve(connection, caller:)` for each authenticated connection.

## Wire format

Each message is one line of UTF-8 JSON ending in `\n`, so the same stream works over SSH stdio and as WebSocket text frames. Dates are ISO 8601 strings in UTC with milliseconds (`2027-01-15T08:00:00.123Z`). There are three kinds of message:

| Message | Shape |
|---|---|
| Request (client → host) | `{"id": "…", "method": "goal.reply", "params": {…}}` |
| Response | `{"id": "…", "result": {…}}` or `{"id": "…", "error": {"code": "…", "message": "…"}}` |
| Event (host → client) | `{"event": "goals.changed", "params": {"revision": 7, …}}` |

- `id` is any string the client chooses. A response carries the request's `id`.
- A line that isn't valid JSON gets an error response without an `id`.
- One connection's requests run one at a time, in order.
- Field names are camelCase. A client must ignore fields it doesn't know.
- The host ignores request fields it doesn't know too, so an older or newer client keeps working. Only agents' ymux tool calls refuse unknown arguments (#423, docs/architecture.md); the host API doesn't.

### Errors

| Code | Meaning |
|---|---|
| `bad_request` | Unreadable line, missing `id` or `method`, wrong params, or a `requestID` that isn't a UUID |
| `unknown_method` | The method doesn't exist in this version |
| `hello_required` | `hello` must come first on a connection |
| `unsupported_protocol` | No shared protocol version |
| `not_found` | No such goal |
| `bad_cursor` | `goal.discussion`'s `before` isn't an entry of that goal |
| `request_conflict` | The `requestID` was already used for a different command (another goal, another kind of command, or another goal's title) |
| `rejected` | The coordinator refused the command; `message` is its own explanation, as the Mac shows it (for example "Goal messages must contain 1–32000 characters") |
| `forbidden` | The caller may not do this: it's a program that an agent on the host started ("Caller" below) |

An error means the command did nothing, so the client mustn't retry it unchanged.

## Version and hello

`hello` must be the first request on a connection.

```json
{"id":"1","method":"hello","params":{"protocols":[1],"client":"ymux iOS 1.0"}}
{"id":"1","result":{"protocol":1,"hostName":"studio","ymuxVersion":"0.177.0","hostID":"…","instanceID":"…","revision":0}}
```

- The host picks the highest version in `protocols` that it supports (`HostAPI.versions`, currently `[1, 2]`). `HostAPI.Hello` and `HostClient.connect` default to `[1]`, so the phone stays on version 1; the Mac's `RemoteHost` asks for `[2, 1]`.
- `hostID` is stable for a data directory: it's kept in `<data>/host-id`.
- `instanceID` changes every time the host starts, and revisions restart from 0 with it.
- `features` lists abilities added after a version shipped (`HostAPI.Feature`): `goal.setStatus`, `attachments`, `goal.attachment` and `scheduledGoals` (version 1, and 2), `review` (version 2, "Review (v2)" below), `goal.stopAgents` (`stopAgents` on `goal.setStatus`) and `goal.runningAgents` (versions 1 and 2), `modelSettings` (`settings.setModels`, version 2), `goal.create.workState` (`workState` and `humanAction` on `goal.create`, versions 1 and 2, #282), `goal.background.activity` (#295: busy background goals stay in Background; `busy`, `backgroundProblem`, `closedInBackground` on summaries and `backgroundProblems`, `closedInBackground` on workspace goals), `goal.background` (#279: `goal.setBackground` and the `background` fields below, versions 1 and 2), `managerDiscussion` (`manager.*`, versions 1 and 2, "Goal manager" below), `host.restart` (`host.restartInfo` and `host.restart`, versions 1 and 2, only the Mac app, "Restarting the Mac app" below), `review.source.workingTree` (`workingTree` on `review.source`, version 2, #291), `review.pullRequest` (inferred PR link for a guide, version 2, #377), `session.timeline` (an agent's conversation, versions 1 and 2, below), `session.panel` (Chat UI, version 2, below), `projects.archived` (`archived` on projects, versions 1 and 2, #298, "Archived projects" below), `goal.move` (`move.*` and `WorkspaceGoal.move`, version 2, only ymuxd, #307, "Moving goals (v2)" below), `goal.localTasks` (`localTask.*` and `WorkspaceGoal.localTasks`, version 2, only ymuxd, #313, "Local tasks (v2)" below), `artifacts.finished` (`finishedAt` on `WorkspaceArtifact` and on `goal.get`'s artifacts, versions 1 and 2, #316: the entry was marked finished; a client of an older host gets none, which means every entry is current), `artifacts.edit` (#374: pin, remove and undo methods in version 2, plus optional pin dates in versions 1 and 2), `goal.freshLeadThreshold` (#468, optional threshold edits on both versions and the default on version 2), `goal.freshLead` (#314: `goal.setFreshLead`, `freshLead`/`freshLeadThreshold` on workspace goals, `contextTokens`/`replacedReason` on workspace sessions, versions 1 and 2), `review.names` (`review.set` `renamed`, version 2, #320, "Review (v2)" below), `manager.attachments` (`attachments` on `manager.message` and `manager.attachment`, versions 1 and 2, #325, "Goal manager" below), `goal.groups` (#373: `groups` on `goals.list` and `goals.changed`, `groupID` on summaries and `goal.setGroup`, version 1 and listed on 2, "Sidebar groups" below). The host lists them in every `hello`, version 1 or 2. `terminal.appearance` (`terminal.setAppearance`, version 2, only PTY hosts, #337, "Terminal appearance (v2)" below) is also listed. `attachments.files` adds named files on goal replies (#348; below). A host from before features omits the field; a 0.185 host had `goal.setStatus` on version 2 only, and a v1 call to it got `unknown_method`. A client offers such an ability only when its host lists it, because an older host answers an unknown method with `unknown_method` but silently ignores an unknown field (an older host would drop a reply's images and post only its text). `apps` (#356): `app.state`, `app.setState`, `app.reload`, and snapshots through `goal.attachment` and `manager.attachment` ("Inline apps" below). `goal.actionChoices` (#400): `actionChoices` on goal summaries, workspace goals and discussion entries ("A request's fixed answers" below). `goal.deniedCalls` (#477, version 2, only ymuxd): `goal.allowDeniedCall` and the denied calls on workspace goals and sessions ("Allowing a denied call (v2)" below).
- A client can list its own abilities in `hello`'s `features`. The only one so far is `goal.deniedCalls`, from a Mac whose window has the buttons. A host ignores names it doesn't know, and a client that sends none is an older one.

A new protocol version is needed to remove or change the meaning of a method, field or event. Adding an optional field or a new method doesn't need one.

## Caller

Every connection carries a `HostCaller`: who the caller is (`kind`, `human` or `agent`), the transport that authenticated them (`transport`), and the transport's identity for them (`identity`, empty until a transport supplies one). Commands from a `human` caller run with the user's semantics: their discussion entries are by "You", and their goal messages are user-origin feedback to the lead.

An `agent` caller is a program that one of `ymuxd`'s own agents started and that connected to its socket, for example with `ymuxd connect` (#477). It may use the methods that only read (`HostService.Request.onlyReads`); every other one gets `forbidden`. `ymuxd` tells by the connecting process and its ancestors; docs/architecture.md, "Allowing a denied call", says what that can't catch. The phone's and the Mac's connections are always `human`.

## Reads (v1)

| Method | Params | Result |
|---|---|---|
| `goals.list` | none | `{revision, goals: [GoalSummary], groups?, usageLimits?}`: open goals plus the 20 most recently finished done goals, in sidebar order; with feature `goal.groups` the Mac's sidebar groups in order (`[{id, name}]`) |
| `goal.get` | `{goalID}` | `{revision, goal: {summary, detail, workState, checks, completionEvidence, artifacts: [{title, url, finishedAt?, pinnedAt?, detail?, worktree?, appSource?, appSnapshot?}], sessions: [{id, title, isLead, provider, model, phase, phaseTitle}]}}` |
| `goal.discussion` | `{goalID, before?, limit?}` | `{revision, goalID, entries, before, total}`: entries newest first; `limit` defaults to 20 (at most 50); pass the result's `before` to read the next older page; `before` is null at the start of the discussion |
| `projects.list` | none | `{projects: [{id, name, archived?}]}`: every catalog project, archived ones with `archived: true` (feature `projects.archived`) |
| `models.list` | none | `{models: [{id, label, provider, model, effort}]}` |
| `goal.attachment` | `{goalID, path, offset?, length?}` | `{goalID, path, type, size, offset, data}`: part of a file the goal links, `data` base64. Feature `goal.attachment` |
| `scheduledGoals.list` | none | `{scheduledGoals: [ScheduledGoal]}`: the Mac's Scheduled goals page, in its order. Feature `scheduledGoals` |
| `goal.runningAgents` | `{goalID}` | `{goalID, agents: [{sessionID, title, role, activity}]}`: the goal's lead and workers, and its subgoals', running now (`agentsRunning(finishing:)`), which Mark as Done asks about (#269). `role` and `activity` are the Mac sheet's words: "Lead", "Worker", "Worker of <subgoal>"; "Working", "Waiting for your answer", "Background task: …", "Starting". Feature `goal.runningAgents` |

Discussion entries can include optional `contextResends` (v1 and v2). Each item has `sentAt`, `reasons`, `bytes` (UTF-8) and `earlierTurn`. The Mac uses it on the first lead post with a confirmed repeat send. Missing metadata means there is no mark to show. Older clients can ignore the field.

Discussion entries can include an optional `model` (v1 and v2): the model the agent that wrote the entry had when it posted, as its model choice names it (for example `claude-opus-5-5`). Clients label an agent's post with it, not with the author session's current model, so changing a lead's model doesn't relabel its earlier posts. It is absent for people, ymux, agents on the provider's default model and entries from before hosts recorded it; a client shows no model for those rather than guessing. Older clients can ignore the field.

`goal.attachment` reads the images a discussion shows: pasted on the Mac (including in the New goal sheet, whose images are stored under the draft's ID rather than the goal's) or sent from a phone. `path` is the link's `assets/…` target as it appears in an entry. A response carries at most 1 MB (`HostAPI.AttachmentChunk.maximumLength`); read on from `offset + data.count` until `size`. The host answers `not_found` unless the path is linked by one of this goal's own entries that isn't deleted, or by its description, and passes `LedgerMarkdown.attachmentFile`, the check the Mac uses to hand attachments to agents: under the goal archive's `assets` folder, no `..`, `%`, `\`, query or fragment, and no symbolic link anywhere in the path. So a client can't read another goal's files, unlinked files, or anything outside the folder, and every refusal looks the same. Reads change nothing (the folder isn't created).

With `linkedFiles` ([#355](https://github.com/yixunx/ymux/issues/355)), `path` can also be the goal's `file:` URL. Omit `artifact`. The host decodes the path once and checks for an exact match against an inline Markdown file link in the goal's description, an entry's body that hasn't been deleted, or a current human action. Completed and withdrawn actions in ledger metadata confer no access. The path must be absolute, name a regular file, contain no `..` component, and pass a no-symlink check at every component. The host returns the same `not_found` for every refusal of the file. Chunk sizing is the same as for artifacts (up to 1 MiB per reply). The Mac checks the feature before sending, downloads on every click, and opens a read-only copy in its host mirror. A file link in a remote review uses the same goal authorization. Obsidian links use the Mac's synced vault mapping. Existing clients can use the original attachment and artifact requests on either protocol version.

A `GoalSummary` is what the sidebar row shows, taken from the same `WorkspaceProjection` summaries rather than worked out again:

- `id`, `title` and `parentID`.
- `status` and `viewStatus`: active, snoozed or done.
- `phase` and `phaseTitle`: the sidebar's `GoalPhase`, that is needsYou, working, waiting, idle, snoozed or done.
- `needsYouCount` and `humanActions`.
- `unseen`, the sidebar's unread dot. `unseenUpdates` and `unseenReviewReplies` give its two causes.
- `running`, `starred`, `attentionNote`, `projectIDs` and `projectName` (the primary project's name). From a host with `goal.groups`, `starred` is true for a goal the sidebar shows in any group, so an older phone lists those goals in Starred.
- `groupID` (feature `goal.groups`, #373): the sidebar group the Mac shows the goal in, its own or, for a subgoal, its parent's; omitted for a goal in none, and for a done or snoozed one.
- `lead`: `{sessionID, title, phase, phaseTitle}`, where `phase` is the lead's `AgentPhase` (needsYou, running, waiting, idle or unknown). It is null when the goal has no lead.
- `order`, the position in the sidebar.
- `updatedAt`, and `finishedAt` for done goals.
- `lastActivityAt`: when the newest entry that isn't deleted was added to the discussion (a post, a reply, or a status change the discussion records). Optional; a host from before it omits it.
- `background` and `inBackground` (feature `goal.background`, #279): the goal (or its top-level goal) runs in the background, and the Mac's sidebar lists it in Background now. With feature `goal.background.activity` (#295) that's while it doesn't need you and has no problem, working or not, and it isn't starred or snoozed; an older host leaves out a goal that works or whose agents are busy (#284). Optional; a host without the feature omits them.
- `busy`, `backgroundProblem` and `closedInBackground` (feature `goal.background.activity`, #295): a background goal's agents are at work or about to be (a turn, background tasks, or work ymux hasn't handed them), which Background's header counts ("· 2 running", top-level goals only); why a top-level background goal left Background (its problems' reasons, one per line); and its lead closed it in the background without it ever needing the user, so it's listed under Background's closed runs instead of Done. `attentionNoteInProblem`: `backgroundProblem` already says what `attentionNote` says (a failed lead turn, a lead that couldn't start, an unconfirmed update), so a client shows the problem alone. Optional; without the feature a client treats them as unknown.

`goal.runningAgents` is a query, not a field of `GoalSummary`: the phone asks when the user taps Mark as Done, so the goal list and its events cost nothing more. The answer is what runs at that moment; Stop Them Too (`stopAgents`) stops what runs when it arrives.

A `ScheduledGoal` (`YmuxProtocol/HostScheduledGoals.swift`) is a row of the Mac's Scheduled goals page (#225, #266): `id`, `title` (may contain `{{timestamp}}`), `detail`, `projectIDs`, `projectName` (the primary project's; null lets the lead choose), `modelLabel` (as the page writes it, "Default model (…)" for the app default), `kind` (once, daily, weekly or interval), `summary` (the page's "Every Monday at 09:00", in the host's time zone), `enabled`, `nextRun`, `lastRun`, `lastGoalID`, `lastError`, `runCount` and `revision`. There are no events for scheduled goals: `HostClient` reads the list on every (re)connect and refresh, after a Run Now, and when asked (`loadScheduledGoals`). Changing or deleting a schedule stays on the Mac and with the goal manager's tools. With feature `goal.background` it also has `background`: each run's goal runs in the background (#279).

A discussion entry has these fields:

- `id`, `author`, `authorID` and `kind`.
- `markdown`, the Markdown source. Clients render it.
- `actions` and `quotedAction`.
- `createdAt`, `editedAt`, `deletedAt` and `revision`.

A `description` entry keeps its ID and creation time when the goal description changes. Its Markdown, `editedAt` and `revision` update together. The `goal.get` result includes optional `editedDescription` (a whole entry) when a goal has an edited description. Version 1 clients can use it to refresh the cached card even when it lies outside the newest discussion page. Older clients ignore this field, and older hosts omit it.

**Goal links (#478).** Posts, requests and other Markdown may contain `ymux://goal?id=<goal ID>` or `ymux://goal?id=<goal ID>&entry=<entry ID>` (#527). The optional `entry` names a post in that goal's discussion. Clients follow the discussion's `before` cursor to find older posts and fall back to the goal for deleted or missing entries. The text arrives as the agent wrote it, with no title or status: a client looks the ID up in its `goals.list` (`GoalReference`, `GoalMention` in YmuxProtocol) and can ask `goal.get` for one that finished too long ago to be listed. A goal of another host is in neither. There is no new method, field or feature.

## Commands (v1)

Every command has a `requestID`, a UUID the client creates when the user acts. The client keeps it until the host answers.

| Method | Params | Outcomes |
|---|---|---|
| `goal.reply` | `{goalID, text, requestID}` | `sent` |
| `goal.replyToAction` | `{goalID, action, text, requestID}` | `replied`, or `sent_as_message` when the action was no longer open: the reply then goes to the goal as a message that quotes the action, so nothing the user wrote is lost |
| `goal.completeAction` | `{goalID, action, requestID}` | `completed`, or `action_gone` when the action was no longer open (nothing changed) |
| `goal.create` | `{title, detail, projectIDs, model?, newProject?, requestID, workState?, humanAction?, spunOffFrom?}` | `created`; the new goal's ID is the `requestID`. `workState: "human"` with `humanAction` is New goal's "You go first" (feature `goal.create.workState`, #282); an older host ignores them and starts the lead, so the Mac refuses to send them to a host that doesn't list the feature, and New goal disables the option there |
| `goal.markSeen` | `{goalID}` | `seen`: clears the goal's unseen agent posts, as opening its discussion on the Mac does |
| `goal.setStatus` | `{goalID, status, until?, requestID, stopAgents?}` | `updated`; `duplicate` when the goal already had that status (and snooze time). Feature `goal.setStatus`. `stopAgents: true` with `done` (feature `goal.stopAgents`, #269) also stops the goal's lead and workers running when the command arrives, as the Mac's Stop Them Too; a duplicate stops nothing |
| `scheduledGoal.runNow` | `{scheduleID, requestID}` | `created`, with `goalID`. Feature `scheduledGoals` |
| `goal.setBackground` | `{goalID, background, requestID}` | `updated`; `duplicate` when the goal already was there. Feature `goal.background` |
| `goal.dismissBackgroundProblem` | `{goalID, key, requestID}` | `dismissed`, with `duplicate` for a repeated or stale key. Feature `goal.background.dismiss` (#385). Use the top-level goal ID and an exact key from its v2 workspace problems. Accepts stopped-agent and skipped-run problems. Lead setup failures require their existing recovery actions. Hosts before #406 also reported unconfirmed deliveries (`delivery_unknown`), which this refuses too |
| `goal.setFreshLead` | `{goalID, on?, threshold?, requestID}` | `updated` with `duplicate` when all supplied settings already match. Feature `goal.freshLead`. Sending `threshold` or omitting `on` also requires `goal.freshLeadThreshold`. |
| `goal.setGroup` | `{goalID, groupID?, requestID}` | `updated`; `duplicate` when the goal is already in that group (or in none, for no `groupID`); `not_found` for a group that no longer exists. Feature `goal.groups` |

`goal.reply` and `goal.replyToAction` also take `attachments: [{type, data, filename?}]`: up to 20 files, `data` base64. The original `attachments` feature accepts PNG images (`type: image/png`, no `filename`). Hosts advertising `attachments.files` additionally accept named files of any type; send their basename as `filename` and a MIME type such as `application/octet-stream`. Named files are stored with `LedgerAttachments.storeFile` under `assets/<goalID>/<UUID>/<sanitized-filename>` and linked as `[filename](assets/…)`, exactly as a local file import. Images retain their original Markdown image links. The lead receives the same host-side absolute attachment paths as for local replies. New clients check both features before sending and again after reconnecting a queued reply: a PNG-only host explicitly asks the user to update for named files, and a host without attachments rejects all uploads locally rather than silently accepting only text. Old clients sending PNG-only payloads work unchanged. Remote New goal attachments remain unavailable (#336): creation needs a separate upload contract. One request is one WebSocket message, which the phone listener caps at 16 MB, so both client and host limit a reply's attachments to 11 MB in all (`HostAPI.Attachment.maximumTotalBytes`). For unnamed images, the host checks each PNG's header (16 MB, 12,000 pixels per side, 32 megapixels; no image decoder, so ymuxd on Linux does the same), stores it in the goal's attachment folder as the Mac's paste does (`LedgerAttachments.storePNG`, `assets/<goalID>/<UUID>.png` beside the discussion archive), and appends `![Image](assets/…)` links to the text, each in its own paragraph. A reply may contain only attachments. If the attachments or the reply are refused, the stored files are removed and nothing is posted. A repeated request finds its entry before storing anything, so a retry never stores an attachment twice.

Every command result is `{outcome, duplicate, entryID?, goalID?}`. Each command takes the same path as the Mac UI:

- `goal.reply` runs `sendGoalMessage`.
- `goal.replyToAction` runs `replyToHumanAction`.
- `goal.completeAction` runs `completeHumanAction`.
- `goal.create` runs `createGoal` (what the New goal composer calls). With feature `goal.sideGoals` (#373), optional `spunOffFrom` names an existing goal on that host. The host creates a top-level goal and appends the two discussion links in the same save. Protocol 2's `WorkspaceGoal` includes the optional origin ID. Clients check the feature before submitting a side goal, so a legacy ymuxd cannot silently discard the relationship. Ordinary creation works with older hosts and clients. On hosts with the lead tool `ymux_reopen_goal` (#480), the originating goal’s current lead can use this same relationship to reopen a done side goal with a follow-up on that host. Clients see the status and discussion links in ordinary workspace updates. This adds no host API method.
- `goal.markSeen` runs `markGoalUpdatesSeen`.
- `goal.setStatus` runs `setGoalStatus`, what the Mac's Mark as Done, Reopen and Snooze call, with its checks (for example "Finish or explicitly move unfinished subgoals before completing this goal"). Every caller is the user, who alone closes a top-level goal.
- `goal.setBackground` runs `setGoalBackground`, the Mac's Move to Background and Move out of Background: only a top-level goal that isn't done (#279).
- `goal.setFreshLead` runs `setGoalFreshLead` for a goal with an automatic lead. Supply at least one of `on` (Boolean) and `threshold` (100,000–2,000,000 tokens). Omitted fields stay unchanged, including a nil `freshLead` that follows background status. Both edits are validated before saving and leave the revision unchanged. A client with only `goal.freshLead` can still send the original toggle request. The Mac hides both controls without that feature and shows the threshold read-only with just that feature. It uses `WorkspaceSession.contextTokens` for the current lead and shows “not measured” when absent.
- `goal.setGroup` runs `setGoalGroup` (#373), the Mac's Move to Group: the goal goes in that group, out of any other, or in none. Only the user's view changes, with no new revision. Groups themselves are made, renamed, moved and deleted on the Mac.
- `scheduledGoal.runNow` runs `runScheduledGoalNow`, the Mac page's Run Now (#227): it creates the schedule's goal now, whether or not the schedule is on, counts it as the last run, and leaves the next run and on/off as they were. An unknown schedule is `not_found`; a goal it can't create is `rejected` with the coordinator's message, and the schedule is unchanged.

The coordinator therefore applies the same validation, delivery and review scheduling as it does for the Mac. The host doesn't touch the Mac's own reply or New goal drafts: drafts belong to each client.

### Idempotency

The `requestID` becomes the identity of what the command makes:

- for `goal.reply`, `goal.replyToAction` and `goal.completeAction`, the ID of the discussion entry it adds;
- for `goal.create` and `scheduledGoal.runNow`, the new goal's ID. (A repeated `scheduledGoal.runNow` whose goal exists answers `duplicate` without checking the schedule, since a run's title carries its time.)

That entry or goal is saved in the same transaction as the rest of the command's effect. So a command repeated with the same `requestID` finds it and answers with `duplicate: true` and the original outcome, without doing anything again. This holds after a lost response, after a reconnect and after a host restart, with no separate result cache.

If the `requestID` was used for a different command (another goal, another kind of command, or a different title or origin for `goal.create`), the host answers `request_conflict`. `goal.markSeen` is naturally idempotent, and so is `goal.setStatus`: setting the status a goal already has does nothing. (A Mark as Done resent after someone reopened the goal would close it again; the phone sends it once it's queued, normally within seconds.)

## Events and ordering

`subscribe` (no params) returns `{revision}`. After that, the connection gets events:

- `goals.changed` `{revision, changed: [GoalSummary], removed: [goalID], groups?, usageLimits?, usageLimitsCleared?}`: whole summaries of goals that changed since the last batch, and the goals no longer listed (deleted, or done goals that dropped out of the 20 most recent). With feature `goal.groups`, `groups` is every group in order when a group was added, renamed, moved or deleted; an event may carry only that.
- `goal.discussion.appended` `{revision, goalID, entries}`: entries added to a listed goal's discussion, oldest first (at most 50; refetch the page if a client needs more).
- `goal.discussion.changed` `{revision, goalID, entries}`: entries edited or deleted in place, whole, including updated goal descriptions. This also carries context resend details when the host confirms a resend after the lead's post arrived. A deleted entry keeps its ID and has `deletedAt`. The coordinator reports changed entry IDs through a hook that is set only while a client is subscribed, so the host never scans discussions for edits.

How the host sends events:

- **Coalescing.** The host gathers changes and sends at most one batch per `batchInterval` (100 ms, so about 10 a second).
- **Typing.** On the Mac, while the user is typing, a batch waits for the sidebar's own deferred update (`ViewRefresh`), so a subscriber never adds a projection rebuild during typing. A batch can lag by up to 2 seconds then.
- **Revisions.** Each event's `revision` is one more than the previous event the host sent.
- **Off the main actor.** JSON encoding runs on each connection's own serial queue.
- **No subscribers, no work.** With no subscriber the host doesn't observe the coordinator at all. Observation stops again when the last subscriber disconnects.

### What the client does

1. Connect, `hello`, `subscribe`, then fetch `goals.list` and any goal discussions it shows. Subscribe *before* fetching. The host puts each response in a connection's stream in the same order as its events, so nothing that changes after the fetch is missed.
2. Set the cache's revision to the `goals.list` result's `revision`. Apply events in revision order:
   - an event at or below the cache's revision is old or repeated; ignore it;
   - the next revision gets applied: replace those summaries and delete the removed IDs; add new discussion entries whose IDs aren't cached yet;
   - a jump of more than one means events were lost (the connection lost or reordered lines), so fetch again as in step 1 and set the revision from the new list.
3. While fetching, hold the events that arrive, then apply those newer than the fetched revision.

Applying an event the fetched data already contains is harmless: summaries are replaced whole, and entries are matched by ID. A fetch can therefore reflect changes that the next event also carries. That's why this ordering has no gap: a change made after `subscribe` is either already in the fetch or in an event with a higher revision.

4. After a disconnect, keep the cache (it is what the user sees offline) and the command queue. On reconnect, start again at step 1, then send queued commands in order. A command whose response doesn't arrive in time is sent again with the same `requestID`. A response or an error removes it from the queue.

`HostClient` does all of this; `HostServiceTests` checks it over a `MemoryPipe` that loses, repeats, reorders, delays and cuts lines.

## Archived projects (feature `projects.archived`)

The host reads archive status from the project's `PROJECT.md` frontmatter (#546) on catalog discovery, including `projects.list`. Values of `archived`, `done`, `completed` and `retired` are case-insensitive. Other values and absent keys or files mean active. The project stays in its folder and the Mac leaves archived projects out of pickers for new work. A host with the feature marks such a project `archived: true` in `projects.list` (version 1) and in the workspace's `projects` (`WorkspaceProject`, version 2; a change arrives in `workspace.changed` like any other change to `projects`). A project that isn't archived has no field, so an older client sees the same list as before, and an older host never sends it, so its projects all show. There is no method to archive: that's done on the host itself.

- **Phone.** New goal leaves archived projects out and offers **Show N archived projects**; a chosen archived project stays listed. It reloads `projects.list` when New goal opens, so a project archived on the Mac since the last refresh is left out.
- **Mac client.** `HostWorkspaceMapping` turns the flags into the remote view's archived set, so New goal for that host hides them the same way, and `ymux_list_hosts` marks them `archived: true`.
- **Unarchiving.** `goal.create` with an archived project among `projectIDs` writes `status: active` on the host, just like New goal on the Mac. If the update fails, the host rejects the request.

## Sidebar groups (feature `goal.groups`)

The Mac's sidebar groups (#373), which replaced Starred, are the Mac's view of every host's goals: a remote host never learns of them, and a ymuxd host has none, so version 2 has no group fields. A version 1 client (the phone) gets them:

- `goals.list` and `goals.changed` carry `groups` (`[{id, name}]` in the Mac's order), and each summary its `groupID`.
- `goal.setGroup` puts a goal in a group or in none. Making, renaming, moving and deleting groups is done on the Mac.
- Old and new mix: an older host sends no `groups` and no `groupID`, so a client shows Starred from `starred`; an older client ignores the new fields and shows the goals of every group in Starred, from `starred`, which a host with the feature sets for them. A host with the feature still accepts `goal.setStarred`, which sets only the old flag.

## Goal manager (feature `managerDiscussion`)

The goal manager's discussion (#280; architecture.md, "Goal manager discussion"): what the phone's Manager tab shows and does, as the Mac's goal manager page. `YmuxProtocol/HostManager.swift` has the types. The methods are in versions 1 and 2; only version 1's subscribers get the events.

Feature **`manager.conversations`** adds multiple open conversations. Use the manager's `sessionID` as `conversationID` across requests, including Clear. A missing ID means the oldest open conversation. An explicit closed or unknown ID fails with `not_found`. Check this feature before sending an ID since an older host could ignore it.

| Method | Params | Result |
|---|---|---|
| `manager.list` | none | `{revision, conversations}` with one `ManagerState` per open conversation in creation order |
| `manager.new` | `{requestID}` | `{revision, manager}` for the new or existing never-sent conversation. The first message starts its agent. |
| `manager.close` | `{requestID, conversationID?}` | `{revision, manager}` for the surviving default. The host interrupts a running turn, keeps the conversation in Past Sessions if it has messages and hands off its goals and inbox. It rejects closing the last conversation. |
| `manager.get` | `{conversationID?}` | `{revision, manager}`: `ManagerState`, or null when there's no goal manager |
| `manager.discussion` | `{conversationID?, before?, limit?}` | `{revision, sessionID, clears, entries, before, total}`: as `goal.discussion`, newest first, with the manager and clear count the entries belong to (`sessionID` empty without a manager) |
| `manager.message` | `{conversationID?, text, requestID, attachments?}` | `sent` (a new turn) or `steered` (it was working); the entry's ID is the request ID. Duplicate detection checks every open manager discussion and the last 256 human entry IDs retained on Close, including after a restart or a change of default. `not_found` without a goal manager, `rejected` with the Mac's reason when it can't take messages. `attachments` needs feature `manager.attachments` |
| `manager.attachment` | `{conversationID?, path, offset?, length?}` | `{goalID: "", path, type, size, offset, data}`: part of a file the goal manager's discussion links, as `goal.attachment`. Feature `manager.attachments` |
| `manager.clear` | `{conversationID?, requestID}` | `cleared`: a new conversation and an empty discussion, as the Mac's Clear. The host keeps the old one in Past Sessions (#479), which the API doesn't carry. `rejected` with `clearBlocker`'s reason while it works; a repeat is a duplicate |

`manager.message`'s `attachments` (feature `manager.attachments`, #325) are images as on `goal.reply`: up to 20 PNGs, under 11 MB in all, with the same header checks; `text` may then be empty. The host stores them in the goal manager's own attachment folder, `<data>/discussion-attachments/goal-manager/assets/<UUID>/<UUID>.png` (it has no discussion archive; one namespace per message), and appends `![Image](assets/…)` links to the text, each in its own paragraph, as a paste on the Mac's page does. The manager gets the message with each file's absolute path, as below for the Mac. If the images or the message are refused before the message is recorded, the stored files are removed; a repeated request finds its entry first and stores nothing. `manager.attachment` reads them back for the phone: the host answers `not_found` unless the path is linked by an entry of the current discussion and passes `LedgerMarkdown.attachmentFile` inside that folder (no `..`, `%`, `\`, query, fragment or symbolic link). An older host, without the feature, ignores `attachments` and would post only the text, so the phone offers photos for the goal manager only when its host lists it; ymuxd lists it as the Mac app does. Clear keeps the files with the cleared conversation in Past Sessions (#479), but `manager.attachment` no longer serves them, because the current discussion doesn't link them.

New and Close run while connected. The host remembers the last 128 mutation request IDs for its lifetime, including in-flight interrupts. A repeated ID returns the same selection. Reusing the ID for a different operation fails with `request_conflict`.

A `ManagerState` includes an optional `description` (first message or renamed title), `sessionID`, `title`, `provider`, `model`, `phase` and `phaseTitle` (its `AgentPhase`), `running`, `clearBlocker` (why Clear can't run now, or null), `clears` (how many times its discussion was cleared) and `total` (its length). Entry kinds are `reply` (the user), `message` (the manager's answer) and `update` (its answer to a turn ymux started; `quotedAction` says what started it, for example "Goal “Ship it” changed").

`ManagerState.inboxCount` is an optional actionable inbox count (#349; absent on older hosts). It changes with new mail, acknowledgement and sender/goal retirement, and travels in `manager.changed`. `manager.message` prompts the manager to read waiting mail. Since #393 the host also starts a turn for that mail once the manager is idle and nobody is typing to it (`managerMailHold`); on ymuxd the Mac page's reply box isn't known, only its terminal's input. The current iPhone UI does not render this count.

Events, in the revision order of the others:

- `manager.changed` `{revision, conversationID, manager}`: the default state, whole, when it changed.
- `manager.discussion.cleared` `{revision, conversationID, sessionID, clears}`: the discussion started over (a clear, or another goal manager). A client drops its cached entries.
- `manager.discussion.appended` `{revision, conversationID, sessionID, clears, entries}`: new entries, oldest first (at most 50). An event for another `sessionID`/`clears` than the cache's replaces it.
- `manager.list.changed` `{revision, conversations}` gives the new ordered states when several conversations are open or the list shrinks back to one. Each state identifies its conversation by `sessionID`.
- `manager.conversation.cleared` and `manager.conversation.appended` carry the same fields as the discussion events for the other conversations. Separate event names let earlier clients ignore them while advancing the revision. The original events always describe the default, including a reset when the next oldest takes its place.

`HostClient` reads the state and newest page on every (re)connect and refresh (`loadManager`), pages back with `loadOlderManagerEntries`, keeps the list and selected discussion in its snapshot (`managers`, `manager`, `managerThread`) and queues `messageManager` and `clearManager` commands like the others. The phone sends Clear only while connected, so a queued clear never runs later by surprise.

## Quick chat (feature `quickChat.conversations`)

Quick chat uses the manager payload types under separate method names. Only show the tab or remote rows when the host advertises the feature. The `conversationID` here is the **open session ID** returned by `quickChat.list`. Every targeted method requires it. A stale target never redirects a message to another chat.

| Method | Input | Result |
| --- | --- | --- |
| `quickChat.list` | none | `ManagerList` in creation order. States include projectID, description, running, pendingRequests, clearBlocker, clears, total, lastEntryID and unseenAt when applicable. |
| `quickChat.new` | requestID, optional projectID | `ManagerResult` for the created or reused empty conversation |
| `quickChat.close` | requestID, conversationID | `ManagerResult` for a surviving conversation. Keeps at least one open. |
| `quickChat.edit` | conversationID, action (`rename` with name, `model` with ModelRef, or `seen`) | `CommandResult` |
| `quickChat.discussion` | conversationID, optional before and limit | `ManagerDiscussion`, newest first |
| `quickChat.message` | conversationID, requestID, text, optional attachments | `CommandResult` for a message or steer |
| `quickChat.clear` | conversationID, requestID | `CommandResult`. Saves history and keeps the row. |
| `quickChat.attachment` | conversationID, path, optional offset and length | `AttachmentChunk` for a file or app snapshot referenced in that discussion |

`quickChat.list.changed` gives the updated list. Clients retain their selected ID when present and reload the selected discussion when its last entry, count or clear generation changes. The phone queues text, photos and clears with their original target. The normal approval methods resolve the selected session's pending cards.

On protocol 2, each open quick chat in `workspace.get` and `workspace.changed` includes an optional `quickChatState` with the same summary as `quickChat.list`. The Mac caches those summaries in `snapshot.quickChats`. Older hosts omit the summary. The open workspace session's `quickChat` flag and ID suffice to display and message it on either version of the host, even before a discussion exists. Once present, the session's discussion fields include up to 20 entries, the chat name, history ID, clears and unread time.

`quickChat.history` accepts an operation (`list`, `search`, `read`, `attachment`, `problem`, `restore`, `delete`, `importEarlier`), an array of history IDs, and optional query or attachment fields. These IDs identify saved conversations independently of live sessions. History access checks the discussion kind. The host retains provider bindings and resumes the conversation itself.

## Restarting the Mac app (feature `host.restart`)

The phone restarts ymux on the Mac with one command (#289), for example to start a version an install just put in place: an install never relaunches a running app (docs/development.md), and the phone only reaches the running app. `YmuxProtocol/HostRestart.swift` has the types; the host side is `HostServiceRestart.swift`, and the app's restart `AppRestart` (YmuxApp) with `AppRelauncher` (YmuxMac).

| Method | Params | Result |
|---|---|---|
| `host.restartInfo` | none | `{running, installed?, agents: [RunningAgent], warning?, blocker?}` |
| `host.restart` | `{instanceID, requestID}` | `restarting`; `restarted` with `duplicate: true` when `instanceID` isn't this instance's |

- **What it tells.** `running` is the version this process runs, as About ymux says it ("0.195.0 (build 412)"). `installed` is the version in the app's bundle on disk when it differs: an install replaced it, and a restart starts it. Builds with the same version and build (development builds) add their commit. `agents` are what a restart interrupts, as `goal.runningAgents` lists them, with roles "Goal manager", "Lead of “…”", "Worker on “…”", "Side chat on “…”" or "Agent": every turn in progress except one only waiting for messages (`sessionsWorkingForQuit`, what the Mac's quit asks about) and every Claude Code or Antigravity background task, which ends with the app. `warning` says when Codex is disconnected while its agents have turns, as the Mac's quit does. `blocker` is why it can't restart now: already quitting or restarting, not an installed app (`swift run`), or the bundle missing mid-install.
- **What it does.** `host.restart` answers, then half a second later the app quits through its ordinary quit (`applicationShouldTerminate`) without any of the Mac's questions, since the phone asked: turns are interrupted as the Mac's quit button would (`QuitPlan`: Claude Code turns always, Codex turns while Codex is connected), the state is saved, terminals are released and the private Codex host stopped. At the end it starts a detached relauncher (`/bin/sh`, its own session, no inherited descriptors) that waits for the process to exit (at most 60 s: an app that never quits isn't opened later by surprise), then runs `open -g` on the bundle path the app was launched from, up to three times. An install keeps the running build under `replaced-bundles` and puts the new one at that path, so the new version starts. `open` passes the app's own `YMUX_*` settings (a `YMUX_DATA_DIR`, say) and `YMUX_RESTARTED_BY`, so the new process uses the same data and opens its window behind other windows instead of taking the Mac's focus. In a live check (ymux Dev, one working Codex lead) the old process had exited 0.7 s after the answer and the new one listened again 1.3 s after it.
- **Agents afterwards.** Their conversations are kept. A goal's lead whose turn the quit interrupted is picked up again once ymux is back (`recoverInterruptedGoalOwner`), and a lead hears that its workers' turns ended interrupted. Other agents wait for the next message.
- **Never twice.** The phone sends it only while connected and never queues or resends it (`HostClient.restartHost`). A request that still reaches a newer instance is answered `restarted` as a duplicate and does nothing, because its `instanceID` names the one that restarted.
- **Log.** `<data>/restart.log` (0600, kept under 256 KB) records the request, the end of the quit, the relauncher's steps and the new process's start.
- **Who has it.** Only the Mac app lists the feature (`HostService.restarter`). ymuxd doesn't: a server's service manager restarts it, and the Mac app restarts nothing remote. A host without it answers `host.restart` with `unknown_method` (older) or `rejected`. Nothing new listens: it is a method of the authenticated phone connection.

## Phone access

The ymux iPhone app (docs/ios.md) reaches a Mac host over Tailscale. It's off until the user turns on **Allow phone connections** in Settings → Phone (`PhoneAccess` and `PhoneListener` in YmuxPhone). While it's off there's no listener, no `HostService`, no path monitor and no timer. A build without phone access (#310; docs/development.md, "Builds without phone access") has no Phone tab and none of this code, and leaves the settings below as another build saved them.

### Transport

- **Framing.** A WebSocket (Network.framework) carries this protocol: one message per text frame, the same JSON as a line.
- **Plain `ws://`.** The connection runs inside the tailnet, and WireGuard already encrypts and authenticates peers. App Transport Security is off in the iPhone app (`NSAllowsArbitraryLoads`), so it can also connect by Tailscale IP when MagicDNS doesn't resolve. That was the owner's choice; see docs/ios.md.
- **Binding.** The host listens only on this Mac's Tailscale addresses, read from its interfaces: IPv4 in 100.64.0.0/10 and IPv6 in fd7a:115c:a1e0::/48. It uses one listener per address and never a wildcard address. Without Tailscale it says so and doesn't listen. It restarts when the addresses change.
- **Port.** Each app identity has its own default, so production ymux and ymux Dev can both have Phone on: 47815 for production, 47816 for Dev and 47817 for Preview. The pairing link carries the port. If the port is taken, Settings says so ("Port 47815 is already in use, probably by another ymux…") instead of listening on part of the addresses.

### Pairing and authentication

- **Token.** Pairing uses a 256-bit random token (base64url), stored in `<data>/phone-token` with mode 0600.
- **Pairing code.** Settings shows a QR code and a link:
  `ymux://pair?v=1&name=…&dns=<MagicDNS name>&ip=<Tailscale IPv4>&port=…&token=…&hostID=…`
  (`HostPairing`). The app tries the MagicDNS name, then the IP.
- **Reset.** "Reset pairing" writes a new token and closes every phone connection.
- **Handshake.** A connection's first frame must be `{"auth": <token>, "device": <name>}`, within 5 seconds. The host compares the token in constant time. If it matches, the host answers `{"auth":"ok","hostID":…}`. Otherwise it answers `{"auth":"denied"}` and closes the connection. Only then does host API traffic start.
- **Caller.** The caller is `HostCaller` human via `tailscale`, identity `phone`.
- **Limits.** Five failed handshakes from one address within 10 minutes ban that address for 10 minutes: its connections are closed at once. At most 4 connections may be waiting to authenticate and 8 may be connected.

### Client persistence

`HostClient.snapshot()` and `init(restoring:)` save and restore the cache and the unsent command queue. That lets an app open offline with what it last saw and still send what was written offline. Queued commands can be edited or removed until they start sending.

## Workspace (v2)

Version 2 is for a Mac client that shows a remote host's goals with its own pages (`RemoteHost`, docs/architecture.md, "Remote hosts"). Everything in version 1 stays, except that a v2 connection's events are the v2 stream below. The types are in `YmuxProtocol/HostWorkspace.swift`; `HostWorkspaceMapping` (YmuxCore) makes them from the host's model and the client's `WorkspaceView` from them.

| Method | Params | Result |
|---|---|---|
| `workspace.get` | none | `Workspace`: `{revision, host, settings, goals, sessions, goalOrder, pinnedSessions, projects, projectIcons, attention, models}` |
| `attention.answer` | `{attentionID, response, requestID}` | `answered`, or `gone` when the request was already answered or withdrawn |
| `goal.setStarred` | `{goalID, starred, requestID}` | `updated`. Sets the host's `Goal.starred`; a Mac with sidebar groups (#373) doesn't send it and reads stars only once, to make its Starred group |
| `settings.setFreshLeadThreshold` | `{threshold}` | `updated` (`duplicate` when unchanged). Feature `goal.freshLeadThreshold`. The Mac sends its default on connect and when it changes. The host saves it for new background goals, including later scheduled runs. Range 100,000–2,000,000 tokens, initially 200,000. |
| `settings.setModels` | `ModelSettings` `{disabled: [ModelRef], defaultModel: ModelRef?}` | `updated` (`duplicate` when unchanged). Feature `modelSettings` (#273) |

A v1 connection that calls them gets `unknown_method`. `goal.setStatus` is version 1's (feature `goal.setStatus`, above), so both versions have it with the same parameters and outcome; `requestID` is a UUID.

- **Goals** (`WorkspaceGoal`) carry what the Mac's pages show: title, detail, status, parent, projects, human actions, checks (with a pull request watch's URL), artifacts, work state, owner and its model, starred and the unseen markers, completion evidence, review state, the discussion's size (`discussionTotal`) and its newest 20 entries (`recentEntries`, oldest first, enough for the sidebar and notifications). Whole discussions come from `goal.discussion`; a v2 client fetches every page of a goal it shows.
- **Sessions** (`WorkspaceSession`): identity, title, provider and model, role and goal links, parent, folder, activity, the running turn, last outcome, archived, canvas position, and with feature `goal.freshLead` the conversation's context in tokens (`contextTokens`, nil until measured) and why ymux replaced a lead (`replacedReason`, #314). Not their streaming output.
- **Attention** (`WorkspaceAttention`): an agent's open request, with its `params` as the host received them (an approval's command, a question's options), so the client can show it. The host's wire ID stays on the host; `attention.answer` names the request by `id`. Its `response` is the agent's own (the Mac's card builds it), `{"decision": <option ID>}` for an option of a `PendingApproval`, or `{"answers": {<question ID>: {"answers": [...]}}}` for questions. A question that Codex doesn't wait for has the method `codex/askedQuestions`; it takes answers to all its open questions at once, or `{"decision": "dismiss"}`.
- **Goal evidence freshness**: `WorkspaceGoal.completionEvidenceAt` and `lastUserFeedbackAt` are optional timestamps used by the Mac to show a missing next step after the user hands work back to the lead. The host still sends the earlier evidence text.
- **Host status** (`HostStatus`): the Codex service's connection text and detail, whether Codex is connected and Claude installed, draining, busy, restoring and waiting sessions, terminal start problems and background tasks, restoration status. The existing `claudeBackgroundTasks` map also carries Antigravity tasks by session ID. The CLI reports a count, so each entry uses a generic task name. `claudeStartingTurns` (optional, #378) lists sessions whose Claude Code is about to start a turn by itself; a client counts them as at work, as it does background tasks.
- **Settings** (`WorkspaceSettings`): only host behavior: the home project, the quick chat project, the default model. Appearance is each client's.
- **Models**: the choices new work can use now, as `models.list`.

The model choices and default are the Mac's Settings → Models (#273). A Mac client sends them with `settings.setModels` each time it connects and whenever they change (`RemoteHosts`, debounced). `disabled` holds the choices of the Mac's catalog it turned off; a choice the host's catalog has and the Mac's doesn't (a different CLI version) stays on, since the user never saw it. `defaultModel` is the Mac's chosen default, or null for the provider's own; the host uses it for work without a model choice when it can run it, else its own default. The host saves them (`Settings.clientModels`, so they hold across a restart) and they apply to everything that starts work there: `models.list` and `workspace.changed`'s models and default, the Mac's New Goal, and the host's own leads' `ymux_list_models` and workers. Running agents keep their models. With several Macs on one host, the last one to connect or change its settings wins. A host without the feature keeps its own catalog and default; the Mac then sends nothing.

`subscribe` on a v2 connection returns `{revision}` of the v2 stream, which has its own revision sequence, so a phone and a Mac on one host never see each other's events as gaps. Its events:

- `workspace.changed` (`WorkspaceChanged`): goals and sessions that changed since the last batch, whole, and the IDs of removed ones; the host status, settings, order, pins, projects, icons, attention and models whole when they changed, else absent.
- `goal.discussion.appended` and `goal.discussion.changed`, as in version 1 but for every goal.

A workspace goal can include `checkRetryFailure` for a scheduled check turn that failed. Each check can include `consecutiveAskFailures` and `lastAskFailureAt` for its current backoff. These fields are optional. A client reading an older host treats an absent failure streak as zero, and an older client can ignore these fields. Reconciliation and retry timing run on the goal's host.

The host compares the stored goals (an equality check for an unchanged one) and the session DTOs with the last batch's, at most every `batchInterval`. With no v2 subscriber it observes nothing. The client follows "What the client does" with `workspace.get` instead of `goals.list`.

## Terminals (v2)

An agent's terminal on a headless host (`ymuxd`) runs on a pseudo-terminal there: Claude Code's process is the agent, and for a Codex session the host starts Codex's TUI as a client of its own Codex (`PTYTerminalBackend.launchCodexTerminal`), stopped `codexTerminalGrace` (30 s) after its last viewer leaves. A v2 client attaches to it with these methods (feature `terminals`; a host whose terminals are Ghostty surfaces, the Mac, doesn't list it and answers `rejected`). The types are in `YmuxProtocol/HostTerminal.swift`; the host side is `HostTerminals`.

| Method | Params | Result |
|---|---|---|
| `terminal.attach` | `{sessionID, columns, rows}` (2–1000 each) | `{terminalID, sessionID, prelude, recentText}`; starts the program if it isn't running |
| `terminal.input` | `{terminalID, data}` (base64, up to 256 KB a request) | `{terminalID}` |
| `terminal.resize` | `{terminalID, columns, rows}` | `{terminalID}` |
| `terminal.detach` | `{terminalID}` | `{terminalID}`; the program keeps running |

- **Attaching** gives `prelude`, the escape sequences that put a fresh terminal into the program's modes (`TerminalStream.modePrelude`: alternate screen, cursor keys, mouse, bracketed paste, focus events, keypad, the kitty keyboard flags), to write before any output. Output isn't replayed. After the response the host sizes the terminal to the client's columns and rows, so the program redraws. A program redraws only when its size changes, so a terminal already that size is made one row shorter first and restored 50 ms later. Several clients may view one terminal; the last resize wins.
- **Events** `terminal.output` `{terminalID, seq, data}` and `terminal.ended` `{terminalID, status, reason}` (`exited` with the exit status, 128 + signal; nothing follows) are outside the workspace's revision order. `seq` starts at 1 for each attachment. The host batches what the program writes for 4 ms, at most 64 KB an event, off its main actor (the process's queue, then the attachment's), and holds output until the attach response is queued, so the response comes first.
- **Input** and resizes are handled on the connection's reader, not behind other requests and not on the host's main actor. Only the connection that attached can type into an attachment; another gets `not_found`. The Mac sends them without waiting for the answers (`TerminalWriter`), in order.
- A closed connection detaches all its attachments.

The Mac shows a remote terminal in its usual Ghostty surface, whose program is `nc -U` on a private Unix socket (`RemoteTerminalBridge`, a 0700 folder, removed once `nc` connects) with the terminal in raw mode: output goes from the `HostClient` actor to the socket, keys come back from it, and nothing passes through the main thread (docs/architecture.md, "Remote terminals").

### Terminal appearance (v2)

`terminal.setAppearance` `{background: "rrggbb"}` returns `CommandResult` (`outcome: "updated"`, `duplicate` when the background already matches). Feature `terminal.appearance` (#337), listed only by hosts with `PTYTerminalBackend`. The background must be exactly six hexadecimal RGB digits without `#`; invalid values get `bad_request`. This is naturally idempotent by value and has no request ID or offline command queue.

The Mac sends its resolved theme's terminal background immediately after `hello` (only if supported), before subscribing, fetching the workspace and sending queued commands, and whenever that background changes. A theme changed during the connection handshake is sent again before the Mac announces the connection. The setting is host-wide, in memory: the last Mac to connect or change its theme wins, and disconnecting leaves its choice in effect. After ymuxd restarts it waits for a supporting Mac to connect again; no client appearance is stored in the workspace or in global Claude configuration.

For Claude PTYs the host answers OSC 11 background queries, the color-scheme query (`CSI ? 996 n`) and mode 2031 support queries. It also answers DA1 (`CSI c` / `CSI 0 c`) with a minimal VT100 attributes response (`CSI ? 1 ; 2 c`): Claude uses DA1 to complete its query queue's flush, so the color reply alone is insufficient without a viewer. It sends `CSI ? 997 ; 1 n` (dark) or `… ; 2 n` (light) on changes to Claude processes, even without a terminal attachment or a successful initial mode probe; Claude's `auto` theme then queries the new background and repaints. Connecting also notifies an already-running Claude that probed before a Mac was connected. New Claude processes receive `COLORFGBG` (`15;0` dark, `0;15` light) as a startup fallback and get the same query responses from the start. These color queries and mode 2031 subscriptions are consumed on the host, so attached viewers cannot race to answer them with different colors; a pre-existing viewer's subscription is disabled on first synchronization. Other terminal bytes pass through as before. The host does not send `/theme`, restart agents or change Claude's selected theme: choose **Auto (match terminal)** in Claude to follow terminal appearance. Codex PTYs keep their existing color detection and restart behavior.

A newer Mac sends no appearance method to an older ymuxd without the feature, keeping the previous terminal behavior. An older Mac never supplies appearance to a newer ymuxd, which then leaves the PTYs' queries, modes and launch environment unchanged (unless another supporting Mac has supplied a background). Both combinations stay connected. The phone sends no appearance setting.

## Files of remote goals

`goal.attachment` (above) also reads a goal's file artifacts: `{goalID, path, artifact, offset?, length?}` with `artifact` the artifact's `url` (feature `artifactFiles`). The host answers `not_found` unless the goal lists that artifact, it's a `file:` URL whose standardized absolute path is a regular file, and no symbolic link is anywhere in the path; `path` is ignored for the check. The Mac opens a read-only copy in its mirror folder. Discussion files and images and imported reply attachments use `goal.attachment` and `attachments` as the phone does; see docs/architecture.md, "Remote hosts".

### Interactive app artifacts (feature `artifacts.apps`, v1 and v2)

Both `goal.get` and `workspace.get` carry optional `detail`, `worktree`, `appSource` and `appSnapshot` on artifacts. An app has an opaque `ymux-app:…` URL for its stable ID. Only its owning host reads the absolute source. Clients fetch its goal-relative snapshot via `goal.attachment` with `{goalID, path}`. A live artifact authorizes its exact snapshot within that goal, including while finished. An Undo token grants no read access.

An app artifact uses `AppRef` `{goalID, surface:"goal", entryID:"", index:0, artifactID}`. Require both `apps` and `artifacts.apps` before using it. A discussion and artifact sharing a snapshot read and write the same state. Reload replaces that snapshot for every live reference and emits goal changes. An artifact reload returns `{revision, snapshot}`. A discussion reload still returns its entry. An artifact Send is a confirmed `goal.reply`.

## Editing artifacts (v2)

`artifacts.edit` ([#374](https://github.com/yixunx/ymux/issues/374)) advertises the methods below. Both `WorkspaceArtifact` and protocol 1's `goal.get` artifacts carry optional `pinnedAt`. An older host omits the field and the feature. An older client ignores the date.

| Method | Params | Result |
|---|---|---|
| `goal.editAppArtifact` | `{goalID, artifactID, expectedRevision, finished?, title?, detail?}`. With `artifacts.apps`, send either `finished` or both `title` and `detail` for an existing app | `{goalRevision}` |
| `goal.pinArtifact` | `{goalID, artifactID, pinned, expectedRevision}` | `{goalRevision}` |
| `goal.removeArtifact` | `{goalID, artifactID, expectedRevision}` | `{goalRevision, undoToken}` |
| `goal.undoArtifactRemoval` | `{goalID, token}` | `{goalRevision}` |

`artifactID` is the artifact's saved URL, including the file URL of a worktree. Pinning and removing require the revision of the goal the client is showing. Pinning an already pinned artifact keeps the first pin date. Remove affects the goal's list only and leaves any file or worktree intact. Undo uses the host's short-lived token (30 seconds), restores the saved entry near its original neighbors even after other changes, and refuses to overwrite an entry already re-added at the same URL. The Mac offers Undo for eight seconds. Changes arrive in `workspace.changed`. The Mac disables these actions and asks to update ymuxd if the feature is absent.

## Review (v2)

Guided review of a host's checkouts (feature `review`; `YmuxProtocol/HostReview.swift`, YmuxCore's `HostServiceReview` and `RemoteHostReview`). The lead's review tools (`ymux_review_diff`, `ymux_save_review_guide`, …) run on the host, against its checkouts and its git; the Mac's review pages read and act through these methods. They are version 2 only, and a client offers review only when `hello` lists `review`: a host from before it (0.186) sends no guides, so the Mac shows no Review tab for its goals, and the page says to update ymuxd if it's asked to read one.

Editing working files from a guided review (#358) is local to the Mac's own checkout. On a remote review, the edit controls are disabled with the host's name. The `review.edit` method edits comment text.

**Guide order (#392).** The optional `WorkspaceGoal.reviewGuideOrder` lists guide IDs in presentation order. Use the listed IDs that exist, then append the remaining guides in `reviewGuides` array order. Older hosts omit the field and older clients ignore it. The lead can call `ymux_reorder_reviews` on the host that owns the goal. Mac clients can also use `review.reorder` when the host advertises that feature (#447). Both paths persist the same order, which propagates through the workspace stream.

**Guide deletion (#456).** The goal's owner calls `ymux_delete_reviews` on the owning host. Deleted guides disappear from `WorkspaceGoal.reviewGuides` and its order. Deleting the shown guide also clears `shownReviewGuideID`. The workspace sends these changes through its normal stream. `ymux_read_goal` returns each review's ISO-8601 `updated_at` and its `pull_request` when saved on the guide or a PR description version.

With feature `review.presence`, a Mac sends v2 `review.presence` with `{sequence, viewing, drafts}`. The arrays replace that connection's open review IDs and IDs with unsent composer text. The host accepts newer sequence numbers and forgets the report when the connection closes. With feature `review.availability`, `review.availability` takes `{guideID}` and returns `{available: Bool}` on v1 or v2, so iPhone discussion links can point the reader to their Mac or say the review is gone.

**Guides.** `WorkspaceGoal.reviewGuides` holds a goal's guides (done and hidden ones too, for "Bring Back a Review" and the Reviews tab; each with its own `unseenAt` since feature `review.sidebar`, #309, the lead's `title` and the reviewer's `userTitle` since `review.names`, #320, the repository's name `repository` since #326 (no feature: a client names a guide without it by its description alone), and `hiddenAt` since `review.hide`, #323), each the JSON of a `ReviewGuide` exactly as the host stores it in the goal's row (plain `JSONEncoder`: dates are seconds since 2001-01-01), and `shownReviewGuideID` the one its tab shows. Both are absent for a goal without guides. They are opaque to `YmuxProtocol` (`JSONValue`), so a field a guide gains reaches a client without a protocol change, and a client decodes what its version knows (a guide it can't read is left out). They change with `workspace.changed` like the rest of a goal, so a goal with guides re-sends them whole whenever it changes (a guide is about 11–15 KB; a goal already re-sends its 20 newest entries). Both sides cache the conversion per guide, so an unchanged guide costs an equality check.

| Method | Params | Result |
|---|---|---|
| `review.source` | `ReviewSourceQuery` `{goalID, guideID, version?, load, commits, workingTree?}` | `ReviewSource` `{guideID, version, isLatest, worktree, head, branch?, checkoutHead?, commitsSince?, rewritten, uncommittedSince, files, contents, uncommitted?, uncommittedContents, error?, notes, commits, uncommittedPending?}` |
| `review.pullRequest` | `ReviewPullRequestQuery` `{goalID, guideID}` (feature `review.pullRequest`) | `ReviewPullRequest` `{url, number}` or `null` |
| `review.media` | `{goalID, name, offset?, length?}` | `AttachmentChunk` with `path` = `name` |
| `review.comment` | `{goalID, guideID, version, stepID?, anchor?, context?, text, keep?, requestID}` | `posted`, or `kept` with `keep`; `entryID` is the comment's ID. An anchor with `side: "text"` (#417) is on lines of a content step's text: `file` is empty and `stepID` names the step. A host before #417 doesn't check such an anchor and treats it as a file's lines |
| `review.reply` | `{goalID, guideID, commentID, text, requestID}` | `replied`; `entryID` is the reply's ID |
| `review.sendKept` | `{goalID, guideID, commentID, requestID}` | `sent` |
| `review.requestUpdate` | `{goalID, guideID, detail, requestID}` | `requested` |
| `review.set` | `{goalID, guideID, change, commentID?, stepID?, on?, fingerprint?, name?, requestID}` | `updated` |
| `review.reorder` | `{goalID, guideIDs, expectedOrder, requestID}` | `reordered` |
| `review.edit` | `{goalID, guideID, commentID, text, requestID}` (feature `review.edit`) | `edited`; `entryID` is the comment's ID |
| `review.proofread` | `{goalID, guideID, commentIDs, requestID}` (feature `review.post`) | `requested`; `duplicate` while the lead hasn't answered any comment named (all awaiting posting for an empty list) |

- **`review.source`** runs the git part of the Mac's own load (`ReviewSource.read`) on the host, off its main actor: the diff from the version's base to the head shown, as files with their `-U0` hunks (`ReviewFile`, `ReviewHunk`; flags only when true); each file's lines at that head (`contents`, path → lines); for the latest version, the uncommitted changes and their working-folder lines; the reply commits named in `commits` that a reply in the guide points to (`ReviewCommitDiff`, files or `error`); and `notes`, the problems that leave part of the page incomplete. The client numbers the units again (`ReviewDiff.number`, as for a diff it read itself) and highlights the code itself (highlighting needs JavaScriptCore). `error` means the diff couldn't be read; the page shows it. The host reads at most 8 MB of file contents (`ReviewSource.contentBudget`; the Mac reads 32 MB from its own disk). A response is bounded at about 24 MB of text (`ReviewSource.maximumBytes`, well under a line's 64 MB): past it the contents are left out with a note, and a diff still larger is an `error` that says so. The client gives the response that long to arrive (`HostClient.reviewSource`, `expecting:`). While git runs, the connection's later requests wait; events don't. With `workingTree: false` (feature `review.source.workingTree`, #291) the host leaves out the working-tree scan for uncommitted changes, which in a large checkout takes seconds (git stats every tracked file and walks for untracked ones): for the latest version the answer has `uncommittedPending: true` and no `uncommitted` or `uncommittedSince` yet. The Mac sends that read first, shows its commit side if the whole read that follows takes more than 150 ms, and shows the commit side with a note if the whole read fails. An older host ignores the field and reads everything, so the Mac sends it only when `hello` lists the feature.
- **`review.pullRequest`** infers the link to the PR for the guide's own checkout with `GitWorktree.pullRequest(forCheckout:)` (#377). The host takes the checkout path from the stored guide and returns `not_found` if the guide doesn't belong to the specified goal. It uses the host's Git credentials and limits the whole off-main-actor lookup to six seconds, with a short grace to stop Git and its helpers. A completed lookup with no match returns `null`; when no eligible remote answers or the deadline expires it returns `rejected`. The Mac keeps the last known link on error. The result is for display only and does not change the guide's `pullRequest`. The Mac skips the request when `hello` omits the feature.
- **`review.media`** reads a picture or video a guide's step shows, in 1 MB chunks like `goal.attachment`. `name` is the stored file's name (`<sha256>.<png|jpg|gif|svg|mp4>`, `ReviewMedia.isName`); the host answers `not_found` unless a step of one of this goal's guides references `ymux-media:<name>` and the name is a regular file, not a symbolic link, directly in the goal's own media folder. The Mac checks the bytes against the name's SHA-256 and keeps them in a folder of its own, so each picture is fetched once.
- **Commands** take the same paths as the host's own Review tab (`postReviewComment`, `replyToReviewComment`, `sendKeptReviewComment`, `requestReviewGuideUpdate`, `setReviewCommentResolved`, …), with their checks: a refusal is `rejected` with the coordinator's message, and the host steers a running lead or starts an idle one as it does for local review feedback (#369). A command result confirms that the host saved the review action. A comment's and a reply's ID is the `requestID`, saved with it, so a repeated request answers `duplicate` after a lost response, a reconnect or a restart; using it for something else is `request_conflict`. `review.sendKept` is `duplicate` once the comment isn't kept any more, and `review.requestUpdate` while an earlier request waits for the lead's next version (the page offers no second one meanwhile).
- **`review.edit`** (feature `review.edit`, #285) sets the text of a comment waiting to be posted through `editReviewComment`: the reviewer's own kept comment, or their wording for an adopted agent comment. It's by value: `duplicate` when the comment already has that text to post. Anything else (sent to the lead, posted, not adopted) is `rejected`. A host without the feature doesn't list it, and the Mac then says to update ymuxd instead of sending it.
- **`review.postPlan`** and **`review.post`** (feature `review.post`, #452) are direct calls, not queued commands. `review.postPlan` `{goalID, guideID}` reads the guide's pull request with the host's `gh` login and returns a `ReviewPostPlan` (HostReviewPost.swift): `pullRequest`, `label`, `commit` (the PR's head), `login`, `items` (each `commentID`, `text`, `location`, and for a line comment `path`, `side` RIGHT or LEFT, `startLine`, `line`; else `note` saying why it goes in the body), `body`, `marker` and `warnings`. Nothing is posted. `review.post` `{goalID, plan}` makes the plan again and answers `rejected` unless it is the same, then posts it as one GitHub review and marks its comments posted: `{posted, url, found}`, `found` when the marker shows an earlier try already posted it. GitHub's refusals and a missing `gh` login come back as `rejected` with the reason; the client gives `review.post` 180 seconds, and after a timeout says posting again is safe. `review.proofread` asks the lead to proofread comments to post (`proofreadAt` on each). A host without the feature doesn't list it, and the Mac disables Proofread and Post… for its reviews with the reason.
- **`review.reorder`** compares `expectedOrder` with the goal's current presentation order, then saves `guideIDs` on the owning host. Both arrays must contain every current guide ID exactly once, including hidden and done guides. A changed order or membership returns `rejected` without a write. A Mac refreshes after a refusal and shows the current order. It enables dragging on connected hosts that advertise `review.reorder`. A request whose expected order still matches and whose desired order is already saved succeeds with `duplicate: true`.
- **`review.set`** sets the reviewer's own state, so it's idempotent by value (`duplicate` when nothing changed): `resolved` and `adopted` (`commentID`, `on`), `dismissed` (`commentID`), `deleted` (`commentID`; feature `review.edit`, #286: the reviewer's own comment kept to post, `duplicate` once it's gone, `rejected` for anything sent to the lead, posted or the agent's), `viewed` (`stepID`, "summary" for the summary; `fingerprint`, none for not viewed), `removed` (`on`: the review is done; with feature `review.sidebar`, #309, a goal's last review can be done too, which an older host refuses), `shown` (the guide a pre-#309 Mac's Review tab shows), and `repliesSeen`: with a `guideID` (feature `review.sidebar`), that review's unseen replies and version; with an empty one, all of the goal's. An older host ignores the guide and clears the goal's. `renamed` (`name`; feature `review.names`, #320) sets the reviewer's own name for the review (`ReviewGuide.userTitle`), which the Mac shows instead of the lead's `title`; the host trims it to one line of at most 120 characters, and none, an empty one or the automatic name itself resets it, so it's `duplicate` when the kept name wouldn't change. A host without the feature answers `renamed` with `bad_request`, so the Mac disables Rename for its reviews and says to update it instead of sending it. `hidden` (`on`; feature `review.hide`, #323) hides the review from the sidebar (`ReviewGuide.hiddenAt`) or shows it again; unlike `removed`, a new version or an agent reply leaves it hidden, and its unseen mark doesn't count toward the goal's `unseenReplyAt`. A host without the feature answers `hidden` with `bad_request`, so the Mac disables Hide for its reviews with the reason and sends nothing; a Mac before #323 ignores `hiddenAt` and lists a hidden review under its goal.

## Moving goals (v2)

A goal tree moves between the Mac and a remote host as one handover (feature `goal.move`, #307): the protocol, the state machine on both sides, what moves and how a crash at any step is recovered are in docs/goal-handover.md. `YmuxProtocol/HostMove.swift` has the types, `HostClientMove.swift` the client's calls, `HostServiceMove.swift` the host's side.

- **Who has it.** Only ymuxd lists the feature (`HostService.acceptsMoves`). The Mac app never takes a goal over the network: a remote host can't push one into it, and a phone has nothing to call. A host without it answers `move.*` with `unknown_method` (older) or `rejected`; the Mac checks `hello` before it freezes anything.
- **Who drives.** The Mac, as source or target: each method is idempotent by `moveID`, and `move.status` returns the remote's record (`MoveStatus`), so the Mac's `GoalMover` resumes from both records after a crash or a lost connection.
- **The package** is files (`MoveFile`: path, size, SHA-256), sent with `move.write` or fetched with `move.read` in 4 MB chunks (`MoveChunk.maximumLength`); `manifest.json` is one of them, and its SHA-256 is the move's `digest`, which `move.commit` must name. `move.import` starts the import and returns; `move.status` says when it's `imported` or why it failed.
- **The mark.** `WorkspaceGoal.move` (`MoveMark`: `leaving`, `arriving` or `moved`, the other host's name, since when, and while leaving what it waits for) is on every goal of a moving tree; a goal marked `moved` is the done stub a move leaves behind.

## Local tasks (v2)

A lead on a remote host asks the Mac to do one step with a local agent (feature `goal.localTasks`, #313); the user approves it on the Mac. The design, the records on both sides and the trust rules are in docs/local-tasks.md. `YmuxProtocol/HostLocalTask.swift` has the types, `HostClientLocalTask.swift` the client's calls, `HostServiceLocalTask.swift` the host's side.

| Method | Params | Result |
|---|---|---|
| `localTask.list` | none | `{tasks: [LocalTask]}`: open requests, and those finished in the last 14 days |
| `localTask.claim` | `{taskID, hostID, hostName, localGoalID}` | `LocalTaskResult` `{outcome, task}`: `claimed`, `duplicate` or `closed` |
| `localTask.complete` | `{taskID, hostID, hostName, by, result, evidence?, localGoalID?}` | `completed`, `duplicate` or `closed` |
| `localTask.decline` | `{taskID, hostID, hostName, reason}` | `declined`, `duplicate` or `closed` |
| `localTask.cancel` | `{taskID, hostID, hostName, reason}` | `cancelled`, `duplicate` or `closed` |

- **Who has it.** Only ymuxd lists the feature (`Coordinator.offersLocalTasks`), and only there do leads get `ymux_request_local_task` and `ymux_cancel_local_task` (tool revision 7, #333). A host without it answers `localTask.*` with `unknown_method` (older) or `rejected`; the Mac checks `hello` before it calls one.
- **Who drives.** The Mac, after the user's click in its own UI: the Mac's host API has no method that approves a request, so neither the phone nor a remote host can start one. Every method is idempotent by `taskID`: a repeat answers `duplicate` and does nothing again, `closed` means the request had already ended otherwise, `request_conflict` that another Mac (or another local goal) has it, `not_found` that there's no such request.
- **The request** (`LocalTask`): `id`, `goalID`, `sessionID` and `requester` (the lead that asked), `title`, `brief`, `why`, optional `project` and `model` (a `ModelRef`), `state` (`pending`, `claimed`, `done`, `declined`, `cancelled`), the claiming Mac (`claimedBy`, `claimedByName`), `localGoalID`, `claimedAt`, and once finished `by` (`agent` or `user` for results; `lead` for withdrawal), `result` (or the reason), `evidence`, `finishedAt`. Its text is written by a remote agent: a client shows it as untrusted text.
- **The goal.** `WorkspaceGoal.localTasks` carries the goal's requests, open and recently finished, so they change with `workspace.changed` like the rest of the goal. A pending request makes the goal need the user; a claimed one makes it wait.
- **Lead withdrawal.** `ymux_cancel_local_task(task_id, reason?)` is an agent tool on ymuxd, not a new `localTask.*` host method. Only the current lead of the request's goal can use it. Open requests become the existing `cancelled` state (`by: "lead"`); repeats return `duplicate`, other final records return `closed`. The Mac stops a claimed local goal and its agents on receiving the workspace update, and late results are closed without delivery. Older Macs already understand `cancelled` and do the same; older ymuxd/Codex tool catalogs offer no withdrawal tool.
- **The outcome** of `complete`, `decline` and `cancel` reaches the lead's inbox as agent evidence from `host:<hostID>`, with a goal review that wakes it.

## A goal's agents and typing into one (feature `session.prompt`, #396)

The phone's goal page lists the goal's agents and can send one of them a prompt that arrives exactly as typed, as if the user had typed it at the agent's terminal on the Mac. `YmuxProtocol/HostSessionPrompt.swift` has the types, `HostServiceSessionPrompt.swift` the host side and `SessionPrompts.swift` the Coordinator's.

- **Agents.** With the feature, each open goal's `GoalSummary` carries `agents`: `[AgentStatus]`, the goal's lead and workers and its subgoals' (`goalCanvasSessions`, without archived or history-only sessions; not the goal manager, a quick chat or a side chat). Each has `id`, `title`, `role` (Mark as Done's words: "Lead", "Worker", "Worker of <subgoal>"), `isLead`, `provider`, `model`, `phase`/`phaseTitle` (the `AgentPhase`; "Hibernated" for a hibernated one), `detail` (the request it waits for, or its background tasks), `hibernated` and `promptBlocker`: why it can't be sent a prompt now (an older plugin, Codex not connected, a goal on its way to another host, a model change), nil when it can. A summary changes whenever one of these does, so `goals.changed` keeps the page current. Being at work isn't a blocker. An older phone ignores the field; an older Mac sends none and the phone shows no Agents row.
- **`session.prompt`** `{goalID, sessionID, text, requestID}` → `CommandResult` with `outcome` `started` (an idle agent's turn started with the text), `queued` (Claude Code holds it for the turn after the running one, as it holds what's typed during a turn) or `steered` (Codex's `turn/steer`, pi's `deliverAs: 'steer'`: what Return does in their terminals during a turn). `not_found` for a session that isn't one of the goal's; `rejected` with the reason (empty or over 32000 characters, `promptBlocker`, Claude Code's own refusal, for example of a text starting with `/`, even after spaces). The phone sends it only while connected and never queues it. The host remembers the last 200 request IDs in memory: a repeat answers the original result with `duplicate: true` and types nothing; a repeat of one that was refused tries again.
- **Exactly the text.** Nothing of ymux's goes with it: no "The user submitted through ymux" line, no `<ymux-application-context>`, no per-turn policy or `additionalContext`, no tags. Claude: the plugin's `verbatim` operation submits `{text, asUser: true}`, so Claude Code doesn't frame it as "The ymux plugin sent a message"; only this operation uses `asUser`. pi: `sendUserMessage(text)`. Codex: `turn/start` or `turn/steer` with only `threadId` (and `expectedTurnId`) and the text as input. Claude Code still adds its own `<system-reminder>` blocks beside the text, and the user's other plugins and hooks see it as they see any prompt.
- **Not one of ymux's messages.** It doesn't go through `send`: no receipt, no `inFlight`, no #391 settling, no retry, no discussion entry. ymux sees the turn as one the user started in the terminal: the agent's intent becomes the text and a wait for messages ends. What ymux holds back for the agent (its context, its policy, a handoff) stays held and goes with ymux's next message or the user's next typed prompt. While a phone prompt waits for its turn, the plugin answers ymux's own prompts "busy", as for any turn about to start.
- **Hibernated agents** (#390) are resumed first, as a key typed at their terminal resumes them, and then get the text.
- **Older plugins.** A Claude Code or pi agent started before this version has a plugin that would add ymux's text. Its `ready` features lack `verbatim`, so the host refuses and says to restart the agent on the Mac (Restart lead, Agent ▸ Restart) or restart ymux.
- **Not supported:** the goal manager, quick chats, side chats and standalone sessions; remote hosts' goals (the phone sees only the Mac's own goals); attachments.

## An agent's conversation (feature `session.timeline`)

The phone shows the conversation when `AgentStatus.panel` is true. This includes every Antigravity agent and any Claude Code, Codex or Pi agent using Chat UI. `YmuxProtocol/AgentFeed.swift` has the types and `HostFeedLog.swift` what changed since when.

- **`session.timeline`** `{goalID, sessionID, stream?, after?, wait?}` → `SessionFeedSnapshot` with the last 80 items, `first` (the oldest of them) and `earlier` (how many older ones it leaves out). Long texts, outputs and diffs are cut (`AgentFeedItem.compacted()`); the Mac has them whole. `not_found` for a session that isn't one of the goal's, `rejected` for an agent in its terminal.
- **Only what changed.** A client that has a snapshot passes its `stream` and `revision` (as `after`). The answer then has `base` = that revision and only the items that are new or different; `SessionFeedSnapshot.items(changing:)` puts them in and drops those before `first`. An answer without `base` is the whole window: the feed started over, or the host did.
- **Following it.** With `wait: true` the answer comes once something changed, or after 25 seconds with nothing new, and the client asks again. The host runs a waiting request beside the connection's others, so it holds none of them up; a new one replaces it. There's no event for it, so a phone that shows no conversation gets none.
- **Writing to it** is `session.prompt`. What it asks is in `pendingApprovals` and `pendingRequests`, as for any agent.

## A request's fixed answers (feature `goal.actionChoices`, #400)

A lead can give a request a few fixed answers (`ymux_update_goal`'s `action_choices`: by index in the call's `human_actions`, 2–6 one-line options of at most 120 characters, `multiple` for several). A choice that doesn't fit is dropped and listed in the result's `action_choices_dropped`; the update is still saved. The host stores them by the request's text (`Goal.humanActionChoices`), so a request that's answered, completed or reworded by the lead loses its own, and one the user rewrites keeps them. `YmuxProtocol/ActionChoices.swift` has the type and the reply rules.

- **Fields.** `GoalSummary.actionChoices` and `WorkspaceGoal.actionChoices`: `{request text: {options, multiple?}}` for open requests only. Discussion entries carry `actionChoices` for the `actions` they asked, as they were asked. All optional: an older host sends none, and an older client ignores them and shows the request's text, as before.
- **Answering.** A tap immediately sends an ordinary `goal.replyToAction` whose `text` is exactly the option. With `multiple: true`, **Send** immediately replies with the selected options as a Markdown list in their original order. The lead gets the same `Human action reply` as for typed text. The Mac sends it through `answerHumanAction`, which preserves the reply box's draft.
- **What a reply chose** (`ActionChoices.chosen(by:)`). The Mac's discussion highlights the option or list of options named in the first paragraph of the reply.
- **Leads.** Claude, Codex and pi leads share `ymux_update_goal`'s schema. A Codex thread keeps the tools it started with, so one from before (tool revision below 9) has no `action_choices` and its instructions don't mention it. The lead's instructions have one sentence about when to use it; the parameter's description has the rest (#394).

## Allowing a denied call (v2)

Feature `goal.deniedCalls` (#477, docs/architecture.md, "Allowing a denied call"). Only `ymuxd` offers it. The Mac app's own host API doesn't list it and answers `unknown_method`, and it isn't on version 1, so the phone sees the request's text alone.

| Method | Params | Result |
|---|---|---|
| `goal.allowDeniedCall` | `{goalID, callID, attempt, similar, text}` | `{outcome: "allowed", duplicate, goalID}`, as soon as sending is under way |

- Workspace goals carry `deniedCallLinks`: the request's text → `{id, delivery?, problem?, attempts?}`. `id` is a denied call's; `delivery` is `waiting`, `sending`, `failed` or `unconfirmed`, and is missing until the user allows it. A client takes a state it doesn't know as `unconfirmed`. Once the agent has the message, the request and its link are gone and the discussion has the entry.
- Workspace sessions carry `deniedCalls`: `[{id, threadID, call, deniedAt, allowedAt?, deniedAgain?}]`, where `call` is the JSON `{"tool", "input"}` that the agent's CLI reported. The client makes the text from it with the host's own code (`DeniedCall.permission`) and shows it.
- `text` is what the window showed, with the last sentence when `similar` is true. The host sends it only if it's exactly what it would send now; otherwise, or when the request is gone, it answers `rejected` and sends nothing. So a new wording needs a new feature name.
- There is no `requestID`. `attempt` is the link's `attempts` (0 if missing) that the window showed. The host takes each number once, and only the next one; for any other it changes nothing and answers `duplicate: true`. The count is part of the goal, so it survives a restart. A client doesn't queue the request or send it again by itself: after a lost answer, the workspace shows whether the host has the click.
- A host that has the feature follows the last version 2 `hello`: if its `features` had `goal.deniedCalls`, denials are recorded and leads can name them in `denied_calls`; if not, leads make ordinary requests. The host remembers it while no Mac is connected and across restarts. An `agent` caller's `hello` doesn't count.

## Inline apps (feature `apps`)

An agent's `ymux-app` blocks (#356; docs/inline-apps.md). The host that owns the discussion copies each block's file when it saves the agent's entry and writes the copy's path into the block's JSON as `snapshot` (`assets/<namespace>/<UUID>/app.html`), or why it couldn't as `error`. Entries travel as before; a client finds the blocks in `markdown` (`InlineApp.fences`, YmuxProtocol). Methods are in versions 1 and 2; `YmuxProtocol/InlineApps.swift` has the types.

| Method | Params | Result |
|---|---|---|
| `goal.attachment`, `manager.attachment` | as above | Also read a goal app artifact snapshot or a snapshot named by a live agent entry's block (`LedgerMarkdown.readableTargets`), with the same checks. A user's entry or a deleted one doesn't make it readable |
| `app.state` | `AppRef` `{goalID, surface?, entryID, index, artifactID?}` | `{revision, snapshot, state}`: the snapshot's path and the app's saved state, JSON text or null. `surface` is `goal` (default) or `manager` or `quickChat` with empty `goalID` |
| `app.setState` | `{app: AppRef, snapshot, state, requestID}` | `saved`. `state` is JSON text up to 256 KiB, or null to clear; the last write wins. `bad_request` for anything else |
| `app.reload` | `{app: AppRef, requestID}` | `{revision, entry?, snapshot?}`: the block's file copied again into a new snapshot, the old copy and its state removed. `rejected` with the reason when the file is gone or no longer allowed |

An app that isn't there (unknown entry or index, a user's or deleted entry, no snapshot) is `not_found` for all three. The state is `state.json` beside the snapshot. A goal's reloaded entry gets a new revision and goes out in `goal.discussion.changed`; the goal manager's discussion has no change event, so `HostClient.reloadApp` puts the returned entry in its own cache and other clients see it on their next read. A confirmed Send is an ordinary `goal.reply` or `manager.message` whose text ends in a `ymux-app-result` block. When the block has a `request` (#484, written by the host from the agent's `action`) and the goal still has that request open, the client sends `goal.replyToAction` with it instead, so the request closes as with any reply to it; no new method or feature is needed, and a client or host without #484 sends an ordinary reply. An older host lists no `apps`: clients show a note to update it instead of the app.

## Triggers (feature `triggers`)

What a goal's check can wait on (docs/architecture.md, Triggers): the built-in `github.pr` and `github.issues`, and script triggers that a lead or the goal manager proposed. A script runs only once the user approves that exact version, here or on the Mac. The iPhone and a remote Mac use these methods. The Mac's own Triggers tab calls the same code. The `github.pr` parameter list includes `ignore_checks`, and configured patterns appear in the wait's `args` and `argsSummary`.

| Method | Params | Result |
|---|---|---|
| `trigger.list` | none | `{triggers: [{id, builtin, versions, waits}]}`: the built-in triggers first, then the script triggers by ID. `versions` (oldest first, the last 20) are `{version, status, title, description, params, env?, everySeconds, minEverySeconds, wake, removalsWake, timeoutSeconds, script?, proposedAt?, proposedByGoalID?, proposedByGoalTitle?, decidedAt?, reason?}`. `version` is the 64-hex sha256, or `builtin`. `status` is `builtin`, `pending`, `approved`, `rejected`, `revoked` or `superseded`. `params` are `{name, type, required, defaultText?, description, pattern?, maxLength?, values?, min?, max?}`. `waits` are the open goals' checks on it: `{goalID, goalTitle, checkID, condition, args, argsSummary, everySeconds, version?, approval, status, lastPollAt?, baselineAt?, lastError?, running, wakeQueuedAt?}`, where `wakeQueuedAt` is when a change was queued for delivery and is present while delivery is unconfirmed. `approval` is `approved`, `waiting_for_approval`, `rejected`, `revoked`, `args_invalid` or `unknown_trigger` |
| `trigger.decide` | `{id, version, decision, reason?, requestID, understandsEnv?}` | `approved`, `rejected`, `revoked` or `deleted`. `decision` is `approve`, `reject`, `revoke` or `delete`; `version` must be the full 64-hex version the card showed: `bad_request` for a prefix, `not_found` for a version the host doesn't have, `rejected` (with the reason) for a decision its state doesn't allow, such as approving a superseded version or deleting a trigger that a check still waits on. When the version is already in the state asked for, the answer is that outcome with `duplicate: true` and nothing changes |
| `trigger.runOnce` | `{id, version, args?, goalID?, checkID?, understandsEnv?}` | `{lines, error?, seconds}`: runs a pending or approved version once on the host, with that check's args (`goalID`, `checkID`) or `args`, which are checked against the version's params (`bad_request` if they don't fit). It answers when the script ends, within its timeout. A failed run is `lines: []` with `error`. It approves nothing, moves no baseline and wakes no one |

- **Host variables (feature `trigger.env`).** A version's optional `env` lists the host variable names its script receives. Clients show the names on the card and in the diff, and send `understandsEnv: true` when the host advertises this feature. For versions requesting variables the host refuses approval and Run once without that flag, so an old client cannot grant access it did not show. Proposal is local to the host via the agent tool `ymux_propose_trigger`, which rejects unknown fields on older hosts. The version hash also prevents a downgraded host from running a version whose variables it ignored.
- **Links.** A proposal's request carries `ymux://trigger?id=…&version=…` (`HostAPI.triggerLink`). The Mac opens it in Scheduled goals → Triggers, and the iPhone in Scheduled → Triggers, at that version's card, or at the trigger when the version is gone.
- **Following changes.** There's no trigger event. A proposal adds that request to its goal and a decision removes it, so a client reads `trigger.list` again when the set of requests carrying such a link changes (`HostAPI.triggerRequests`), on connecting and when the Triggers view appears. Workspace checks (`WorkspaceCheck.trigger`) name the trigger a check waits on.
- **Older hosts.** Without the feature the iPhone shows no Triggers segment, and the Mac's Triggers tab lists nothing for that host ("an older ymux there has none").

## Limits of v1

- Only the user's own commands exist. Version 1 supports native approvals through `attention.answer`. Terminal and review data require version 2.
- `goal.attachment` returns only authorized attachments, file links or artifacts for the requested goal. Web images load from their own URLs.
- Reads return summaries and pages, not the whole host state, so a client that wants every discussion has to page through each one.

### Approval cards and questions

A goal summary carries its own lead, worker and side chat requests. Subgoals have their own summaries. Each open manager or Quick chat conversation’s `ManagerState.pendingRequests?` contains that session’s cards, including plain approvals. Read them from `quickChat.list`, `manager.list` or `manager.get`. Changes arrive through the existing `manager.changed` and `manager.list.changed` events, even if the phase stays the same.

A `PendingApproval` can include `target` for a separate network or MCP line. The target remains in `detail` for older clients. A question choice can include a text `preview` to show when selected. These fields and the manager's list are optional.

For Antigravity, each rule suggestion has `id`, `label` and `pattern`. A `missing_segments` suggestion also has `patterns`, the ordered, distinct rules for uncovered segments. Show **all** of them before submitting. Its legacy `pattern` is the exact full line. In `attention.answer.response`, send `{"decision":"allow_session","rules":["command(swift test)","command(tail)"]}` for a batch or `{"decision":"allow_session","rule":"command(=git status)"}` for one edited rule. Both forms also accept `allow_forever`. The host validates the entire list before saving or consuming the request. An empty or malformed list leaves the request open.

### Antigravity sessions (features `harness.agy`, `agy.acp`, `approvals.native`)

The host runs Antigravity directly over stdio ACP (`agy acp`) with per-session HTTP MCP and advertises enabled choices with provider string `agy`. Clients can select them for goals and defaults, send manager messages, reply to goals, complete actions, and answer pending approval requests natively. `session.prompt` sends the user's message directly over ACP (`session/prompt`) whether idle or busy, preserving request-ID deduplication and uncertain-delivery rules.

Protocol 2 adds `session.feed` (pulling a `SessionFeedSnapshot` and streaming `session.feed` events containing feed items, live `steps` checklist, and active status) and `session.interrupt` for ACP sessions. `attention.answer` is available on both protocol v1 and v2 so Mac and iPhone clients can answer native approval cards (`GoalSummary.pendingApprovals` exposes pending approvals for a goal's lead, workers, and side chats). Codex's and Claude Code's are in it too, with their own `options` (each with an optional `note` on what it saves), `kind`, `folder` and `changes`. `GoalSummary.pendingRequests` has the ones that an app from before it would show wrong or in part, because that app always draws "Allow once" and "Deny" and one line of what's asked (`PendingApproval.isPlain`): questions, file changes, wider permissions, and requests only the agent's terminal can answer (`inTerminal`). A command is cut to 4,000 characters and all diffs of a request to 6,000, ending in `… (cut short)`; at most 100 files are listed, then how many more there are. Workspace snapshots and changes continue to include optional `agyCatalog` and `agyInstalled`, and `settings.setModels` accepts `enabledAgy`. Moving a goal with Antigravity requires a capable destination and uses a visible checkpoint instead of a native transcript.

### Chat UI (feature `session.panel`)

Claude Code, Codex and Pi can use [Chat UI](architecture.md#chat-ui) without an embedded terminal. Protocol 2 keeps the original field and method names.

- `WorkspaceSession.panel` is true when Claude Code, Codex or Pi uses Chat UI. Antigravity always uses Chat UI regardless of this field. Clients display `session.feed` for these sessions. The host rejects `terminal.attach`.
- **`session.setPanel`** `{sessionID, panel, requestID}` → `CommandResult`. Set `panel` to `true` for Chat UI or `false` for Terminal. The agent keeps its conversation. The host returns `duplicate: true` when the agent is already in that mode. For Claude Code and Pi, `rejected` includes the reason when the agent is working, waiting for an answer or running a background task (`Coordinator.headlessBlocker`).
- `settings.setModels` takes `panelProviders`, the providers whose new agents open in Chat UI. The Mac sends its own choice, as it does with models.
- User items keep the prompt text, including any submission prefix and trailing `<ymux-application-context>` block supplied in that message. The Mac folds this block locally. Older hosts may have omitted it.
- Hosts advertising `session.feed.reload` accept `reload: true` on `session.feed` to reread Claude Code, Codex or Pi history for a Chat UI session. A normal request uses the current cache. Pi delivers its refreshed history asynchronously through feed events.
- **`session.feed`** also takes `changes: true`. The host then sends that client `session.feed.changed` events instead of `session.feed`: a snapshot with `base` (the revision before this change), only the new or different items, and `first`. A client whose revision isn't `base` asks for the feed again. A long conversation is about 1 MB and changes many times a second while text streams, so older clients, which don't ask for this, still get it whole each time.
- `PendingApproval` questions can carry `onlyChoices` (nothing else can be typed), `placeholder` and `prefill`, which Pi's dialogs have.

An older host doesn't list the feature: the Mac then leaves its agents in their terminals and says to update ymuxd.

### Session inspection (feature `session.inspect`)

Protocol 2 adds the human-only, read-only **`session.inspect`** request `{sessionID, threadID, tab}` → `SessionInspection {sections: [InspectionSection]}`. Send it on demand to the host that owns the session. The host checks the thread again after asynchronous reads. A client connected to an older host can keep showing the latest context count and suggest updating ymuxd.

Each section has string fields `tab` (`context`, `calls` or `instructions`), `shape`, `title` and `precision` (`reported`, `estimated` or `observed`). Skip unknown shapes. Payloads are optional.

- `facts` and `breakdown` carry a `meter` and/or named integer `facts`. The context tab may ask Claude Code for its summary, including the effective `rawMaxTokens` ceiling and deferred tools outside active usage. Pi can supply session statistics and an estimated message breakdown.
- `ledger` carries `calls` and an optional count of `earlier` calls. The owner keeps the latest 200 samples in memory per conversation. History coverage depends on the provider and the available transcript. Input includes cached reads exactly once. A cache drop estimates the shortfall of the next cache read against the preceding prompt in the same segment. Any accompanying observation describes timing and does not establish a cause. Optional one-based `turnNumber` and `callInTurn` count from the start of the observed history, including evicted calls. The context tab ranks positive `delta` values by estimated net prompt growth (current prompt minus the preceding prompt and output). Each batch contains the tool results sent together to that model call. There are no per-tool token counts.
  - Alongside `tools` and the last `toolID`, calls can include ordered `toolIDs` and matching `toolEntries`. Optional entry fields are `id`, `name`, `title`, `subtitle`, `outputBytes` (observed UTF-8 bytes, falling back to the visible output), `argumentBytes` and `canJump` (still in the timeline). The host resolves details on demand. Entries outside the feed retain their IDs and names.
- `document` carries text in `document`, its `source` and optionally a feed `itemID` for a compaction summary. System instructions, per-turn context, summaries, full call lists and breakdowns stay out of feed snapshots, search and workspace changes.

`SessionFeedSnapshot.meter` is optional. It can carry `used`, `ceiling`, `compactAt`, `estimated`, `threadID`, `callID` and a measurement `basis`. A meter-only change may arrive with an empty item list and unchanged revision in `session.feed.changed`. Apply the sample independently from the timeline.

All new `AgentFeedItem` fields are optional. Tools can include `durationMs`, `exitCode`, `contextDelta`, `contextDeltaTools`, `argumentBytes` (serialized argument JSON), `outputBytes` (UTF-8 before preview truncation), `readOffset`, `readLimit`, `bypassRequested` and `decision` (decision, source, reason and risk when known). Existing `status` items can carry a completed turn's `receipt` or a `cacheDrop`. Existing `compaction` items can carry `compactionReason` and `hasSummary`. Older clients can still display the item's text.

### Pi harness (feature `harness.pi`, #344)

The Mac app and Linux/macOS ymuxd run Pi in every existing session role. `models.list` and workspace models include enabled Pi choices, with vendor-prefixed model IDs and thinking levels. `Workspace.piCatalog` (also `workspace.changed.piCatalog`) optionally lists all discovered Pi combinations, including disabled ones, so the Mac can show host-only choices in its existing Models settings. `HostStatus.piInstalled` is optional. These additive fields keep protocol 1/2 unchanged.

`settings.setModels` accepts optional `enabledPi: [ModelRef]`, protected by `harness.pi`. Every Pi choice starts off; a Mac sends explicit enabled local Pi combinations plus that host's own opt-ins, and the host intersects them with its catalog. `disabled` takes precedence. Omitted enabledPi preserves the host's local Pi selection (older clients); an empty list enables none. An older host ignores unknown fields; a new Mac additionally strips Pi choices/default and enabledPi when the feature is absent. It refuses explicit Pi goal creation or a move containing Pi history before queuing/freezing it, with an update message.

Existing goal creation, worker tools, host-core model changes, goal moves and terminal attach support Pi. There is no new createSession/changeModel API: those remote Mac operations remain unavailable equally for Codex, Claude and Pi. iPhone cannot attach terminals of any harness; it can select enabled Pi choices for goals and mutate existing Pi goals/managers through the usual methods.

Provider DTOs are Strings. Older Mac/iPhone clients can decode `pi` without losing a workspace or goal. An older iPhone can use the flat model list from a new host and control existing Pi goals; its Clear prompt may still say Codex. Reinstall the new iPhone app for Pi vendor grouping and correct labels. New clients against an older ymuxd retain that host's existing Codex/Claude behavior and do not offer Pi.
