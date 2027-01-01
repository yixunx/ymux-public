import Foundation
import YmuxProtocol
#if canImport(Combine)
import Combine
#endif

/// A host a page shows and acts on (docs/architecture.md, "Workspace host").
///
/// A page renders a goal from some host and performs actions on it without knowing
/// whether that host is the in-process `Coordinator` or, in step 6 of the remote plan,
/// a remote `ymuxd`. It reads `view`, redraws when what it read changes (`tracking`, which
/// follows `changes`, #121), and calls the actions below.
///
/// Actions keep the local host's timing: what was synchronous stays synchronous, so a
/// reply still clears its draft in the same tick (a remote host will need its own
/// semantics, noted on each group). Host-local configuration, lifecycle and test
/// harnesses keep using `Coordinator` directly.
@MainActor public protocol WorkspaceHost: WorkspaceClientHints, WorkspaceFeedback, WorkspaceGoalActions, WorkspaceDiscussionActions, WorkspaceAgentActions, WorkspaceReviewActions, WorkspaceReviewSources, WorkspaceScheduleActions, WorkspaceTriggerActions, WorkspaceDrafts, WorkspaceChats, WorkspaceLocalFiles, WorkspacePreferences {
    /// The workspace as a value, current until `changes` fires again.
    var view: WorkspaceView { get }
    /// Fires before anything `view` shows changes (an `ObservableObject`'s `objectWillChange`).
    var changes: ObservableObjectPublisher { get }
    /// Whether the user is typing, for work that waits for a pause (the sidebar's projection).
    var viewRefresh: ViewRefresh { get }
    /// What the window's bodies read of `view`, which redraws each when that changes.
    var tracking: ViewTracking { get }
    /// The sidebar's per-goal summaries, recomputed from `view` once per change.
    var projection: WorkspaceProjection { get }
    /// Streaming output of running turns, apart from `view` so it redraws only what shows it (#112).
    var liveOutput: LiveOutput { get }
}

/// What a client tells its host, and how it hears back (docs/architecture.md, "Client state").
/// A remote host (`RemoteHost`) keeps them for this client, and tells agent posts from
/// the host API's discussion events.
@MainActor public protocol WorkspaceClientHints: AnyObject {
    /// Registers a client's listener for `ClientEvent`s (`client` is its `clientID`); returns its token.
    func addClientListener(client: String, _ listener: @escaping (ClientEvent) -> Void) -> UUID
    func removeClientListener(_ token: UUID)
    /// Which goals' discussions and which reviews (guide IDs, #309) this client shows.
    func reportViewing(client: String, goals: Set<String>, reviews: Set<String>)
    /// Whether the reviewer has unsent text in a review composer on this Mac.
    func reportReviewDraft(guideID: String, hasText: Bool)
    /// Sessions this client wants restored first after a restart.
    var prioritizedSessionIDs: [String] { get set }
    /// Registers a listener for agents' posts to goals' discussions, after each is saved
    /// (the Mac shows a notification); returns its token. A remote host calls it for posts
    /// its events bring.
    func addAgentPostListener(_ listener: @escaping (Goal, GoalLedgerEntry) -> Void) -> UUID
    func removeAgentPostListener(_ token: UUID)
}

/// The host's own problems for the window to show (a failed recovery, an inconsistent
/// store). An action's failure belongs to the client that acted: `WorkspaceUIState`'s
/// `perform` and `errorMessage` (step 6b).
@MainActor public protocol WorkspaceFeedback: AnyObject {
    var errorMessage: String? { get set }
}

/// Changing goals: status, order, nesting, projects, lead, artifacts, pins, and creating
/// them. Locally each applies and saves before it returns, and the next `view` shows it.
/// Step 6: each becomes a host-API command with a request ID; a remote host applies it
/// and the client sees the result in a change event. Synchronous calls then return once
/// the command is queued, and a refusal arrives as an error afterwards.
@MainActor public protocol WorkspaceGoalActions: AnyObject {
    func assignManager(_ id: String, parentID: String, expectedRevision: Int) throws
    func moveGoal(_ id: String, direction: Int, among visibleIDs: [String]) throws
    func pinSession(_ sessionID: String?, forGoal goalID: String) throws
    func requestGoalReview(_ id: String) throws
    func setGoalStatus(_ id: String, status: String, until: Date?, now: Date) throws
    /// The goal's lead and workers (its subgoals' too) still running (#269), which Mark as
    /// Done asks about. A remote host's are what its last snapshot showed.
    func agentsRunning(finishing goalID: String) -> [Session]
    /// Mark as Done after that question: `stopAgents` also interrupts the agents running
    /// now (a remote host needs feature `goal.stopAgents`). Returns their IDs.
    @discardableResult func markGoalDone(_ id: String, stopAgents: Bool, now: Date) throws -> [String]
    func delegateGoal(_ id: String, expectedRevision: Int, caller: String, modelChoice: ModelChoice?) async throws -> String
    /// Ends the goal's lead agent's process and starts it again on the same conversation.
    func restartGoalLead(_ goalID: String) async throws
    func setGoalArtifactPinned(_ goalID: String, artifactID: String, pinned: Bool, expectedRevision: Int) async throws
    func removeGoalArtifact(_ goalID: String, artifactID: String, expectedRevision: Int) async throws -> UUID
    func undoGoalArtifactRemoval(_ goalID: String, token: UUID) async throws
    func deleteGoalArtifact(_ goalID: String, artifactID: String, expectedRevision: Int) throws
    func editGoalArtifact(_ goalID: String, artifactID: String, title: String, link: String, detail: String, expectedRevision: Int) throws
    /// Mark as Finished / Mark as Unfinished on the Artifacts tab (#316).
    func setGoalArtifactsFinished(_ goalID: String, artifactIDs: [String], finished: Bool, expectedRevision: Int, now: Date) throws
    func setGoalStarred(_ id: String, _ starred: Bool)
    /// Moves a top-level goal into or out of the background (#279).
    func setGoalBackground(_ id: String, _ background: Bool, now: Date) throws
    var canDismissBackgroundProblems: Bool { get }
    @discardableResult func dismissBackgroundProblem(_ rootID: String, key: String) throws -> Bool
    /// Start a Fresh Lead When Idle (#314).
    var canSetGoalFreshLead: Bool { get }
    var canSetGoalFreshLeadThreshold: Bool { get }
    func setGoalFreshLead(_ id: String, _ on: Bool?, threshold: Int?) throws
    func renameGoal(_ id: String, title: String, expectedRevision: Int) throws
    func setGoalProjects(_ id: String, projectIDs: [String], expectedRevision: Int) throws
    func setGoalParent(_ id: String, parentID: String?, expectedRevision: Int, caller: String) throws
    func setGoalRoutingInstructions(_ text: String) throws
    @discardableResult func placeGoal(_ id: String, relativeTo targetID: String, after: Bool, among visibleIDs: [String]) throws -> Bool
    @discardableResult func createGoal(title: String, detail: String, projectIDs: [String], workState: GoalWorkState, humanAction: String, modelChoice: ModelChoice?, newProject: Bool, consumingDraft: NewGoalDraft?, id: String?) throws -> Goal
    @discardableResult func createGoal(from draft: NewGoalDraft) throws -> Goal
    func messageGoalManager(_ text: String) async throws -> String
    @discardableResult func messageGoalManager(_ text: String, conversationID: String?) async throws -> String
    @discardableResult func newManagerConversation() throws -> String
    @discardableResult func closeManagerConversation(_ id: String) async throws -> String
    func useManagerConversation(_ id: String)
    func renameManagerConversation(_ id: String, name: String) throws
    @discardableResult func clearGoalManager(requestID: String?, conversationID: String?) async throws -> Bool
    func goalManagerClearBlocker(conversationID: String?) -> String?
    func markManagerDiscussionSeen(conversationID: String?)
    /// Saves the goal manager's conversation to Past Sessions, starts it a new one and empties its discussion (#280, #479).
    @discardableResult func clearGoalManager(requestID: String?) async throws -> Bool
    /// Why the goal manager can't be cleared now, or nil.
    func goalManagerClearBlocker() -> String?
    /// The user looked at the goal manager's page; its answers aren't unread any more.
    func markManagerDiscussionSeen()
    /// Quick chat's page (#303): a message (sent, or steering it while it works), Clear, its
    /// model and its unread mark.
    @discardableResult func messageQuickChat(_ text: String, conversationID: String?, entryID: String?) async throws -> String
    func newQuickChatConversation(projectID: String?) async throws -> String
    func renameQuickChatConversation(_ id: String, name: String) async throws
    @discardableResult func closeQuickChatConversation(_ id: String) async throws -> String
    @discardableResult func clearQuickChat(conversationID: String?, requestID: String?) async throws -> Bool
    func setQuickChatModel(_ choice: ModelChoice, conversationID: String?) async throws
    func quickChatClearBlocker(conversationID: String?) -> String?
    func markQuickChatDiscussionSeen(conversationID: String?)
    /// The goal manager's and quick chat's earlier conversations (#479, PastSessions.swift).
    func pastSessions(_ kind: SessionDiscussionKind) async throws -> [PastSession]
    func searchPastSessions(_ kind: SessionDiscussionKind, query: String) async throws -> [PastSessionMatch]
    func pastSessionEntries(_ id: String) async throws -> [GoalLedgerEntry]
    func importEarlierSessions(_ kind: SessionDiscussionKind) async
    /// Why nothing can be restored now, and why this conversation can't be at all; or nil.
    func restoreBlocker(_ kind: SessionDiscussionKind) -> String?
    func restoreProblem(_ past: PastSession) async -> String?
    func restorePastSession(_ id: String) async throws
    func deletePastSessions(_ ids: [String], kind: SessionDiscussionKind) async throws
    func markGoalUpdatesSeen(_ id: String)
    func markGoalRepliesSeen(_ id: String)
    /// The user has looked at one review (#309).
    func markReviewGuideSeen(_ guideID: String)
    func setProjectIcon(_ id: String, iconID: String?) throws
    @discardableResult func createHomeProject() throws -> Project
}
/// What the coordinator's own functions default, filled in.
public extension WorkspaceGoalActions {
    @discardableResult func messageQuickChat(_ text: String, conversationID: String? = nil) async throws -> String {
        try await messageQuickChat(text, conversationID: conversationID, entryID: nil)
    }
    func clearQuickChat(conversationID: String? = nil) async throws { try await clearQuickChat(conversationID: conversationID, requestID: nil) }
    func setQuickChatModel(_ choice: ModelChoice) async throws { try await setQuickChatModel(choice, conversationID: nil) }
    func quickChatClearBlocker() -> String? { quickChatClearBlocker(conversationID: nil) }
    func markQuickChatDiscussionSeen() { markQuickChatDiscussionSeen(conversationID: nil) }
    func setGoalStatus(_ id: String, status: String, until: Date? = nil) throws { try setGoalStatus(id, status: status, until: until, now: Date()) }
    @discardableResult func markGoalDone(_ id: String, stopAgents: Bool) throws -> [String] { try markGoalDone(id, stopAgents: stopAgents, now: Date()) }
    func delegateGoal(_ id: String, expectedRevision: Int, caller: String = "human") async throws -> String { try await delegateGoal(id, expectedRevision: expectedRevision, caller: caller, modelChoice: nil) }
    func setGoalParent(_ id: String, parentID: String?, expectedRevision: Int) throws { try setGoalParent(id, parentID: parentID, expectedRevision: expectedRevision, caller: "human") }
    func setGoalFreshLead(_ id: String, _ on: Bool) throws { try setGoalFreshLead(id, on, threshold: nil) }
    func setGoalBackground(_ id: String, _ background: Bool) throws { try setGoalBackground(id, background, now: Date()) }
    @discardableResult func createGoal(title: String, detail: String, projectIDs: [String], workState: GoalWorkState = .agent, humanAction: String = "", modelChoice: ModelChoice? = nil, newProject: Bool = false, consumingDraft: NewGoalDraft? = nil) throws -> Goal { try createGoal(title: title, detail: detail, projectIDs: projectIDs, workState: workState, humanAction: humanAction, modelChoice: modelChoice, newProject: newProject, consumingDraft: consumingDraft, id: nil) }
}

/// A goal's discussion: replies, edits and deletions, and the user's requests. Locally a
/// reply is saved before it returns, so the composer clears its draft in the same tick.
/// Step 6: a queued command with a request ID; the client keeps the draft until the host
/// confirms the reply.
@MainActor public protocol WorkspaceDiscussionActions: AnyObject {
    func completeHumanAction(_ goalID: String, action: String, now: Date, requestID: String?) throws
    /// A reply to a request that leaves the reply box's draft alone: a tap on a fixed answer (#400).
    func answerHumanAction(_ goalID: String, action: String, text: String, requestID: String) throws
    /// The user allowed a request's denied call (#477): `shown`, the text the window showed them, goes
    /// to the denied agent as their own message. A remote host sends it; this Mac asks it only once,
    /// while connected. Only the window's button calls this.
    func allowDeniedCall(_ goalID: String, call: String, similar: Bool, shown: String) async throws
    /// Why a denied call can't be allowed now; nil when it can.
    var deniedCallBlocker: String? { get }
    func editGoalLedgerComment(_ goalID: String, entryID: String, text: String, expectedRevision: Int, now: Date) throws
    func editHumanAction(_ goalID: String, action: String, to newAction: String, now: Date) throws
    /// Posts a reply with the same delivery path for editor submissions and standalone text.
    func postGoalLedgerReply(_ id: String, text: String, action: String?, clearDraft: Bool) throws
    func deleteGoalLedgerComment(_ goalID: String, entryID: String, expectedRevision: Int, now: Date) throws
}
/// What the coordinator's own functions default, filled in.
public extension WorkspaceDiscussionActions {
    func completeHumanAction(_ goalID: String, action: String, now: Date = Date()) throws { try completeHumanAction(goalID, action: action, now: now, requestID: nil) }
    func editGoalLedgerComment(_ goalID: String, entryID: String, text: String, expectedRevision: Int) throws { try editGoalLedgerComment(goalID, entryID: entryID, text: text, expectedRevision: expectedRevision, now: Date()) }
    func editHumanAction(_ goalID: String, action: String, to newAction: String) throws { try editHumanAction(goalID, action: action, to: newAction, now: Date()) }
    func postGoalLedgerReply(_ id: String, text: String, action: String? = nil) throws {
        try postGoalLedgerReply(id, text: text, action: action, clearDraft: true)
    }
    func deleteGoalLedgerComment(_ goalID: String, entryID: String, expectedRevision: Int) throws { try deleteGoalLedgerComment(goalID, entryID: entryID, expectedRevision: expectedRevision, now: Date()) }
}

/// Agents and the host's services: messages, steering, interrupts, refresh, archive, model
/// changes, answers to agents' requests (`answer`), sessions and chat drafts, the Codex
/// connection, the model catalog and project discovery. Step 6: commands to the remote
/// host; an answer goes to the host that holds the request, and `connect` and
/// `refreshModelCatalog` act on the remote host's own services.
@MainActor public protocol WorkspaceAgentActions: AnyObject {
    func archiveSettledSession(_ id: String) throws
    func interrupt(_ id: String) async throws
    /// Interrupts the turn of this Codex thread, which a restart drain waits for (`turnsBlockingDrain`, #462).
    func interruptBlockingTurn(_ threadID: String) async throws
    @discardableResult func refresh(_ id: String) async throws -> Object
    func send(_ id: String, text: String, caller: String, expectedRevision: Int?, title: String?) async throws
    func steer(_ id: String, text: String) async throws
    @discardableResult func promptSession(_ id: String, text: String, steers: Bool) async throws -> HostAPI.SessionPromptOutcome
    func inspectSession(_ request: SessionInspectRequest) async throws -> SessionInspection
    func loadSessionFeed(_ id: String) async
    var supportsFeedReload: Bool { get }
    func reloadSessionFeed(_ id: String) async
    func fullToolOutput(sessionID: String, itemID: String) -> String?
    func fullToolOutputEntry(sessionID: String, itemID: String) -> (text: String, isComplete: Bool)?
    func openInNativeTUI(_ id: String) async throws
    /// Switches between Terminal and Chat UI, or explains why the switch is blocked.
    func setHeadless(_ id: String, _ headless: Bool) async throws
    func headlessBlocker(_ id: String) -> String?
    func canArchiveSettledSession(_ s: Session) -> Bool
    func changeModel(_ id: String, to choice: ModelChoice) async throws
    func createStandaloneSession(projectID: String, readOnly: Bool, modelChoice: ModelChoice?) async throws -> String
    func createSession(projectID: String, title: String, workspace: String, manager: Bool, readOnly: Bool, parentID: String?, select: Bool, coordinatorGoalID: String?, coordinatorGeneration: Int?, standalone: Bool, modelChoice: ModelChoice?, quickChat: Bool, sideChatGoalID: String?) async throws -> String
    func postSideChatDraft(_ sessionID: String, text: String, now: Date) throws
    func acknowledge(_ id: String)
    /// Archives or unarchives a project in ymux (#298); a remote host's are changed on that host.
    func setProjectArchived(_ id: String, archived: Bool) throws
    func answer(_ request: Attention, response: Object) async throws
    func connect() async throws
    func refreshModelCatalog() async
    func discoverProjectsAsync() async
    func idleMailHold(_ id: String, now: Date) -> String?
    /// Hibernated agents (#390): start one now, end an idle one's process now, and why not.
    func wake(_ id: String, for reason: WakeReason) async throws
    func hibernateNow(_ id: String) async throws
    func startNewLead(insteadOf id: String) throws
    func hibernationBlockers(_ id: String, manual: Bool, now: Date) -> [HibernationBlocker]
}
/// What the coordinator's own functions default, filled in.
public extension WorkspaceAgentActions {
    func fullToolOutput(sessionID: String, itemID: String) -> String? { nil }
    func fullToolOutputEntry(sessionID: String, itemID: String) -> (text: String, isComplete: Bool)? {
        fullToolOutput(sessionID: sessionID, itemID: itemID).map { ($0, true) }
    }
    func send(_ id: String, text: String, caller: String = "human", expectedRevision: Int? = nil) async throws { try await send(id, text: text, caller: caller, expectedRevision: expectedRevision, title: nil) }
    @discardableResult func promptSession(_ id: String, text: String) async throws -> HostAPI.SessionPromptOutcome { try await promptSession(id, text: text, steers: true) }
    func createStandaloneSession(projectID: String, readOnly: Bool = false) async throws -> String { try await createStandaloneSession(projectID: projectID, readOnly: readOnly, modelChoice: nil) }
    func createSession(projectID: String, title: String, workspace: String, manager: Bool, readOnly: Bool = false, parentID: String? = nil, select: Bool = true, coordinatorGoalID: String? = nil, coordinatorGeneration: Int? = nil, standalone: Bool = false, modelChoice: ModelChoice? = nil, quickChat: Bool = false) async throws -> String { try await createSession(projectID: projectID, title: title, workspace: workspace, manager: manager, readOnly: readOnly, parentID: parentID, select: select, coordinatorGoalID: coordinatorGoalID, coordinatorGeneration: coordinatorGeneration, standalone: standalone, modelChoice: modelChoice, quickChat: quickChat, sideChatGoalID: nil) }
    func postSideChatDraft(_ sessionID: String, text: String) throws { try postSideChatDraft(sessionID, text: text, now: Date()) }
    func idleMailHold(_ id: String) -> String? { idleMailHold(id, now: Date()) }
    /// Why Hibernate Now can't be chosen for this agent; nil when it can.
    func hibernateNowBlocker(_ id: String) -> String? { hibernationBlockers(id, manual: true, now: Date()).first?.reason }
}

/// Guided reviews: comments, replies, verdicts, viewed steps and guide updates. Step 6:
/// commands with request IDs, like discussion replies.
@MainActor public protocol WorkspaceReviewActions: AnyObject {
    func dismissReviewComment(guideID: String, commentID: String, now: Date) throws
    /// The text of a comment waiting to be posted (#285): the reviewer's own kept comment, or their wording for an adopted agent comment.
    func editReviewComment(guideID: String, commentID: String, text: String, now: Date) async throws
    /// Deletes the reviewer's own comment kept to post (#286); nothing sent to the lead or posted.
    func deleteReviewComment(guideID: String, commentID: String, now: Date) throws
    func postReviewComment(guideID: String, version: Int, stepID: String?, anchor: ReviewAnchor?, context: Int?, text: String, keep: Bool, now: Date) async throws -> ReviewComment
    func requestReviewGuideUpdate(guideID: String, detail: String, now: Date) async throws
    func sendKeptReviewComment(guideID: String, commentID: String, now: Date) async throws
    func setReviewCommentAdopted(guideID: String, commentID: String, adopted: Bool, now: Date) throws
    func setReviewCommentResolved(guideID: String, commentID: String, resolved: Bool, now: Date) throws
    func setReviewGuideRemoved(_ guideID: String, _ removed: Bool, now: Date) throws
    /// The reviewer's name for a review (#320); nil resets it.
    func renameReviewGuide(_ guideID: String, to name: String?, now: Date) throws
    /// Why this host can't rename reviews (a remote host from before #320), or nil when it can.
    var reviewRenameUnavailable: String? { get }
    /// Hides a review from the sidebar, or shows it there again (#323).
    func setReviewGuideHidden(_ guideID: String, _ hidden: Bool, now: Date) throws
    /// Why this host can't hide reviews (a remote host from before #323), or nil when it can.
    var reviewHideUnavailable: String? { get }
    var reviewReorderUnavailable: String? { get }
    @discardableResult
    func setReviewGuideOrder(goalID: String, guideIDs: [String], expectedOrder: [String]) async throws -> Bool
    func setReviewStepViewed(guideID: String, stepID: String, fingerprint: String?) throws
    func showReviewGuide(_ guideID: String)
    func replyToReviewComment(guideID: String, commentID: String, text: String, now: Date) async throws
    /// Why this host can't post comments to the pull request or ask the lead to proofread them
    /// (#452; a remote host from before it, or offline), or nil when it can.
    var reviewPostUnavailable: String? { get }
    /// What Post would send for a guide's comments waiting to be posted (#452); posts nothing.
    func prepareReviewPost(guideID: String) async throws -> ReviewPostPlan
    /// Posts the plan the reviewer confirmed as one GitHub review, and marks its comments posted (#452).
    func postReviewComments(_ plan: ReviewPostPlan, now: Date) async throws -> ReviewPostResult
    /// Asks the lead to proofread comments waiting to be posted, all of them when `commentIDs` is empty (#452).
    func requestReviewProofread(guideID: String, commentIDs: [String], now: Date) async throws
}
/// What the coordinator's own functions default, filled in.
public extension WorkspaceReviewActions {
    func dismissReviewComment(guideID: String, commentID: String) throws { try dismissReviewComment(guideID: guideID, commentID: commentID, now: Date()) }
    func editReviewComment(guideID: String, commentID: String, text: String) async throws { try await editReviewComment(guideID: guideID, commentID: commentID, text: text, now: Date()) }
    func deleteReviewComment(guideID: String, commentID: String) throws { try deleteReviewComment(guideID: guideID, commentID: commentID, now: Date()) }
    func postReviewComment(guideID: String, version: Int, stepID: String?, anchor: ReviewAnchor?, context: Int? = nil, text: String, keep: Bool = false) async throws -> ReviewComment { try await postReviewComment(guideID: guideID, version: version, stepID: stepID, anchor: anchor, context: context, text: text, keep: keep, now: Date()) }
    func requestReviewGuideUpdate(guideID: String, detail: String) async throws { try await requestReviewGuideUpdate(guideID: guideID, detail: detail, now: Date()) }
    func sendKeptReviewComment(guideID: String, commentID: String) async throws { try await sendKeptReviewComment(guideID: guideID, commentID: commentID, now: Date()) }
    func setReviewCommentAdopted(guideID: String, commentID: String, adopted: Bool) throws { try setReviewCommentAdopted(guideID: guideID, commentID: commentID, adopted: adopted, now: Date()) }
    func setReviewCommentResolved(guideID: String, commentID: String, resolved: Bool) throws { try setReviewCommentResolved(guideID: guideID, commentID: commentID, resolved: resolved, now: Date()) }
    func setReviewGuideRemoved(_ guideID: String, _ removed: Bool) throws { try setReviewGuideRemoved(guideID, removed, now: Date()) }
    func renameReviewGuide(_ guideID: String, to name: String?) throws { try renameReviewGuide(guideID, to: name, now: Date()) }
    func setReviewGuideHidden(_ guideID: String, _ hidden: Bool) throws { try setReviewGuideHidden(guideID, hidden, now: Date()) }
    func replyToReviewComment(guideID: String, commentID: String, text: String) async throws { try await replyToReviewComment(guideID: guideID, commentID: commentID, text: text, now: Date()) }
    func postReviewComments(_ plan: ReviewPostPlan) async throws -> ReviewPostResult { try await postReviewComments(plan, now: Date()) }
    func requestReviewProofread(guideID: String, commentIDs: [String]) async throws { try await requestReviewProofread(guideID: guideID, commentIDs: commentIDs, now: Date()) }
}

/// Scheduled goals and pull request checks. Step 6: commands to the remote host.
@MainActor public protocol WorkspaceScheduleActions: AnyObject {
    func pollPullRequestWatchNow(goalID: String, checkID: String)
    @discardableResult func saveScheduledGoal(_ schedule: ScheduledGoal, expectedRevision: Int?, now: Date) throws -> ScheduledGoal
    func deleteScheduledGoal(_ id: String, expectedRevision: Int) throws
    @discardableResult func runScheduledGoalNow(_ id: String, now: Date) throws -> Goal
}
/// What the coordinator's own functions default, filled in.
public extension WorkspaceScheduleActions {
    @discardableResult func saveScheduledGoal(_ schedule: ScheduledGoal, expectedRevision: Int?) throws -> ScheduledGoal { try saveScheduledGoal(schedule, expectedRevision: expectedRevision, now: Date()) }
    @discardableResult func runScheduledGoalNow(_ id: String) throws -> Goal { try runScheduledGoalNow(id, now: Date()) }
}

/// Triggers and their approval: the Triggers tab of the Scheduled goals page. A remote
/// host's come from the host API (`trigger.list`, `trigger.decide`, `trigger.runOnce`).
@MainActor public protocol WorkspaceTriggerActions: AnyObject {
    /// The local host's triggers, current; a remote host's as last read (nil before the first
    /// read, or when the host has no triggers).
    var triggerListing: HostAPI.Triggers? { get }
    /// Script trigger versions waiting for the user, for the sidebar's badge.
    var pendingTriggerCount: Int { get }
    /// Reads a remote host's triggers again; the local host's are always current.
    func refreshTriggers() async throws
    /// The user's decision on exactly `version`: approve, reject, revoke or delete.
    func decideTrigger(id: String, version: String, decision: String, reason: String?) async throws
    func runTriggerOnce(_ run: HostAPI.TriggerRunOnce) async throws -> HostAPI.TriggerRunResult
}

/// Drafts are the client's own; the local host keeps them in its store for its in-process
/// client (#99, #116): staging is in memory, saving is coalesced off the main thread.
/// The Mac app injects its local Coordinator as the shared new-goal draft owner (#336);
/// goal reply drafts remain per-host. A remote client keeps its drafts locally.
@MainActor public protocol WorkspaceDrafts: AnyObject {
    func newGoalDraft() -> NewGoalDraft
    func stageNewGoalDraft(_ draft: NewGoalDraft)
    func discardNewGoalDraft() throws
    func goalLedgerDraft(_ id: String) -> GoalLedgerDraft
    func stageGoalLedgerDraft(_ id: String, draft: GoalLedgerDraft)
    func saveGoalLedgerDraft(_ id: String, draft: GoalLedgerDraft) throws
    func flushGoalLedgerDrafts() throws
    func discardSideChatDraft(_ sessionID: String)
}

/// Starting or finding chats. Step 6: a remote host returns the session ID once the
/// session exists; the client then opens it.
@MainActor public protocol WorkspaceChats: AnyObject {
    func quickChatSession() async throws -> String
    func sideChatSession(_ goalID: String, fresh: Bool) async throws -> String
}

/// Files on the host's disk: the discussion archive, attachment and review-media folders,
/// saved history, new-goal draft folders. Only a host whose files are on this Mac can
/// answer. Step 6: a remote host has no local paths (nil or an error), and attachments
/// are uploaded instead (YmuxMac's importers then write to a local staging folder).
@MainActor public protocol WorkspaceLocalFiles: AnyObject {
    func savedHistoryDirectory(_ id: String) throws -> URL
    func goalLedgerURL(_ id: String) -> URL?
    func exportGoalLedgers(changedOnly: Bool)
    func goalLedgerAttachmentDirectory(_ id: String) throws -> URL
    func reviewMediaFolder(_ goalID: String) -> URL?
    func ensureGoalLedger(_ id: String) throws
    func newGoalDraftDirectory(_ draft: NewGoalDraft) -> URL
    /// The goal manager's or quick chat's attachment folder (#325); nil on a remote host.
    func discussionAttachmentDirectory(_ kind: SessionDiscussionKind) -> URL?
}
/// What the coordinator's own functions default, filled in.
public extension WorkspaceLocalFiles {
    func exportGoalLedgers() { exportGoalLedgers(changedOnly: false) }
}

/// The client's appearance and other preferences, saved with the local host's settings.
/// Step 6: kept by the client itself.
@MainActor public protocol WorkspacePreferences: AnyObject {
    func saveUI()
}

extension Coordinator: WorkspaceHost, WorkspaceClientHints, WorkspaceFeedback, WorkspaceGoalActions, WorkspaceDiscussionActions, WorkspaceAgentActions, WorkspaceReviewActions, WorkspaceScheduleActions, WorkspaceTriggerActions, WorkspaceDrafts, WorkspaceChats, WorkspaceLocalFiles, WorkspacePreferences {
    public var changes: ObservableObjectPublisher { objectWillChange }
    public var deniedCallBlocker: String? { nil }
    public func loadSessionFeed(_ id: String) async {
        if let s = state.sessions.first(where: { $0.id == id }), !s.isHibernated, s.headless == true, s.provider != .agy { await openSessionFeed(s); return }
        guard let s = state.sessions.first(where: { $0.id == id }), s.provider == .agy,
              view.attachesTerminalWhenShown(s), canStartWork(provider: .agy) else { return }
        _ = try? await ensureAgyACP(id)
    }
    public func fullToolOutput(sessionID: String, itemID: String) -> String? {
        sessionFeeds[sessionID]?.outputs.text(for: itemID) ?? agyFullToolOutput(sessionID: sessionID, itemID: itemID)
    }
    public func fullToolOutputEntry(sessionID: String, itemID: String) -> (text: String, isComplete: Bool)? {
        sessionFeeds[sessionID]?.outputs.entry(for: itemID).map { ($0.text, $0.isComplete) } ?? agyFullToolOutputEntry(sessionID: sessionID, itemID: itemID)
    }
    public func openInNativeTUI(_ id: String) async throws { try await openAgyInNativeTUI(id) }
}
