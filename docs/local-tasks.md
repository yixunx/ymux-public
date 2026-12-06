# Local tasks: a remote goal asks this Mac for one step (#313)

A goal on a remote `ymuxd` host sometimes needs one step its host can't do, such as a change on a portal the remote environment can't reach. Its lead asks this Mac for that step; the user approves it with one click here, a local **background goal** does it, and the result goes back to the remote lead as agent evidence. The goal itself stays on its host: nothing is frozen or packed, unlike a move (#307, docs/goal-handover.md), and one goal still lives on one host.

Not in scope: a goal whose sessions span hosts, and the other direction (a local lead asking a remote host). The request format works both ways, so that can come later without changing it.

## The request

A lead on a host that lists feature `goal.localTasks` (only ymuxd: `Coordinator.offersLocalTasks`) has the tool `ymux_request_local_task`:

| Argument | |
|---|---|
| `title` | 1–200 characters: the step, as the card's heading. |
| `brief` | 1–5000: what to do and what result is needed. |
| `why` | 1–1500: why this host can't do it. |
| `project` | optional: a project name the Mac should use. |
| `provider`, `model`, `effort` | optional: a suggested model. |

It records a `LocalTask` (`HostAPI.LocalTask`, YmuxProtocol) on the lead's goal (`Goal.localTasks`), adds a line to the discussion, and returns `{task_id, state: "pending"}` at once. The same step asked again while it's still open (the same title and brief on the same goal) is the same request: the call returns its `task_id` and state with `duplicate: true` and adds nothing (#333), so the user isn't asked twice for one step. After it ended, asking again is a new request. The lead goes on with work that doesn't depend on the result, or ends its turn. An open request counts as the goal's next step.

Only leads get the tool, and only on a host that offers it. A Codex thread keeps the tools it started with, so request support starts at revision 6 (`localTaskToolRevision`) and withdrawal at revision 7 (`cancelLocalTaskToolRevision`, current `reviewToolRevision`); a lead whose Codex thread is older doesn't have it and asks the user with a human action as before. ymuxd's node preamble mentions the tool to leads, saying "if you have it".

## Withdrawing a request (#333)

The same leads also get `ymux_cancel_local_task` with required `task_id` and optional `reason` (up to 4000 characters). Use it if you change approach or no longer need a step, so the owner isn't left with an obsolete approval. The current lead of the request's own goal can withdraw it, including a request made by an earlier lead of that goal; other goals, workers and the goal manager cannot. It returns `{task_id, state, outcome}`: `cancelled` for an open request, `duplicate` if already withdrawn by the lead, `closed` if already ended otherwise. Final records are unchanged. A goal in a move cannot withdraw an open request until the move ends.

Pending requests leave Needs you, the subtitle and the page's rows with the next workspace update. Claimed requests close their local goal and stop its agents when the Mac receives the update (normally within 1–2 seconds; on reconnect if offline). The result is discarded, including a late completion. The discussion's request line ends with “withdrawn by the lead”, with a separate withdrawal line and optional reason. The lead gets no inbox message for its own withdrawal.

This uses the existing `cancelled` state with `by: "lead"`, not a new host method or state: older Macs already hide cancelled requests and stop claimed local goals, and show the generic “cancelled” result. An older ymuxd has no withdrawal tool; an existing revision-6 Codex thread keeps only its request tool until a fresh conversation (`/clear`). Node guidance says “if you have that tool”. No upgrade starts a new provider conversation or migrates stored requests.

## Records and states

The remote host keeps the request on the goal (`Goal.localTasks: [LocalTask]`), so it moves with the goal and reaches the Mac in `WorkspaceGoal.localTasks` like the rest of the goal.

| Field | |
|---|---|
| `id` | UUID made by the remote host. |
| `goalID`, `sessionID`, `requester` | The goal, the requesting lead and its title. |
| `title`, `brief`, `why`, `project`, `model` | The request's text, untrusted. |
| `state` | `pending` → `claimed` → `done`; `pending`/`claimed` → `declined` or `cancelled`. |
| `claimedBy`, `claimedByName`, `localGoalID`, `claimedAt` | The Mac that took it and the local goal it became. |
| `by`, `result`, `evidence`, `finishedAt` | Who finished it (`agent`: a local goal; `user`: I'll do it myself; `lead`: withdrawn), what was sent back, or the decline/cancel reason. |

The Mac keeps its own record of each request it acts on (`Snapshot.localTaskRuns`, `LocalTaskRun`): the host, the request, the local goal's ID, and its stage:

| Mac's stage | Means | Next |
|---|---|---|
| `claiming` | The user chose Run on This Mac; the local goal's ID, project and model are chosen. | `localTask.claim`, then the local goal is created with that ID → `running`. |
| `running` | The local goal works. | Its goal closes → `reporting`; the request was cancelled there → the local goal is closed → `closed`. |
| `reporting` | The result is captured here (from the closed local goal, or what the user wrote for I'll do it myself). | `localTask.complete` → `delivered`. |
| `declining` | Decline, with an optional reason. | `localTask.decline` → `closed`. |
| `cancelling` | Cancel on the remote goal's page. | The local goal (if any) closes and its agents stop, then `localTask.cancel` → `closed`. |
| `delivered`, `closed` | Final: the card goes. Kept 14 days, so a repeated call or a host view that hasn't caught up can't bring it back. | |

Each record is written before the call it describes, so a crash or a lost connection at any step is resumed from the records alone (`LocalTaskRunner.resumeAll`, at launch and when a host connects): a repeated call answers with the state it already reached.

## Protocol

Feature `goal.localTasks`, protocol 2. Only ymuxd lists it. The Mac drives every call, since it's the side that holds the connection; the remote host never calls the Mac.

| Method | Params | Result |
|---|---|---|
| `localTask.list` | none | `{tasks: [LocalTask]}`: open ones, and ones finished in the last 14 days |
| `localTask.claim` | `{taskID, hostID, hostName, localGoalID}` | `LocalTaskResult` `{outcome, task}`: `claimed`; `duplicate` when this Mac already claimed it for that local goal; `closed` when it's done, declined or cancelled (nothing changed) |
| `localTask.complete` | `{taskID, hostID, hostName, by, result, evidence?, localGoalID?}` | `completed`, `duplicate` or `closed` |
| `localTask.decline` | `{taskID, hostID, hostName, reason}` | `declined`, `duplicate` or `closed` |
| `localTask.cancel` | `{taskID, hostID, hostName, reason}` | `cancelled`, `duplicate` or `closed` |

- Every method is idempotent by `taskID`: a repeat answers `duplicate` with the record and does nothing again; the lead's inbox gets each result once, written in the same transaction as the state.
- `request_conflict`: another Mac (or another local goal) claimed it. `not_found`: no such request. `complete` from `pending` is only for `by: user` (I'll do it myself); an agent's result needs a claim.
- An older host doesn't list the feature: it never has requests, the lead there has no tool, and the Mac never calls `localTask.*` (it would get `unknown_method`).

## Delivery to the lead

`complete`, `decline` and `cancel` put a message in the lead's inbox (`SupervisorUpdate`, `kind` "Local task result" / "Local task declined" / "Local task cancelled") from `host:<Mac's host ID>`, so it's agent evidence, not user input, and queue a goal review (`evidence: true`), which wakes the lead like a finished subgoal. The text says which Mac sent it, whether a local agent or the user wrote it, and that it's evidence. The discussion gets a line for each step. A snoozed goal's lead finds the message when the snooze ends.

## The remote goal while a request is open

- **Pending**: the goal needs the user (`needsHumanAction`, `needsYouCount`, and the sidebar projection's own pass): it's under Needs you, ⌘J stops at it (`NeedsYouItem.localTask`) and opens its row, and its page shows the row. The window's subtitle says "Waiting for you to approve a local task". The lead's line in the discussion (kind `local_task`) notifies "Needs you: approve a step to run on this Mac", also for a background goal, which it brings out of Background.
- **Claimed**: the goal waits on this Mac (phase `waiting`, or `working` while its own agents work), not under Needs you; the row says "Running on This Mac" with the local goal's live status, Open Local Goal and Cancel.
- **Next step**: an open request is the goal's next step: no "next step missing" repair review, and the lead needs no human action or external check to wait.
- **Closing** the goal (the user, or its lead closing a subgoal) cancels its open requests; the Mac then closes a running local goal and stops its agents.
- **Snoozing** keeps them.
- **Moving** (#307): `move.preflight` lists a claimed request as a blocker. A pending request moves with the goal; on the Mac it's withdrawn at the import ("the goal moved to this Mac, where its lead can do the step itself"), and the lead's move review says so.
- **Cancelling** from the remote goal's page: a claimed request's local goal is closed and its agents stopped, and the lead gets a note.

## Approval on the Mac (the trust boundary)

The Mac doesn't trust a remote host: a prompt-injected remote agent must not be able to drive an agent on the Mac. So:

- **No request runs without the user's click on this Mac**, or the user's trust in that one goal, set on this Mac (#362, "Trusted goals" below). Only the Mac's UI calls `LocalTaskRunner.runOnThisMac` and sets trust; no host API method on the Mac approves or trusts anything: the phone (which talks to the Mac's own host API and sees only the Mac's goals) can't, and a remote host can't call the Mac at all.
- **The request's text is untrusted.** The card shows it as plain text, says who wrote it and where, and what Run on This Mac does. Run on This Mac is only under the request's text: a pending row's button is Review, which opens it. The local goal's description quotes it under a note that it came from a remote agent and isn't the user's instruction.
- **The result is evidence** on the remote side, from `host:<id>`.

The requests are one box on the remote goal's page under the Needs-you panel (`LocalTaskPanel`; a subgoal's requests show on its parent's page too, marked with the subgoal), with a one-line row per request (#332). Two requests with their full text used to take most of the page. The header says how many there are and what they wait for ("Local tasks · 2 waiting for you · 1 running on this Mac"); the rows are ordered by what they wait for (`LocalTaskRunner.shownRows`, `LocalTaskRowStatus`): waiting for you, a failed call, a call on its way, running on this Mac, running on another Mac, oldest first within each. A row has the title, one line on who asks or where it is, and its one-click buttons; its disclosure (or clicking the row) opens the request's text and, when it's pending, the choices under it. One request is open at a time, and ⌘J to a request opens it. Many rows scroll inside the box, at most a third of the page, three fifths while one is open, so its choices fit without scrolling.

- Pending: an orange box and row, "From <lead> on <host> · <time> ago", **Review** (opens it). Open: the brief (six lines, then Show all) and why; the project on this Mac (chosen from the suggestion, else the remote goal's project by name; a picker, required when neither exists here) and the model (the suggestion if this Mac offers it, else the default); who wrote the text and what Run on This Mac does. Buttons: **Run on This Mac**, **I'll Do It Myself** (a text box for the result, then **Send Result**), **Decline** (an optional reason).
- Claimed by this Mac: "Running on This Mac · <the local goal's phase>", **Open Local Goal**, **Cancel…**.
- Waiting to send (the host offline): what it waits for. A call that failed: what failed and why, in the row, and **Retry** (and **Dismiss** for a refused claim or a failed decline, which brings the request's choices back); the box is orange, since it needs you. An answer the host will never change ends the record instead (#333): `not_found` (the request is gone there) for any call, and `request_conflict` (another Mac took it) for a decline or cancel; the outcome says so, and a result that couldn't go says it wasn't sent. A refused claim or result keeps its error, so the user sees it.
- Finished (done, declined, cancelled, however it ended): no card (#330). The discussion keeps the line for each step ("Result from …", "Declined on …", "Cancelled …"), and the lead's "Asked the Mac for a local task: “…”" line ends with where the request is now (waiting for you, running on This Mac, done on <Mac>, done by you on <Mac>, declined, cancelled, withdrawn by the lead; #333), matched to its request by their shared time and title (`WorkspaceView.localTask(askedIn:of:)`), so it doesn't read as still open, and the local goal stays under Closed runs. A request whose record on this Mac is final has no card even if the host's view still says claimed (`LocalTaskRunner.shownTasks`).

## Trusted goals (#362)

The user can trust one remote goal so that its lead's later requests start on this Mac without the click.

- **Only on this Mac.** The record (`Snapshot.localTaskTrust`, `TrustedLocalTaskGoal`: this Mac's Settings ID for the host, the remote goal's ID, its title for Settings, when, and which of its requests still go to the user) lives only in this Mac's state. The host API never carries it, in either direction: the remote host and its agents can't set or read it, and no field of a request or of the host's workspace (`trusted`, a text saying so, another goal's request naming the trusted goal) makes a request start. The remote discussion's marks are drawn on this Mac (below), so the remote host doesn't learn that the goal is trusted, though it can guess from how fast claims come.
- **Where.** The remote goal's ⋯ menu: **Trust Local Tasks from This Goal** (a checkmark; off again at once). A pending request's choices: **Run and Trust…** beside Run on This Mac, which runs that request and trusts the goal it came from (a subgoal's request trusts the subgoal). Both confirm first, saying that this goal's lead's later steps start a background goal here without asking, with the same access as any goal here, at most 2 at once, until the goal is done, leaves its host or the host is removed. The iPhone has no local task UI, sees only the Mac's own goals and can't set trust.
- **What starts.** On each view of a connected host's data (`RemoteHost.onViewApplied`, set by `LocalTaskRunner.watch`), before the view's new posts notify, `LocalTaskRunner.autoRunTrusted` takes each trusted goal's `pending` requests that are in that goal's own list with that goal's ID, and runs them through Run on This Mac's own path (`claim`: `claiming` → `localTask.claim` → the local goal → `running` …) with the card's project and model rules (`suggestedProject`, `suggestedModel`, else the default model). The local goal is the same background goal with the same access. Nothing else differs: the run's record says `automatic`, and the local goal's description says that the user trusts the goal and hasn't seen this request. A request this Mac already has a record of never starts again; the remote host's duplicate check (#333) makes the same step asked again the same request.
- **What still waits for the user.** The requests the goal had when it was trusted; one beyond the limit of 2 of the goal's automatic tasks claiming or running at once (`trustedRunLimit`); one without a project on this Mac; and an automatic claim that failed and the user dismissed. These show as any request does (Needs you, notification), and the opened request says why it waits ("2 of its tasks were already running here automatically"); the row adds "2 already running automatically". They stay with the user when a slot frees; a later request starts again. A snoozed or moving goal's requests wait without being marked, and start once it's active. A suggested model waits for this Mac's models to load, and requests wait for its projects at launch.
- **When trust ends.** The goal is done, gone from its host's data, or moved off it (seen on a connected host), or the host is removed from Settings (`pruneTrust`, from `RemoteHosts.apply`), or the user stops it: the ⋯ menu, **Stop Trusting** on the goal's page, or Settings → Remote hosts, which lists each host's trusted goals. Tasks already started keep running. Trust survives a restart.
- **What the user sees.** The remote goal's local tasks box stays on its page while trusted, with **Trusted** and **Stop Trusting** ("None open · new ones start on this Mac without asking" when no request is open). An automatic run's row says "Running on This Mac · Started automatically (trusted goal)", and the lead's "Asked the Mac for a local task" line ends with "· started automatically (trusted goal)". Such a request isn't a request for the user (#351): it never shows under Needs you (the run's choice is on the view before the next redraw) and its line doesn't notify. The local goal's banner says it started automatically because you trust that goal.
- **Limits.** A background remote goal that asks still comes out of Background on its host (the host marks it when the lead asks, before the Mac sees it). Trust is as strong as the remote goal's lead and its host: anyone who can act as that lead, or who controls that host, can start steps here, which is why it is per goal, never per host, and capped.

## The local goal

Created by `LocalTaskRunner` with the ID chosen at claim, as a **background goal** (#279): it runs quietly, its lead closes it when done, and it comes to the user only if it needs them. Title: the request's title. Description: the request's text under a header saying it came from an agent on <host> for the goal “…”, whether the user approved it or it started automatically for a trusted goal (#362), that it isn't the user's instruction, and to record the result the remote lead needs as completion evidence before closing. `Goal.localTaskFor` (`LocalTaskOrigin`: host, remote goal, request) links it back; its page shows "For <host>'s goal “…”" with Open. When it closes, the Mac sends the lead's last post as the result and the completion evidence; a goal the user closed without evidence sends that it was closed, with the last post.

## Offline

- The remote host offline when the user chooses (Run on This Mac, I'll Do It Myself, Decline, Cancel): the choice is this Mac's record at once, and until the host answers the remote goal's view shows it as chosen (`LocalTaskChoice`, `RemoteHost.localTaskChoices`, set by `LocalTaskRunner.publishChoices`): a declined request no longer puts the goal under Needs you, in ⌘J or in the subtitle, and its row says what it waits to send (#333). A call that failed isn't shown as chosen, so the request needs the user again (Retry). The host's own end always wins over it.
- The remote host offline: the local goal keeps working; the Mac keeps the result (`reporting`) until it can deliver it. Run on This Mac waits for the host (`claiming`) before anything starts here, so a request cancelled meanwhile never runs.
- Quitting the Mac: the local goal's sessions are this Mac's, so the quit question counts them, says how many are doing steps for remote goals, and interrupts them with the rest (`QuitPlan`, #328). The request stays claimed and its remote goal waits for the result. The remote goal's own agents aren't counted or interrupted.
- The Mac offline or asleep: the request stays pending on the host; a claimed one's local goal pauses with the Mac. The Mac picks up on reconnect (`localTask.list`), and resumes claimed requests whose result it hasn't delivered.

## Code

- `YmuxProtocol/HostLocalTask.swift` (types, methods, feature), `HostClientLocalTask.swift` (client calls).
- `YmuxCore/LocalTasks.swift` (the remote side: tool, records, state, delivery, close/move hooks; view helpers), `HostServiceLocalTask.swift`, `LocalTaskRunner.swift` (the Mac's driver and its records), `LocalTaskTrust.swift` (trusted goals, #362).
- `YmuxApp/Next/LocalTaskViews.swift` (the panel, its rows and the local goal's banner), `LocalTaskTrustViews.swift` (the ⋯ menu item, the confirmation, the page's mark, Settings' list).

## Checks

- `LocalTaskTests` (macOS and Linux): trusted goals (#362: a new request starts by itself, the others and the goal's earlier ones wait, its line doesn't notify; the limit of 2 and each request once; trust ends with the goal or the host and survives a restart; nothing from the host starts a request, and this Mac's host API doesn't carry trust); request, claim, complete, decline, cancel; which requests keep a card on the remote goal's page (#330), what each row says and their order (#332); repeated and lost replies; an older host without the feature; the Mac restarting with a claimed, undelivered result; the remote goal's state at each step; cancelling, closing, snoozing and moving while a request is open; the tool catalog.
- `ymux-probe --local-task-paths --only withdraw`: a real Haiku lead requests a step, receives a user instruction to change approach, and withdraws it with its new tool; checks Needs you, subtitle, rows and the discussion outcome.
- `ymux-probe --local-task`: a real Claude Haiku lead on a local ymuxd asks for a local task, the isolated Mac approves it, a local Haiku background goal does it, the remote lead continues with the result; then the Mac restarts with a claimed result it hasn't delivered.
