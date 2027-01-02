import Foundation

/// The host API's wire format and version 1 data (docs/host-api.md). Each message is
/// one line of JSON: a request `{id, method, params}`, a response `{id, result}` or
/// `{id, error: {code, message}}`, or an event `{event, params}`. These types are
/// the contract; they don't expose `Snapshot`, which mixes settings, drafts and caches.
public enum HostAPI {
    /// The protocol versions this host speaks; `hello` picks the highest both sides have.
    /// 2 adds the workspace a Mac client shows (`HostWorkspace.swift`); 1 is the phone's.
    public static let versions = [1, 2]

    public enum Method: String, CaseIterable, Sendable {
        case hello, subscribe
        case goalsList = "goals.list", goalGet = "goal.get", goalDiscussion = "goal.discussion"
        case projectsList = "projects.list", modelsList = "models.list", modelsRefresh = "models.refresh"
        case goalReply = "goal.reply", goalReplyToAction = "goal.replyToAction", goalCompleteAction = "goal.completeAction"
        case goalCreate = "goal.create", goalMarkSeen = "goal.markSeen"
        /// Mark done, reopen or snooze, as the Mac's Mark as Done and Reopen. Added to protocol 1
        /// after 1.0 without a new version: a host that has it lists it in `HelloResult.features`.
        /// Protocol 2 has it too. Parameters: `GoalStatusChange` (HostWorkspace.swift).
        case goalSetStatus = "goal.setStatus"
        /// Reads an image or file a goal's discussion links (feature `goal.attachment`).
        case goalAttachment = "goal.attachment"
        /// The goal's lead and workers still running, which Mark as Done asks about (feature `goal.runningAgents`, #269).
        case goalRunningAgents = "goal.runningAgents"
        /// Moves a top-level goal into or out of the background (feature `goal.background`, #279). Parameters: `GoalBackground`.
        case goalSetBackground = "goal.setBackground"
        /// Dismisses one background problem (feature goal.background.dismiss, #385).
        case goalDismissBackgroundProblem = "goal.dismissBackgroundProblem"
        /// The user's Start a Fresh Lead When Idle (feature `goal.freshLead`, #314). Parameters: `GoalFreshLead`.
        case goalSetFreshLead = "goal.setFreshLead"
        /// Puts a goal in one of the Mac's sidebar groups, or in none (feature `goal.groups`, #373). Parameters: `GoalGroupChange`.
        case goalSetGroup = "goal.setGroup"
        /// Scheduled goals and their Run Now (feature `scheduledGoals`, HostScheduledGoals.swift).
        case scheduledGoalsList = "scheduledGoals.list", scheduledGoalRunNow = "scheduledGoal.runNow"
        /// The goal manager's discussion (feature `managerDiscussion`, HostManager.swift).
        case quickChatHistory = "quickChat.history"
        case quickChatList = "quickChat.list", quickChatNew = "quickChat.new", quickChatClose = "quickChat.close"
        case quickChatDiscussion = "quickChat.discussion", quickChatMessage = "quickChat.message", quickChatClear = "quickChat.clear"
        case quickChatAttachment = "quickChat.attachment", quickChatEdit = "quickChat.edit"
        case managerList = "manager.list", managerNew = "manager.new", managerClose = "manager.close"
        case managerGet = "manager.get", managerDiscussion = "manager.discussion", managerMessage = "manager.message", managerClear = "manager.clear"
        /// Reads an image or file the goal manager's discussion links (feature `manager.attachments`, #325).
        case managerAttachment = "manager.attachment"
        /// Inline apps in a goal's or the goal manager's discussion (feature `apps`, #356; InlineApps.swift).
        case appState = "app.state", appSetState = "app.setState", appReload = "app.reload"
        /// Restarting the Mac's app (feature `host.restart`, #289; HostRestart.swift).
        case hostRestartInfo = "host.restartInfo", hostRestart = "host.restart"
        /// Typing a prompt into one of a goal's agents (feature `session.prompt`, #396; HostSessionPrompt.swift).
        case sessionPrompt = "session.prompt"
        /// A user-requested inspection tab, scoped to a single conversation.
        case sessionInspect = "session.inspect"
        /// Structured native session timeline (`session.feed`) and interruption (`session.interrupt`) for ACP agents.
        case sessionFeed = "session.feed", sessionInterrupt = "session.interrupt"
        /// Moves an idle agent between its terminal and Chat UI (feature `session.panel`). Parameters: `SessionPanel`.
        case sessionSetPanel = "session.setPanel"
        /// The end of an agent's conversation, for the phone (feature `session.timeline`; AgentFeed.swift).
        case sessionTimeline = "session.timeline"
        /// Triggers and their approval (feature `triggers`, HostTriggers.swift).
        case triggerList = "trigger.list", triggerDecide = "trigger.decide", triggerRunOnce = "trigger.runOnce"
        // Version 2.
        case goalEditAppArtifact = "goal.editAppArtifact"
        case goalPinArtifact = "goal.pinArtifact", goalRemoveArtifact = "goal.removeArtifact", goalUndoArtifactRemoval = "goal.undoArtifactRemoval"
        case workspaceGet = "workspace.get", attentionAnswer = "attention.answer", goalSetStarred = "goal.setStarred"
        /// An agent's terminal (feature `terminals`, HostTerminal.swift).
        case terminalAttach = "terminal.attach", terminalInput = "terminal.input", terminalResize = "terminal.resize", terminalDetach = "terminal.detach"
        /// Guided review (feature `review`, HostReview.swift).
        case reviewPullRequest = "review.pullRequest"
        case reviewSource = "review.source", reviewMedia = "review.media", reviewComment = "review.comment", reviewReply = "review.reply"
        case reviewSendKept = "review.sendKept", reviewRequestUpdate = "review.requestUpdate", reviewSet = "review.set"
        /// Editing a comment waiting to be posted (feature `review.edit`, #285).
        case reviewEdit = "review.edit", reviewReorder = "review.reorder"
        /// Posting a review's comments to its pull request and asking the lead to proofread them (feature `review.post`, #452).
        case reviewPostPlan = "review.postPlan", reviewPost = "review.post", reviewProofread = "review.proofread"
        case reviewPresence = "review.presence", reviewAvailability = "review.availability"
        /// On-demand usage check (v1/v2) and explicit host-local opt-in (v2).
        case usageLimitsRefresh = "usage.limits.refresh", settingsSetUsageLimits = "settings.setUsageLimits"
        /// The client's model settings, which the host follows (feature `modelSettings`, #273; `ModelSettings`).
        case settingsSetModels = "settings.setModels"
        /// A Mac's default for new background goals (feature goal.freshLeadThreshold).
        case settingsSetFreshLeadThreshold = "settings.setFreshLeadThreshold"
        /// The viewing Mac's terminal appearance (#337; `TerminalAppearance`).
        case terminalSetAppearance = "terminal.setAppearance"
        /// Moving a goal between hosts (feature `goal.move`, #307; HostMove.swift).
        case movePreflight = "move.preflight", moveProbe = "move.probe", moveBegin = "move.begin", moveStatus = "move.status", moveDecide = "move.decide"
        case moveRead = "move.read", moveCommit = "move.commit", moveOffer = "move.offer", moveWrite = "move.write"
        case moveImport = "move.import", moveActivate = "move.activate", moveCancel = "move.cancel"
        /// A remote goal asking the Mac for one step (feature `goal.localTasks`, #313; HostLocalTask.swift).
        case localTaskList = "localTask.list", localTaskClaim = "localTask.claim", localTaskComplete = "localTask.complete"
        case localTaskDecline = "localTask.decline", localTaskCancel = "localTask.cancel"
        /// The user allows an agent's denied call (feature `goal.deniedCalls`, #477; HostDeniedCalls.swift).
        case goalAllowDeniedCall = "goal.allowDeniedCall"
        /// The protocol version a connection needs to call this method.
        public var version: Int {
            switch self {
            case .quickChatHistory, .workspaceGet, .goalSetStarred, .terminalAttach, .terminalInput, .terminalResize, .terminalDetach, .sessionFeed, .sessionInspect, .sessionInterrupt, .sessionSetPanel: 2
            case .reviewSource, .reviewPullRequest, .reviewMedia, .reviewComment, .reviewReply, .reviewSendKept, .reviewRequestUpdate, .reviewSet, .reviewEdit, .reviewReorder: 2
            case .reviewPostPlan, .reviewPost, .reviewProofread, .reviewPresence: 2
            case .settingsSetUsageLimits, .settingsSetModels, .settingsSetFreshLeadThreshold, .terminalSetAppearance: 2
            case .goalEditAppArtifact, .goalPinArtifact, .goalRemoveArtifact, .goalUndoArtifactRemoval: 2
            case .movePreflight, .moveProbe, .moveBegin, .moveStatus, .moveDecide, .moveRead, .moveCommit, .moveOffer, .moveWrite, .moveImport, .moveActivate, .moveCancel: 2
            case .localTaskList, .localTaskClaim, .localTaskComplete, .localTaskDecline, .localTaskCancel: 2
            case .goalAllowDeniedCall: 2
            default: 1
            }
        }
    }

    /// Optional abilities added within a protocol version. A host lists the ones it has in
    /// `HelloResult.features`; a client offers an ability only when its host lists it.
    /// An older host lists none, and would ignore a field it doesn't know (`attachments`).
    public enum Feature: String, CaseIterable, Sendable {
        /// Pi catalog/selection, terminal PTYs, moves and explicit enabled Pi settings (#344).
        case piHarness = "harness.pi"
        /// Antigravity discovery, explicit opt-in, terminals and ACP moves (#515).
        case agyHarness = "harness.agy"
        /// Antigravity direct ACP with native structured feed (`session.feed`, `session.interrupt`) and native approvals.
        case agyACP = "harness.agy.acp"
        /// Protocol 2: read-only, on-demand inspection of a session on its owner.
        case sessionInspect = "session.inspect"
        /// Protocol 2: Claude Code, Codex and Pi in Chat UI: `session.setPanel`,
        /// `panel` on workspace sessions and `panelProviders` in the model settings.
        case sessionPanel = "session.panel"
        /// Protocol 2: the owner can rebuild a Chat UI feed from provider history.
        case sessionFeedReload = "session.feed.reload"
        /// `session.timeline`, and `panel` on agent statuses: the conversation of an agent using Chat UI (versions 1 and 2).
        case sessionTimeline = "session.timeline"
        /// Structured native approval cards on goal summaries and `attention.answer` over protocol v1 & v2.
        case nativeApprovals = "attention.nativeApprovals"
        /// Run the host's capability discovery again after updating its agent CLIs (#346).
        case modelsRefresh = "models.refresh"
        case usageLimits = "usage.limits"
        /// The `goal.setStatus` method.
        case goalSetStatus = "goal.setStatus"
        /// `attachments` on `goal.reply` and `goal.replyToAction` (`Attachment`).
        case attachments
        /// Named files on goal replies, in addition to the original PNG-only attachments (#348).
        case fileAttachments = "attachments.files"
        /// The `goal.attachment` method, to show a discussion's images.
        case goalAttachment = "goal.attachment"
        /// The `terminal.*` methods and events (protocol 2): attaching to agents' terminals.
        case terminals
        /// Protocol 2: the Mac supplies the background for headless terminals (#337).
        case terminalAppearance = "terminal.appearance"
        /// `goal.attachment` with `artifact`: reading a goal's file artifacts.
        case artifactFiles
        /// `goal.attachment` with a `file:` path linked in the goal.
        case linkedFiles
        /// Protocol 2: guided reviews (`review.*`, and `WorkspaceGoal.reviewGuides`).
        case review
        /// `scheduledGoals.list` and `scheduledGoal.runNow` (versions 1 and 2).
        case scheduledGoals
        /// `stopAgents` on `goal.setStatus` (#269): marking done also stops the goal's running agents.
        case goalStopAgents = "goal.stopAgents"
        /// The `goal.runningAgents` method (#269), for Mark as Done's question on the phone.
        case goalRunningAgents = "goal.runningAgents"
        /// Protocol 2: `settings.setModels` (#273). The Mac sends its Settings → Models, so
        /// a remote host offers and defaults to the models the user chose there.
        case modelSettings
        /// `workState` and `humanAction` on `goal.create` (#282): New goal's "You go first".
        case goalCreateWorkState = "goal.create.workState"
        /// `spunOffFrom` on goal.create and WorkspaceGoal (#373).
        case goalSideGoals = "goal.sideGoals"
        /// Background goals (#279): `goal.setBackground`, `background`/`inBackground` on goal
        /// summaries, `background` on workspace goals and scheduled goals.
        case goalBackground = "goal.background"
        /// Background goals that stay quiet while they work (#295): `inBackground` keeps a busy goal
        /// in Background; `busy`, `backgroundProblem` and `closedInBackground` on goal summaries;
        /// `backgroundProblems` and `closedInBackground` on workspace goals. Without it, a client
        /// treats those as unknown, not as "none".
        case goalBackgroundActivity = "goal.background.activity"
        case goalBackgroundDismiss = "goal.background.dismiss"
        /// `manager.*` (#280): the goal manager's discussion, messages and Clear (HostManager.swift).
        case managerDiscussion
        case quickChat = "quickChat.conversations"
        case managerConversations = "manager.conversations"
        /// Protocol 2: `review.edit` and `review.set` `deleted` (#285, #286): editing a comment
        /// waiting to be posted, and deleting the reviewer's own comment kept to post.
        case reviewEdit = "review.edit"
        /// Protocol 2: `workingTree` false on `review.source` (#291) reads the commit side only
        /// (`uncommittedPending`), so the page shows it before the working-tree scan ends.
        case reviewSourceWorkingTree = "review.source.workingTree"
        /// Protocol 2: read the inferred link to the PR of a guide's own checkout (#377).
        case reviewPullRequest = "review.pullRequest"
        /// `host.restartInfo` and `host.restart` (#289): the Mac app quits and starts again from
        /// its installed bundle. Only the Mac app lists it; ymuxd and older Macs don't.
        case hostRestart = "host.restart"
        /// `archived` on `projects.list`'s projects and on workspace projects (#298): the user
        /// archived the project in ymux, so a client's New goal leaves it out until asked to show it.
        case projectsArchived = "projects.archived"
        /// Protocol 2: `move.*` (#307): the host takes part in moving a goal to or from the Mac,
        /// and `WorkspaceGoal.move` marks goals that are moving or moved. Only ymuxd lists it:
        /// the Mac app never takes a goal over the network.
        case goalMove = "goal.move"
        /// Protocol 2: reviews are sidebar items of their own (#309). `review.set` `removed` can
        /// mark a goal's last listed review done; `repliesSeen` with a `guideID` clears that
        /// review's unseen mark only; and a guide carries its own (`unseenAt`).
        case reviewSidebar = "review.sidebar"
        /// Protocol 2: `localTask.*` and `WorkspaceGoal.localTasks` (#313): a lead on this host can ask
        /// the Mac to do one step with a local agent, which the user approves there. Only ymuxd lists it.
        case goalLocalTasks = "goal.localTasks"
        /// `finishedAt` on `WorkspaceArtifact` and on `goal.get`'s artifacts (#316): the entry
        /// was marked finished, so a client lists it in a collapsed Finished section. A client of
        /// an older host gets none, which means every entry is current, as it was.
        case artifactsFinished = "artifacts.finished"
        /// Pin dates on artifacts and protocol 2's pin, remove and undo methods (#374).
        case artifactsEdit = "artifacts.edit"
        /// Goal-scoped app references, snapshots and protocol 2 metadata edits.
        case artifactsApps = "artifacts.apps"
        /// Fresh leads at idle (#314): `goal.setFreshLead`, `freshLead`/`freshLeadThreshold` on
        /// workspace goals, and `contextTokens`/`replacedReason` on workspace sessions.
        case goalFreshLead = "goal.freshLead"
        /// Also accepts a threshold in goal.setFreshLead and allows on to be omitted.
        case goalFreshLeadThreshold = "goal.freshLeadThreshold"
        /// Protocol 2: review names (#320). `review.set` `renamed` sets the reviewer's name for a
        /// review (`name`; none resets it), and a guide carries the lead's `title` and the
        /// reviewer's `userTitle`. An older host refuses `renamed`.
        case reviewNames = "review.names"
        /// Protocol 2: hiding reviews (#323). `review.set` `hidden` (`on`) takes a review off the
        /// sidebar, or puts it back, and a guide carries `hiddenAt`. Unlike `removed` (done), a new
        /// version or an agent reply leaves it hidden. An older host refuses `hidden`.
        case reviewHide = "review.hide"
        /// Protocol 2: the reviewer can reorder a goal's guides with compare-and-save.
        case reviewReorder = "review.reorder"
        /// Attachments in the goal manager's discussion (#325): `attachments` on `manager.message`
        /// (images, as on `goal.reply`) and `manager.attachment`, which reads the files its entries
        /// link. An older host ignores `attachments` and would post only the text, so a client
        /// offers photos for the goal manager only when its host lists this.
        case managerAttachments = "manager.attachments"
        /// Inline apps (#356): `app.state`, `app.setState` and `app.reload`, and `goal.attachment` and
        /// `manager.attachment` reading the apps' snapshots. An older host has none of them, so a
        /// client shows an app block as a note to update the host instead of running it.
        case inlineApps = "apps"
        /// The Mac's sidebar groups (#373), which replaced Starred: `groups` on `goals.list` and
        /// `goals.changed`, `groupID` on goal summaries, and `goal.setGroup`. Without it a client
        /// shows Starred from `starred`, which a host with it sets for a goal in any group.
        case goalGroups = "goal.groups"
        /// A goal's agents and typing into one (#396): `agents` on goal summaries and `session.prompt`,
        /// which hands the user's exact text to the agent as its terminal would.
        case sessionPrompt = "session.prompt"
        /// A request's fixed answers (#400): `actionChoices` on goal summaries, workspace goals and
        /// discussion entries. A client shows them as buttons whose tap is an ordinary
        /// `goal.replyToAction`, so it needs nothing else from the host; without the field it shows
        /// the request's text, as before.
        case goalActionChoices = "goal.actionChoices"
        /// Triggers (HostTriggers.swift): `trigger.list`, `trigger.decide` (approve, reject, revoke
        /// or delete exactly the version shown) and `trigger.runOnce`. A client of an older host
        /// shows no Triggers section; `WorkspaceCheck.trigger` is nil there.
        case triggers
        /// Approval cards show the host variable names a script requests.
        case triggerEnv = "trigger.env"
        /// Protocol 2 (#452): `review.postPlan` and `review.post` post a review's comments to its pull
        /// request with the host's `gh` login, and `review.proofread` asks the lead to check them.
        /// A guide's comments carry `proofreadAt`, and the reviewer can reply under a comment kept to
        /// post once the lead has answered in its thread. An older host has none of them.
        case reviewPost = "review.post"
        /// A Mac reports review pages and drafts over v2. A phone can check a review link over v1.
        case reviewPresence = "review.presence", reviewAvailability = "review.availability"
        /// Protocol 2 (#477): `deniedCallLinks` on workspace goals, `deniedCalls` on sessions and
        /// `goal.allowDeniedCall`. Only ymuxd lists it. A Mac whose window has the buttons lists it in
        /// its own hello, and ymuxd offers its leads such requests only then.
        case goalDeniedCalls = "goal.deniedCalls"
    }
    /// What this host supports beyond protocol 1's original methods.
    public static let features = Feature.allCases.map(\.rawValue)

    public enum Event: String, Sendable {
        case goalsChanged = "goals.changed", discussionAppended = "goal.discussion.appended"
        /// Entries edited or deleted in place, sent whole (a deleted one has `deletedAt`).
        case discussionChanged = "goal.discussion.changed"
        /// Version 2: the workspace's goals, agents and host state (`WorkspaceChanged`).
        case workspaceChanged = "workspace.changed"
        /// The goal manager (feature `managerDiscussion`; version 1 subscribers).
        // Separate names keep older clients' single discussion on the default manager.
        case quickChatListChanged = "quickChat.list.changed"
        case managerListChanged = "manager.list.changed"
        case managerConversationAppended = "manager.conversation.appended", managerConversationCleared = "manager.conversation.cleared"
        case managerChanged = "manager.changed", managerDiscussionAppended = "manager.discussion.appended", managerDiscussionCleared = "manager.discussion.cleared"
        /// A terminal's output and its end (HostTerminal.swift); outside the revision order.
        case terminalOutput = "terminal.output", terminalEnded = "terminal.ended"
        /// Live native structured feed snapshot for protocol-driven agents; outside the revision order.
        case sessionFeed = "session.feed"
        /// The same with only what changed, for a client that asked with `SessionFeedRequest.changes`.
        case sessionFeedChanged = "session.feed.changed"
    }

    /// Error codes. `rejected` carries the coordinator's own validation message.
    public enum ErrorCode: String, Sendable {
        case badRequest = "bad_request", unknownMethod = "unknown_method", helloRequired = "hello_required"
        case unsupportedProtocol = "unsupported_protocol", notFound = "not_found", badCursor = "bad_cursor"
        case requestConflict = "request_conflict", rejected, forbidden
    }

    // MARK: Requests

    public struct Hello: Codable, Sendable { public var protocols: [Int]; public var client: String?
        /// `Feature` raw values that the host has to know the client has; older hosts ignore them.
        public var features: [String]?
        /// Version 1 unless a client asks for more: the Mac client asks for 2.
        public init(protocols: [Int] = [1], client: String? = nil, features: [String]? = nil) { self.protocols = protocols; self.client = client; self.features = features } }
    public struct GoalRef: Codable, Sendable, Equatable { public var goalID: String; public init(goalID: String) { self.goalID = goalID } }
    /// One of a goal's agents still running, as the Mac's Mark as Done question lists it (#269).
    public struct RunningAgent: Codable, Sendable, Equatable, Identifiable {
        public var sessionID: String; public var title: String
        /// "Lead" or "Worker", with " of <subgoal>" for a subgoal's agent.
        public var role: String
        /// "Working", "Waiting for your answer", "Background task: …" or "Starting".
        public var activity: String
        public var id: String { sessionID }
        public init(sessionID: String, title: String, role: String, activity: String) { self.sessionID = sessionID; self.title = title; self.role = role; self.activity = activity }
    }
    /// `goal.runningAgents`: the goal's lead and workers, and its subgoals', running now.
    public struct RunningAgents: Codable, Sendable, Equatable {
        public var goalID: String; public var agents: [RunningAgent]
        public init(goalID: String, agents: [RunningAgent]) { self.goalID = goalID; self.agents = agents }
    }
    public struct DiscussionQuery: Codable, Sendable {
        public var goalID: String; public var before: String?; public var limit: Int?
        public init(goalID: String, before: String? = nil, limit: Int? = nil) { self.goalID = goalID; self.before = before; self.limit = limit }
    }
    public struct Reply: Codable, Sendable, Equatable {
        public var goalID: String; public var text: String; public var requestID: String
        /// Images and files the host stores with the discussion and links at the end of
        /// the text (`attachments` for PNGs, `attachments.files` for named files).
        public var attachments: [Attachment]?
        public init(goalID: String, text: String, requestID: String, attachments: [Attachment]? = nil) { self.goalID = goalID; self.text = text; self.requestID = requestID; self.attachments = attachments }
    }
    public struct ActionReply: Codable, Sendable, Equatable {
        public var goalID: String; public var action: String; public var text: String; public var requestID: String
        public var attachments: [Attachment]?
        public init(goalID: String, action: String, text: String, requestID: String, attachments: [Attachment]? = nil) { self.goalID = goalID; self.action = action; self.text = text; self.requestID = requestID; self.attachments = attachments }
    }
    /// A reply attachment; `data` is base64 in JSON. Unnamed attachments are PNG images.
    /// Named files require `attachments.files`; old clients omit `filename` and remain compatible.
    public struct Attachment: Codable, Sendable, Equatable {
        public var type: String; public var data: Data
        public var filename: String?
        public init(type: String = Attachment.png, data: Data, filename: String? = nil) { self.type = type; self.data = data; self.filename = filename }
        public static let png = "image/png"
        /// The most a reply may carry, as the Mac's paste allows.
        public static let maximumCount = 20
        /// One request is one WebSocket message, which the phone listener caps at 16 MB;
        /// base64 makes the bytes a third larger.
        public static let maximumTotalBytes = 11 * 1024 * 1024
    }
    /// `goal.attachment`: part of a file the goal's discussion or description links as
    /// `assets/…` or, with `linkedFiles`, a `file:` URL. `offset` defaults to 0 and `length` to (and at most) `AttachmentChunk.maximumLength`.
    public struct AttachmentQuery: Codable, Sendable, Equatable {
        public var goalID: String; public var path: String; public var offset: Int?; public var length: Int?
        /// Instead of a discussion's link: a file artifact of the goal, named by its `url`
        /// (feature `artifactFiles`). `path` is then the file's path, for the answer.
        public var artifact: String?
        public init(goalID: String, path: String, offset: Int? = nil, length: Int? = nil, artifact: String? = nil) { self.goalID = goalID; self.path = path; self.offset = offset; self.length = length; self.artifact = artifact }
    }
    public struct ActionCompletion: Codable, Sendable, Equatable {
        public var goalID: String; public var action: String; public var requestID: String
        public init(goalID: String, action: String, requestID: String) { self.goalID = goalID; self.action = action; self.requestID = requestID }
    }
    public struct NewGoal: Codable, Sendable, Equatable {
        public var title: String; public var detail: String; public var projectIDs: [String]
        /// A `models.list` ID; nil lets ymux choose, as the New goal sheet's default does.
        public var model: String?
        /// With no project, ask the lead to create one (the sheet's "New project").
        public var newProject: Bool?
        public var requestID: String
        /// `human` with `humanAction`: the user goes first (New goal's "You go first"); nil
        /// or `agent`, the lead starts. Feature `goal.create.workState` (#282); an older host
        /// ignores them, so a client checks the feature before sending `human`.
        public var workState: String?
        public var humanAction: String?
        /// The ID of an existing goal on this host. Send only with `goal.sideGoals`.
        public var spunOffFrom: String?
        public init(title: String, detail: String = "", projectIDs: [String] = [], model: String? = nil, newProject: Bool? = nil, requestID: String, workState: String? = nil, humanAction: String? = nil, spunOffFrom: String? = nil) {
            self.title = title; self.detail = detail; self.projectIDs = projectIDs; self.model = model; self.newProject = newProject; self.requestID = requestID
            self.workState = workState; self.humanAction = humanAction; self.spunOffFrom = spunOffFrom
        }
    }

    // MARK: Results

    public struct HelloResult: Codable, Sendable, Equatable {
        public var `protocol`: Int; public var hostName: String; public var ymuxVersion: String
        /// Stable for this data directory.
        public var hostID: String
        /// New each time the host starts; revisions restart with it.
        public var instanceID: String
        public var revision: Int
        /// `Feature` raw values this host supports; nil from a host older than features.
        public var features: [String]?

        public init(`protocol`: Int, hostName: String, ymuxVersion: String, hostID: String, instanceID: String, revision: Int, features: [String]? = nil) { self.`protocol` = `protocol`; self.hostName = hostName; self.ymuxVersion = ymuxVersion; self.hostID = hostID; self.instanceID = instanceID; self.revision = revision; self.features = features }
        public func supports(_ feature: Feature) -> Bool { features?.contains(feature.rawValue) == true }
    }
    public struct Subscribed: Codable, Sendable, Equatable { public var revision: Int
        public init(revision: Int) { self.revision = revision }
    }

    /// One goal as the sidebar shows it, computed from the same `WorkspaceProjection` summaries.
    public struct GoalSummary: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var title: String
        public var parentID: String?
        /// "active", "snoozed" or "done"; `viewStatus` is how the sidebar groups it.
        public var status: String
        public var viewStatus: String
        /// The sidebar's `GoalPhase`: needsYou, working, waiting, idle, snoozed, done; `phaseTitle` is its label.
        public var phase: String
        public var phaseTitle: String
        public var needsYouCount: Int
        public var humanActions: [String]
        /// The sidebar's unread state: new agent posts or review replies since the user looked.
        public var unseen: Bool
        public var unseenUpdates: Bool
        public var unseenReviewReplies: Bool
        public var running: Bool
        public var starred: Bool
        public var attentionNote: String?
        public var projectIDs: [String]
        public var projectName: String?
        public var lead: Lead?
        /// Position in the sidebar's goal order.
        public var order: Int
        public var updatedAt: Date
        public var finishedAt: Date?
        /// When the newest discussion entry was added: a post, a reply, or a status change
        /// the discussion records. Nil from an older host; use `updatedAt` then.
        public var lastActivityAt: Date?
        /// Feature `goal.background` (#279): the goal (or its top-level goal) runs in the background.
        public var background: Bool? = nil
        /// The sidebar lists it in Background now: it runs in the background and doesn't need you. From a
        /// host with `goal.background.activity` (#295) that includes while it works, until it has a problem;
        /// an older host leaves out a goal that works.
        public var inBackground: Bool? = nil
        /// Feature `goal.background.activity` (#295): a background goal's agents are at work or about to be
        /// (a turn, background tasks, or work not yet handed to them). Background's header counts these.
        public var busy: Bool? = nil
        /// Feature `goal.background.activity`: why a background goal left Background, one reason per line.
        public var backgroundProblem: String? = nil
        /// Feature `goal.background.activity`: its lead closed it in the background without it ever needing
        /// the user; listed under Background's closed runs instead of Done.
        public var closedInBackground: Bool? = nil
        /// Feature `goal.background.activity`: `backgroundProblem` already says what `attentionNote` says,
        /// so a client shows the problem alone. An older client shows both.
        public var attentionNoteInProblem: Bool? = nil
        /// Feature `goal.groups` (#373): the sidebar group the Mac shows the goal in (its own,
        /// else its parent's), by `GoalGroupInfo.id`; nil when it's in none.
        public var groupID: String? = nil
        /// Feature `session.prompt` (#396): the goal's lead and workers, and its subgoals', with what
        /// each is doing; nil from an older host.
        public var agents: [AgentStatus]? = nil
        /// Feature `goal.actionChoices` (#400): the fixed answers of open requests, by the request's text.
        public var actionChoices: [String: ActionChoices]? = nil
        /// Feature `attention.nativeApprovals`: open protocol-level approval requests for this goal's agents.
        public var pendingApprovals: [PendingApproval]? = nil
        /// Feature `attention.nativeApprovals`: open requests that a client from before this field would show wrong or
        /// in part (`PendingApproval.isPlain`): questions, file changes, wider permissions, and approvals only the
        /// agent's terminal takes.
        public var pendingRequests: [PendingApproval]? = nil

        public init(id: String, title: String, parentID: String? = nil, status: String, viewStatus: String, phase: String, phaseTitle: String, needsYouCount: Int, humanActions: [String], unseen: Bool, unseenUpdates: Bool, unseenReviewReplies: Bool, running: Bool, starred: Bool, attentionNote: String? = nil, projectIDs: [String], projectName: String? = nil, lead: Lead? = nil, order: Int, updatedAt: Date, finishedAt: Date? = nil, lastActivityAt: Date? = nil, background: Bool? = nil, inBackground: Bool? = nil) { self.background = background; self.inBackground = inBackground; self.id = id; self.title = title; self.parentID = parentID; self.status = status; self.viewStatus = viewStatus; self.phase = phase; self.phaseTitle = phaseTitle; self.needsYouCount = needsYouCount; self.humanActions = humanActions; self.unseen = unseen; self.unseenUpdates = unseenUpdates; self.unseenReviewReplies = unseenReviewReplies; self.running = running; self.starred = starred; self.attentionNote = attentionNote; self.projectIDs = projectIDs; self.projectName = projectName; self.lead = lead; self.order = order; self.updatedAt = updatedAt; self.finishedAt = finishedAt; self.lastActivityAt = lastActivityAt }
    }
    public struct Lead: Codable, Sendable, Equatable {
        public var sessionID: String; public var title: String
        /// The session's `AgentPhase`: needsYou, running, waiting, idle, unknown.
        public var phase: String; public var phaseTitle: String

        public init(sessionID: String, title: String, phase: String, phaseTitle: String) { self.sessionID = sessionID; self.title = title; self.phase = phase; self.phaseTitle = phaseTitle }
    }
    public struct GoalsList: Codable, Sendable, Equatable { public var revision: Int; public var goals: [GoalSummary]
        /// Feature `goal.groups` (#373): the Mac's sidebar groups in their order; nil from an older host.
        public var groups: [GoalGroupInfo]?
        public var usageLimits: UsageLimits?
        public init(revision: Int, goals: [GoalSummary], groups: [GoalGroupInfo]? = nil, usageLimits: UsageLimits? = nil) { self.usageLimits = usageLimits; self.revision = revision; self.goals = goals; self.groups = groups }
    }
    /// One of the Mac's sidebar groups (#373).
    public struct GoalGroupInfo: Codable, Sendable, Equatable, Identifiable {
        public var id: String; public var name: String
        public init(id: String, name: String) { self.id = id; self.name = name }
    }

    public struct GoalDetail: Codable, Sendable, Equatable {
        public var summary: GoalSummary
        public var detail: String
        public var workState: String
        public var checks: [Check]
        public var completionEvidence: String
        public var artifacts: [Artifact]
        public var sessions: [SessionSummary]

        public init(summary: GoalSummary, detail: String, workState: String, checks: [Check], completionEvidence: String, artifacts: [Artifact], sessions: [SessionSummary]) { self.summary = summary; self.detail = detail; self.workState = workState; self.checks = checks; self.completionEvidence = completionEvidence; self.artifacts = artifacts; self.sessions = sessions }
    }
    public struct Check: Codable, Sendable, Equatable { public var id: String; public var condition: String; public var method: String; public var nextCheck: Date
        public init(id: String, condition: String, method: String, nextCheck: Date) { self.id = id; self.condition = condition; self.method = method; self.nextCheck = nextCheck }
    }
    public struct Artifact: Codable, Sendable, Equatable { public var title: String; public var url: String
        /// When the entry was marked finished (#316, feature `artifacts.finished`); nil while current.
        public var finishedAt: Date?
        public var pinnedAt: Date?
        public var detail: String?
        public var worktree: String?
        public var appSnapshot: String?
        public var appSource: String?
        public init(title: String, url: String, finishedAt: Date? = nil, pinnedAt: Date? = nil, detail: String? = nil,
                    worktree: String? = nil, appSnapshot: String? = nil, appSource: String? = nil) {
            self.title = title; self.url = url; self.finishedAt = finishedAt; self.pinnedAt = pinnedAt
            self.detail = detail; self.worktree = worktree; self.appSnapshot = appSnapshot; self.appSource = appSource
        }
    }
    public struct SessionSummary: Codable, Sendable, Equatable {
        public var id: String; public var title: String; public var isLead: Bool; public var provider: String; public var model: String?
        public var phase: String; public var phaseTitle: String

        public init(id: String, title: String, isLead: Bool, provider: String, model: String? = nil, phase: String, phaseTitle: String) { self.id = id; self.title = title; self.isLead = isLead; self.provider = provider; self.model = model; self.phase = phase; self.phaseTitle = phaseTitle }
    }
    public struct GoalResult: Codable, Sendable, Equatable { public var revision: Int; public var goal: GoalDetail
        /// Keeps the phone's cached first card current even when it is outside the newest page.
        public var editedDescription: Entry?
        public init(revision: Int, goal: GoalDetail, editedDescription: Entry? = nil) {
            self.revision = revision; self.goal = goal; self.editedDescription = editedDescription
        }
    }

    /// Presentation metadata for a goal discussion post.
    public struct ContextResend: Codable, Sendable, Equatable {
        public var sentAt: Date
        public var reasons: [String]
        public var bytes: Int
        public var earlierTurn: Bool

        public init(sentAt: Date, reasons: [String], bytes: Int, earlierTurn: Bool) {
            self.sentAt = sentAt
            self.reasons = reasons
            self.bytes = bytes
            self.earlierTurn = earlierTurn
        }
    }

    public struct Entry: Codable, Sendable, Equatable, Identifiable {
        public var id: String; public var author: String; public var authorID: String; public var kind: String
        /// Markdown source; clients render it.
        public var markdown: String
        public var actions: [String]; public var quotedAction: String?
        public var createdAt: Date; public var editedAt: Date?; public var deletedAt: Date?; public var revision: Int
        /// Feature `goal.actionChoices` (#400): the fixed answers `actions` had when they were asked, by text.
        public var actionChoices: [String: ActionChoices]? = nil
        public var contextResends: [ContextResend]? = nil
        /// The model the agent that wrote it had when it posted (v1 and v2). Absent for people, ymux and posts from before it was recorded.
        public var model: String? = nil

        public init(id: String, author: String, authorID: String, kind: String, markdown: String, actions: [String], quotedAction: String? = nil, createdAt: Date, editedAt: Date? = nil, deletedAt: Date? = nil, revision: Int) { self.id = id; self.author = author; self.authorID = authorID; self.kind = kind; self.markdown = markdown; self.actions = actions; self.quotedAction = quotedAction; self.createdAt = createdAt; self.editedAt = editedAt; self.deletedAt = deletedAt; self.revision = revision }
    }
    public struct Discussion: Codable, Sendable, Equatable {
        public var revision: Int; public var goalID: String
        /// Newest first.
        public var entries: [Entry]
        /// Pass as `before` for the next older page; nil at the start of the discussion.
        public var before: String?
        public var total: Int

        public init(revision: Int, goalID: String, entries: [Entry], before: String? = nil, total: Int) { self.revision = revision; self.goalID = goalID; self.entries = entries; self.before = before; self.total = total }
    }
    /// Part of an attachment. `size` is the whole file's; read on from `offset + data.count`.
    public struct AttachmentChunk: Codable, Sendable, Equatable {
        public var goalID: String; public var path: String
        /// `image/png`, `image/jpeg`, … by the file's extension, else `application/octet-stream`.
        public var type: String
        public var size: Int; public var offset: Int; public var data: Data
        public init(goalID: String, path: String, type: String, size: Int, offset: Int, data: Data) { self.goalID = goalID; self.path = path; self.type = type; self.size = size; self.offset = offset; self.data = data }
        /// 1 MB a response, so a download doesn't hold up the connection's other requests for long.
        public static let maximumLength = 1024 * 1024
    }
    public struct Project: Codable, Sendable, Equatable { public var id: String; public var name: String
        /// True when the user archived it in ymux (feature `projects.archived`, #298); omitted otherwise.
        public var archived: Bool?
        public var isArchived: Bool { archived == true }
        public init(id: String, name: String, archived: Bool? = nil) { self.id = id; self.name = name; self.archived = archived }
    }
    public struct Projects: Codable, Sendable, Equatable { public var projects: [Project]
        public init(projects: [Project]) { self.projects = projects }
    }
    public struct Model: Codable, Sendable, Equatable { public var id: String; public var label: String; public var provider: String; public var model: String; public var effort: String
        public init(id: String, label: String, provider: String, model: String, effort: String) { self.id = id; self.label = label; self.provider = provider; self.model = model; self.effort = effort }
    }
    public struct Models: Codable, Sendable, Equatable { public var models: [Model]
        /// Provider discovery problems from models.refresh; absent on older hosts.
        public var warnings: [String]?
        public init(models: [Model], warnings: [String]? = nil) { self.models = models; self.warnings = warnings }
    }

    /// What a command did. `duplicate` is true when an earlier request with the same
    /// `requestID` already did it; then nothing happened again.
    public struct CommandResult: Codable, Sendable, Equatable {
        /// sent, replied, sent_as_message (the action had closed), completed, action_gone, created, seen, updated.
        /// `scheduledGoal.runNow` answers created, with the new goal's ID.
        public var outcome: String
        public var duplicate: Bool
        public var entryID: String?
        public var goalID: String?

        public init(outcome: String, duplicate: Bool, entryID: String? = nil, goalID: String? = nil) { self.outcome = outcome; self.duplicate = duplicate; self.entryID = entryID; self.goalID = goalID }
    }

    // MARK: Events

    public struct GoalsChanged: Codable, Sendable, Equatable { public var revision: Int; public var changed: [GoalSummary]; public var removed: [String]
        /// Feature `goal.groups` (#373): every group, in order, when any was added, renamed,
        /// moved or deleted; nil when they didn't change.
        public var groups: [GoalGroupInfo]?
        public var usageLimits: UsageLimits?
        public var usageLimitsCleared: Bool?
        public init(revision: Int, changed: [GoalSummary], removed: [String], groups: [GoalGroupInfo]? = nil, usageLimits: UsageLimits? = nil) { self.usageLimits = usageLimits; self.revision = revision; self.changed = changed; self.removed = removed; self.groups = groups }
    }
    public struct DiscussionAppended: Codable, Sendable, Equatable { public var revision: Int; public var goalID: String; public var entries: [Entry]
        public init(revision: Int, goalID: String, entries: [Entry]) { self.revision = revision; self.goalID = goalID; self.entries = entries }
    }
    public struct DiscussionChanged: Codable, Sendable, Equatable { public var revision: Int; public var goalID: String; public var entries: [Entry]
        public init(revision: Int, goalID: String, entries: [Entry]) { self.revision = revision; self.goalID = goalID; self.entries = entries }
    }

    /// A refused request. Its description is the host's message, so the Mac shows the
    /// host's reason ("The agent's terminal didn't start") rather than a type name (#275).
    public struct Failure: Error, LocalizedError, Codable, Sendable, Equatable {
        public var code: String; public var message: String
        public init(_ code: ErrorCode, _ message: String) { self.code = code.rawValue; self.message = message }
        public var errorDescription: String? { message }
    }
}

/// JSON coding for the host API: dates are ISO 8601 with fractional seconds. Each
/// encoder or decoder belongs to one thread or serial queue.
public enum HostJSON {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder(), formatter = HostISO8601(fractional: true)
        encoder.dateEncodingStrategy = .custom { date, encoder in var c = encoder.singleValueContainer(); try c.encode(formatter.string(from: date)) }
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder(), fractional = HostISO8601(fractional: true), whole = HostISO8601()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = fractional.date(from: text) ?? whole.date(from: text) else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not an ISO 8601 date: \(text)")) }
            return date
        }
        return decoder
    }
}

/// The envelopes, shared with the host (YmuxCore) but not part of the public API.
/// `AnyHostEncodable` lets one response type carry any result.
package struct HostRequestHeader: Decodable { package var id: String?; package var method: String? }
package struct HostRequestParams<P: Decodable>: Decodable { package var params: P }
package struct HostResponse: Encodable, Sendable {
    package var id: String?; package var result: AnyHostEncodable?; package var error: HostAPI.Failure?
    package init(id: String?, result: AnyHostEncodable? = nil, error: HostAPI.Failure? = nil) { self.id = id; self.result = result; self.error = error }
}
package struct HostEventMessage<P: Encodable & Sendable>: Encodable, Sendable {
    package var event: String; package var params: P
    package init(event: String, params: P) { self.event = event; self.params = params }
}
package struct AnyHostEncodable: Encodable, Sendable {
    package let value: any Encodable & Sendable
    package init(value: any Encodable & Sendable) { self.value = value }
    package func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
/// A line the client reads: a response (`id`) or an event (`event`).
struct HostIncomingHeader: Decodable { var id: String?; var event: String?; var error: HostAPI.Failure? }
struct HostResultEnvelope<R: Decodable>: Decodable { var result: R }
struct HostEventEnvelope<P: Decodable>: Decodable { var params: P }
