import Foundation
import YmuxProtocol
#if canImport(Combine)
import Combine
#endif

/// The one status vocabulary the new interface uses for goals. Internal review
/// and delivery states surface as an attention note, never as another status.
public enum GoalPhase: Int, CaseIterable, Comparable {
    case needsYou, working, waiting, idle, snoozed, done
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    public var title: String {
        switch self {
        case .needsYou: "Needs you"
        case .working: "Working"
        case .waiting: "Waiting"
        case .idle: "Idle"
        case .snoozed: "Snoozed"
        case .done: "Done"
        }
    }
}

/// The matching vocabulary for a single agent session.
public enum AgentPhase {
    case needsYou, running, waiting, idle, unknown, archived, history
    public var title: String {
        switch self {
        case .needsYou: "Needs you"
        case .running: "Running"
        case .waiting: "Waiting for reports"
        case .idle: "Idle"
        case .unknown: "Status unknown"
        case .archived: "Archived"
        case .history: "Saved history"
        }
    }
}

@MainActor extension Coordinator {
    public func phase(of goal: Goal) -> GoalPhase { view.phase(of: goal) }
    public func goalHasRunningWork(_ goal: Goal) -> Bool { view.goalHasRunningWork(goal) }
    public func hasBackgroundWork(_ session: Session) -> Bool { view.hasBackgroundWork(session) }
    public func phase(of session: Session) -> AgentPhase { view.phase(of: session) }
    public func needsYouCount(_ goal: Goal) -> Int { view.needsYouCount(goal) }
    public func newestRequestDate(_ goal: Goal) -> Date? { view.newestRequestDate(goal) }
    func newestRequestDate(family: [Goal], inputSessionIDs: Set<String>) -> Date? { view.newestRequestDate(family: family, inputSessionIDs: inputSessionIDs) }
    public func oldestRequestDate(_ goal: Goal) -> Date? { view.oldestRequestDate(goal) }
    /// A wait as the goal page shows it: "under a minute", "12m", "3h", "2d".
    public nonisolated static func shortWait(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "under a minute" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86400 { return "\(Int(seconds / 3600))h" }
        return "\(Int(seconds / 86400))d"
    }
    /// How many badge shades there are: under an hour, under a day, and older.
    public static let needsYouShades = 3
    /// A badge's shade from how long its goal has waited for you: 0 under an hour,
    /// 1 under a day, 2 after that. Position in the list shows which goals
    /// arrived first, so the shade says how long ago, not which is newest.
    public nonisolated static func needsYouShade(waitingSince: Date?, now: Date) -> Int {
        guard let waitingSince else { return 0 }
        let waited = now.timeIntervalSince(waitingSince)
        return waited < 3600 ? 0 : waited < 86400 ? 1 : 2
    }
    public func attentionNote(_ goal: Goal) -> String? { view.attentionNote(goal) }
    public func leadTurnFailure(_ goal: Goal) -> String? { view.leadTurnFailure(goal) }
    /// Codex records a failed turn's error as JSON after "failed: ".
    nonisolated static func turnFailureNote(_ outcome: String, provider: AgentProvider, retry: String) -> String {
        let detail = outcome.dropFirst("failed".count).drop { $0 == ":" || $0 == " " }
        let body = (try? JSONSerialization.jsonObject(with: Data(detail.utf8))) as? Object
        let message = body.map { string($0["message"]) } ?? String(detail)
        let status = (object(object(body?["codexErrorInfo"])["httpConnectionFailed"])["httpStatusCode"] as? Int)
        if provider == .codex, status == 401 || message.contains("401 Unauthorized") {
            return "Codex isn't logged in. Run `codex login` in a terminal, then \(retry) to continue."
        }
        return "The lead agent's last turn failed" + (message.isEmpty ? "" : ": " + message.trimmingCharacters(in: CharacterSet(charactersIn: ". "))) + ". To retry, \(retry)."
    }
    public func agentName(_ session: Session) -> String { view.agentName(session) }
}

/// In-memory live timeline state for one protocol-driven native session (such as Antigravity ACP).
public struct AgentFeedState: Equatable, Sendable {
    public var revision: Int = 0
    public var items: [AgentFeedItem] = []
    public var steps: [AgentFeedStep] = []
    public var activeStatus: String? = nil

    public init(revision: Int = 0, items: [AgentFeedItem] = [], steps: [AgentFeedStep] = [], activeStatus: String? = nil) {
        self.revision = revision
        self.items = items
        self.steps = steps
        self.activeStatus = activeStatus
    }
}

/// Per-session observable publisher for a single native feed session so updating another
/// session (or Codex/Claude `LiveOutput.text`) never invalidates an unrelated feed panel.
@MainActor public final class SessionFeedChannel: ObservableObject {
    #if !canImport(Combine)
    public let objectWillChange = ObservableObjectPublisher()
    #endif
    @Published public private(set) var state: AgentFeedState

    public init(_ state: AgentFeedState = AgentFeedState()) {
        self.state = state
    }

    func update(_ next: AgentFeedState) {
        if state != next {
            state = next
        }
    }
}

@MainActor public final class ContextMeterChannel: ObservableObject {
    #if !canImport(Combine)
    public let objectWillChange = ObservableObjectPublisher()
    #endif
    @Published public private(set) var value: ContextMeter?
    var onUpdate: ((ContextMeter) -> Void)?
    public func update(_ next: ContextMeter?) {
        guard value != next else { return }
        value = next
        if let next { onUpdate?(next) }
    }
}

/// Output of running turns, published apart from `Coordinator.state` so that
/// streaming re-renders only the views that show it.
@MainActor public final class LiveOutput: ObservableObject {
    #if !canImport(Combine)
    public let objectWillChange = ObservableObjectPublisher()  // Combine synthesizes this on macOS
    #endif
    @Published public internal(set) var text: [String: String] = [:]
    /// Structured native session timelines (Antigravity ACP, etc.), updated independently of `Coordinator.state`.
    @Published public internal(set) var feeds: [String: AgentFeedState] = [:]
    /// Observed by remote host feed publishers (`HostWorkspaceFeed`) to push `session.feed` deltas.
    package var onFeedChange: ((String, AgentFeedState) -> Void)?

    var onMeterChange: ((String, ContextMeter) -> Void)?
    private var meters: [String: ContextMeterChannel] = [:]
    public func meterChannel(for id: String) -> ContextMeterChannel {
        if let channel = meters[id] { return channel }
        let channel = ContextMeterChannel()
        channel.onUpdate = { [weak self] sample in self?.onMeterChange?(id, sample) }
        meters[id] = channel
        return channel
    }
    private var channels: [String: SessionFeedChannel] = [:]
    private var remoteFeedEpochs: [String: Int] = [:]

    public func feed(for sessionID: String) -> [AgentFeedItem] { feeds[sessionID]?.items ?? [] }
    public func feedState(for sessionID: String) -> AgentFeedState { feeds[sessionID] ?? AgentFeedState() }

    /// Returns a stable per-session publisher that only fires when `sessionID`'s feed changes.
    public func feedChannel(for sessionID: String) -> SessionFeedChannel {
        if let existing = channels[sessionID] {
            return existing
        }
        let channel = SessionFeedChannel(feeds[sessionID] ?? AgentFeedState())
        channels[sessionID] = channel
        return channel
    }

    public func setFeed(_ items: [AgentFeedItem], steps: [AgentFeedStep]? = nil, activeStatus: String?? = nil, for sessionID: String) {
        var current = feeds[sessionID] ?? AgentFeedState()
        let nextSteps = steps ?? current.steps
        let nextStatus = activeStatus ?? current.activeStatus
        if current.items == items && current.steps == nextSteps && current.activeStatus == nextStatus { return }
        current.revision += 1
        current.items = items
        current.steps = nextSteps
        current.activeStatus = nextStatus
        feeds[sessionID] = current
        channels[sessionID]?.update(current)
        onFeedChange?(sessionID, current)
    }

    /// False when it's a change of a revision this client doesn't have: it needs the whole feed again.
    @discardableResult public func applyRemoteFeed(_ snapshot: HostAPI.SessionFeedSnapshot, epoch: Int = 0) -> Bool {
        let sessionID = snapshot.sessionID
        var items = snapshot.items
        if let base = snapshot.base {
            guard let current = feeds[sessionID], remoteFeedEpochs[sessionID] == epoch else { return false }
            if snapshot.revision == current.revision, let meter = snapshot.meter { meterChannel(for: sessionID).update(meter) }
            if snapshot.revision <= current.revision { return true }
            guard base == current.revision, let changed = snapshot.items(changing: current.items) else { return false }
            items = changed
        }
        if let previousEpoch = remoteFeedEpochs[sessionID] {
            if epoch < previousEpoch { return true }
            if epoch == previousEpoch,
               let current = feeds[sessionID],
               snapshot.revision > 0,
               current.revision > snapshot.revision {
                return true
            }
        }
        if let meter = snapshot.meter { meterChannel(for: sessionID).update(meter) }
        remoteFeedEpochs[sessionID] = epoch
        let next = AgentFeedState(
            revision: snapshot.revision,
            items: items,
            steps: snapshot.steps ?? [],
            activeStatus: snapshot.activeStatus
        )
        if feeds[sessionID] != next {
            feeds[sessionID] = next
        }
        channels[sessionID]?.update(next)
        return true
    }

    public func clearFeed(for sessionID: String) {
        meters[sessionID]?.update(nil)
        remoteFeedEpochs.removeValue(forKey: sessionID)
        let hadFeed = feeds.removeValue(forKey: sessionID) != nil
        channels[sessionID]?.update(AgentFeedState())
        guard hadFeed else { return }
        onFeedChange?(sessionID, AgentFeedState())
    }
}

extension WorkspaceView {
    public func phase(of goal: Goal) -> GoalPhase {
        if goal.status == "done" { return .done }
        if goalViewStatus(goal) == "snoozed" { return .snoozed }
        if needsHumanAction(goal) || goalWorkState(goal) == .human { return .needsYou }
        if goalWorkState(goal) == .external { return .waiting }
        if !goal.checks.isEmpty && goalWork(goal).isEmpty { return .waiting }
        if goalHasRunningWork(goal) { return .working }
        // A local task a Mac is doing for it (#313): the goal waits on that Mac.
        if !claimedLocalTasks(goal).isEmpty { return .waiting }
        return .idle
    }
    /// Whether an agent of the goal or its subgoals is at work or about to be (#284): one
    /// is in a turn, a stopped one still has background tasks, or ymux holds work for one
    /// that hasn't reached it yet (`goalHasUndeliveredWork`). A background goal stays out
    /// of the Background section while this holds, whatever its phase says.
    public func goalIsBusy(_ goal: Goal) -> Bool {
        goal.status != "done" && (goalHasRunningWork(goal) || goalHasUndeliveredWork(family: goalFamily(goal), sessions: goalCanvasSessions(goal.id)))
    }
    /// Work ymux has queued for the goal's agents and not yet handed over (#284):
    /// - an open goal's update for its lead, such as a stopped worker's report, which the
    ///   lead's next turn brings (`reviewState` pending or being sent). Only a goal with a
    ///   lead counts; without one nothing would deliver it.
    /// - a session message to the lead or a worker that hasn't reached it, which starts its
    ///   turn if it's idle, e.g. the lead's next assignment for a worker.
    /// An update whose delivery is uncertain (`unknown`) waits for the user and doesn't count,
    /// so the goal can settle; the goal page says what's wrong.
    /// `recipients`: `messageRecipients`, when the caller asks for many goals.
    func goalHasUndeliveredWork(family: [Goal], sessions: [Session], recipients: Set<String>? = nil) -> Bool {
        if family.contains(where: { $0.status != "done" && ["pending", "sending"].contains($0.reviewState) && goalOwner($0) != nil }) { return true }
        let recipients = recipients ?? messageRecipients
        return !recipients.isEmpty && sessions.contains { !$0.archived && recipients.contains($0.id) }
    }
    /// Sessions with a session message that hasn't reached them yet.
    var messageRecipients: Set<String> {
        Set((state.supervisorUpdates ?? []).filter { $0.kind == "Message" && ["pending", "sending"].contains($0.delivery) }.map(\.managerID))
    }
    /// Whether an agent on the goal or its subgoals has a turn in progress. A
    /// goal that needs you can also have work running, e.g. after you answer
    /// one of several requests (#119).
    public func goalHasRunningWork(_ goal: Goal) -> Bool {
        guard goal.status != "done" else { return false }
        return !goalWork(goal).isEmpty || goalCanvasSessions(goal.id).contains(where: { $0.activeTurn != nil || waitingSessionIDs.contains($0.id) || hasBackgroundWork($0) })
    }
    /// Claude and Antigravity resume when their background tasks finish.
    /// Claude also announces a turn it is about to start (#378).
    public func hasBackgroundWork(_ session: Session) -> Bool {
        !session.archived && (claudeBackgroundTasks[session.id] != nil || claudeStartingTurns.contains(session.id))
    }
    /// Whether the agent stands still until the user answers it. Codex can also ask and go on (`Attention.holdsAgent`).
    public func isHeldUp(_ sessionID: String) -> Bool { attention.contains { $0.sessionID == sessionID && $0.holdsAgent } }
    /// What the agent asks the user, in a word or two; one that holds it up goes first.
    public func requestTitle(_ sessionID: String) -> String? {
        let asked = attention.filter { $0.sessionID == sessionID }
        return (asked.first(where: \.holdsAgent) ?? asked.first)?.title
    }
    public func phase(of session: Session) -> AgentPhase {
        if session.isHistoryOnly { return .history }
        if session.archived { return .archived }
        if isHeldUp(session.id) { return .needsYou }
        if waitingSessionIDs.contains(session.id) { return .waiting }
        if session.activity == "Running" || hasBackgroundWork(session) { return .running }
        // Asked without waiting: it shows once the agent has nothing else to do.
        if attention.contains(where: { $0.sessionID == session.id }) { return .needsYou }
        if session.activity == "Idle" { return .idle }
        return .unknown
    }
    /// Count shown on a goal's "Needs you" badge.
    public func needsYouCount(_ goal: Goal) -> Int { goalActionSources(goal).count + goalInputSessions(goal).count + pendingLocalTasks(goal).count }
    /// When the newest open request on a goal or its subgoals arrived (#156).
    public func newestRequestDate(_ goal: Goal) -> Date? {
        newestRequestDate(family: goalFamily(goal), inputSessionIDs: Set(goalInputSessions(goal).map(\.id)))
    }
    func newestRequestDate(family: [Goal], inputSessionIDs: Set<String>) -> Date? {
        requestDates(family: family, inputSessionIDs: inputSessionIDs).newest
    }
    /// When the goal started waiting for you: its oldest open request.
    public func oldestRequestDate(_ goal: Goal) -> Date? {
        oldestRequestDate(family: goalFamily(goal), inputSessionIDs: Set(goalInputSessions(goal).map(\.id)))
    }
    func oldestRequestDate(family: [Goal], inputSessionIDs: Set<String>) -> Date? {
        requestDates(family: family, inputSessionIDs: inputSessionIDs).oldest
    }
    private func requestDates(family: [Goal], inputSessionIDs: Set<String>) -> (oldest: Date?, newest: Date?) {
        var newest: Date?, oldest: Date?
        func note(_ date: Date) {
            if newest.map({ date > $0 }) ?? true { newest = date }
            if oldest.map({ date < $0 }) ?? true { oldest = date }
        }
        for source in family where source.status != "done" {
            // The discussion records each action when it is added; a goal without
            // a discussion falls back to its last change.
            for action in source.humanActions { note(source.ledgerEntries?.last { $0.actions.contains(action) }?.createdAt ?? source.updatedAt) }
            for task in source.localTasks ?? [] where task.state == .pending { note(task.createdAt) }
        }
        for item in attention where inputSessionIDs.contains(item.sessionID) { note(item.receivedAt) }
        return (oldest, newest)
    }
    /// Short, user-facing wording for internal attention states.
    public func attentionNote(_ goal: Goal) -> String? {
        if let failure = goal.ownerSetupError { return "Couldn't start the lead agent: " + failure }
        if let owner = goalOwner(goal), let problem = claudeStartProblems[owner.id] { return problem }
        if let failure = leadTurnFailure(goal) { return failure }
        if let note = updateNotSentNote(goal) { return note }
        switch goalAttentionKind(goal) {
        case .checkNeedsUpdate: return "A scheduled check is overdue: the lead agent hasn't recorded a result or a new time."
        case .nextStepMissing: return "The lead agent hasn't recorded a next step."
        case .inputRequested: return nil
        case nil:
            if goal.status == "active", goalWorkState(goal) == .agent, let lead = goalOwner(goal),
               !lead.isHistoryOnly, lead.activeTurn == nil, !goalIsBusy(goal), stoppedWithFailure(lead) != nil,
               isBackgroundProblemDismissed(stoppedProblemKey(lead), on: goal) ||
                   (checkFailureMatchesLastTurn(goal, lead: lead) && goal.checkRetryFailureKey.map({ isBackgroundProblemDismissed($0, on: goal) }) == true) {
                return "No agent is working on this goal. Ask for an update to continue."
            }
            return nil
        }
    }
    /// The background problem kind (#295) that says what `attentionNote` says, so the goal
    /// page shows it once, in its "Out of Background" card with the note's buttons.
    public func attentionNoteProblemKind(_ goal: Goal) -> String? {
        if goal.ownerSetupError != nil { return BackgroundProblem.ownerSetup }
        if let owner = goalOwner(goal), claudeStartProblems[owner.id] != nil { return BackgroundProblem.ownerSetup }
        return leadTurnFailure(goal) != nil ? BackgroundProblem.agentStopped : nil
    }
    /// Why the lead stopped, including a scheduled check that ymux is still retrying.
    public func leadTurnFailure(_ goal: Goal) -> String? {
        guard goal.status == "active" else { return nil }
        if let note = visibleCheckRetryFailure(goal) { return note }
        guard goalWorkState(goal) == .agent, let owner = goalOwner(goal), owner.activeTurn == nil,
              owner.lastOutcome.hasPrefix("failed"), !checkFailureMatchesLastTurn(goal, lead: owner),
              !isBackgroundProblemDismissed(stoppedProblemKey(owner), on: goal) else { return nil }
        return Coordinator.turnFailureNote(owner.lastOutcome, provider: owner.provider, retry: "reply in this discussion")
    }
    /// "Lead agent" for a goal's owner; otherwise the session's own title.
    public func agentName(_ session: Session) -> String {
        if session.coordinatorGoalID != nil { return "Lead agent" }
        if session.isGoalManager { return "Goal manager" }
        return session.title
    }
}
