import Foundation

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
    public final class State {
        public let settings: Settings
        public let sessions: [Session]
        public let goals: [Goal]?
        public let goalOrder: [String]?
        public let goalGroups: [GoalGroup]?
        public let goalPinnedSessionIDs: [String: String]?
        public let scheduledGoals: [ScheduledGoal]?
        public let managerDiscussion: ManagerDiscussion?
        public let quickChatDiscussion: ManagerDiscussion?
        public let projectIcons: [String: String]?
        public let archivedProjects: [String: Date]?
        public let supervisorUpdates: [SupervisorUpdate]?
        public let workspaceBindings: [String: [String]]
        public init(_ snapshot: Snapshot) {
            settings = snapshot.settings; sessions = snapshot.sessions; goals = snapshot.goals; goalOrder = snapshot.goalOrder; goalGroups = snapshot.goalGroups
            goalPinnedSessionIDs = snapshot.goalPinnedSessionIDs; scheduledGoals = snapshot.scheduledGoals
            managerDiscussion = snapshot.managerDiscussion; quickChatDiscussion = snapshot.quickChatDiscussion
            projectIcons = snapshot.projectIcons; archivedProjects = snapshot.archivedProjects; supervisorUpdates = snapshot.supervisorUpdates; workspaceBindings = snapshot.workspaceBindings
        }
    }
    /// Who the host is and what it can do now.
    public struct Host: Equatable {
        /// The private Codex service's instance, while there is one.
        public var codexInstanceID: String?
        public var codexVersion: String?
        public var codexConnected: Bool
        /// Whether the Claude Code CLI is there to start Claude agents.
        public var piInstalled: Bool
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
        var host: Host = Host()
        /// A remote host's model choices, as it sent them; nil for the local host, whose
        /// view works them out from its settings' catalog.
        var modelChoices: [ModelChoice]?
        /// Whether this is a remote host's workspace (`RemoteHost`).
        var remote = false
        /// `needsYouItems()`, worked out the first time it's asked for. Menus validate on
        /// every keystroke and ask twice each time (#432).
        var needsYouItems: [NeedsYouItem]?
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
    public var projects: [Project] { storage.projects }
    // Live status.
    public var attention: [Attention] { storage.attention }
    public var waitingSessionIDs: Set<String> { storage.waitingSessionIDs }
    public var claudeBackgroundTasks: [String: [String]] { storage.claudeBackgroundTasks }
    public var claudeStartingTurns: Set<String> { storage.claudeStartingTurns }
    public var claudeStartProblems: [String: String] { storage.claudeStartProblems }
    public var restartingAgents: Set<String> { storage.restartingAgents }
    public var claudeReady: Set<String> { storage.claudeReady }
    /// Agents whose Claude Code started but didn't connect, with their process still there (#405).
    public var claudeNotConnected: Set<String> { storage.claudeNotConnected }
    /// Agents the watchdog is restarting, with how many times it has (#406).
    public var reconnectAttempts: [String: Int] { storage.reconnectAttempts }
    public var restoringSessionIDs: Set<String> { storage.restoringSessionIDs }
    /// Hibernated agents whose process is being started again (#390).
    public var wakingSessionIDs: Set<String> { storage.wakingSessionIDs }
    /// Those whose saved conversation is gone.
    public var lostConversationIDs: Set<String> { storage.lostConversationIDs }
    public var embeddedAttachments: Set<String> { storage.embeddedAttachments }
    public var connection: String { storage.connection }
    public var connectionDetail: String { storage.connectionDetail }
    public var sessionRestoration: SessionRestorationProgress? { storage.sessionRestoration }
    public var hostDraining: Bool { storage.hostDraining }
    /// When Codex started its restart drain, as this Mac saw it (#445).
    public var drainingSince: Date? { storage.drainingSince }
    /// Sessions whose restore failed, and those ymux stopped restoring (#445).
    public var restoreFailures: [String: RestoreFailure] { storage.restoreFailures }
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
        if let turns = storage.drainTurns { return turns.map { BlockingTurn(turn: $0, session: $0.sessionID.flatMap(session)) } }
        // Codex hasn't listed them, or can't: the agents whose turns ymux last saw running.
        // One whose restore failed isn't loaded in Codex, so its turn can't be what Codex waits for.
        return state.sessions.filter { $0.provider == .codex && !$0.archived && $0.activeTurn != nil && restoreFailures[$0.id] == nil }
            .map { BlockingTurn(turn: CodexTurn(threadID: $0.threadID, turnID: $0.activeTurn, sessionID: $0.id, workspace: $0.workspace), session: $0) }
    }
    /// Whether Codex itself listed `turnsBlockingDrain`, so that it's complete.
    public var drainTurnsKnown: Bool { storage.drainTurns != nil }
    public var busy: Bool { storage.busy }
    /// Updates ymux keeps failing to send each lead (by lead), for the goal's note.
    public var updateRetry: [String: (attempts: Int, next: Date, reason: String)] { storage.updateRetry }
    /// Leads a goal review is being sent to right now.
    public var sendingReviewsTo: Set<String> { storage.sendingReviewsTo }
    public var discoveringProjects: Bool { storage.discoveringProjects }
    public var projectDiscoveryError: String? { storage.projectDiscoveryError }
    /// Goals whose discussion couldn't be exported to their project's notes, and why.
    public var ledgerExportErrors: [String: String] { storage.ledgerExportErrors }
    /// Pull request checks being polled right now.
    public var pullRequestPollsRunning: Set<String> { storage.pullRequestPollsRunning }
    public var host: Host { storage.host }
    /// A remote host's workspace (`RemoteHost`): no local files, no terminals yet (step 6c).
    public var isRemote: Bool { storage.remote }
    var caches: StateCaches { storage.caches }

    /// The goal hierarchy index of this state version, built on first use.
    var goalHierarchyIndex: GoalHierarchyIndex { caches.goalHierarchy(goals: state.goals ?? [], goalOrder: state.goalOrder, sessions: state.sessions) }
    /// The session with this ID, from an index built once per state version.
    public func session(_ id: String) -> Session? {
        caches.sessionPositions(state.sessions)[id].map { state.sessions[$0] }
    }
    public var connectionStatus: String { sessionRestoration?.status ?? connection }
    /// Whether Codex can start work now.
    public var canStartWork: Bool { host.codexConnected && !hostDraining && !busy }
    /// Whether an agent of this provider can start now. Claude runs its own CLI and needs no Codex.
    public func canStartWork(provider: AgentProvider) -> Bool {
        switch provider {
        case .codex: return canStartWork
        case .claude: return !busy && host.claudeInstalled
        case .pi: return !isRemote && !busy && host.piInstalled
        }
    }
    /// Whether a new agent on the default model can start now.
    public var canStartNewWork: Bool { canStartWork(provider: defaultModelChoice?.provider ?? .codex) }
    public var isConnecting: Bool { busy || !restoringSessionIDs.isEmpty }
}

/// Indexes over one version of the state. `Coordinator` starts a new one whenever its
/// state changes; views of the same state share it, so a change to live status alone
/// (attention, connection) doesn't rebuild them.
final class StateCaches {
    private var hierarchy: GoalHierarchyIndex?
    private var sessionIndex: [String: Int]?
    private var modelChoices: [ModelChoice]?
    /// Catalog/allowlist/client restrictions belong to this state version. Live-status
    /// views share the result; a settings change starts a fresh cache (#341).
    func availableModelChoices(settings: @autoclosure () -> Settings) -> [ModelChoice] {
        if let modelChoices { return modelChoices }
        let settings = settings()
        let disabled = Set(settings.clientModels?.disabled ?? [])
        let allowed = settings.allowedModels.map { Set($0) }
        let enabledPi = settings.clientModels?.enabledPi.map { Set($0) }
        let choices = (settings.modelCatalog ?? []).flatMap(\.choices).filter { choice in
            !disabled.contains(choice) && (choice.provider == .pi && enabledPi != nil ? enabledPi!.contains(choice) : (allowed?.contains(choice) ?? (choice.provider != .pi)))
        }
        modelChoices = choices
        return choices
    }
    /// Each session's position in `sessions`; the first one, should an ID repeat.
    func sessionPositions(_ sessions: @autoclosure () -> [Session]) -> [String: Int] {
        if let sessionIndex { return sessionIndex }
        let index = Dictionary(sessions().enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        sessionIndex = index; return index
    }
    func goalHierarchy(goals: @autoclosure () -> [Goal], goalOrder: @autoclosure () -> [String]?, sessions: @autoclosure () -> [Session]) -> GoalHierarchyIndex {
        if let hierarchy { return hierarchy }
        let index = GoalHierarchyIndex(goals: goals(), goalOrder: goalOrder(), sessions: sessions())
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
        let storage = WorkspaceView.Storage(state: WorkspaceView.State(state), caches: stateCaches)
        storage.projects = projects; storage.attention = attention; storage.waitingSessionIDs = waitingSessionIDs
        storage.claudeBackgroundTasks = claudeBackgroundTasks; storage.claudeStartingTurns = claudeStartingTurns; storage.claudeStartProblems = claudeStartProblems; storage.claudeReady = claudeReady; storage.claudeNotConnected = claudeNotConnected; storage.reconnectAttempts = reconnectAttempts
        storage.restartingAgents = restartingAgents
        storage.restoringSessionIDs = restoringSessionIDs; storage.wakingSessionIDs = wakingSessionIDs; storage.lostConversationIDs = lostConversationIDs; storage.embeddedAttachments = embeddedAttachments; storage.connection = connection
        storage.connectionDetail = connectionDetail; storage.sessionRestoration = sessionRestoration; storage.hostDraining = hostDraining; storage.busy = busy
        storage.drainingSince = drainingSince; storage.drainTurns = drainTurns; storage.restoreFailures = restoreFailures
        storage.updateRetry = updateRetry; storage.sendingReviewsTo = sendingReviewsTo; storage.discoveringProjects = discoveringProjects
        storage.projectDiscoveryError = projectDiscoveryError; storage.ledgerExportErrors = ledgerExportErrors; storage.pullRequestPollsRunning = pullRequestPollsRunning
        storage.host = WorkspaceView.Host(codexInstanceID: host.record?.instanceID, codexVersion: host.record?.version, codexConnected: client.connected,
                                          claudeInstalled: claudeInstalled(), piInstalled: piInstalled())
        let view = WorkspaceView(storage: storage)
        viewCache = view
        return view
    }
}
