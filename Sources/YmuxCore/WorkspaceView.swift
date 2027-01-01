import Foundation
import YmuxProtocol

/// What a client reads of a host's workspace, as a value (docs/architecture.md, "Workspace view").
///
/// The views read this instead of the live `Coordinator`, so in step 6 of the remote plan
/// the same views can show a remote `ymuxd`'s goals from data that arrives over the wire.
/// It holds the published part of the stored state, the live status the views show, and
/// the host's identity and capabilities; the pure query functions the views call
/// (`phase(of:)`, `agentName`, `goalCanvasSessions`, …) are its extensions. `Coordinator`
/// exposes its own as `view` and forwards its old query functions to it.
///
/// Producing one costs a few reference-count increments: every field is a copy-on-write
/// value. Indexes over the state (`goalHierarchyIndex`) live in `StateCaches`, one per
/// state version, shared by every view of that version and built once, on first use.
/// Streaming output isn't here; it stays the separate `LiveOutput` stream (#112).
public struct WorkspaceView {
    /// The stored workspace without what only the host uses (receipts, tool results,
    /// drafts, migration bookkeeping). Field names match `Snapshot`. Immutable, and a
    /// class so that reading `state.sessions` in a loop doesn't copy every field
    /// (`Settings` alone has dozens) on each access.
    ///
    /// Each field tells its host's `ViewTracking` when it's read, so a body redraws when a
    /// field it read changes.
    public final class State {
        let _settings: Settings
        let _sessions: [Session]
        let _goals: [Goal]?
        let _goalOrder: [String]?
        let _goalGroups: [GoalGroup]?
        let _goalPinnedSessionIDs: [String: String]?
        let _scheduledGoals: [ScheduledGoal]?
        let _additionalManagerDiscussions: [String: ManagerDiscussion]?
        let _managerDiscussion: ManagerDiscussion?
        let _additionalQuickChatDiscussions: [String: ManagerDiscussion]?
        let _quickChatDiscussion: ManagerDiscussion?
        let _projectIcons: [String: String]?
        let _archivedProjects: [String: Date]?
        let _supervisorUpdates: [SupervisorUpdate]?
        let _workspaceBindings: [String: [String]]
        /// The host's tracking; nil for a view no body draws (tests, the host's own work).
        weak var tracking: ViewTracking?
        public init(_ snapshot: Snapshot, tracking: ViewTracking? = nil) {
            _settings = snapshot.settings; _sessions = snapshot.sessions; _goals = snapshot.goals; _goalOrder = snapshot.goalOrder; _goalGroups = snapshot.goalGroups
            _goalPinnedSessionIDs = snapshot.goalPinnedSessionIDs; _scheduledGoals = snapshot.scheduledGoals
            _additionalManagerDiscussions = snapshot.additionalManagerDiscussions
            _additionalQuickChatDiscussions = snapshot.additionalQuickChatDiscussions
            _managerDiscussion = snapshot.managerDiscussion; _quickChatDiscussion = snapshot.quickChatDiscussion
            _projectIcons = snapshot.projectIcons; _archivedProjects = snapshot.archivedProjects; _supervisorUpdates = snapshot.supervisorUpdates; _workspaceBindings = snapshot.workspaceBindings
            self.tracking = tracking
        }
        @inline(__always) func track(_ field: ViewTracking.Field) { tracking?.access(field, self) }
        public var settings: Settings { track(.settings); return _settings }
        public var sessions: [Session] { track(.sessions); return _sessions }
        public var goals: [Goal]? { track(.goals); return _goals }
        public var goalOrder: [String]? { track(.goalOrder); return _goalOrder }
        public var goalGroups: [GoalGroup]? { track(.goalGroups); return _goalGroups }
        public var goalPinnedSessionIDs: [String: String]? { track(.goalPinnedSessionIDs); return _goalPinnedSessionIDs }
        public var scheduledGoals: [ScheduledGoal]? { track(.scheduledGoals); return _scheduledGoals }
        var additionalManagerDiscussions: [String: ManagerDiscussion]? { track(.managerDiscussion); return _additionalManagerDiscussions }
        public var managerDiscussion: ManagerDiscussion? { track(.managerDiscussion); return _managerDiscussion }
        var additionalQuickChatDiscussions: [String: ManagerDiscussion]? { track(.quickChatDiscussion); return _additionalQuickChatDiscussions }
        public var quickChatDiscussion: ManagerDiscussion? { track(.quickChatDiscussion); return _quickChatDiscussion }
        public var projectIcons: [String: String]? { track(.projectIcons); return _projectIcons }
        public var archivedProjects: [String: Date]? { track(.archivedProjects); return _archivedProjects }
        public var supervisorUpdates: [SupervisorUpdate]? { track(.supervisorUpdates); return _supervisorUpdates }
        public var workspaceBindings: [String: [String]] { track(.workspaceBindings); return _workspaceBindings }
    }
    /// Who the host is and what it can do now.
    public struct Host: Equatable {
        /// The private Codex service's instance, while there is one.
        public var codexInstanceID: String?
        public var codexVersion: String?
        public var codexConnected: Bool
        /// Whether the Claude Code CLI is there to start Claude agents.
        public var piInstalled: Bool
        package var agyProblem: String? = nil
        public var claudeInstalled: Bool
        public init(codexInstanceID: String? = nil, codexVersion: String? = nil, codexConnected: Bool = false, claudeInstalled: Bool = false, piInstalled: Bool = false) {
            self.codexInstanceID = codexInstanceID; self.codexVersion = codexVersion; self.codexConnected = codexConnected; self.claudeInstalled = claudeInstalled; self.piInstalled = piInstalled
        }
    }

    /// One box: copying a view is one reference, whatever it holds. Filled once when the
    /// view is made, never changed after.
    final class Storage {
        var state: State
        var projects: [Project] = []
        var attention: [Attention] = []
        var waitingSessionIDs: Set<String> = []
        var claudeBackgroundTasks: [String: [String]] = [:]
        var claudeStartingTurns: Set<String> = []
        var claudeStartProblems: [String: String] = [:]
        var restartingAgents: Set<String> = []
        var claudeReady: Set<String> = []
        var claudeNotConnected: Set<String> = []
        var reconnectAttempts: [String: Int] = [:]
        var restoringSessionIDs: Set<String> = []
        var wakingSessionIDs: Set<String> = []
        var lostConversationIDs: Set<String> = []
        var embeddedAttachments: Set<String> = []
        var connection: String = "Disconnected"
        var connectionDetail: String = ""
        var sessionRestoration: SessionRestorationProgress? = nil
        var hostDraining: Bool = false
        var drainingSince: Date? = nil
        var drainTurns: [CodexTurn]? = nil
        var restoreFailures: [String: RestoreFailure] = [:]
        var busy: Bool = false
        var updateRetry: [String: (attempts: Int, next: Date, reason: String)] = [:]
        var sendingReviewsTo: Set<String> = []
        var discoveringProjects: Bool = false
        var projectDiscoveryError: String? = nil
        var ledgerExportErrors: [String: String] = [:]
        var pullRequestPollsRunning: Set<String> = []
        var hostError: String?
        var host: Host = Host()
        /// A remote host's model choices, as it sent them; nil for the local host, whose
        /// view works them out from its settings' catalog.
        var modelChoices: [ModelChoice]?
        /// Whether this is a remote host's workspace (`RemoteHost`).
        var remote = false
        /// `needsYouItems()`, worked out the first time it's asked for. Menus validate on
        /// every keystroke and ask twice each time (#432).
        var needsYouItems: (items: [NeedsYouItem], reads: ViewTracking.Reads)?
        let caches: StateCaches
        init(state: State, caches: StateCaches) { self.state = state; self.caches = caches }
    }
    let storage: Storage
    init(storage: Storage) { self.storage = storage }

    /// A view from parts, for a host other than the local coordinator and for tests.
    public init(state: State, projects: [Project] = [], attention: [Attention] = [], waitingSessionIDs: Set<String> = [], claudeBackgroundTasks: [String: [String]] = [:], claudeStartProblems: [String: String] = [:], claudeReady: Set<String> = [], restoringSessionIDs: Set<String> = [], embeddedAttachments: Set<String> = [], connection: String = "Disconnected", connectionDetail: String = "", sessionRestoration: SessionRestorationProgress? = nil, hostDraining: Bool = false, busy: Bool = false, updateRetry: [String: (attempts: Int, next: Date, reason: String)] = [:], sendingReviewsTo: Set<String> = [], discoveringProjects: Bool = false, projectDiscoveryError: String? = nil, ledgerExportErrors: [String: String] = [:], pullRequestPollsRunning: Set<String> = [], host: Host = Host()) {
        let storage = Storage(state: state, caches: StateCaches())
        storage.projects = projects
        storage.attention = attention
        storage.waitingSessionIDs = waitingSessionIDs
        storage.claudeBackgroundTasks = claudeBackgroundTasks
        storage.claudeStartProblems = claudeStartProblems
        storage.claudeReady = claudeReady
        storage.restoringSessionIDs = restoringSessionIDs
        storage.embeddedAttachments = embeddedAttachments
        storage.connection = connection
        storage.connectionDetail = connectionDetail
        storage.sessionRestoration = sessionRestoration
        storage.hostDraining = hostDraining
        storage.busy = busy
        storage.updateRetry = updateRetry
        storage.sendingReviewsTo = sendingReviewsTo
        storage.discoveringProjects = discoveringProjects
        storage.projectDiscoveryError = projectDiscoveryError
        storage.ledgerExportErrors = ledgerExportErrors
        storage.pullRequestPollsRunning = pullRequestPollsRunning
        storage.host = host
        self.storage = storage
    }

    public var state: State { storage.state }
    public var projects: [Project] { track(.projects); return storage.projects }
    // Live status.
    public var attention: [Attention] { track(.attention); return storage.attention }
    public var waitingSessionIDs: Set<String> { track(.waitingSessionIDs); return storage.waitingSessionIDs }
    public var claudeBackgroundTasks: [String: [String]] { track(.claudeBackgroundTasks); return storage.claudeBackgroundTasks }
    public var claudeStartingTurns: Set<String> { track(.claudeStartingTurns); return storage.claudeStartingTurns }
    public var claudeStartProblems: [String: String] { track(.claudeStartProblems); return storage.claudeStartProblems }
    public var restartingAgents: Set<String> { track(.restartingAgents); return storage.restartingAgents }
    public var claudeReady: Set<String> { track(.claudeReady); return storage.claudeReady }
    /// Agents whose Claude Code started but didn't connect, with their process still there (#405).
    public var claudeNotConnected: Set<String> { track(.claudeNotConnected); return storage.claudeNotConnected }
    /// Agents the watchdog is restarting, with how many times it has (#406).
    public var reconnectAttempts: [String: Int] { track(.reconnectAttempts); return storage.reconnectAttempts }
    public var restoringSessionIDs: Set<String> { track(.restoringSessionIDs); return storage.restoringSessionIDs }
    /// Hibernated agents whose process is being started again (#390).
    public var wakingSessionIDs: Set<String> { track(.wakingSessionIDs); return storage.wakingSessionIDs }
    /// Those whose saved conversation is gone.
    public var lostConversationIDs: Set<String> { track(.lostConversationIDs); return storage.lostConversationIDs }
    public var embeddedAttachments: Set<String> { track(.embeddedAttachments); return storage.embeddedAttachments }
    public var connection: String { track(.connection); return storage.connection }
    public var connectionDetail: String { track(.connectionDetail); return storage.connectionDetail }
    public var sessionRestoration: SessionRestorationProgress? { track(.sessionRestoration); return storage.sessionRestoration }
    public var hostDraining: Bool { track(.hostDraining); return storage.hostDraining }
    /// When Codex started its restart drain, as this Mac saw it (#445).
    public var drainingSince: Date? { track(.drainingSince); return storage.drainingSince }
    /// Sessions whose restore failed, and those ymux stopped restoring (#445).
    public var restoreFailures: [String: RestoreFailure] { track(.restoreFailures); return storage.restoreFailures }
    /// A turn a restart drain waits for, with the ymux agent it works for, if any.
    public struct BlockingTurn: Identifiable {
        public var turn: CodexTurn
        public var session: Session?
        public var id: String { turn.threadID }
        /// The agent's name.
        public var title: String { session.map { $0.title.isEmpty ? "Untitled agent" : $0.title } ?? "Another Codex client" }
    }
    /// The turns a restart drain waits for (#445): agents' own, their subagents' and other
    /// clients' (#462), as Codex lists them.
    public var turnsBlockingDrain: [BlockingTurn] {
        guard hostDraining else { return [] }
        track(.drainTurns)
        if let turns = storage.drainTurns { return turns.map { BlockingTurn(turn: $0, session: $0.sessionID.flatMap(session)) } }
        // Codex hasn't listed them, or can't: the agents whose turns ymux last saw running.
        // One whose restore failed isn't loaded in Codex, so its turn can't be what Codex waits for.
        return state.sessions.filter { $0.provider == .codex && !$0.archived && $0.activeTurn != nil && restoreFailures[$0.id] == nil }
            .map { BlockingTurn(turn: CodexTurn(threadID: $0.threadID, turnID: $0.activeTurn, sessionID: $0.id, workspace: $0.workspace), session: $0) }
    }
    /// Whether Codex itself listed `turnsBlockingDrain`, so that it's complete.
    public var drainTurnsKnown: Bool { track(.drainTurns); return storage.drainTurns != nil }
    public var busy: Bool { track(.busy); return storage.busy }
    /// Updates ymux keeps failing to send each lead (by lead), for the goal's note.
    public var updateRetry: [String: (attempts: Int, next: Date, reason: String)] { track(.updateRetry); return storage.updateRetry }
    /// Leads a goal review is being sent to right now.
    public var sendingReviewsTo: Set<String> { track(.sendingReviewsTo); return storage.sendingReviewsTo }
    public var discoveringProjects: Bool { track(.discoveringProjects); return storage.discoveringProjects }
    public var projectDiscoveryError: String? { track(.projectDiscoveryError); return storage.projectDiscoveryError }
    /// Goals whose discussion couldn't be exported to their project's notes, and why.
    public var ledgerExportErrors: [String: String] { track(.ledgerExportErrors); return storage.ledgerExportErrors }
    /// Pull request checks being polled right now.
    public var pullRequestPollsRunning: Set<String> { track(.pullRequestPollsRunning); return storage.pullRequestPollsRunning }
    public var host: Host { track(.hostInfo); return storage.host }
    package var agyExecutable: String { state.settings.agyExecutable ?? AgyCatalog.executable }
    /// The host's own error (`Coordinator.errorMessage`), which the window shows.
    public var hostError: String? { track(.hostError); return storage.hostError }
    /// A remote host's workspace (`RemoteHost`): no local files, no terminals yet (step 6c).
    public var isRemote: Bool { track(.hostInfo); return storage.remote }
    @inline(__always) func track(_ field: ViewTracking.Field) { storage.state.tracking?.access(field, field.isStored ? storage.state as AnyObject : storage) }
    /// The host's tracking, for queries that track their own result (`derived`).
    var tracking: ViewTracking? { storage.state.tracking }
    var caches: StateCaches { storage.caches }

    /// The goal hierarchy index of this state version, built on first use. It's made of
    /// goals, their order and sessions, so reading it tracks all three.
    var goalHierarchyIndex: GoalHierarchyIndex {
        track(.goals); track(.goalOrder); track(.sessions)
        let state = storage.state
        return caches.goalHierarchy(goals: state._goals ?? [], goalOrder: state._goalOrder, sessions: state._sessions)
    }
    /// The session with this ID, from an index built once per state version. A body
    /// that reads it redraws when this session changes, not when any does.
    public func session(_ id: String) -> Session? {
        guard let tracking else { return indexedSession(id) }
        return tracking.derived(self, "session", id) { $0.indexedSession(id) }
    }
    /// The session with this ID, tracking all sessions.
    func indexedSession(_ id: String) -> Session? {
        let sessions = state.sessions
        return caches.sessionPositions(sessions)[id].map { sessions[$0] }
    }
    /// The goal with this ID. A body that reads it redraws when this goal changes, not when any does.
    public func goal(_ id: String) -> Goal? {
        guard let tracking else { return indexedGoal(id) }
        return tracking.derived(self, "goal", id) { $0.indexedGoal(id) }
    }
    /// Whether there's a goal with this ID; a body that asks redraws only when that changes.
    public func hasGoal(_ id: String) -> Bool {
        guard let tracking else { return indexedGoal(id) != nil }
        return tracking.derived(self, "hasGoal", id) { $0.indexedGoal(id) != nil }
    }
    /// The goal with this ID, tracking all goals.
    func indexedGoal(_ id: String) -> Goal? {
        let goals = state.goals ?? []
        return caches.goalPositions(goals)[id].map { goals[$0] }
    }
    /// `compute`'s result, tracked as itself (`ViewTracking.derived`): a body that reads it
    /// redraws when it changes, not when anything else `compute` reads does. `name` and `id`
    /// say what it is; the same pair always means the same computation, which reads only the
    /// view it's given. Without tracking it's just `compute(self)`.
    public func derived<T: Equatable>(_ name: String, _ id: String = "", _ compute: @escaping (WorkspaceView) -> T) -> T {
        guard let tracking else { return compute(self) }
        return tracking.derived(self, name, id, compute)
    }
    public var connectionStatus: String { sessionRestoration?.status ?? connection }
    /// Whether Codex can start work now.
    public var canStartWork: Bool { host.codexConnected && !hostDraining && !busy }
    /// Whether an agent of this provider can start now. Claude runs its own CLI and needs no Codex.
    public func canStartWork(provider: AgentProvider) -> Bool {
        switch provider {
        case .codex: return canStartWork
        case .claude: return !busy && host.claudeInstalled
        case .agy: return !busy && host.agyProblem == nil
        case .pi: return !isRemote && !busy && host.piInstalled
        }
    }
    /// Whether a new agent on the default model can start now.
    public var canStartNewWork: Bool { canStartWork(provider: defaultModelChoice?.provider ?? .codex) }
    /// Whether at least one enabled model's provider can start a new session now
    /// (falling back to the default provider when no model catalog is loaded yet).
    public var canStartAnyWork: Bool {
        let providers = Set(availableModelChoices.map(\.provider))
        if providers.isEmpty { return canStartNewWork }
        return providers.contains { canStartWork(provider: $0) }
    }
    /// Whether Quick chat can start or take messages now: uses its existing session's
    /// provider, else its remembered model, else the app default.
    public var canStartQuickChat: Bool {
        if let chat = quickChat { return canStartWork(provider: chat.provider) }
        let remembered = state.settings.quickChatModel.flatMap { availableModelChoices.contains($0) ? $0 : nil }
        return canStartWork(provider: (remembered ?? defaultModelChoice)?.provider ?? .codex)
    }
    /// Whether a new side chat can start now, using its remembered model else the app default.
    public var canStartSideChat: Bool {
        let remembered = state.settings.sideChatModel.flatMap { availableModelChoices.contains($0) ? $0 : nil }
        return canStartWork(provider: (remembered ?? defaultModelChoice)?.provider ?? .codex)
    }
    public var isConnecting: Bool { busy || !restoringSessionIDs.isEmpty }
}

/// Indexes over one version of the state. `Coordinator` starts a new one whenever its
/// state changes; views of the same state share it, so a change to live status alone
/// (attention, connection) doesn't rebuild them.
final class StateCaches {
    private var hierarchy: GoalHierarchyIndex?
    /// The hierarchy's goals-only part, from the previous state when its goals were the same.
    private var tree: GoalHierarchyIndex.Tree?
    private var sessionIndex: [String: Int]?
    private var modelChoices: [ModelChoice]?
    init() {}
    /// Caches for the state that follows `old`, keeping what's made only of parts that didn't
    /// change: an agent's status changes many times a second, and each would otherwise rebuild
    /// the goal tree and both indexes on the main thread.
    init(following previous: StateCaches, from old: Snapshot, to new: Snapshot) {
        // Equal arrays that weren't changed share storage, so these are quick when nothing changed.
        if old.goals == new.goals {
            goalIndex = previous.goalIndex; goalPrefixIndex = previous.goalPrefixIndex
            if old.goalOrder == new.goalOrder { tree = previous.hierarchy?.tree ?? previous.tree }
        }
        if old.sessions.count == new.sessions.count, zip(old.sessions, new.sessions).allSatisfy({ $0.id == $1.id }) { sessionIndex = previous.sessionIndex }
        if old.settings == new.settings { modelChoices = previous.modelChoices }
    }
    /// Catalog/allowlist/client restrictions belong to this state version. Live-status
    /// views share the result; a settings change starts a fresh cache (#341).
    func availableModelChoices(settings: @autoclosure () -> Settings) -> [ModelChoice] {
        if let modelChoices { return modelChoices }
        let settings = settings()
        let disabled = Set(settings.clientModels?.disabled ?? [])
        let allowed = settings.allowedModels.map { Set($0) }
        let enabledPi = settings.clientModels?.enabledPi.map { Set($0) }
        let enabledAgy = settings.clientModels?.enabledAgy.map { Set($0) }
        let choices = (settings.modelCatalog ?? []).flatMap(\.choices).filter { choice in
            if disabled.contains(choice) { return false }
            if choice.provider == .pi, let enabledPi { return enabledPi.contains(choice) }
            if choice.provider == .agy, let enabledAgy { return enabledAgy.contains(choice) }
            return allowed?.contains(choice) ?? (choice.provider != .pi && choice.provider != .agy)
        }
        modelChoices = choices
        return choices
    }
    private var goalIndex: [String: Int]?
    /// Each goal's position in `goals`; the first one, should an ID repeat.
    func goalPositions(_ goals: @autoclosure () -> [Goal]) -> [String: Int] {
        if let goalIndex { return goalIndex }
        let index = Dictionary(goals().enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        goalIndex = index; return index
    }
    private var goalPrefixIndex: [String: [Int]]?
    /// The positions in `goals` of the goals whose UUID starts with each 8 characters (#478), in lowercase.
    func goalPrefixes(_ goals: @autoclosure () -> [Goal]) -> [String: [Int]] {
        if let goalPrefixIndex { return goalPrefixIndex }
        let index = Dictionary(grouping: goals().enumerated().filter { GoalReference.isUUID($0.element.id.utf8) }, by: { $0.element.id.prefix(8).lowercased() }).mapValues { $0.map(\.offset) }
        goalPrefixIndex = index; return index
    }
    /// Each session's position in `sessions`; the first one, should an ID repeat.
    func sessionPositions(_ sessions: @autoclosure () -> [Session]) -> [String: Int] {
        if let sessionIndex { return sessionIndex }
        let index = Dictionary(sessions().enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        sessionIndex = index; return index
    }
    func goalHierarchy(goals: @autoclosure () -> [Goal], goalOrder: @autoclosure () -> [String]?, sessions: @autoclosure () -> [Session]) -> GoalHierarchyIndex {
        if let hierarchy { return hierarchy }
        let index = GoalHierarchyIndex(goals: goals(), goalOrder: goalOrder(), sessions: sessions(), tree: tree)
        hierarchy = index; return index
    }
}

@MainActor extension Coordinator {
    /// Whether Claude's CLI is at its configured path. Finding the path and checking it
    /// are file checks (with no path set, several), so the answer is remembered for a
    /// second per setting: views are made on every change (typing, streaming), and
    /// installing the CLI shows within a second.
    func claudeInstalled(now: Date = Date()) -> Bool {
        let setting = state.settings.claudeExecutable
        if let cached = claudeInstalledCache, cached.setting == setting, now.timeIntervalSince(cached.checked) < 1 { return cached.installed }
        let installed = FileManager.default.isExecutableFile(atPath: claudeExecutable)
        claudeInstalledCache = (setting, installed, now)
        return installed
    }

    func agyInstallationProblem(now: Date = Date()) -> String? {
        let setting = state.settings.agyExecutable
        if let cached = agyProblemCache, cached.setting == setting, now.timeIntervalSince(cached.checked) < 1 { return cached.problem }
        let problem = providerProblem(.agy)
        agyProblemCache = (setting, problem, now)
        return problem
    }

    func piInstalled(now: Date = Date()) -> Bool {
        let setting = state.settings.piExecutable
        if let cached = piInstalledCache, cached.setting == setting, now.timeIntervalSince(cached.checked) < 1 { return cached.installed }
        let installed = FileManager.default.isExecutableFile(atPath: piExecutable)
        piInstalledCache = (setting, installed, now)
        return installed
    }

    /// This host's workspace as a value, made once per change and reused until the next.
    public var view: WorkspaceView {
        if let viewCache { return viewCache }
        let storage = WorkspaceView.Storage(state: WorkspaceView.State(state, tracking: tracking), caches: stateCaches)
        storage.projects = projects; storage.attention = attention; storage.waitingSessionIDs = waitingSessionIDs
        storage.claudeBackgroundTasks = claudeBackgroundTasks; storage.claudeStartingTurns = claudeStartingTurns; storage.claudeStartProblems = claudeStartProblems; storage.claudeReady = claudeReady; storage.claudeNotConnected = claudeNotConnected; storage.reconnectAttempts = reconnectAttempts
        storage.restartingAgents = restartingAgents
        storage.restoringSessionIDs = restoringSessionIDs; storage.wakingSessionIDs = wakingSessionIDs; storage.lostConversationIDs = lostConversationIDs; storage.embeddedAttachments = embeddedAttachments; storage.connection = connection
        storage.connectionDetail = connectionDetail; storage.sessionRestoration = sessionRestoration; storage.hostDraining = hostDraining; storage.busy = busy
        storage.drainingSince = drainingSince; storage.drainTurns = drainTurns; storage.restoreFailures = restoreFailures
        storage.updateRetry = updateRetry; storage.sendingReviewsTo = sendingReviewsTo; storage.discoveringProjects = discoveringProjects
        storage.projectDiscoveryError = projectDiscoveryError; storage.ledgerExportErrors = ledgerExportErrors; storage.pullRequestPollsRunning = pullRequestPollsRunning
        storage.hostError = errorMessage
        storage.host = WorkspaceView.Host(codexInstanceID: host.record?.instanceID, codexVersion: host.record?.version, codexConnected: client.connected,
                                          claudeInstalled: claudeInstalled(), piInstalled: piInstalled())
        storage.host.agyProblem = agyInstallationProblem()
        let view = WorkspaceView(storage: storage)
        viewCache = view
        return view
    }
}
