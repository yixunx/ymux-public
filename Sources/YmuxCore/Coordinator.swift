import Foundation
import YmuxPrompts
import YmuxProtocol
#if canImport(Combine)
import Combine
#endif

@MainActor public final class Coordinator: ObservableObject {
    #if !canImport(Combine)
    public let objectWillChange = ObservableObjectPublisher()  // Combine synthesizes this on macOS
    #endif
    var artifactRemovals: [UUID: GoalArtifactRemoval] = [:]
    @Published public var state: Snapshot { didSet { stateCaches = StateCaches(following: stateCaches, from: oldValue, to: state); viewCache = nil; threadIndexCache = nil } }
    /// Indexes over the current state, shared by its views (`WorkspaceView`).
    var stateCaches = StateCaches()
    /// `claudeInstalled()`'s last answer.
    var agyProblemCache: (setting: String?, problem: String?, checked: Date)?
    var piInstalledCache: (setting: String?, installed: Bool, checked: Date)?
    var claudeInstalledCache: (setting: String?, installed: Bool, checked: Date)?
    /// The Review tab's last reads of this Mac's checkouts (#291).
    var reviewSources = ReviewSourceCache()
    /// The current `view`, until something it shows changes.
    var viewCache: WorkspaceView?
    /// Session index by thread for agent events; rebuilt after any state change.
    private var threadIndexCache: [String: Int]?
    /// The first live session on a thread, as `firstIndex(where:)` would find it.
    func sessionIndex(thread: String) -> Int? {
        if threadIndexCache == nil {
            var index: [String: Int] = [:]
            for (i, s) in state.sessions.enumerated() where !s.isHistoryOnly && index[s.threadID] == nil { index[s.threadID] = i }
            threadIndexCache = index
        }
        return threadIndexCache?[thread]
    }
    /// Derived display state for the goal-centred UI; see `WorkspaceProjection`.
    public private(set) lazy var projection = WorkspaceProjection(host: self) { [weak self] ids in self?.sendToBottom(ids) ?? false }
    /// The remote hosts' goals, each host's in its own order, for the sidebar order this
    /// Mac keeps (`sidebarOrder`, #278). The app sets it; without it there are none.
    public var remoteSidebarGoals: (() -> [SidebarOrder.Remote])?
    /// The remote hosts this Mac shows, for the goal manager's host tools (#282). The app sets it; without it there are none.
    public var remoteHosts: (() -> [RemoteHost])?
    package var macAppearance: MacAppearance?
    /// The optional phone extension offers only its AC power preference, while enabled.
    package var phoneKeepAwake: ((Bool?) -> Bool?)?
    /// The Mac supplies its local focused pane preference. A headless host has no pane style.
    public var focusedPanePreference: ((FocusedPaneStyle?) -> FocusedPaneStyle)?
    /// Whether the user is typing, for work that waits for a pause; see `ViewRefresh`.
    public let viewRefresh = ViewRefresh()
    /// Timings of main-thread work that grows with the workspace (#485), for the stall probes.
    public let perfCounters = PerfCounters()
    /// What the window's bodies read of `view` (`ViewTracking`).
    public private(set) lazy var tracking = ViewTracking(changes: objectWillChange) { [weak self] in self?.view }
    @Published public var ledgerExportErrors: [String: String] = [:] { didSet { viewCache = nil } }
    /// Entries last exported per goal; an identical array skips the goal (#121).
    var ledgerExported: [String: [GoalLedgerEntry]] = [:]
    let ledgerExporter = LedgerExporter()
    // Draft edits are local UI state, not workspace changes. Merge them into
    // disk snapshots without publishing every character to all observers.
    var storedNewGoalDraft: NewGoalDraft?
    /// Drafts already turned into goals. A text field that commits as the page
    /// closes must not stage one again and bring it back next time (#141).
    var consumedNewGoalDraftIDs: Set<String> = []
    /// Themes from files in the data folder's `themes` folder and their problems (#207).
    @Published public internal(set) var themeFiles = ThemeFiles(folder: URL(fileURLWithPath: NSTemporaryDirectory()))
    var themeWatcher: DispatchSourceTimer?
    var ledgerDrafts: [String: GoalLedgerDraft] = [:]
    // Streaming output arrives per token. Publishing `state` for each one
    // re-renders the whole window and delays typing (#112), so running output
    // is published separately to the views that show it and folded into
    // `state` when the turn completes. Saves include it without publishing.
    var pendingOutput: [String: (turn: String?, text: String)] = [:]
    var outputPublishTask: Task<Void, Never>?
    public let liveOutput = LiveOutput()
    var ledgerDraftsDirty = false
    var ledgerDraftSaveTask: Task<Void, Never>?
    @Published public var projects: [Project] = [] { didSet { viewCache = nil } }
    @Published public var discoveringProjects = false { didSet { viewCache = nil } }
    @Published public var projectDiscoveryError: String? { didSet { viewCache = nil } }
    private var discoveryGeneration = 0
    private var catalogRoot: String?
    var nextCatalogRefresh = Date.distantFuture
    /// Clients' listeners for `ClientEvent`s (docs/architecture.md, "Client state").
    var clientListeners: [(UUID, String, (ClientEvent) -> Void)] = []
    /// The goals each client reports it shows (`reportViewing`).
    var viewing: [String: (goals: Set<String>, reviews: Set<String>)] = [:]
    /// Sessions a client wants restored first after a restart, most wanted first: the
    /// one it has selected. A hint; restoration order is still the host's.
    public var prioritizedSessionIDs: [String] = []
    @Published public var selectedGoalID: String?
    @Published public var attention: [Attention] = [] { didSet { viewCache = nil } }
    @Published public var connection = "Disconnected" { didSet { viewCache = nil } }
    @Published public var errorMessage: String? { didSet { viewCache = nil } }
    @Published public var busy = false { didSet { viewCache = nil } }
    @Published public private(set) var hostDraining = false { didSet { viewCache = nil } }
    /// Sessions `connect` has yet to restore. New work can start meanwhile;
    /// dispatch to one of these waits for its restore (#127).
    @Published public internal(set) var restoringSessionIDs: Set<String> = [] { didSet { viewCache = nil } }
    /// How many sessions `connect` restores at once.
    public var restoreConcurrency = 6
    /// Sessions whose restore failed, and those ymux stopped restoring (#445). In memory.
    @Published public internal(set) var restoreFailures: [String: RestoreFailure] = [:] { didSet { viewCache = nil } }
    /// Codex sessions being resumed right now, and those that were when the connection dropped.
    var restoresInFlight: Set<String> = []
    var restoresAtDisconnect: Set<String> = []
    var lastDisconnectReason = ""
    /// When Codex started its restart drain (#445).
    @Published public private(set) var drainingSince: Date? { didSet { viewCache = nil } }
    /// The turns a restart drain waits for (#462); nil until Codex has listed them, or when it can't.
    @Published public internal(set) var drainTurns: [CodexTurn]? { didSet { viewCache = nil } }
    var checkingDrain = false, drainCheckDue = false, lastDrainCheck = Date.distantPast
    /// Running Codex threads that aren't agents' own, with the agent each works for ("" until
    /// it's known, or another client's), and what ymux has read about threads (`CodexSubagents.swift`).
    var runningSubagents: [String: String] = [:]
    var codexThreadFacts: [String: CodexThreadFacts] = [:]
    /// Connecting to the host or restoring sessions after it.
    public var isConnecting: Bool { busy || !restoringSessionIDs.isEmpty }
    /// Whether Codex can start work. Claude runs its own CLI and needs no Codex: use the provider's check.
    public var canStartWork: Bool { client.connected && !hostDraining && !busy }
    public func canStartWork(provider: AgentProvider) -> Bool {
        switch provider {
        case .codex: return canStartWork
        case .claude: return !busy && FileManager.default.isExecutableFile(atPath: claudeExecutable)
        case .agy: return !busy && providerProblem(.agy) == nil
        case .pi: return !busy && FileManager.default.isExecutableFile(atPath: piExecutable)
        }
    }
    /// Whether a new agent on the app's default model can start now.
    public var canStartNewWork: Bool { canStartWork(provider: (try? resolveModel(nil))?.provider ?? .codex) }
    /// Whether at least one enabled model's provider can start a new session now.
    public var canStartAnyWork: Bool { view.canStartAnyWork }
    /// Why a new agent of this provider can't start, when the user has to do something about it.
    package func providerProblem(_ provider: AgentProvider) -> String? {
        switch provider {
        case .claude:
            return FileManager.default.isExecutableFile(atPath: claudeExecutable) ? nil : "Claude Code isn't installed at \(claudeExecutable). Install it, set its path in Settings → Advanced, or choose a Codex model."
        case .agy:
            return FileManager.default.isExecutableFile(atPath: agyExecutable) ? nil : "Antigravity isn't installed at \(agyExecutable). Install agy 1.6.4 or newer or set its path in Settings → Advanced."
        case .pi:
            return FileManager.default.isExecutableFile(atPath: piExecutable) ? nil : "Pi isn't installed at \(piExecutable). Install @earendil-works/pi-coding-agent 1.5.2 or newer, set its path in Settings → Advanced, and configure its login or API key in pi."
        case .codex:
            if client.connected || hostDraining { return nil }
            if host.record == nil, !FileManager.default.isExecutableFile(atPath: state.settings.codexExecutable) { return CodexHost.missingMessage(state.settings.codexExecutable) }
            return reconnectAttempt > 0 ? "Codex isn't connected and ymux keeps retrying. The connection status in the agent panel has the details." : nil
        }
    }
    /// Managers a goal review is being sent to right now. A Claude lead's first one can wait a while for it to connect.
    var sendingReviewsTo: Set<String> = [] { didSet { viewCache = nil } }
    /// Claude sessions that haven't connected, and what the user can do about it.
    @Published public internal(set) var claudeStartProblems: [String: String] = [:] { didSet { viewCache = nil } }
    /// `connect` restores sessions but stops without Codex, which Claude doesn't need.
    var claudeStartedWithoutCodex = false
    /// Model setting problems the last catalog refresh reported (#503), so a refresh alerts only new ones.
    var shownModelProblems: Set<String> = []
    @Published public var embeddedAttachments: Set<String> = [] { didSet { viewCache = nil } }
    /// Where sessions' terminal processes run: the Mac app's `TerminalPool`, or a
    /// headless host's `PTYTerminalBackend` (see `TerminalBackend`). Without one,
    /// Claude sessions can't start.
    public var terminals: TerminalBackend? {
        get { agentRuns }
        set { agentRuns = newValue.map { AgentRuns(terminals: $0, model: self) } }
    }
    private var agentRuns: AgentRuns?
    /// A server host (`ymuxd`) marks ymux-managed folders trusted for Claude and Codex
    /// right before it starts an agent there (FolderTrust, docs/ymuxd.md). The Mac never does.
    public var trustsManagedFolders = false
    /// The home folder whose `.claude.json` and `.codex/config.toml` folder trust edits.
    public var trustHome = URL(fileURLWithPath: NSHomeDirectory())
    /// Said to every agent on a server host, after its instructions: which machine it's
    /// on and what differs from the owner's Mac (`ymuxd` sets it; empty on the Mac).
    public static var nodePreamble = ""
    /// Opens an external terminal launcher (`openTerminal`); the app sets this to `NSWorkspace.open`.
    public var openLauncher: ((URL) -> Bool)?
    /// Told about a discussion entry edited or deleted in place (goal ID, entry ID); the
    /// host API sets it while a client is subscribed, to send `goal.discussion.changed`.
    var ledgerEntryChanged: ((String, String) -> Void)?
    /// Agents of finished goals whose terminals close once they settle (#158).
    var pendingTerminalParking: Set<String> = []
    /// Agents the user chose to stop when marking their goal done (#269), until they
    /// settle; the value is the turn ymux interrupted ("" before one has started).
    var goalAgentStops: [String: String] = [:]
    /// Codex sessions whose thread this connection isn't subscribed to, because
    /// they're hibernated, archived or on a finished goal (#210, #235, #549). Sending work resumes the thread first.
    var deferredThreads: Set<String> = []
    /// Unsubscribes still on their way. A resume waits for them, so it can't be undone by an earlier one.
    var unloadingThreads: [String: Task<Void, Never>] = [:]
    /// The login environment embedded terminals start with (#209), in memory only.
    public internal(set) var terminalEnvironment: [String: String]?
    var terminalEnvironmentLoad: Task<[String: String], Error>?
    /// Sessions whose terminal ymux is closing on purpose, so Claude's exit isn't a disconnect.
    var parkingTerminals: Set<String> = []
    /// Called after an agent's post to a goal's discussion is saved (the app shows a notification).
    var agentPostListeners: [(UUID, (Goal, GoalLedgerEntry) -> Void)] = []
    public func addAgentPostListener(_ listener: @escaping (Goal, GoalLedgerEntry) -> Void) -> UUID { let token = UUID(); agentPostListeners.append((token, listener)); return token }
    public func removeAgentPostListener(_ token: UUID) { agentPostListeners.removeAll { $0.0 == token } }
    /// Keeps background goals' problems current after each change (`queueBackgroundReconcile`, #295).
    var backgroundReconcileSubscription: AnyCancellable?
    var backgroundReconcileQueued = false
    /// A reconcile waits for the projection's next rebuild, which waits for a pause in typing (#485).
    var backgroundReconcileWaits = false
    var backgroundReconcileFollowsProjection = false
    // Antigravity direct ACP state (replaces legacy 7-channel helper).
    var agyConfigDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/config")
    var agySettingsURL = AgySettingsSync.defaultSettingsURL
    var agyMCPDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/mcp")
    public var cleansLegacyAgyConfig = false
    var agyLegacyCleaned = false
    var agyACPSessions: [String: AgyACPSession] = [:]
    /// Usage is independent of whether the panel has been opened.
    var callLedgers: [String: CallLedger] = [:]
    /// Timelines of Claude Code, Codex and Pi agents whose panel was opened (SessionFeed.swift).
    var sessionFeeds: [String: SessionFeed] = [:]
    /// Codex can report userMessage before the panel opens and before thread/items/list includes it.
    var codexTurnUsers: [String: (thread: String, turn: String, items: [AgentFeedItem])] = [:]
    var agyConnecting: [String: Task<AgyACPSession, Error>] = [:]
    var agySessionRules: [String: [AgyApprovalRule]] = [:]
    var agyAllowRulesCache = AgyAllowRulesCache()
    var agyDenyRulesCache = AgyDenyRulesCache()
    // Shared terminal CLI state for Claude Code and Pi.
    var claudeTransport: ClaudeTransport?
    var claudePlugins: [String: URL] = [:]
    var claudeReady: Set<String> = [] { didSet { viewCache = nil } }
    var claudeHeartbeats: [String: Date] = [:]
    /// Hibernated agents being woken whose plugin ymux answered `ready` and that haven't polled since
    /// (#405). The answer may never have reached the plugin, which then never polls, so such an agent
    /// counts as connected, and stops being hibernated, only at its first heartbeat.
    var claudeAwaitingHeartbeat: Set<String> = []
    /// Agents whose Claude Code ymux started but that didn't connect in time, and whose process hasn't
    /// ended (#405): nothing ymux sends can reach them, and only a restart helps.
    @Published public internal(set) var claudeNotConnected: Set<String> = [] { didSet { viewCache = nil } }
    /// Why a Claude terminal exited before connecting, read once by `ensureClaude`.
    var claudeLaunchFailures: [String: String] = [:]
    /// Claude Code's own transcript folders (`<config>/projects/<encoded cwd>/<session>.jsonl`).
    public internal(set) var claudeProjectsDirectory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path).appendingPathComponent("projects")
    /// How long one plugin `result` request waits for a running tool.
    var claudeResultWait: TimeInterval = 15
    /// How long one plugin `dialog` request waits for the user, and an answer for the plugin to take it.
    /// Claude Code gives up on a request after 30 s.
    var claudeDialogWait: TimeInterval = 25
    var claudeAnswerWait: TimeInterval = 5
    var toolResultLimit = 500
    var claudeCommands: [String: [Object]] = [:]
    var claudeAcknowledgements: [String: Object] = [:]
    var claudeToolTasks: Set<String> = []
    var claudeCheckpoints: [String: ClaudeCheckpointUpload] = [:]
    var switchingModels: Set<String> = []
    var executingTools: [String: Int] = [:]
    public let directory: URL
    /// Every script trigger version with its approval record (`Store.loadTriggers`).
    @Published public internal(set) var triggerVersions: [TriggerVersion] = [] { didSet { viewCache = nil } }
    /// Writes a trigger version before it changes in memory, so a decision is never lost.
    func saveTriggerVersion(_ version: TriggerVersion) throws {
        try store.saveTrigger(version)
        if let i = triggerVersions.firstIndex(where: { $0.id == version.id }) { triggerVersions[i] = version } else { triggerVersions.append(version) }
    }
    public let host: CodexHost
    public let client: RPCClient
    public var codexClientIdentityNeedsRestart: Bool {
        client.connected && (client.identityMismatch || client.clientIdentity != (state.settings.codexClientIdentity ?? .codexDefault))
    }
    private let store: Store
    private(set) var generation = 0
    /// The goal manager's and quick chat's earlier conversations (#479, PastSessions.swift).
    public let pastSessions: PastSessionStore
    var restoringPastSession: String?
    /// The kinds whose conversations from before this version are being looked up.
    var importingPastSessions: Set<SessionDiscussionKind> = []
    /// The messages with apps of the past conversation last opened, so that its apps can load.
    var readPastEntries: [GoalLedgerEntry] = []
    var inFlight: Set<String> = []
    /// A turn that only compacts the conversation (`/compact`, `thread/compact/start`) is maintenance:
    /// it keeps the previous result and reports nothing. Keyed by session ID.
    var compactionTurns: [String: String] = [:]
    /// A running Codex turn's latest context size, saved on the session when the turn ends (#314).
    var contextDuringTurn: [String: ContextUsage] = [:]
    var outputBeforeTurn: [String: String] = [:]
    /// The latest completed agent message in the running turn of a session with a discussion
    /// (the goal manager, #280; quick chat, #303).
    var discussionLastMessage: [String: String] = [:]
    /// What the next turn ymux starts for the goal manager answers, more specific than its caller.
    var managerTriggerOverride: [String: String] = [:]
    /// Per thread, since its last compaction: fingerprints of read results it
    /// already holds, and the fingerprint of the `developerInstructions`
    /// confirmed on the Codex thread.
    var deliveredReads: [String: [String: String]] = [:]
    var threadPolicies: [String: String] = [:]
    var goalWorkTasks: [String: Task<Void, Never>] = [:]
    var goalWorkNeedsPass: Set<String> = []
    /// In-flight disk saves and active turns that refused review steering.
    var savingReviewFeedback: Set<String> = []
    var reviewFeedbackRefusedTurn: [String: String] = [:]
    /// A source's stop of each move (GoalMoves.swift), while it runs.
    var moveTasks: [String: Task<Void, Never>] = [:]
    /// Checks that a moved agent's process has exited, by move, until the handover has waited for them.
    var stoppingAfterMove: [String: [() -> Bool]] = [:]
    /// How long a start waits for the session's earlier process to exit (AgentProcesses.swift).
    var agentExitWait: TimeInterval = 10
    /// How long a prompt sent to a terminal-hosted agent waits for its plugin to take it (#391).
    var terminalPromptAckTimeout: TimeInterval = 60
    /// Sessions whose last send had an unknown outcome: the next one says it may repeat (#406). Transient.
    var uncertainSessions: Set<String> = []
    /// Agents with work waiting that aren't connected, and the awake time each has waited since it was
    /// last restarted (#406, Watchdog.swift).
    var watchdog: [String: TimeInterval] = [:]
    var watchdogClock: TimeInterval?
    var watchdogLimit: TimeInterval = 180
    /// How long a start waits for a terminal agent's plugin to connect.
    var terminalConnectTimeout: TimeInterval = 60
    /// How many times the watchdog has restarted each agent that hasn't connected since.
    @Published public internal(set) var reconnectAttempts: [String: Int] = [:] { didSet { viewCache = nil } }
    /// Agents being restarted (Restart lead, the watchdog).
    var restartingAgents: Set<String> = [] { didSet { viewCache = nil } }
    /// Claude Code sessions currently performing a SIGHUP graceful restart to refresh
    /// `--append-system-prompt(-file)` at an idle turn boundary (#522).
    var claudeGracefulRestarting: Set<String> = []
    /// Last system prompt written by `claudeArguments` for a launching Claude Code process.
    var claudeLaunchedSystemPrompt: [String: (binding: String, threadID: String, digest: String?, bytes: Int, parts: ApplicationContextParts?)] = [:]
    /// System prompt digest currently active in each connected Claude Code process (key present while connected).
    var claudeAppliedSystemPromptDigests: [String: String?] = [:]
    /// Optional test override for Claude CLI flag detection (`--append-system-prompt-file`, `--system-prompt-snapshot`).
    var claudeCapabilitiesOverride: ClaudeCLICapabilities?
    /// How often a move's stop looks again at the turns it waits for.
    var moveStopPoll: UInt64 = 300_000_000
    /// How often a permission the user gave looks whether a Codex agent's turn has ended (#477).
    var deniedCallPoll: UInt64 = 500_000_000
    /// A server host (ymuxd) takes moved goals as they are; the Mac marks what came from a
    /// server as written there (docs/goal-handover.md, "A move into this Mac").
    public var trustsMovedGoals = false
    /// A server host (ymuxd) lets its goals' leads ask the Mac for a local task (#313,
    /// docs/local-tasks.md): the tool, the `localTask.*` methods and feature `goal.localTasks`.
    public var offersLocalTasks = false
    /// ymuxd reads and updates this host's file. The Mac uses the Settings snapshot.
    var repositoryFoldersFile: URL?
    /// Host-local ymuxd configuration takes precedence over Mac-style saved settings.
    public var moveRepositoryFolderOverrides: [String]?
    /// The home folder moves map checkouts under and look for clones in. Tests use their own;
    /// `YMUX_MOVE_HOME` sets it for a process (an isolated end-to-end check on one machine).
    public var moveHome = ProcessInfo.processInfo.environment["YMUX_MOVE_HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil } ?? FileManager.default.homeDirectoryForCurrentUser
    /// Codex's home for moved conversations; nil is `$CODEX_HOME`, else `~/.codex`.
    public var codexHomeOverride: URL?
    var provisioningGoals: Set<String> = []
    var terminalRelays: [String: TerminalRelay] = [:]

    @Published var usageCache = UsageMonitor()
    package var usageProbeOverride: (@Sendable (AgentProvider) async throws -> [HostAPI.UsageLimits.Window])?
    var maintenanceTask: Task<Void, Never>?
    var maintenanceEnabled = false
    /// The watches' and triggers' own loop (#444), which nothing the maintenance tick waits on can hold up.
    var watchTask: Task<Void, Never>?
    /// The clock the watch loop schedules polls by (tests move it).
    var watchClock: () -> Date = { Date() }
    /// The maintenance tick's current step, so a tick that waits too long says where (#444).
    var maintenanceProgress = MaintenanceProgress()
    var reconnectAttempt = 0
    var nextReconnect = Date.distantPast
    var lastReconciliation = Date.distantPast
    var inboxWaits: [String: InboxWait] = [:]
    /// The newest review event each lead's wait or inbox read has returned. In memory:
    /// after a restart a lead's next wait returns once with what's pending.
    var shownGoalEvents: [String: Int] = [:]
    var idleMailRetry: [String: Date] = [:]
    /// Leads whose last update was refused: when to try again, and why it was refused.
    var updateRetry: [String: (attempts: Int, next: Date, reason: String)] = [:] { didSet { viewCache = nil } }
    /// Pull request watches (#257), in memory: when each pull request's last poll
    /// started, the polls running now, checks whose "Poll now" waits for a poll, and
    /// the `gh` login of each host. `ghExecutable` replaces the `gh` ymux finds (tests).
    var pullRequestPolls: [String: Date] = [:]
    @Published public var pullRequestPollsRunning: Set<String> = [] { didSet { viewCache = nil } }
    var pullRequestPollsForced: [String: Set<String>] = [:]
    var gitHubLogins: [String: String] = [:]
    /// Script trigger runs in flight, by poll key, so revoking a version stops them.
    var triggerRunCancels: [String: ProcessCancel] = [:]
    var triggerStateCleanedAt: Date?
    var ghExecutable: String?
    /// Posting review comments (#452): the guides being posted now, so a second click waits for
    /// the first, and a test's stand-in for `gh`.
    var reviewPostsRunning: Set<String> = []
    var savingReviewGuides: [String: Int] = [:]
    var reviewMediaWrites: [String: Int] = [:]
    var pendingReviewMediaRemoval: Set<String> = []
    var reviewFileWrites: [String: Int] = [:]
    var reviewDrafts: Set<String> = []
    var remoteReviewDrafts: [String: Set<String>] = [:]
    var gitHubRunOverride: GitHubRun?
    /// The PR description's API deadline. Tests shorten it for a stuck gh process.
    var reviewPRAPITimeout = ReviewPullRequestDescription.apiTimeout
    @Published public var waitingSessionIDs: Set<String> = [] { didSet { viewCache = nil } }
    /// Terminal agents can resume themselves after a turn (#135). The
    /// historical name matches the host protocol. Both Claude and agy put
    /// their process-local background tasks here, keyed by session ID.
    @Published public var claudeBackgroundTasks: [String: [String]] = [:] { didSet { viewCache = nil } }
    /// Claude Code's task IDs for `claudeBackgroundTasks`, in the same order, so
    /// a task's end notification can remove it before the next `Stop` (#253).
    /// Empty strings stand for tasks an older plugin reported without IDs.
    var claudeBackgroundTaskIDs: [String: [String]] = [:]
    /// The wait reason for a message Claude Code queued while no inbox wait
    /// was pending; the next wait returns it at once (#184). Transient.
    var claudeQueued: [String: String] = [:]
    /// Idle Claude sessions whose plugin says Claude Code is about to start a turn by
    /// itself, e.g. for a background task's notification (#378). Like background work,
    /// this counts as working. Transient; `claudeTurnStartingAt` is the last report.
    @Published public internal(set) var claudeStartingTurns: Set<String> = [] { didSet { viewCache = nil } }
    var claudeTurnStartingAt: [String: Date] = [:]
    /// Hooks of the ymux plugin that Claude Code reported skipping in
    /// the current Claude process, as "<event> (<plugin or reason>)" (#272).
    /// A managed plugin can send `classic.Stop` past ymux's tier. Transient.
    var claudeSkippedHooks: [String: [String]] = [:]
    let claudeCompactionScanner = ClaudeCompactionScanner()
    /// What the connected plugin last said about schedules (ClaudeSessionWork.swift), and what
    /// its version can do. Transient.
    var claudeWorkReports: [String: ClaudeWorkRecord] = [:]
    var claudePluginFeatures: [String: Set<String>] = [:]
    /// The changes of Codex's running file-change items, by thread and item: an approval names only the item. Transient.
    var codexFileChanges: [String: [Object]] = [:]
    /// Answers to Codex's questions on their way to it, by attention ID, and what ymux reads of each session's
    /// conversation after it connects (CodexQuestions.swift). Transient.
    var answeringAsked: [String: AskedAnswer] = [:]
    var askedCatchUps: [String: AskedCatchUp] = [:]
    /// Between two tries at reading one.
    var askedCatchUpPause: UInt64 = 5_000_000_000
    /// Claude Code's open approvals and questions, by their attention's ID, and those that are over (ClaudeDialogs.swift).
    var claudeDialogs: [String: ClaudeDialog] = [:]
    var claudeClosedDialogs: Set<String> = []
    /// The answers the plugin was given, until it says the dialog is over: a lost response is sent again.
    var claudeTakenAnswers: [String: ClaudeDialog] = [:]
    /// When the person last typed or clicked in an agent's terminal. Transient.
    var terminalInputs: [String: Date] = [:]
    /// The same for input that can have changed the agent's permission mode.
    var terminalKeys: [String: Date] = [:]
    /// When each agent's terminal process started, and its latest turn, in this run of ymux.
    var terminalStartedAt: [String: Date] = [:]
    var turnStartedAt: [String: Date] = [:]
    /// Hibernation's state (HibernatedSessions.swift, #390).
    let hibernation = HibernationState()
    /// Whether this host hibernates idle agents at all: the Mac app does, `ymuxd` doesn't yet.
    /// Waking one works on every host.
    public var hibernatesOnThisHost = false
    /// Which sessions' terminals someone is looking at now. Without it nothing is known to be unseen.
    public var viewedTerminals: (() -> Set<String>)?
    /// Whether the computer is fully awake (#405): false in a maintenance wake (DarkWake), when only
    /// the CPU runs and it sleeps again within seconds; nil, or no closure, when that isn't known.
    /// Waking a hibernated agent waits for a full wake. The Mac app sets it (`SystemPower`).
    public var systemFullyAwake: (() -> Bool?)?
    /// Whether the goal manager page's reply box holds text the user hasn't sent (#393). The Mac
    /// app keeps that draft; elsewhere (ymuxd, the phone's own box) it's unknown and taken as none.
    public var managerComposerHasDraft: ((String) -> Bool)?
    /// When the user last sent each agent something themselves (`send` with caller human), in this run. Transient.
    var humanMessageAt: [String: Date] = [:]
    /// Why the last idle-mail delivery to an agent was refused before anything was sent, for its inbox's hold line.
    var idleMailRetryReason: [String: String] = [:]
    /// Agents whose next prompt from ymux its plugin submits only into an empty prompt box (#393).
    var emptyPromptBoxPrompts: Set<String> = []
    /// Hibernated sessions whose process is being started again.
    @Published public internal(set) var wakingSessionIDs: Set<String> = [] { didSet { viewCache = nil } }
    /// Hibernated sessions whose saved conversation is gone, so that they can't be started.
    @Published public internal(set) var lostConversationIDs: Set<String> = [] { didSet { viewCache = nil } }
    @Published public var connectionDetail = "" { didSet { viewCache = nil } }
    @Published public private(set) var sessionRestoration: SessionRestorationProgress? { didSet { viewCache = nil } }
    public var connectionStatus: String { sessionRestoration?.status ?? connection }

    public init(directory: URL, ymuxVersion: String = "development") throws {
        client = RPCClient(ymuxVersion: ymuxVersion)
        self.directory = directory; store = try Store(url: directory.appendingPathComponent("ymux.sqlite")); state = try store.load(); host = try CodexHost(directory: directory)
        pastSessions = PastSessionStore(url: directory.appendingPathComponent(PastSessionStore.fileName))
        triggerVersions = try store.loadTriggers()
        themeFiles = ThemeFiles(folder: directory.appendingPathComponent(ThemeFiles.folderName))
        ledgerDrafts = state.goalLedgerDrafts ?? [:]
        storedNewGoalDraft = state.newGoalDraft
        if archiveFinishedLeadsAtLaunch() { try store.save(state, event: "goal.finished_leads_archived") }
        state.reconcileLegacyManagerRoots()
        // A hibernated agent was settled when it was stopped, and nothing starts it at launch (#390).
        for i in state.sessions.indices where !state.sessions[i].isHistoryOnly {
            if !state.sessions[i].isHibernated || state.sessions[i].activeTurn != nil { state.sessions[i].hibernatedAt = nil }
            state.sessions[i].activity = state.sessions[i].isHibernated ? "Idle" : "Unknown"
        }
        deferredThreads = Set(state.sessions.filter { $0.provider == .codex && $0.isHibernated }.map(\.id))
        pruneSavedToolResults()
        // Report structural problems in saved data rather than refusing to open it (#121).
        let problems = state.violations()
        if !problems.isEmpty { errorMessage = "Saved workspace has \(problems.count) inconsistencies: " + problems.prefix(3).joined(separator: "; ") }
        relabelClaudeDeliveries()
        recoverUncertainDeliveries()
        recoverDeniedCallLinks()
        identifyLegacyCheckFailures()
        recoverResolvedTriggerActions()
        migrateFallbackGoalLedgers()
        backgroundReconcileSubscription = objectWillChange.sink { [weak self] _ in self?.queueBackgroundReconcile() }
        queueBackgroundReconcile()
        showAskedQuestions()
        client.onNotification = { [weak self] method, params in self?.observe(method, params) }
        client.onRequest = { [weak self] id, method, params in await self?.request(id: id, method: method, params: params) }
        client.onConnectedChange = { [weak self] in self?.viewCache = nil }
        client.onServerDraining = { [weak self] in
            guard let self else { return }
            self.sessionRestoration = nil
            if !self.hostDraining || self.drainingSince == nil { self.drainingSince = Date() }
            self.hostDraining = true; self.connection = "Codex stopping"
            self.connectionDetail = "Codex is finishing shutdown. Existing work can finish; ymux will reconnect automatically after the service exits."
            Task { await self.checkDrain() }
        }
        client.onDisconnect = { [weak self] reason in
            guard let self else { return }; self.cancelInboxWaits(reason: "Connection lost; read your inbox after reconnecting", codexOnly: true)
            // The resumes the connection took down with it (#445).
            self.restoresAtDisconnect = self.restoresInFlight; self.lastDisconnectReason = reason
            self.sessionRestoration = nil; self.forgetCodexThreads()
            self.stopTerminalRelays(); self.detachCodexTerminals()
            self.connection = self.hostDraining ? "Codex stopping" : "Disconnected"; self.attention.removeAll { request in request.holdsAgent && self.state.sessions.first(where: { $0.id == request.sessionID })?.provider == .codex }; self.generation += 1
            for i in self.state.sessions.indices where self.state.sessions[i].provider == .codex && !self.state.sessions[i].isHistoryOnly && !self.state.sessions[i].isHibernated { self.state.sessions[i].activity = "Unknown" }
            if !self.hostDraining { self.connectionDetail = "Connection lost; retrying automatically. \(reason)" }
        }
        if state.archivedProjects != nil { discoverProjects() }
    }
    public func perform(_ operation: @escaping () async throws -> Void) {
        Task { do { try await operation() } catch { self.errorMessage = error.localizedDescription } }
    }
    /// Latest output including the running turn's unpublished text.
    func currentOutput(_ s: Session) -> String {
        if let pending = pendingOutput[s.id], pending.turn == s.activeTurn { return pending.text }
        return s.latestOutput
    }
    /// Records a running turn's output; output views see it within a quarter second.
    func streamOutput(_ i: Int, _ text: String) {
        let s = state.sessions[i]
        // At most 24000 bytes means at most 24000 characters, so short output needs no trimming.
        let text = text.utf8.count <= 24000 ? text : String(text.suffix(24000))
        if pendingOutput[s.id] == nil && text == s.latestOutput { return }
        pendingOutput[s.id] = (s.activeTurn, text)
        guard outputPublishTask == nil else { return }
        outputPublishTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, !Task.isCancelled else { return }
            self.outputPublishTask = nil
            var live: [String: String] = [:]
            for (id, pending) in self.pendingOutput where self.state.sessions.first(where: { $0.id == id })?.activeTurn == pending.turn { live[id] = pending.text }
            if self.liveOutput.text != live { self.liveOutput.text = live }
        }
    }
    /// Applies running output to `state` in one change. Output from a turn that has since ended is dropped.
    func flushOutput() {
        outputPublishTask?.cancel(); outputPublishTask = nil
        guard !pendingOutput.isEmpty else { return }
        var sessions = state.sessions, changed = false
        for (id, pending) in pendingOutput {
            guard let i = sessions.firstIndex(where: { $0.id == id }), sessions[i].activeTurn == pending.turn, sessions[i].latestOutput != pending.text else { continue }
            sessions[i].latestOutput = pending.text; changed = true
        }
        pendingOutput.removeAll()
        if changed { state.sessions = sessions }
        if !liveOutput.text.isEmpty { liveOutput.text = [:] }
    }
    public func persist(_ event: String? = nil) throws {
        try store.save(snapshot(), event: event)
        didSave()
    }
    /// Saves without blocking the main thread, for changes that don't roll back on failure.
    public func persistInBackground(_ event: String? = nil) {
        store.saveInBackground(snapshot(), event: event) { [weak self] error in
            Task { @MainActor in self?.errorMessage = error.localizedDescription }
        }
        didSave()
    }
    /// Like `persist`, but waits for the disk write off the main thread.
    func persistDurably(_ event: String? = nil) async throws {
        try await store.saveDurably(snapshot(), event: event)
        didSave()
    }
    /// The state to save, including running output that hasn't been folded into `state`.
    /// Folding it here would publish `state` and re-render the window on every save.
    private func snapshot() -> Snapshot {
        var snapshot = state
        let index = pendingOutput.isEmpty ? [:] : Dictionary(snapshot.sessions.indices.map { (snapshot.sessions[$0].id, $0) }, uniquingKeysWith: { a, _ in a })
        for (id, pending) in pendingOutput {
            guard let i = index[id], snapshot.sessions[i].activeTurn == pending.turn else { continue }
            snapshot.sessions[i].latestOutput = pending.text
        }
        snapshot.goalLedgerDrafts = ledgerDrafts
        snapshot.newGoalDraft = storedNewGoalDraft
        return snapshot
    }
    /// Waits for background saves, e.g. before the app exits.
    public func flushSaves() { store.flush(); flushLedgerExports() }
    deinit { store.flush() }
    private func didSave() {
        ledgerDraftsDirty = false; ledgerDraftSaveTask?.cancel(); ledgerDraftSaveTask = nil
        showAskedQuestions()
        exportGoalLedgers(changedOnly: true)
    }
    func persistDrafts() throws {
        try store.saveDrafts(StoredDrafts(goalLedgerDrafts: ledgerDrafts, newGoalDraft: storedNewGoalDraft))
        ledgerDraftsDirty = false; ledgerDraftSaveTask?.cancel(); ledgerDraftSaveTask = nil
    }
    func persistDraftsInBackground() {
        store.saveDraftsInBackground(StoredDrafts(goalLedgerDrafts: ledgerDrafts, newGoalDraft: storedNewGoalDraft)) { [weak self] error in
            // Keep the drafts unsaved so the next save retries them.
            Task { @MainActor in self?.ledgerDraftsDirty = true; self?.errorMessage = "Could not save the goal draft: " + error.localizedDescription }
        }
        ledgerDraftsDirty = false; ledgerDraftSaveTask?.cancel(); ledgerDraftSaveTask = nil
    }
    public func saveUI() { persistInBackground() }
    private func beginDiscovery() -> Int {
        discoveryGeneration += 1
        discoveringProjects = true; projectDiscoveryError = nil
        if catalogRoot != state.settings.projectRoot { projects = [] }
        nextCatalogRefresh = Date().addingTimeInterval(60)
        return discoveryGeneration
    }
    private func finishDiscovery(_ catalog: [Project], token: Int, rootPath: String) {
        guard token == discoveryGeneration, state.settings.projectRoot == rootPath else { return }
        var catalog = catalog
        migrateArchivedProjects(in: &catalog)
        catalogRoot = rootPath
        if projects != catalog { projects = catalog }
        discoveringProjects = false
        if !catalog.contains(where: { $0.id == state.settings.metaProject }) {
            state.settings.metaProject = catalog.first(where: { $0.name == "0_meta" || $0.name == "meta" })?.id ?? ""
        }
    }
    private func failDiscovery(_ error: Error, token: Int, rootPath: String) {
        guard token == discoveryGeneration, state.settings.projectRoot == rootPath else { return }
        projects = []; discoveringProjects = false
        projectDiscoveryError = ProjectCatalog.folderProblem(rootPath: rootPath) ?? "Can't read your projects folder: \(error.localizedDescription) Choose it again to grant access."
    }
    public func discoverProjects() {
        let path = state.settings.projectRoot; let token = beginDiscovery()
        do { finishDiscovery(try ProjectCatalog.load(rootPath: path, bindings: state.workspaceBindings), token: token, rootPath: path) }
        catch { failDiscovery(error, token: token, rootPath: path) }
    }
    public func discoverProjectsAsync() async {
        let path = state.settings.projectRoot; let bindings = state.workspaceBindings; let token = beginDiscovery()
        do {
            let catalog = try await Task.detached(priority: .userInitiated) { try ProjectCatalog.load(rootPath: path, bindings: bindings) }.value
            finishDiscovery(catalog, token: token, rootPath: path)
        } catch { failDiscovery(error, token: token, rootPath: path) }
    }
    public func connect() async throws {
        guard !isConnecting else { return }
        // Keep the existing transport available for pending tools, approvals and
        // interruption while Codex drains. Never launch a competing host.
        if hostDraining && host.isRunning { return }
        // Nothing to retry until it's installed, and Claude sessions shouldn't notice.
        if host.record == nil, !FileManager.default.isExecutableFile(atPath: state.settings.codexExecutable) {
            connection = "Codex not installed"
            throw YmuxError.message(CodexHost.missingMessage(state.settings.codexExecutable))
        }
        let previousHost = host.record?.instanceID
        hostDraining = false; drainingSince = nil; busy = true; sessionRestoration = nil; forgetCodexThreads()
        restoresAtDisconnect = []
        defer { busy = false; sessionRestoration = nil }
        // Reconnecting is how the user picks up changed shell startup files.
        terminalEnvironment = nil
        defer { if !client.connected && !hostDraining { connection = "Disconnected" } }
        cancelInboxWaits(reason: "Reconnecting", codexOnly: true)
        connection = "Connecting"; generation += 1; attention.removeAll { request in request.holdsAgent && state.sessions.first(where: { $0.id == request.sessionID })?.provider == .codex }
        try await host.connect(client, executable: state.settings.codexExecutable,
                               identity: state.settings.codexClientIdentity ?? .codexDefault)
        if previousHost != host.record?.instanceID { stopTerminalRelays(); detachCodexTerminals() }
        else { Task { await findRunningSubagents() } }
        errorMessage = nil; connectionDetail = ""
        adoptUnassignedSessions()
        tellClients(.connected)
        // A settled agent on a finished goal would only sit idle: a Claude process
        // (#158) or a loaded Codex thread with its MCP servers (#210). Both start on demand.
        // A session ymux stopped restoring stays as it is until someone asks (#445).
        let restorable = state.sessions.filter { shouldRestoreAutomatically($0) && !restoreStopped($0.id) }
        deferredThreads = Set(state.sessions.filter { $0.provider == .codex && !$0.isHistoryOnly && !$0.threadID.isEmpty && ($0.archived || $0.isHibernated || waitsForFinishedGoal($0)) }.map(\.id))
        let ordered = Self.restoreOrder(restorable, goals: state.goals ?? [], selectedID: prioritizedSessionIDs.first)
        // One whose restore failed last time goes after the others, one at a time, so that
        // if it takes the connection down again, it alone is blamed and the rest are back.
        var pending = ordered.filter { restoreFailures[$0] == nil }
        var suspects = ordered.filter { restoreFailures[$0] != nil }
        var progress = SessionRestorationProgress(total: ordered.count)
        if !ordered.isEmpty { connection = "Restoring sessions"; sessionRestoration = progress }
        // The host is ready: new sessions can start while existing ones restore.
        restoringSessionIDs = Set(ordered); busy = false
        defer { restoringSessionIDs = [] }
        /// The selected session first whenever it is still waiting, so opening one restores it next.
        func next(from list: inout [String]) -> String? {
            guard client.connected, !hostDraining, !list.isEmpty else { return nil }
            for id in prioritizedSessionIDs { if let i = list.firstIndex(of: id) { return list.remove(at: i) } }
            return list.removeFirst()
        }
        /// Restores one session; false when the connection is gone or draining.
        func restore(_ id: String) async -> Bool {
            defer { self.restoringSessionIDs.remove(id) }
            do {
                if try await self.restoreIfNeeded(id) { progress.restored += 1 }
                else { progress.total -= 1 }
            } catch {
                guard self.client.connected, !self.hostDraining else { return false }
                progress.failed += 1
                self.errorMessage = "Session recovery (\(self.sessionName(id))): \(error.localizedDescription)"
            }
            guard self.client.connected, !self.hostDraining else { return false }
            self.sessionRestoration = progress.total > 0 ? progress : nil
            return true
        }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<max(1, min(restoreConcurrency, pending.count)) {
                group.addTask { @MainActor in
                    while let id = next(from: &pending) { guard await restore(id) else { return } }
                }
            }
        }
        while let id = next(from: &suspects) { guard await restore(id) else { break } }
        guard client.connected, !hostDraining else { return }
        connectionDetail = ([progress.failed > 0 ? progress.failureDescription : nil, stoppedRestoresDescription()].compactMap { $0 }).joined(separator: " ")
        reconnectAttempt = 0
        connection = "Connected"
        cleanupReplacedQuickChats()
        Task { await self.refreshModelCatalog() }
    }
    /// Waits while `connect` has yet to restore this session, so work is never
    /// dispatched on its pre-restart state.
    func waitForRestore(_ id: String) async throws {
        let deadline = Date().addingTimeInterval(180)
        while restoringSessionIDs.contains(id) {
            guard Date() < deadline else { throw YmuxError.message("This session is still being restored; try again shortly") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
    func shouldRestoreAutomatically(_ session: Session) -> Bool {
        !session.archived && !session.isHistoryOnly && !session.threadID.isEmpty && !session.isHibernated && !waitsForFinishedGoal(session) && !lostConversationIDs.contains(session.id)
    }
    /// A conversation can close both in the queue and while its provider starts.
    /// Drop it from progress without reporting a failure, even if the backend threw.
    @discardableResult func restoreIfNeeded(_ id: String, wakingCodex: Bool = false) async throws -> Bool {
        guard let session = view.session(id) else { return false }
        if wakingCodex {
            // Keep the mark through the RPC. A failed resume or crash leaves work pending.
            guard session.provider == .codex, session.isHibernated, canStartWork else { return false }
            _ = try await restoreCodex(session)
            return view.session(id)?.isHibernated == false && !deferredThreads.contains(id)
        }
        guard shouldRestoreAutomatically(session), !restoreStopped(id) else { return false }
        func stillNeeded() -> Bool {
            guard let current = view.session(id), current.provider == session.provider else { return false }
            return shouldRestoreAutomatically(current)
        }
        do { try await refresh(id) } catch where !stillNeeded() { return false }
        return stillNeeded()
    }
    /// Restore order after a restart: the selected session, running turns and
    /// active goal owners first, then everything else by most recent activity.
    static func restoreOrder(_ sessions: [Session], goals: [Goal], selectedID: String?) -> [String] {
        let owners = Set(goals.filter { $0.status == "active" }.map(\.managerID))
        func rank(_ s: Session) -> Int {
            if s.id == selectedID { return 0 }
            if s.activeTurn != nil { return 1 }
            if owners.contains(s.id) { return 2 }
            return 3
        }
        return sessions.enumerated().sorted { a, b in
            let (ra, rb) = (rank(a.element), rank(b.element))
            if ra != rb { return ra < rb }
            if a.element.updatedAt != b.element.updatedAt { return a.element.updatedAt > b.element.updatedAt }
            return a.offset < b.offset
        }.map(\.element.id)
    }
    @discardableResult public func refresh(_ id: String) async throws -> Object {
        guard let s = state.sessions.first(where: { $0.id == id }) else { return [:] }
        guard !s.isHistoryOnly else { throw YmuxError.message("This session is saved history. Create a new session to start work.") }
        if s.provider == .agy {
            let r = try await refreshAgyACP(s)
            try recoverInterruptedGoalOwner(sessionID: id, thread: object(r["thread"]))
            return r
        }
        // Refreshing status alone must not wake an idle agent or reload its MCP servers.
        if s.isHibernated { return ["thread": ["id": s.threadID, "status": ["type": "idle"], "turns": [] as [Object]] as Object] }
        if s.provider.terminalHosted {
            let r = try await refreshClaude(s)
            try recoverInterruptedGoalOwner(sessionID: id, thread: object(r["thread"]))
            return r
        }
        guard !s.threadID.isEmpty else { throw YmuxError.message("Thread creation was not confirmed. Archive this placeholder and create a new session.") }
        return try await restoreCodex(s)
    }
    private func restoreCodex(_ s: Session) async throws -> Object {
        let id = s.id
        // Closing a manager archives it without changing its revision. A late read
        // must neither resume/replace that thread nor undo the close's unsubscribe.
        // Compare with the original state: reuse explicitly refreshes an archived worker.
        func currentThread() -> Session? {
            guard let current = view.session(id), current.archived == s.archived, current.isHibernated == s.isHibernated, !current.isHistoryOnly,
                  current.provider == .codex, current.threadID == s.threadID else { return nil }
            return current
        }
        await unloadingThreads[id]?.value
        guard currentThread() != nil else { return [:] }
        let counts = client.connected && !hostDraining
        let wasDeferred = deferredThreads.contains(id)
        var resumedFromUnloaded = false
        restoresInFlight.insert(id); defer { restoresInFlight.remove(id) }
        let r: Object
        do {
            r = try await ThreadRecovery.restore(
                session: s, hasReceipt: s.isHibernated || state.receipts.contains { $0.representsInput && $0.sessionID == id && $0.time >= (s.threadStartedAt ?? .distantPast) },
                read: { try await self.client.call("thread/read", ["threadId": s.threadID, "includeTurns": false]) },
                resume: {
                    guard currentThread() != nil else { return [:] }
                    let result = try await self.resumeWithRecentTurns(s)
                    if wasDeferred { resumedFromUnloaded = true }
                    return result
                },
                start: { guard currentThread() != nil else { return [:] }; return try await self.startThread(s) })
        } catch {
            guard currentThread() != nil else { return [:] }
            if counts { noteRestoreFailure(id, error) }
            throw error
        }
        guard let current = currentThread() else { return [:] }
        if s.isHibernated {
            guard string(object(r["thread"])["id"]) == s.threadID, current.revision == s.revision,
                  let i = state.sessions.firstIndex(where: { $0.id == id }) else {
                throw YmuxError.message("Codex didn't confirm the same conversation during resume.")
            }
            noteAwake(i)
            // A Chat UI session has no terminal start to reset its idle clock.
            state.sessions[i].updatedAt = Date()
        }
        restoreFailures[id] = nil
        deferredThreads.remove(id)
        if resumedFromUnloaded { notePolicy(s, threadID: s.threadID) }
        // Live events can already have moved the session on; what it missed before them is still to be read.
        if string(object(r["thread"])["id"]) == s.threadID { startAskedCatchUp(id, turns: object(r["thread"])["turns"] as? [Object] ?? [], again: true) }
        guard current.revision == s.revision, current.reportedTurnID == s.reportedTurnID else { return [:] }
        let threadID = string(object(r["thread"])["id"])
        guard !threadID.isEmpty else { throw YmuxError.message("Codex did not return a thread ID during recovery") }
        if let i = state.sessions.firstIndex(where: { $0.id == id }) { state.sessions[i].threadID = threadID }
        applyThread(object(r["thread"]), sessionID: id)
        if let i = state.sessions.firstIndex(where: { $0.id == id }), state.sessions[i].modelChoice == nil, !string(r["model"]).isEmpty {
            state.sessions[i].modelChoice = ModelChoice(provider: .codex, model: string(r["model"]), effort: string(r["reasoningEffort"]))
        }
        let turns = (object(r["thread"])["turns"] as? [Object] ?? []).filter { !Self.isCompactionOnly($0) }
        if let last = turns.last, ["completed", "failed", "interrupted"].contains(string(last["status"])) {
            recordCompletion(sessionID: id, turn: last)
        }
        try persist("session.reconciled")
        try recoverInterruptedGoalOwner(sessionID: id, thread: object(r["thread"]))
        return r
    }
    static func resumeParameters(_ session: Session, routing: String = "") -> Object {
        var params: Object = ["threadId": session.threadID, "cwd": session.workspace]
        if let choice = session.modelChoice { params["model"] = choice.model; if !choice.effort.isEmpty { params["config"] = ["model_reasoning_effort": choice.effort] } }
        // Existing managers must receive the current interaction policy as well.
        if hasInstructions(session) { params["developerInstructions"] = instructions(for: session, routing: routing) }
        return params
    }
    func applyThread(_ thread: Object, sessionID: String) {
        guard let i = state.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let turns = thread["turns"] as? [Object] ?? []
        if let current = turns.last(where: { string($0["status"]) == "inProgress" }) { state.sessions[i].activeTurn = string(current["id"]); state.sessions[i].activity = "Running" }
        else {
            let status = string(object(thread["status"])["type"])
            if status != "active" { state.sessions[i].activeTurn = nil }
            state.sessions[i].activity = Self.codexThreadActivity(status)
        }
        if let latest = turns.last(where: { !Self.isCompactionOnly($0) }) {
            let output = Self.turnOutput(latest)
            pendingOutput[sessionID] = nil
            state.sessions[i].latestOutput = Self.clippedReply(output)
        }
    }
    private static func codexThreadActivity(_ status: String) -> String {
        switch status {
        case "active": return "Running"
        // Codex keeps systemError until another turn starts. It describes an idle thread with a failure.
        case "idle", "notLoaded", "systemError": return "Idle"
        default: return "Unknown"
        }
    }
    /// A completed turn whose only content is a context compaction: no agent message to report.
    static func isCompactionOnly(_ turn: Object) -> Bool {
        let types = (turn["items"] as? [Object] ?? []).map { string($0["type"]) }
        return string(turn["status"]) == "completed" && types.contains("contextCompaction") && !types.contains("agentMessage")
    }
    func reconcileObservedThread(_ thread: Object, sessionID: String) {
        applyThread(thread, sessionID: sessionID)
        let turns = (thread["turns"] as? [Object] ?? []).filter { !Self.isCompactionOnly($0) }
        if let last = turns.last, ["completed", "failed", "interrupted"].contains(string(last["status"])) { recordCompletion(sessionID: sessionID, turn: last) }
    }
    public func createProject(name: String, goal: String) throws -> Project {
        guard ControlPolicy.safeProjectName(name) else { throw YmuxError.message("Project folder must use letters, digits, underscores, or hyphens, starting with a letter or digit") }
        if let problem = ProjectCatalog.folderProblem(rootPath: state.settings.projectRoot) { throw YmuxError.message(problem) }
        let root = URL(fileURLWithPath: (state.settings.projectRoot as NSString).expandingTildeInPath).resolvingSymlinksInPath()
        let target = root.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: target.path) else {
            // An archived project's folder is still there (#298); say so rather than clash with it.
            if let archived = projects.first(where: { $0.path == target.resolvingSymlinksInPath().path && isProjectArchived($0.id) }) {
                throw YmuxError.message("An archived project named \(name) already exists (id \(archived.id)). To use it, give the goal that project; that unarchives it. Otherwise choose another name.")
            }
            throw YmuxError.message("Project already exists; list projects and use its ID")
        }
        let staging = root.appendingPathComponent(".ymux-create-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            try "---\nstatus: active\n---\n# \(name)\n\n## Goal\n\n\(goal)\n\n## Current State & Decisions\n\n## Backlog\n\n## Key Links\n".write(to: staging.appendingPathComponent("PROJECT.md"), atomically: true, encoding: .utf8)
            try ProjectInstructions.seed(in: staging, projectRoot: root)
            try FileManager.default.moveItem(at: staging, to: target)
        } catch { try? FileManager.default.removeItem(at: staging); throw error }
        discoverProjects()
        guard let project = projects.first(where: { $0.path == target.path }) else { throw YmuxError.message(projectDiscoveryError ?? "Project created; refresh the catalog to see it") }
        return project
    }
    /// The project goals work from until they have their own, and the goal manager's home.
    @discardableResult public func createHomeProject() throws -> Project {
        try createProject(name: "0_meta", goal: "Route unassigned goals to their work projects.")
    }
    public func createSession(projectID: String, title: String, workspace: String, manager: Bool, readOnly: Bool = false, parentID: String? = nil, select: Bool = true, coordinatorGoalID: String? = nil, coordinatorGeneration: Int? = nil, standalone: Bool = false, modelChoice: ModelChoice? = nil, quickChat: Bool = false, sideChatGoalID: String? = nil) async throws -> String {
        if (state.settings.modelCatalog ?? []).isEmpty {
            if client.connected { state.settings.modelCatalog = try await loadCodexModelCatalog() } else { await refreshModelCatalog() }
        }
        let resolvedChoice = try resolveModel(modelChoice)
        if resolvedChoice?.provider == .agy { try validateAgySession(readOnly: readOnly) }
        if resolvedChoice?.provider == .pi {
            if let problem = providerProblem(.pi) { throw YmuxError.message(problem) }
        }
        guard canStartWork(provider: resolvedChoice?.provider ?? .codex) else { throw YmuxError.message("Connect the selected provider before starting a session") }
        guard let project = projects.first(where: { $0.id == projectID }) else { throw YmuxError.message("Project is not in the catalog") }
        guard !standalone || (!manager && parentID == nil && coordinatorGoalID == nil) else { throw YmuxError.message("Standalone sessions cannot belong to a manager or goal") }
        let parent = standalone ? nil : (parentID ?? topManager?.id)
        if let parent { try Hierarchy.validateParent(childID: nil, parentID: parent, sessions: state.sessions) }
        let cwd = URL(fileURLWithPath: workspace).resolvingSymlinksInPath().path
        guard cwd == project.path || project.workspaces.contains(cwd) else { throw YmuxError.message("Start sessions in the project's own folder; agents can still work on files elsewhere") }
        var s = Session(projectID: projectID, title: title, workspace: cwd, manager: manager, readOnly: readOnly)
        s.modelChoice = resolvedChoice
        s.standalone = standalone
        if quickChat && standalone { s.quickChat = true }
        if let sideChatGoalID, standalone, let goal = state.goals?.first(where: { $0.id == sideChatGoalID }) {
            s.sideChatGoalID = sideChatGoalID; s.sideChatOrientation = sideChatOrientation(goal)
        }
        s.parentID = parent; s.coordinatorGoalID = coordinatorGoalID; s.coordinatorGeneration = coordinatorGeneration
        // A lead that takes over shows as the one before it did.
        let former = state.goals?.first { $0.id == coordinatorGoalID }.flatMap { goal in state.sessions.first { $0.id == goal.managerID && $0.coordinatorGoalID == goal.id && $0.provider == s.provider } }
        s.headless = former.map { $0.headless } ?? (state.settings.opensInPanel(s.provider) ? true : nil)
        s.x = 200 + Double(state.sessions.count % 3) * 300; s.y = manager ? 120 : 340 + Double(state.sessions.count / 3) * 190
        s.activity = "Creating"; state.sessions.append(s); tellClients(.sessionCreated(s.id, select: select))
        try persist("session.requested")
        do {
            let result = try await startThread(s)
            guard let i = state.sessions.firstIndex(where: { $0.id == s.id }) else { throw YmuxError.message("Missing session") }
            let threadID = string(object(result["thread"])["id"])
            guard !threadID.isEmpty else { throw YmuxError.message("Codex did not return a thread ID") }
            state.sessions[i].threadID = threadID; state.sessions[i].activity = "Idle"
            adoptUnassignedSessions(); try persist("session.created"); return s.id
        } catch {
            if let i = state.sessions.firstIndex(where: { $0.id == s.id }) { state.sessions[i].activity = "Unknown"; state.sessions[i].lastOutcome = "Creation outcome unknown: \(error.localizedDescription)" }
            try? persist("session.creation_unknown"); throw error
        }
    }
    public func createStandaloneSession(projectID: String, readOnly: Bool = false, modelChoice: ModelChoice? = nil) async throws -> String {
        guard let project = projects.first(where: { $0.id == projectID }) else { throw YmuxError.message("Choose a catalog project") }
        return try await createSession(projectID: project.id, title: project.name + " session", workspace: project.path, manager: false, readOnly: readOnly, standalone: true, modelChoice: modelChoice)
    }
    /// A new thread gets this build's tools (`dynamicTools`), so its instructions are this build's
    /// too, whatever revision the session's earlier conversation had (#394).
    static func startedSession(_ session: Session) -> Session { var s = session; s.reviewToolRevision = reviewToolRevision; return s }
    static func startParameters(_ session: Session, model: String = "", routing: String = "", localTasks: Bool = false) -> Object {
        let started = startedSession(session)
        var params: Object = ["cwd": session.workspace, "sandbox": session.readOnly ? "read-only" : "workspace-write", "approvalPolicy": "on-request"]
        if let choice = session.modelChoice { params["model"] = choice.model; if !choice.effort.isEmpty { params["config"] = ["model_reasoning_effort": choice.effort] } }
        else if !model.isEmpty { params["model"] = model }
        let tools = dynamicTools(for: session, localTasks: localTasks)
        if !tools.isEmpty { params["dynamicTools"] = tools }
        if hasInstructions(session) { params["developerInstructions"] = instructions(for: started, routing: routing) }
        return params
    }
    func startThread(_ session: Session) async throws -> Object {
        // agy creates its conversation only on submission of the first message.
        if session.provider == .agy {
            try validateAgySession(readOnly: session.readOnly)
            return ["thread": ["id": "agy-new-" + session.id, "status": ["type": "idle"]]]
        }
        if session.provider.terminalHosted { return ["thread": ["id": UUID().uuidString.lowercased(), "status": ["type": "idle"]]] }
        trustManagedFolder(session)
        let result = try await client.call("thread/start", Self.startParameters(session, model: state.settings.model, routing: routingInstructions(for: session), localTasks: offersLocalTasks), timeout: 120)
        notePolicy(Self.startedSession(session), threadID: string(object(result["thread"])["id"]))
        // The new thread has this build's tools for good.
        if let i = state.sessions.firstIndex(where: { $0.id == session.id }) { state.sessions[i].reviewToolRevision = Self.reviewToolRevision }
        return result
    }
    public func send(_ id: String, text: String, caller: String = "human", expectedRevision: Int? = nil, title: String? = nil) async throws {
        try await send(id, text: text, caller: caller, expectedRevision: expectedRevision, title: title, onAccepted: { _ in })
    }
    /// Bind the work carried by a review to the provider's exact turn.
    func send(_ id: String, text: String, caller: String, expectedRevision: Int?, title: String? = nil, pendingInput: [String]? = nil, onAccepted: (String?) -> Void) async throws {
        let assignmentTitle = try Self.assignmentTitle(title)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        try ensureSessionNotMoving(id)
        try await waitForRestore(id)
        // A hibernated agent is started and connected before anything records this as being sent (#390).
        beginWork(id); defer { endWork(id) }
        try await wake(id, for: caller == "human" ? .user : .work)
        guard var i = state.sessions.firstIndex(where: { $0.id == id }) else { throw YmuxError.message("Unknown session") }
        guard !inFlight.contains(id), !switchingModels.contains(id) else { throw YmuxError.message("Another action or model change is being dispatched") }
        // Agents cannot refresh a terminal themselves. A disconnected Claude, Pi, or
        // Antigravity session reconnects first and settles any unfinished turn.
        if caller != "human", !state.sessions[i].archived,
           (state.sessions[i].provider.terminalHosted && !claudeReady.contains(id))
            || (state.sessions[i].provider == .agy && agyACPSessions[id]?.connected != true) {
            _ = try await refresh(id)
            guard let current = state.sessions.firstIndex(where: { $0.id == id }) else { throw YmuxError.message("Unknown session") }
            i = current
            guard !inFlight.contains(id), !switchingModels.contains(id) else { throw YmuxError.message("Another action or model change is being dispatched") }
        }
        if caller.hasPrefix("manager:"), let target = state.sessions.first(where: { $0.id == id }), target.manager {
            guard target.coordinatorGoalID == nil else { throw YmuxError.message("Use ymux_message_goal for this dedicated coordinator; do not assign it a second goal or occupy the front conversation") }
            let callerID = String(caller.dropFirst(8))
            guard Hierarchy.isDescendant(id, of: callerID, sessions: state.sessions) else { throw YmuxError.message("Managers can instruct only subordinate managers") }
        }
        // Goal state gates automation, not an explicit human conversation.
        try validateGoalSessionProject(state.sessions[i])
        if caller != "human" { try validateCoordinatorDispatch(state.sessions[i]) }
        try ControlPolicy.validate(session: state.sessions[i], expectedRevision: expectedRevision ?? state.sessions[i].revision, caller: caller)
        guard canStartWork(provider: state.sessions[i].provider), !state.sessions[i].threadID.isEmpty else { throw YmuxError.message(hostDraining ? "Codex is finishing shutdown; this instruction was not sent" : "Reconnect and reconcile the session first") }
        inFlight.insert(id); defer { inFlight.remove(id) }
        if caller.hasPrefix("manager:") {
            if let gid = state.sessions[i].goalID {
                guard state.goals?.contains(where: { $0.id == gid && goalIsEffectivelyActive($0) && $0.managerID == String(caller.dropFirst(8)) }) == true else { throw YmuxError.message("Choose your own active goal; this session belongs to another manager or a snoozed/done goal") }
            } else {
                let owner = String(caller.dropFirst(8))
                guard state.sessions[i].parentID == owner else { throw YmuxError.message("Associate a worker reporting to you before dispatch") }
                guard state.sessions.first(where: { $0.id == owner })?.intent.hasPrefix("ymux goal reconciliation") != true else { throw YmuxError.message("Associate the worker with an explicit active goal before dispatching from a goal review") }
                let goal = try updateGoal(managerID: owner, args: ["title": String(state.sessions[i].title.prefix(200)), "detail": String(text.prefix(8000))])
                state.sessions[i].goalID = goal.id
            }
        }
        let beforeInstruction = state, turnBeforeDispatch = state.sessions[i].activeTurn
        // An explicit send can beat the turn-end task to this dispatch. Claim
        // the same prefix atomically, ahead of the newer message in that case.
        let pending = caller == "human" && state.sessions[i].provider == .claude ? state.sessions[i].pendingClaudeInput : nil
        if let pendingInput, pendingInput != pending { return }
        let combined = pendingInput == nil && pending != nil ? ((pending ?? []) + [text]).joined(separator: "\n\n") : text
        if pending != nil {
            state.sessions[i].pendingClaudeInput = nil
            state.sessions[i].claudeInputOffer = nil
        }
        if let assignmentTitle { state.sessions[i].title = assignmentTitle }
        // After a send whose outcome wasn't known, ymux's next one says it may repeat (#406).
        let text = caller == "human" ? combined : withResendNote(id, text)
        state.sessions[i].intent = text; state.sessions[i].revision += 1
        noteDiscussionTurn(id, caller: caller)
        if caller == "human" { humanMessageAt[id] = Date() }
        let receipt = ActionReceipt(sessionID: id, operation: "turn/start", detail: String(text.prefix(500)))
        state.receipts.append(receipt); state.receipts = Array(state.receipts.suffix(300))
        do { try persist("instruction.requested") } catch { state = beforeInstruction; throw error }
        do {
            let previousTurn = state.sessions[i].reportedTurnID
            let r = try await providerTurn(state.sessions[i], text: text, human: caller == "human")
            let turnID = string(object(r["turn"])["id"])
            if let i = state.sessions.firstIndex(where: { $0.id == id }) {
                if turnID.isEmpty {
                    // Wait for provider status when the acceptance gives us no turn.
                    // Keep any start or finish already observed during the dispatch.
                    if state.sessions[i].activeTurn == nil, state.sessions[i].reportedTurnID == previousTurn {
                        state.sessions[i].activity = "Unknown"
                        state.sessions[i].updatedAt = Date()
                    }
                } else if state.sessions[i].reportedTurnID != turnID {
                    state.sessions[i].activeTurn = turnID; state.sessions[i].activity = "Running"
                    state.sessions[i].latestOutput = ""; state.sessions[i].updatedAt = Date()
                }
            }
            onAccepted(turnID.isEmpty || turnID == previousTurn ? nil : turnID)
            uncertainSessions.remove(id)
            setReceipt(receipt.id, "Accepted"); try persist("instruction.accepted")
        } catch where error is NothingDelivered {
            // Nothing reached the agent: keep the previous intent and revision.
            if let i = state.sessions.firstIndex(where: { $0.id == id }), let before = beforeInstruction.sessions.first(where: { $0.id == id }) {
                if let pending { state.sessions[i].pendingClaudeInput = pending + (state.sessions[i].pendingClaudeInput ?? []) }
                state.sessions[i].title = before.title; state.sessions[i].intent = before.intent; state.sessions[i].revision = before.revision
            }
            setReceipt(receipt.id, "Not delivered"); try? persist("instruction.not_delivered"); throw error
        } catch {
            // Whether the text arrived is unknown, but a turn that started meanwhile is running (#378).
            if let i = state.sessions.firstIndex(where: { $0.id == id }) {
                let s = state.sessions[i]
                if s.activity != "Running" || s.activeTurn == nil || s.activeTurn == turnBeforeDispatch { state.sessions[i].activity = "Unknown" }
            }
            // Taken as not delivered: what it carried goes again, with a note that it may repeat (#406).
            uncertainSessions.insert(id)
            setReceipt(receipt.id, "Outcome unknown"); try? persist("instruction.unknown"); throw error
        }
    }
    public func steer(_ id: String, text: String) async throws {
        _ = try await steerTurn(id, text: text)
    }

    /// The turn the provider accepted the input into, when it returns an ID.
    func steerTurn(_ id: String, text: String) async throws -> String? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        try ensureSessionNotMoving(id)
        guard !inFlight.contains(id), !switchingModels.contains(id), state.sessions.first(where: { $0.id == id })?.archived == false else { throw YmuxError.message("Wait for pending actions before steering") }
        if let session = state.sessions.first(where: { $0.id == id }), session.provider == .agy {
            return try await steerAgyTurn(id, text: text, human: true)
        }
        if let session = state.sessions.first(where: { $0.id == id }), session.provider == .pi {
            return try await queuedTerminalDelivery(id, text: text, deliverAs: "steer", human: true)
        }
        if let session = state.sessions.first(where: { $0.id == id }), session.provider == .claude {
            if let turn = session.activeTurn, session.isGoalManager || session.isQuickChat || session.isSideChat {
                try steerClaudeConversation(session, text: text)
                return turn
            }
            // Explicit interruptions of reports and lead feedback still use the original path.
            do { try await interruptAndWait(id) } catch { throw ClaudeRefused(message: error.localizedDescription) }
            var acceptedTurn: String?
            try await send(id, text: text, caller: "human", expectedRevision: nil) { acceptedTurn = $0 }
            return acceptedTurn
        }
        guard let i = state.sessions.firstIndex(where: { $0.id == id }),
              !state.sessions[i].archived,
              state.sessions[i].activity == "Running", let turn = state.sessions[i].activeTurn,
              client.connected, !inFlight.contains(id) else {
            throw YmuxError.message("Connect a running, non-archived session before steering")
        }
        inFlight.insert(id); defer { inFlight.remove(id) }
        let before = state, previous = state.sessions[i]
        state.sessions[i].intent = text; state.sessions[i].revision += 1
        let receipt = ActionReceipt(sessionID: id, operation: "turn/steer", detail: String(text.prefix(500)))
        state.receipts.append(receipt); state.receipts = Array(state.receipts.suffix(300))
        do { try persist("steer.requested") } catch { state = before; throw error }
        do {
            let session = state.sessions[i]
            let params = turnParameters(["threadId": session.threadID, "expectedTurnId": turn, "input": [["type": "text", "text": text]]], session: session)
            _ = try await client.call("turn/steer", params)
            finishInboxWait(id, reason: "Human input received; respond to the latest user instruction")
            setReceipt(receipt.id, "Accepted"); try persist("steer.accepted")
            return turn
        } catch where error is NothingDelivered {
            // For example, the turn ended just before the steer arrived.
            if let j = state.sessions.firstIndex(where: { $0.id == id }) { state.sessions[j].intent = previous.intent; state.sessions[j].revision = previous.revision }
            setReceipt(receipt.id, "Not delivered"); try? persist("steer.not_delivered"); throw error
        } catch {
            if let j = state.sessions.firstIndex(where: { $0.id == id }) { state.sessions[j].activity = "Unknown" }
            setReceipt(receipt.id, "Outcome unknown"); try? persist("steer.unknown"); throw error
        }
    }
    func setReceipt(_ id: String, _ status: String) { if let i = state.receipts.firstIndex(where: { $0.id == id }) { state.receipts[i].state = status } }
    /// Stops an agent: its own turn, and the Codex subagents it started, which Codex would
    /// keep running (#462). An agent whose own turn has ended can still have some.
    public func interrupt(_ id: String) async throws {
        let outcome = try await interruptWork(id)
        guard !outcome.stillRunning.isEmpty else { return }
        throw YmuxError.message("Codex hasn't stopped \(sessionName(id))’s \(outcome.stillRunning.count == 1 ? "subagent" : "subagents") \(outcome.stillRunning.joined(separator: ", ")) yet. Try again.")
    }
    /// `interrupt`, saying what it stopped instead of failing over a subagent that still runs.
    @discardableResult func interruptWork(_ id: String) async throws -> InterruptOutcome {
        var outcome = InterruptOutcome()
        guard let s = state.sessions.first(where: { $0.id == id }) else { return outcome }
        var failure: Error?
        if let turn = s.activeTurn {
            do { outcome.ownTurn = try await interruptOwnTurn(s, turn: turn) } catch { failure = error }
            // An interrupt and its reply can straddle the start of a new turn.
            if failure == nil, state.sessions.first(where: { $0.id == id })?.activeTurn == turn {
                finishInboxWait(id, reason: "Turn interrupted")
            }
        }
        if s.provider == .codex, !s.isHistoryOnly {
            let stop = await stopSubagents(under: codexRoots(s), deadline: Date().addingTimeInterval(Self.subagentStopTimeout))
            outcome.subagents = stop.stopped.map { $0.subagent ?? "subagent" }
            outcome.stillRunning = stop.running.map { $0.subagent ?? "subagent" }
            outcome.checkedSubagents = stop.checked
        }
        if let failure { throw failure }
        return outcome
    }
    /// Whether the turn was still running.
    private func interruptOwnTurn(_ s: Session, turn: String) async throws -> Bool {
        if s.provider == .agy {
            try await interruptAgyTurn(s.id)
            return true
        }
        if s.provider.terminalHosted {
            _ = try await claudeCommand(s.id, operation: "interrupt")
            return true
        }
        do {
            _ = try await client.call("turn/interrupt", ["threadId": s.threadID, "turnId": turn])
        } catch {
            // In a restart drain Codex exits as soon as its last turn ends, and can close
            // the connection before it replies (#445). ymux reconnects once it's gone and
            // reconciles the turn; one that didn't end stays listed as blocking the drain.
            if hostDraining, !(error is NothingDelivered) { return true }
            // Codex can reject an interrupt for a turn that already ended. Its history says how.
            if Self.codexTurnHadEnded(error), await settleEndedTurn(s) { return false }
            guard await reconcileCodexInterrupt(s, turn: turn) else { throw error }
            return false
        }
        _ = await reconcileCodexInterrupt(s, turn: turn)
        return true
    }
    static func codexTurnHadEnded(_ error: Error) -> Bool { error is NothingDelivered && error.localizedDescription.contains("no active turn") }
    private func reconcileCodexInterrupt(_ session: Session, turn: String) async -> Bool {
        guard let current = state.sessions.first(where: { $0.id == session.id }), current.threadID == session.threadID else { return false }
        guard current.activeTurn == turn else { return current.activeTurn == nil && current.activity == "Idle" }
        guard client.connected,
              let response = try? await client.call("thread/read", ["threadId": session.threadID, "includeTurns": false], timeout: 3) else { return false }
        let thread = object(response["thread"])
        guard string(thread["id"]) == session.threadID,
              Self.codexThreadActivity(string(object(thread["status"])["type"])) == "Idle",
              let i = state.sessions.firstIndex(where: { $0.id == session.id && $0.threadID == session.threadID }) else { return false }
        if state.sessions[i].activeTurn == nil { return state.sessions[i].activity == "Idle" }
        guard state.sessions[i].activeTurn == turn, state.sessions[i].revision == current.revision else { return false }

        // The snapshot confirms it stopped even if the completion notification was missed.
        // Leave the outcome open for a later completion or refresh to fill in.
        flushOutput()
        state.sessions[i].activeTurn = nil
        state.sessions[i].activity = "Idle"
        state.sessions[i].lastOutcome = "Turn ended. Use Refresh status to retrieve its result."
        clearCodexTurnAttention(session.id, turn: turn)
        finishInboxWait(session.id, reason: "Turn ended")
        state.sessions[i].updatedAt = Date()
        saveUI()
        return true
    }
    /// A single deadline bounds quit even with several stale or stalled turns.
    /// Sessions doing real work, which quitting would stop. A session inside
    /// `ymux_wait_for_updates` has an open turn but nothing running; its conversation
    /// resumes after a restart.
    /// A Codex agent whose own turn ended still works while a subagent it started does (#462).
    public var sessionsWorkingForQuit: [Session] {
        let subagents = sessionsRunningSubagents
        return state.sessions.filter { ($0.activeTurn != nil && !waitingSessionIDs.contains($0.id)) || subagents.contains($0.id) }
    }
    /// Interrupts every open turn it can: Claude Code's through their terminals, Codex's
    /// while Codex is connected, then the Codex subagents those and idle agents left running
    /// (#462). With Codex disconnected it still interrupts the Claude Code
    /// turns, then throws for the Codex ones unless `skippingDisconnectedCodex`, which the
    /// Mac's quit passes after its question said so (`QuitPlan`, #311).
    ///
    /// Subagents share the quit's limit and never fail it: one that doesn't stop in time holds
    /// the old Codex host open, and the next ymux lists it under Codex stopping.
    public func interruptForQuit(timeout: TimeInterval = 3, skippingDisconnectedCodex: Bool = false) async throws {
        let active = state.sessions.filter { $0.activeTurn != nil }
        guard !active.isEmpty || client.connected else { return }
        let unreachable = !client.connected && active.contains { $0.provider == .codex }
        let deadline = Date().addingTimeInterval(timeout)
        var interrupted: [Session] = [], failure: Error?
        do {
            for session in active where session.provider != .codex || client.connected {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { throw YmuxError.message("Agents did not confirm interruption before the quit deadline.") }
                if session.provider == .agy { try await interruptAgyTurn(session.id); continue }
                if session.provider.terminalHosted { _ = try await claudeCommand(session.id, operation: "interrupt", timeout: remaining); continue }
                do { _ = try await client.call("turn/interrupt", ["threadId": session.threadID, "turnId": session.activeTurn!], timeout: remaining) }
                // It ended by itself, before this or while ymux was away.
                catch where Self.codexTurnHadEnded(error) { continue }
                interrupted.append(session)
            }
        } catch { failure = error }
        if client.connected {
            let roots = state.sessions.reduce(into: Set<String>()) { $0.formUnion(codexRoots($1)) }
            _ = await stopSubagents(under: roots, deadline: min(deadline, Date().addingTimeInterval(Self.subagentQuitTimeout)))
            // Codex sends each turn's end right after its reply. Taking it here records and
            // reports the turn as interrupted, where the next start would find it unknown.
            let patience = min(deadline, Date().addingTimeInterval(0.5))
            while client.connected, Date() < patience, interrupted.contains(where: { s in state.sessions.contains { $0.id == s.id && $0.activeTurn == s.activeTurn } }) {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        if let failure { throw failure }
        if unreachable, !skippingDisconnectedCodex { throw YmuxError.message("Codex is disconnected; interruption cannot be confirmed.") }
    }
    public func recordQuit() throws {
        stopMaintenance()
        stopAllAgyACPSessions()
        // Retain thread/turn IDs and receipts so reconnect can reconcile instead
        // of treating an unconfirmed interrupt as a completed or cancelled turn.
        for i in state.sessions.indices where state.sessions[i].activeTurn != nil {
            state.sessions[i].activity = "Unknown"
            state.sessions[i].lastOutcome = "Outcome unknown after quit; refresh before sending more work"
        }
        try persist("app.quit")
    }
    /// Used by automatic quick-chat cleanup and the canvas menu. Check before
    /// detaching a terminal, especially Claude's terminal-owned process.
    public func canArchiveSettledSession(_ s: Session) -> Bool {
        tracking.access(.host)
        return !s.archived && archiveBlockers(s, beforeDetaching: true).isEmpty
    }
    /// The menu command, with its shortcut as set on this Mac. A remote host doesn't know the Mac's.
    private var nextNeedsYouHint: String {
        let keys = state.settings.clientModels == nil ? state.settings.shortcuts.combo(.nextNeedsYou) : nil
        return "Go → Next Thing That Needs You" + (keys.map { " (\($0.display))" } ?? "")
    }
    private func archiveBlockers(_ s: Session, beforeDetaching: Bool) -> [String] {
        if s.isGoalManager || (s.manager && s.parentID == nil && s.coordinatorGoalID == nil && s.archived && !s.isHistoryOnly) {
            return ["Use Close Conversation or Restore in Past Sessions for goal manager conversations."]
        }
        if s.isHistoryOnly { return ["This is migrated history. Create a new session to continue."] }
        var reasons: [String] = []
        // Its conversation can't be restored, so its state can't be confirmed either (#445).
        if !s.archived && restoreStopped(s.id) {
        } else if s.activeTurn != nil {
            reasons.append("A turn is still running. Wait for it to finish or choose Interrupt.")
        } else if beforeDetaching && s.activity == "Running" {
            reasons.append("A turn is still running. Choose Refresh status to retrieve it.")
        } else if beforeDetaching && s.activity != "Idle" {
            reasons.append("Its work status is unknown. Choose Refresh status in the agent panel’s menu.")
        }
        if beforeDetaching && inFlight.contains(s.id) {
            reasons.append("An action is still being sent. Wait for it to finish.")
        }
        let requests = attention.filter { $0.sessionID == s.id && $0.holdsAgent }
        if requests.contains(where: { $0.title == "Approval needed" }) {
            reasons.append("An approval is waiting. Review it in the terminal or open it with \(nextNeedsYouHint).")
        }
        if requests.contains(where: { $0.title != "Approval needed" }) {
            reasons.append("The session is waiting for input. Respond in the terminal or open the request with \(nextNeedsYouHint).")
        }
        if externalTerminalIsOpen(s.id) {
            reasons.append("Its external terminal is open. Close that terminal window.")
        }
        if s.terminalPID != nil || (!beforeDetaching && embeddedAttachments.contains(s.id)) {
            reasons.append("Its embedded terminal is open. Choose Detach terminal in the agent panel’s menu.")
        }
        if !s.archived {
            if (state.goals ?? []).contains(where: { $0.managerID == s.id && $0.status != "done" }) {
                reasons.append("It leads active or snoozed goals. Mark those goals as done first.")
            }
            if state.sessions.contains(where: { !$0.archived && $0.parentID == s.id }) {
                reasons.append("It has active reports. Reassign or archive those agents first.")
            }
        }
        return reasons
    }
    private func checkArchive(_ s: Session, beforeDetaching: Bool) throws {
        let reasons = archiveBlockers(s, beforeDetaching: beforeDetaching)
        guard reasons.isEmpty else {
            let operation = s.archived ? "unarchive" : "archive"
            throw YmuxError.message("Can’t \(operation) this session.\n\n" + reasons.joined(separator: "\n"))
        }
    }
    public func archiveSettledSession(_ id: String) throws {
        guard let s = state.sessions.first(where: { $0.id == id }) else { return }
        if !s.archived {
            try checkArchive(s, beforeDetaching: true)
            terminals?.stop(id)
        }
        let previous = state
        do { try archive(id) } catch { state = previous; throw error }
    }
    public func archive(_ id: String) throws {
        guard let i = state.sessions.firstIndex(where: { $0.id == id }) else { return }
        try checkArchive(state.sessions[i], beforeDetaching: false)
        let restoring = state.sessions[i].archived
        if !restoring, state.sessions[i].isQuickChat {
            try keepCurrentConversation(id)
            retireQuickChat(id)
        }
        if !restoring, restoreStopped(id) {
            // Archived without being restored: what its last turn did is unknown (#445).
            state.sessions[i].activeTurn = nil; state.sessions[i].activity = "Unknown"
            state.sessions[i].lastOutcome = "Archived while ymux couldn't restore its conversation (\(restoreFailures[id]?.reason ?? "")); its last turn's outcome is unknown"
            restoreFailures[id] = nil
        }
        state.sessions[i].archived.toggle(); state.sessions[i].hibernatedAt = nil
        // Used again, it starts with nothing open: what it asked belongs to what it did before.
        state.sessions[i].askedQuestions = nil; state.sessions[i].askedProgress = nil
        if restoring {
            state.sessions[i].goalArchiveRevision = nil; state.sessions[i].revision += 1
            if state.sessions[i].isReplacedQuickChat { state.sessions[i].replacedQuickChat = false }
        } else {
            let goalID = state.sessions[i].sideChatGoalID ?? state.sessions[i].goalID
            let lead = goalID.flatMap { goalID in state.goals?.first(where: { $0.id == goalID })?.managerID }
            tellClients(.sessionArchived(id, goalLead: lead.flatMap { lead in lead != id && state.sessions.contains(where: { $0.id == lead && !$0.archived }) ? lead : nil }))
        }
        try persist("session.archive_changed")
        if !restoring, let session = state.sessions.first(where: { $0.id == id }) { unloadThread(of: session) }
    }
    func shouldStartBlankTerminal(_ session: Session) -> Bool {
        if session.handoffContext != nil, let started = session.threadStartedAt, session.activeTurn == nil, session.reportedTurnID == nil,
           !state.receipts.contains(where: { $0.representsInput && $0.sessionID == session.id && $0.time >= started }) { return true }
        return session.isStandalone && session.intent.isEmpty && session.activeTurn == nil
            && session.latestOutput.isEmpty && session.lastOutcome.isEmpty
            && !state.receipts.contains { $0.representsInput && $0.sessionID == session.id && $0.time >= (session.threadStartedAt ?? .distantPast) }
    }
    public func prepareTerminal(_ id: String) async throws {
        guard state.sessions.first(where: { $0.id == id })?.isHistoryOnly != true else { throw YmuxError.message("This session is saved history; create a fresh session instead") }
        await loadTerminalEnvironment()
        if let s = state.sessions.first(where: { $0.id == id }), s.provider == .agy { _ = try await ensureAgyACP(s.id); return }
        if let s = state.sessions.first(where: { $0.id == id }), s.provider.terminalHosted { try await prepareClaude(s); return }
        guard canStartWork else { throw YmuxError.message(hostDraining ? "Waiting for Codex to finish shutdown and reconnect" : "Wait for Codex to reconnect") }
        // initialize can succeed while the server is draining. Resume is the
        // readiness check the remote terminal itself needs, without a new turn.
        if try await !wakeIfHibernated(id, for: .user) { try await refresh(id) }
        guard canStartWork else { throw YmuxError.message("Codex connection changed; wait for reconnection") }
        try await prepareTerminalRelay(id)
    }
    public func openTerminal(_ id: String) async throws {
        if state.sessions.first(where: { $0.id == id })?.provider == .agy { try await openAgyInNativeTUI(id); return }
        if state.sessions.first(where: { $0.id == id })?.provider.terminalHosted == true { throw YmuxError.message("Use the embedded terminal so ymux can keep this agent connected") }
        try await prepareTerminal(id)
        guard let s = state.sessions.first(where: { $0.id == id }), !s.threadID.isEmpty, canStartWork else { throw YmuxError.message("Connect a valid session first") }
        guard !terminalIsOpen(id) else { throw YmuxError.message("This session already has an open terminal") }
        let path = directory.appendingPathComponent("terminal-\(s.id).command")
        var command = try host.terminalCommand(threadID: s.threadID, cwd: s.workspace, endpoint: try terminalEndpoint(id), startBlank: shouldStartBlankTerminal(s))
        // The marker prevents duplicate terminal attachments and unsafe host restarts.
        let marker = directory.appendingPathComponent("terminal-\(s.id).pid")
        command = command.replacingOccurrences(of: "exec ", with: "echo $$ > \(CodexHost.quote(marker.path))\ntrap \(CodexHost.quote("rm -f " + CodexHost.quote(marker.path))) EXIT\n")
        try command.write(to: path, atomically: true, encoding: .utf8); try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        // Reserve attachment ownership before Terminal has a chance to launch.
        try String(getpid()).write(to: marker, atomically: true, encoding: .utf8)
        guard openLauncher?(path) == true else {
            try? FileManager.default.removeItem(at: marker)
            throw YmuxError.message("macOS could not open the terminal launcher")
        }
    }
    public func embeddedTerminalCommand(_ id: String) throws -> String {
        if let s = state.sessions.first(where: { $0.id == id }), s.provider == .agy { throw YmuxError.message("Antigravity uses Chat UI. Use Open in Antigravity TUI from the session menu when idle.") }
        if let s = state.sessions.first(where: { $0.id == id }), s.provider.terminalHosted { return try terminalCLITerminalCommand(s) }
        guard let s = state.sessions.first(where: { $0.id == id }), !s.archived, !s.threadID.isEmpty, canStartWork else { throw YmuxError.message("Connect a valid session first") }
        guard !externalTerminalIsOpen(id) else { throw YmuxError.message("Close this session's external terminal before attaching here") }
        guard s.canAttachTerminal else { throw YmuxError.message("Send the first instruction to initialize this conversation") }
        let path = directory.appendingPathComponent("embedded-\(s.id).command")
        let command = try host.terminalCommand(threadID: s.threadID, cwd: s.workspace, endpoint: try terminalEndpoint(id), startBlank: shouldStartBlankTerminal(s), loginShell: false).replacingOccurrences(of: "\nexec ", with: "\nexport TERM=xterm-256color COLORTERM=truecolor\nexec ")
        try command.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        // No startup files: the login environment comes from `terminalEnvironment` (#209).
        // On Linux the script runs under /bin/sh (`CodexHost.scriptShell`).
        return CodexHost.scriptShell + " " + CodexHost.quote(path.path)
    }
    public func terminalIsOpen(_ id: String) -> Bool { embeddedAttachments.contains(id) || externalTerminalIsOpen(id) }
    public func externalTerminalIsOpen(_ id: String) -> Bool {
        let marker = directory.appendingPathComponent("terminal-\(id).pid")
        if let text = try? String(contentsOf: marker, encoding: .utf8), let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), kill(pid, 0) == 0 { return true }
        return false
    }
    public func restartHost() async throws {
        guard state.sessions.allSatisfy({ $0.activeTurn == nil }), !attention.contains(where: \.holdsAgent) else { throw YmuxError.message("Interrupt or finish all active turns and resolve attention before restarting Codex") }
        terminals?.stopAll()
        guard !state.sessions.contains(where: { terminalIsOpen($0.id) }) else { throw YmuxError.message("Close attached terminals before restarting Codex") }
        client.disconnect(); try host.stopOwned()
        for _ in 0..<30 { try? await Task.sleep(nanoseconds: 100_000_000); if (try? host.clearStoppedRecord()) != nil { break } }
        try await connect()
    }
    public func acknowledge(_ id: String) { if let i = state.sessions.firstIndex(where: { $0.id == id }) { state.sessions[i].unread = false; saveUI() } }
    func observe(_ method: String, _ p: Object) {
        relayNotification(method, p)
        noteCodexThread(method, p)
        if method == "serverRequest/resolved" {
            resolveServerRequest(jsonText(p["requestId"] ?? ""))
            return
        }
        let tid = string(p["threadId"])
        guard let i = sessionIndex(thread: tid) else { return }
        if state.sessions[i].provider == .codex { noteCodexFeed(state.sessions[i].id, method, p) }
        if ["turn/started", "turn/completed", "item/started", "item/completed"].contains(method) {
            startAskedCatchUp(state.sessions[i].id, again: method == "turn/started")
            if method.hasPrefix("turn/") { noteAskedProgress(i, turn: string(object(p["turn"])["id"]), complete: method == "turn/completed") }
        }
        switch method {
        case "turn/started":
            turnStartedAt[state.sessions[i].id] = Date()
            // Claude Code wrote its prompt with the permission mode it's in.
            if state.sessions[i].provider == .claude, state.sessions[i].claudeQuietSincePrompt != true { state.sessions[i].claudeQuietSincePrompt = true; saveUI() }
            // Direct terminal work invalidates stale manager plans without locking out either caller.
            // A turn Claude Code starts for its own prompt is the same assignment (#381).
            let turn = object(p["turn"]), turnID = string(turn["id"])
            let selfStarted = turn["selfStarted"] as? Bool == true
            if !selfStarted, !inFlight.contains(state.sessions[i].id) && state.sessions[i].activeTurn != turnID {
                state.sessions[i].revision += 1
            }
            outputBeforeTurn[state.sessions[i].id] = state.sessions[i].latestOutput
            state.sessions[i].selfStartedTurnID = selfStarted ? turnID : nil
            state.sessions[i].activeTurn = turnID; state.sessions[i].activity = "Running"; state.sessions[i].latestOutput = ""
        case "thread/compacted": noteCodexCompaction(i, threadID: tid, turnID: string(p["turnId"])); return
        case "thread/tokenUsage/updated": noteCodexTokenUsage(i, p); return
        case "item/autoApprovalReview/completed": noteCodexReview(state.sessions[i].id, p); return
        case "item/started", "item/completed":
            let item = object(p["item"])
            if string(item["type"]) == "contextCompaction" { noteCodexCompaction(i, threadID: tid, turnID: string(p["turnId"])); return }
            if string(item["type"]) == "fileChange" {
                codexFileChanges[tid + "/" + string(item["id"])] = method == "item/started" ? AgentRequestCard.codexItemChanges(item) : nil
                return
            }
            if noteAskedQuestions(state.sessions[i].id, item: item) { return }
            // The goal manager's and quick chat's discussions record a turn's last message (#280, #303).
            if method == "item/completed", string(item["type"]) == "agentMessage", hasDiscussion(state.sessions[i].id) {
                discussionLastMessage[state.sessions[i].id] = string(item["text"]); return
            }
            guard method == "item/started", string(item["type"]) == "userMessage" else { return }
            finishInboxWait(state.sessions[i].id, reason: "Human input received; respond to the latest user instruction")
            let message = Self.userText(item), text = CodexQuestionReply.shown(message)
            noteAskedAnswers(state.sessions[i].id, message: message)
            let intent = text.isEmpty ? "Direct terminal input (see conversation)" : text
            // Includes terminal steering during an existing turn. Repeated notifications
            // with the same text do not keep advancing the revision.
            if state.sessions[i].intent != intent {
                state.sessions[i].intent = intent
                state.sessions[i].revision += 1
            }
        case "item/agentMessage/delta":
            let session = state.sessions[i]
            if Self.alreadyReportedPolicyRefusal(session, turn: string(p["turnId"])) { return }
            streamOutput(i, currentOutput(session) + string(p["delta"]))
            return
        case "turn/completed":
            completeObservedTurn(i, turn: object(p["turn"]))
            return
        case "error":
            let turnID = string(p["turnId"])
            let failure: Object = ["id": turnID, "status": "failed", "error": object(p["error"])]
            // A policy denial is terminal. A retry or an error for another turn cannot settle this one.
            guard state.sessions[i].provider == .codex, p["willRetry"] as? Bool == false,
                  !turnID.isEmpty, state.sessions[i].activeTurn == turnID, Self.isCodexPolicyRefusal(failure) else { return }
            completeObservedTurn(i, turn: failure)
            return
        case "thread/status/changed":
            var activity = Self.codexThreadActivity(string(object(p["status"])["type"]))
            // An idle thread with a turn ymux saw start and never saw end: its turn/completed
            // was lost (a dropped connection, a restarted host). Until a refresh reads how the
            // turn ended, its state is unknown, not Idle beside a running turn (#445).
            if activity == "Idle", state.sessions[i].activeTurn != nil { activity = "Unknown" }
            // Repeated statuses arrive throughout a turn; publishing them re-renders the window.
            guard state.sessions[i].activity != activity else { return }
            state.sessions[i].activity = activity
        default: return
        }
        state.sessions[i].updatedAt = Date(); saveUI()
    }

    private static func alreadyReportedPolicyRefusal(_ session: Session, turn: String) -> Bool {
        session.reportedTurnID == turn && session.lastOutcome == "failed: " + codexRefusalMessage
    }

    private func completeObservedTurn(_ i: Int, turn: Object) {
        let session = state.sessions[i], turnID = string(turn["id"])
        guard session.activeTurn == nil || session.activeTurn == turnID else { return }
        // The refusal can arrive before turn/completed. Its outcome and discussion are already saved.
        if Self.alreadyReportedPolicyRefusal(session, turn: turnID) { return }
        flushOutput()
        let output = Self.turnOutput(turn), before = outputBeforeTurn.removeValue(forKey: session.id)
        saveContextOfEndedTurn(i)
        let compacted = compactionTurns.removeValue(forKey: session.id)
        state.sessions[i].activeTurn = nil
        state.sessions[i].activity = "Idle"
        let compactionOnly = compacted == turnID && string(turn["status"]) == "completed" && output.isEmpty && state.sessions[i].latestOutput.isEmpty
        if compactionOnly {
            state.sessions[i].latestOutput = before ?? ""
        } else {
            state.sessions[i].lastOutcome = Self.turnOutcome(turn)
            state.sessions[i].unread = true
            if !output.isEmpty { state.sessions[i].latestOutput = Self.clippedReply(output) }
            if session.provider == .codex {
                clearCodexTurnAttention(session.id, turn: turnID)
                codexFileChanges = codexFileChanges.filter { !$0.key.hasPrefix(session.threadID + "/") }
            }
        }
        finishInboxWait(session.id, reason: "Turn finished")
        if compactionOnly { state.sessions[i].updatedAt = Date() }
        else { recordCompletion(sessionID: session.id, turn: turn) }
        saveUI()
        if session.pendingClaudeInput != nil {
            Task { [weak self] in await self?.deliverClaudeInput(session.id) }
        }
    }

    private func resolveServerRequest(_ wire: String) {
        for sid in inboxWaits.filter({ $0.value.requestKey == wire }).map(\.key) { finishInboxWait(sid, reason: "Tool request resolved") }
        let source = attention.first { $0.isCodexRequest(wire) }?.sessionID
        attention.removeAll { $0.isCodexRequest(wire) }
        if let source, !isHeldUp(source) {
            settleHumanInputUpdate(source)
            saveUI()
        }
    }

    func clearCodexTurnAttention(_ sessionID: String, turn: String) {
        guard !turn.isEmpty else { return }
        for request in attention.filter({ $0.sessionID == sessionID && string($0.params["turnId"]) == turn }) {
            // A request belongs to the turn that just ended. Unblock its terminal even if Codex's resolution was missed.
            relayNotification("serverRequest/resolved", ["requestId": request.wireID])
            resolveServerRequest(jsonText(request.wireID))
        }
    }

    private func request(id: Any, method: String, params: Object) async {
        if method == "item/tool/call" { await handleTool(id: id, params: params); return }
        guard let s = state.sessions.first(where: { !$0.isHistoryOnly && $0.threadID == string(params["threadId"]) }) else { await client.reject(id, message: "No managed session for request"); return }
        let turnID = string(params["turnId"])
        // RPC request handlers can run after the completion notification for the same turn.
        if !turnID.isEmpty, s.reportedTurnID == turnID, s.activeTurn != turnID { return }
        if !attention.contains(where: { $0.isCodexRequest(jsonText(id)) }) {
            var shown = params
            if method == "item/fileChange/requestApproval" { shown[AgentRequestCard.codexChanges] = codexFileChanges[s.threadID + "/" + string(params["itemId"])] }
            // An app-server counts its requests from 0 again when it restarts. An answer that waited for the
            // connection on another Mac or an iPhone must not reach the next request with the same number.
            attention.append(Attention(id: "codex:" + UUID().uuidString, wireID: id, method: method, params: shown, sessionID: s.id, generation: generation))
            terminalRelays[s.id]?.broadcast(["id": id, "method": method, "params": params])
            enqueueUpdate(from: s.id, kind: "Needs human input", detail: method + ": " + String(jsonText(params).prefix(4000)))
            saveUI()
        }
    }
    public func answer(_ request: Attention, response: Object) async throws {
        if request.method == Attention.piDialog || request.method == Attention.folderTrust { try await answerHeadless(request, response: response); return }
        guard !request.method.hasPrefix("pi/") else { throw YmuxError.message("Answer in the agent's terminal") }
        if request.method.hasPrefix("claude/") { try await answerClaudeDialog(request, response: response); return }
        if request.method == Attention.agyApproval {
            guard attention.contains(where: { $0.id == request.id }) else { throw YmuxError.message("This request is stale") }
            try answerAgyPermission(request, response: response)
            return
        }
        if request.method == Attention.codexAsked { try await answerAskedQuestions(request, response: response); return }
        guard request.generation == generation, attention.contains(where: { $0.id == request.id }) else { throw YmuxError.message("This request is stale") }
        try await client.respond(request.wireID, result: request.agentResponse(response))
        // Keep the request until Codex emits resolution; sending is not confirmation. An open
        // terminal hears of it too (`relayNotification`) and closes its own prompt.
    }
        public func project(for session: Session) -> Project? { view.project(for: session) }
    public func sessionInfo(_ s: Session) -> Object {
        let denied = (s.deniedCalls ?? []).filter { $0.threadID == s.threadID }.map { Self.deniedCallInfo($0, session: s) }
        return sessionFields(s).merging(denied.isEmpty ? [:] : ["deniedCalls": denied]) { _, new in new }
    }
    func reuseWorkerInfo(_ worker: Session) -> Object {
        var result: Object = ["session_id": worker.id, "status": "reused", "activity": worker.activity, "intent_revision": worker.revision,
                              "archived": worker.archived, "goal_id": worker.goalID as Any? ?? NSNull()]
        let denied = (worker.deniedCalls ?? []).filter { $0.threadID == worker.threadID }
        if !denied.isEmpty { result["deniedCalls"] = denied.map { Self.deniedCallInfo($0, session: worker) } }
        let pending = pendingAttention(worker)
        if !pending.isEmpty { result["pendingAttention"] = pending }
        if let restore = restoreInfo(worker.id) as? Object { result["restore"] = restore }
        if worker.isHibernated { result["hibernated"] = hibernationInfo(worker) }
        if let skipped = claudeSkippedHooks[worker.id], !skipped.isEmpty { result["skippedClaudeHooks"] = skipped }
        if !worker.lastOutcome.isEmpty && worker.lastOutcome != "completed" { result["lastOutcome"] = worker.lastOutcome }
        return result
    }
    private func pendingAttention(_ session: Session) -> [[String: String]] {
        attention.filter { $0.sessionID == session.id }.map { request in
            var details = ["type": request.title, "method": request.method]
            if session.provider == .agy {
                details["tool"] = request.params["tool"] as? String
                details["message"] = request.params["message"] as? String
            }
            return details
        }
    }
    private func sessionFields(_ s: Session) -> Object { ["id": s.id, "provider": s.provider.rawValue, "model": s.modelChoice?.model ?? "provider default", "effort": s.modelChoice?.effort ?? "provider default", "goal_id": (s.goalID ?? s.coordinatorGoalID) as Any? ?? NSNull(), "goal_role": Self.goalRole(s) as Any? ?? NSNull(), "manager": s.manager, "standalone": s.isStandalone, "parentID": s.parentID as Any? ?? NSNull(), "threadId": s.threadID, "title": s.title, "projectID": s.projectID, "workspace": s.workspace, "interactionMode": "shared", "intentRevision": s.revision, "intent": s.intent, "activity": s.activity, "lastOutcome": s.lastOutcome, "latestOutput": currentOutput(s), "archived": s.archived, "unread": s.unread, "waitingForUpdates": waitingSessionIDs.contains(s.id), "backgroundTasks": claudeBackgroundTasks[s.id] ?? [], "skippedClaudeHooks": claudeSkippedHooks[s.id] ?? [], "ownWork": s.provider == .agy ? agyWorkSummary(s.id) : claudeSessionWork(s.id).summary, "hibernated": hibernationInfo(s), "inboxCount": (state.supervisorUpdates ?? []).filter { $0.managerID == s.id }.count, "pendingAttention": pendingAttention(s), "turnRunning": s.activeTurn != nil, "restore": restoreInfo(s.id) ] }
    /// A goal's lead has `coordinatorGoalID` and no `goalID`; the session tools show either as
    /// the session's goal, with its role in it (#442).
    static func goalRole(_ s: Session) -> String? { s.coordinatorGoalID != nil ? "lead" : s.goalID != nil ? "worker" : nil }
    /// The most recently updated archived sessions `ymux_list_sessions` lists with include_archived.
    static let listedArchivedLimit = 30
    func sessionSummary(_ s: Session) -> Object {
        return ["id": s.id, "provider": s.provider.rawValue, "model": s.modelChoice?.model ?? "provider default", "effort": s.modelChoice?.effort ?? "provider default", "goal_id": (s.goalID ?? s.coordinatorGoalID) as Any? ?? NSNull(), "goal_role": Self.goalRole(s) as Any? ?? NSNull(), "manager": s.manager, "parentID": s.parentID as Any? ?? NSNull(), "title": s.title, "projectID": s.projectID, "workspace": s.workspace, "intentRevision": s.revision, "intent": SessionPreview.text(s.intent), "activity": s.activity, "lastOutcome": SessionPreview.text(s.lastOutcome), "archived": s.archived, "unread": s.unread, "waitingForUpdates": waitingSessionIDs.contains(s.id), "backgroundTasks": claudeBackgroundTasks[s.id] ?? [], "inboxCount": (state.supervisorUpdates ?? []).filter { $0.managerID == s.id }.count, "pendingAttention": pendingAttention(s)]
    }
    private func handleTool(id: Any, params: Object) async {
        let requestGeneration = generation
        let response = await executeTool(id: id, params: params)
        if requestGeneration == generation { try? await client.respond(id, result: response) }
    }
    func executeTool(id: Any, params: Object) async -> Object {
        guard let manager = state.sessions.first(where: { !$0.archived && $0.threadID == string(params["threadId"]) }) else { return Self.toolFailure("Tools require an active ymux session") }
        // Reject before consulting receipts. A caller with another role must never get a cached result.
        if string(params["tool"]) == Self.appActionToolName, !manager.isGoalManager || manager.isStandalone || manager.threadID.isEmpty {
            return Self.toolFailure(Self.appActionDenied)
        }
        if let refusal = Self.unknownArgumentsError(tool: string(params["tool"]), args: object(params["arguments"])) { return Self.toolFailure(refusal) }
        if string(params["tool"]) == "ymux_reopen_goal", !manager.manager || manager.coordinatorGoalID == nil || manager.isStandalone {
            return Self.toolFailure("Only the current lead of the goal that opened a side goal can reopen it. Ask that lead or the user.")
        }
        if string(params["tool"]) == "ymux_read_handoff" {
            do { return ["success": true, "contentItems": [["type": "inputText", "text": jsonText(try readHandoff(manager, args: object(params["arguments"])) )]]] }
            catch { return Self.toolFailure(error.localizedDescription) }
        }
        // Read-only text (#394), for any role that lists it; no receipt, nothing to reconcile.
        if string(params["tool"]) == Self.guideToolName {
            let topic = string(object(params["arguments"])["topic"])
            do {
                let text = jsonText(try Self.guide(topic, for: manager, routing: userRouting))
                noteGuideRead(topic, session: manager)
                return ["success": true, "contentItems": [["type": "inputText", "text": text]]]
            }
            catch { return Self.toolFailure(error.localizedDescription) }
        }
        guard !manager.isStandalone || (manager.isQuickChat && string(params["tool"]) == Self.quickChatHandoffTool) || (manager.isSideChat && Self.sideChatToolNames.contains(string(params["tool"]))) else { return Self.toolFailure("Management tools are unavailable in standalone sessions") }
        let call = string(params["callId"])
        if let cached = state.toolResults[call] {
            if let data = cached.data(using: .utf8), let result = try? JSONSerialization.jsonObject(with: data) as? Object { return result }
            return Self.toolFailure("Previous tool action has an unknown outcome. Inspect current sessions and projects; do not repeat blindly.")
        }
        executingTools[manager.id, default: 0] += 1
        defer { executingTools[manager.id, default: 1] -= 1 }
        beginToolCall(call)
        do { try await persistDurably("tool.requested") } catch { return Self.toolFailure("Cannot persist tool action; nothing dispatched") }
        let name = string(params["tool"]); let args = object(params["arguments"])
        do {
            let value: Any
            if manager.isQuickChat {
                value = try await handOffQuickChat(manager.id, title: string(args["title"]), summary: string(args["summary"]))
                let response: Object = ["success": true, "contentItems": [["type": "inputText", "text": jsonText(value)]]]; state.toolResults[call] = jsonText(response); try await persistDurably("tool.completed"); return response
            }
            if manager.isSideChat {
                value = try await sideChatTool(name, sessionID: manager.id, args: args)
                let response: Object = ["success": true, "contentItems": [["type": "inputText", "text": jsonText(value)]]]; state.toolResults[call] = jsonText(response); try await persistDurably("tool.completed"); return response
            }
            // An older Codex worker still lists the wait tool, which `communicationTools` no longer does.
            guard manager.manager || name == "ymux_wait_for_updates" || Self.communicationTools.contains(where: { string($0["name"]) == name }) else { throw YmuxError.message("Management operations require a manager") }
            try validateCoordinatorTool(manager, name: name, args: args)
            switch name {
            case Self.appActionToolName: value = try await appAction(caller: manager, arguments: args)
            case "ymux_list_models": value = modelOptions
            case "ymux_delegate_goal":
                let sid = try await delegateGoal(string(args["goal_id"]), expectedRevision: args["expected_revision"] as? Int ?? -1, caller: manager.id, modelChoice: try requestedModel(args))
                value = ["coordinator_id": sid, "status": "assigned"]
            case "ymux_replace_goal_owner":
                let requested = args["provider"] != nil || args["model"] != nil || args["effort"] != nil ? try requestedModel(args) : nil
                try replaceGoalOwner(string(args["goal_id"]), expectedRevision: args["expected_revision"] as? Int ?? -1, caller: manager.id, modelChoice: requested)
                value = ["status": "replacing"]
            case "ymux_reopen_goal": value = try await reopenSideGoal(manager, args: args, callID: call)
            case "ymux_message_goal": value = try await messageGoalTool(manager, args: args)
            case Self.forwardToolName: value = try await forwardMessage(manager, args: args)
            case "ymux_reorder_goals", "ymux_list_goals", "ymux_read_goal", "ymux_read_goal_ledger", "ymux_update_goal", "ymux_assign_goal", "ymux_set_goal_parent":
                value = try goalTool(name, managerID: manager.id, args: args)
            case "ymux_list_scheduled_goals", "ymux_update_scheduled_goal": value = try scheduledGoalTool(name, args: args)
            case "ymux_list_triggers", "ymux_propose_trigger": value = try triggerTool(name, session: manager, args: args)
            case "ymux_list_hosts", "ymux_create_host_goal", "ymux_read_host_goals": value = try await remoteHostTool(name, manager: manager, args: args)
            case "ymux_request_local_task": value = try requestLocalTask(manager, args: args)
            case "ymux_cancel_local_task": value = try cancelLocalTask(manager, args: args)
            case "ymux_review_diff", "ymux_save_review_guide", "ymux_reorder_reviews", "ymux_delete_reviews", "ymux_reply_review_comment", "ymux_read_review_comment", "ymux_review_comments_to_post", "ymux_mark_review_comments_posted":
                value = try await reviewTool(name, manager: manager, args: args)
            case "ymux_reuse_worker":
                let sid = string(args["session_id"])
                guard let worker = state.sessions.first(where: { $0.id == sid }), worker.archived, !worker.manager, worker.parentID == manager.id,
                      worker.revision == args["expected_revision"] as? Int else { throw YmuxError.message("Inspect your archived worker's current revision before reusing it") }
                // Codex can check the thread after a host restart. A terminal CLI can't connect
                // while archived, so reuseWorker checks its saved turn before the next send resumes it.
                if worker.provider == .codex { try await refresh(sid) }
                value = try goalTool(name, managerID: manager.id, args: args)
            case "ymux_read_inbox", "ymux_wait_for_updates":
                try acknowledgeInbox(manager.id, ids: args["acknowledge_ids"] as? [String] ?? [])
                let sources = args["source_ids"] as? [String] ?? []
                if name == "ymux_wait_for_updates" {
                    value = await waitForInbox(manager.id, sources: sources, timeout: Double(args["timeout_seconds"] as? Int ?? 1800), requestKey: jsonText(id))
                } else { value = inboxResult(manager.id, sources: sources, reason: "read"); noteGoalEventsShown(manager.id); noteManagerInboxRead(manager.id, value as? Object ?? [:]) }
            case "ymux_send_message": value = try await deliverMessage(from: manager.id, to: string(args["session_id"]), text: string(args["message"]), delivery: args["delivery"] as? String ?? "auto")
            case "ymux_list_projects": value = await listProjectsTool(args: args)
            case "ymux_list_repository_folders", "ymux_set_repository_folders":
                let environment = await loadTerminalEnvironment()
                value = try repositoryFoldersTool(name, args: args, environment: environment)
            case "ymux_set_project_archived": value = try setProjectArchivedTool(args: args)
            case "ymux_create_project", "ymux_list_project_icons", "ymux_set_project_icon": value = try projectIconTool(name, args: args)
            case "ymux_list_sessions":
                // Summaries of live sessions keep the listing small (#126); inspect one for its full record.
                let includeArchived = args["include_archived"] as? Bool ?? false
                let goal = string(args["goal_id"]), project = string(args["project_id"])
                let visible = sessionsVisibleTo(manager).filter { (goal.isEmpty || $0.goalID == goal || $0.coordinatorGoalID == goal) && (project.isEmpty || $0.projectID == project) }
                let archived = visible.filter(\.archived).sorted { $0.updatedAt > $1.updatedAt }
                let shownArchived = includeArchived ? Array(archived.prefix(Self.listedArchivedLimit)) : []
                value = ["sessions": (visible.filter { !$0.archived } + shownArchived).map(sessionSummary),
                         "archived_not_listed": archived.count - shownArchived.count,
                         "note": "Summaries with shortened intent and outcome, without output. Use ymux_inspect_session for a session's full intent and latest output."]
            case "ymux_inspect_session": guard let s = state.sessions.first(where: { $0.id == string(args["session_id"]) }) else { throw YmuxError.message("Unknown session") }; value = sessionInfo(s)
            case "ymux_start_worker", "ymux_start_manager":
                let projectID = string(args["project_id"]); let workspace = string(args["workspace"])
                let goalID = string(args["goal_id"])
                if manager.intent.hasPrefix("ymux goal reconciliation"), goalID.isEmpty { throw YmuxError.message("Pass an explicit active goal_id during goal reconciliation") }
                if !goalID.isEmpty { guard try goalIsEffectivelyActive(ownedGoal(goalID, managerID: manager.id)) else { throw YmuxError.message("Choose an active goal") } }
                let sid = try await createSession(projectID: projectID, title: string(args["title"]), workspace: workspace.isEmpty ? projectID : workspace, manager: name == "ymux_start_manager", readOnly: args["read_only"] as? Bool ?? false, parentID: manager.id, select: false, modelChoice: try requestedModel(args))
                if !goalID.isEmpty { try assignGoal(sid, goalID: goalID, managerID: manager.id, expectedRevision: 0) }
                do { try await send(sid, text: string(args["instruction"]), caller: "manager:" + manager.id, expectedRevision: state.sessions.first { $0.id == sid }!.revision) }
                catch let error as ClaudeNotConnected where error.exited {
                    // The new session's CLI exited without connecting, so it holds no conversation; don't leave it behind.
                    terminals?.stop(sid)
                    let archived = (try? archive(sid)) != nil
                    if archived, let i = state.sessions.firstIndex(where: { $0.id == sid }) { state.sessions[i].lastOutcome = error.message; try? persist("session.launch_failed") }
                    throw YmuxError.message(error.message + (archived ? "\n\nNothing was delivered. ymux archived the new session \(sid) because it never connected." : "\n\nNothing was delivered to the new session \(sid)."))
                }
                value = ["session_id": sid, "status": "started"]
            case "ymux_send_instruction":
                let sid = string(args["session_id"])
                let title = try Self.assignmentTitle(args["title"])
                try await send(sid, text: string(args["instruction"]), caller: "manager:" + manager.id, expectedRevision: args["expected_revision"] as? Int ?? -1, title: title)
                value = ["status": "accepted", "session_id": sid, "title": state.sessions.first { $0.id == sid }?.title ?? ""]
            case "ymux_interrupt_worker":
                let sid = string(args["session_id"]); guard let s = state.sessions.first(where: { $0.id == sid }), !s.archived, !s.manager || Hierarchy.isDescendant(sid, of: manager.id, sessions: state.sessions) else { throw YmuxError.message("Choose an active worker or subordinate manager") }
                value = Self.interruptReport(try await interruptWork(sid), provider: s.provider)
            case "ymux_assign_manager":
                try assignManager(string(args["session_id"]), parentID: string(args["manager_id"]), expectedRevision: args["expected_revision"] as? Int ?? -1)
                value = ["status": "assigned"]
            case "ymux_archive_worker":
                try retireWorker(string(args["session_id"]), expectedRevision: args["expected_revision"] as? Int ?? -1)
                value = ["status": "archived; conversation retained"]
            case "ymux_read_changes": value = sessionsVisibleTo(manager).filter(\.unread).map(sessionInfo)
            default: throw YmuxError.message("Unknown ymux tool")
            }
            if manager.isGoalManager, ["ymux_message_goal", "ymux_replace_goal_owner", "ymux_delegate_goal", "ymux_assign_goal", "ymux_set_goal_parent"].contains(name) {
                noteManagerActivity(manager.id, goalID: string(args["goal_id"]))
            }
            noteLedgerRead(name, value: value, session: manager)
            var sent = value
            if var result = value as? Object, result[Self.reviewShownKey] != nil { result.removeValue(forKey: Self.reviewShownKey); sent = result }
            let visible = abbreviateRepeatedRead(name, args: args, value: sent, session: manager)
            let response: Object = ["success": true, "contentItems": [["type": "inputText", "text": jsonText(visible)]]]; state.toolResults[call] = jsonText(response); try await persistDurably("tool.completed"); return response
        } catch { let response: Object = ["success": false, "contentItems": [["type": "inputText", "text": error.localizedDescription]]]; state.toolResults[call] = jsonText(response); try? await persistDurably("tool.failed"); return response }
    }
    static func toolFailure(_ message: String) -> Object { ["success": false, "contentItems": [["type": "inputText", "text": message]]] }
    /// Added to new sessions' tools, only by probes that stand in for an older conversation.
    public static var probeExtraTools: [Object] = []
    /// `localTasks`: the host offers local tasks (`offersLocalTasks`), so a goal's lead gets the request and cancel local task tools (#313, #333).
    static func dynamicTools(for session: Session, localTasks: Bool = false) -> [Object] {
        let catalog: [Object]
        if session.isQuickChat { catalog = quickChatTools }
        else if session.isSideChat { catalog = sideChatTools }
        else if session.isStandalone { catalog = [] }
        else if !session.manager { catalog = communicationTools(worker: true) }
        else if session.coordinatorGoalID != nil { catalog = leadTools + (localTasks ? localTaskTools : []) }
        else if session.isGoalManager { catalog = tools }
        else { catalog = tools.filter { !["ymux_reorder_goals", appActionToolName].contains(string($0["name"])) } }
        return probeExtraTools + catalog + ((session.conversationHistory ?? []).isEmpty ? [] : handoffTools)
    }
    static var leadTools: [Object] {
        tools.compactMap { tool -> Object? in
            let name = string(tool["name"])
            if managerOnlyTools.contains(name) || scheduledGoalToolNames.contains(name) || remoteHostToolNames.contains(name) { return nil }
            guard name == "ymux_update_goal" else { return tool }
            // Keep the manager schema intact for argument validation and older threads.
            var update = tool, schema = object(tool["inputSchema"])
            var fields = object(schema["properties"])
            fields.removeValue(forKey: "parent_goal_id")
            schema["properties"] = fields
            update["inputSchema"] = schema
            return update
        } + [reopenGoalTool]
    }
    static func hasInstructions(_ session: Session) -> Bool { !session.isStandalone || session.isQuickChat || session.isSideChat }
    /// The user's routing guidance (#157) as part of a session's instructions: only the top-level
    /// goal manager's. The lead of a goal with no project (#215) reads it in `ymux_guide`'s
    /// goal_routing topic (#464).
    func routingInstructions(for session: Session) -> String { session.isGoalManager ? userRouting : "" }
    var userRouting: String { (state.settings.goalRoutingInstructions ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    /// A goal's current lead while the goal has no project yet (New goal → Any project).
    func isRoutingLead(_ session: Session) -> Bool {
        guard let id = session.coordinatorGoalID, let goal = state.goals?.first(where: { $0.id == id }) else { return false }
        return goal.managerID == session.id && goalProjectIDs(goal).isEmpty
    }
    public func setGoalRoutingInstructions(_ text: String) throws {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        guard (value?.count ?? 0) <= 32000 else { throw YmuxError.message("Routing instructions must be at most 32,000 characters") }
        guard state.settings.goalRoutingInstructions != value else { return }
        state.settings.goalRoutingInstructions = value
        // A lead that read the old text is told to read the topic again.
        for i in state.sessions.indices { state.sessions[i].readGuides?.topics.removeAll { $0 == Self.routingTopic } }
        try persist("settings.goal_routing")
    }
    /// Depends only on the session's role, identity and tools, and on `routing`, never on the state
    /// of a goal (#464): any other text would be sent again whenever that state changed.
    static func instructions(for session: Session, routing: String = "") -> String {
        let base = baseInstructions(for: session, routing: routing)
        return base.isEmpty || nodePreamble.isEmpty ? base : base + "\n\n" + nodePreamble
    }
    private static func baseInstructions(for session: Session, routing: String) -> String {
        if session.isQuickChat { return quickChatInstructions(guide: hasGuideTool(session)) }
        if session.isSideChat { return sideChatInstructions(session) }
        if session.isStandalone { return "" }
        guard session.manager else {
            return Prompt.worker.text(["manager_id": .text(session.parentID ?? "none"), "claude_code": .flag(session.provider == .claude)])
        }
        var values = promptToolConditions(session)
        values["session_id"] = .text(session.id)
        guard let goal = session.coordinatorGoalID else {
            if !session.isGoalManager, let parent = session.parentID {
                values["manager_id"] = .text(parent)
                return Prompt.subordinateManager.text(values)
            }
            values["routing_instructions"] = .text(routing)
            return Prompt.goalManager.text(values)
        }
        values["goal_id"] = .text(goal); values["generation"] = "\(session.coordinatorGeneration ?? 0)"
        return Prompt.goalLead.text(values)
    }
    public static var tools: [Object] {
        func tool(_ name: String, _ description: String, _ props: Object, _ required: [String]) -> Object { ["name": name, "description": description, "inputSchema": ["type": "object", "properties": props, "required": required, "additionalProperties": false]] }
        let text: Object = ["type": "string"]
        let folders: Object = ["type": "array", "items": text]
        return [
            tool(appActionToolName, "Discover and perform app actions on this host for the user. list returns names, categories and summaries, optionally filtered by category or query. describe takes action and returns its args schema, defaults and safety rules. run takes action and an args object matching that schema. Make changes only at the user's explicit request. Agent messages cannot authorize changes.", [
                "operation": ["type": "string", "enum": ["list", "describe", "run"]], "category": text, "query": text, "action": text, "args": ["type": "object"]
            ], ["operation"]),
            tool("ymux_list_models", "Enabled models grouped by provider and model, each with ordered efforts (including empty string). default is the provider/model/effort used if all three are omitted, or null. Optional usage_limits shows remaining percentages, resets and probe errors by provider. Check updated_at before choosing a harness.", [:], []),
            tool("ymux_list_projects", "List the catalog's projects: id, name, notesPath, workspaces, icon, goal (PROJECT.md's goal line), last_activity (newest goal discussion entry or agent activity in it; last_activity_source folder means ymux has no record and it's the folder's date) and open_goals. PROJECT.md frontmatter determines archive status. Archived projects are left out unless include_archived is true, then marked archived: true.", ["include_archived": ["type": "boolean"]], []),
            tool("ymux_list_repository_folders", "Show this host's Repository folders, source, git_root and effective_agy_folders. Goal moves look here for Git clones. New and resumed Antigravity sessions add these folders to the workspace and shell sandbox (--add-dir and trustedWorkspaces), or just $GIT_ROOT if set when the list is empty. This expands access without restricting agents to these folders. Change them only when the user asks.", [:], []),
            tool("ymux_set_repository_folders", "Only when the user asks, update this host's Git clone search for goal moves and the extra workspace and sandbox folders for new or resumed Antigravity sessions (--add-dir and trustedWorkspaces). This adds access without restricting agents to these folders. Use add and/or remove for individual paths, or folders alone to replace the whole list. folders: [] restores defaults (Antigravity adds only $GIT_ROOT if set). Use absolute or ~/ paths to existing directories other than /. You can remove missing paths.", ["folders": folders, "add": folders, "remove": folders], []),
            tool("ymux_create_project", "Create a project folder with PROJECT.md and template-seeded AGENTS.md plus CLAUDE.md under the configured root. Pass icon: the ID from ymux_list_project_icons that best fits the project's subject, so the sidebar shows it instead of a keyword guess. An unknown icon creates nothing.", ["name": text, "goal": text, "icon": text], ["name", "goal"]),
            tool("ymux_set_project_archived", "Archive (archived: true) or unarchive (false) a catalog project, only when the user asks. This sets status in PROJECT.md frontmatter to archived or active. Archiving hides the project from New goal, quick chat and ymux_list_projects. Its folder stays in place and open goals keep working. A goal created in an archived project, or given it as a project, unarchives it.", ["project_id": text, "archived": ["type": "boolean"]], ["project_id", "archived"]),
            tool("ymux_list_project_icons", "List the project icons (id and title) to choose from for ymux_create_project or ymux_set_project_icon.", [:], []),
            tool("ymux_set_project_icon", "Set a catalog project's sidebar icon (goals show their primary project's icon) to an ID from ymux_list_project_icons. ymux_list_projects shows each project's icon and icon_chosen: false means it is only a keyword guess from the name and goal. Replace a chosen icon only when the user asks.", ["project_id": text, "icon": text], ["project_id", "icon"]),
            tool("ymux_list_sessions", "List live sessions across every project as short summaries (shortened intent and outcome, no output). Archived sessions are counted but not listed; include_archived adds the 30 most recently updated (for example, to find a worker for ymux_reuse_worker). Filter by goal_id or project_id. Use ymux_inspect_session for one session's full record", ["include_archived": ["type": "boolean"], "goal_id": text, "project_id": text], []),
            tool("ymux_inspect_session", "Read current intent, status, evidence and revision for a concrete decision or mutation. Do not poll a running worker or re-inspect unchanged progress; wait for inbox evidence instead.", ["session_id": text], ["session_id"]),
            tool("ymux_start_worker", "Start a worker in any catalog project; writable by default (read_only is optional). Returns promptly without waiting for completion", ["project_id": text, "workspace": text, "title": text, "instruction": text, "read_only": ["type": "boolean"], "goal_id": text, "provider": text, "model": text, "effort": text], ["project_id", "workspace", "title", "instruction"]),
            tool("ymux_start_manager", "Start a subordinate manager for a group of work; it reports to you and can coordinate all projects", ["project_id": text, "workspace": text, "title": text, "instruction": text, "goal_id": text, "provider": text, "model": text, "effort": text], ["project_id", "workspace", "title", "instruction"]),
            tool("ymux_assign_manager", "Move a session under a manager; rejects reporting cycles and stale revisions", ["session_id": text, "manager_id": text, "expected_revision": ["type": "integer"]], ["session_id", "manager_id", "expected_revision"]),
            tool("ymux_archive_worker", "Retire a confirmed idle worker after reviewing its results; retains history and closes its embedded terminal", ["session_id": text, "expected_revision": ["type": "integer"]], ["session_id", "expected_revision"]),
            tool("ymux_send_instruction", "Send a new instruction to an idle worker, including after direct human interaction; inspect its current revision first. When reusing for a changed task, include title (1–200 characters) to update the session label with the assignment. Omit title to retain it.", ["session_id": text, "instruction": text, "expected_revision": ["type": "integer"], "title": text], ["session_id", "instruction", "expected_revision"]),
            tool("ymux_interrupt_worker", "Interrupt an active worker or subordinate manager, and the native Codex subagents it started. A worker whose own turn ended can still have some running.", ["session_id": text], ["session_id"]),
            tool("ymux_read_changes", "Read worker changes and unreviewed results", [:], [])
        ] + communicationTools + forwardTools + goalTools + guideTools() + scheduledGoalTools + remoteHostTools + triggerTools
    }
}

extension WorkspaceView {
    public func project(for session: Session) -> Project? { projects.first { $0.id == session.projectID } }
}
