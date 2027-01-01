import Foundation

public struct Project: Codable, Identifiable, Hashable {
    public var id: String { path }
    public var name: String
    public var path: String
    public var workspaces: [String]
    public var suggestedIconID: String? = nil
    /// PROJECT.md's goal, shortened to one line (#298), read during discovery.
    public var goalLine: String? = nil
    /// The newer of the folder's and PROJECT.md's modification dates: a project's last
    /// activity only when ymux has no goal or session for it (`ProjectActivity`).
    public var folderModifiedAt: Date? = nil
    /// Discovered from PROJECT.md, or supplied by the remote host. Nil means active.
    public var archived: Bool? = nil
}
public struct HeldContext: Codable, Equatable {
    public var threadID: String
    public var digest: String
}
/// The part of its own goal's discussion a lead's conversation holds (#149),
/// saved so a restart doesn't send the lead back to read all of it (#155).
/// Discussion entries are only appended, so this is every entry up to and
/// including `through`, plus `also`.
public struct SeenDiscussion: Codable, Equatable {
    public var threadID: String
    public var goalID: String
    public var through: String?
    public var also: [String]?
    /// Fingerprint of the missing entry IDs named by the last delivered count (#502).
    public var notifiedGap: String?
}
/// The guided-review thread messages (comment and reply IDs) a lead's
/// conversation holds: delivered in its prompt or a tool result, or written by
/// it. A reply then carries only what the conversation lacks. Forgotten on
/// compaction or rollback; another conversation starts with none.
public struct SeenReview: Codable, Equatable {
    public var threadID: String
    public var messages: [String]
}
/// The `ymux_guide` topics a conversation has read (#464), so prompts name only those it lacks.
/// Forgotten like `SeenReview`.
struct ReadGuides: Codable, Equatable {
    var threadID: String
    var topics: [String]
}
public struct Session: Codable, Identifiable, Equatable {
    public var id = UUID().uuidString
    public var projectID: String
    public var title: String
    public var threadID = ""
    public var previousThreadIDs: [String]?
    public var toolCatalogVersion: Int? = 1
    /// The guided-review tool revision its conversation was given (#188 review
    /// R23-8): Codex keeps a thread's tools from its start, Claude gets them at
    /// each connect. Nil for conversations started before revisions were kept.
    public var reviewToolRevision: Int?
    public var retiredAt: Date?
    public var savedHistoryPath: String?
    public var isHistoryOnly: Bool { retiredAt != nil }
    public var modelChoice: ModelChoice?
    public var lastModelUsed: String?
    /// How large the conversation is, measured after the agent's latest model call (#314).
    public var context: ContextUsage?
    /// Why ymux replaced this lead with a new conversation (#314, #152), e.g. "context 640k at idle".
    public var replacedReason: String?
    public var conversationHistory: [ConversationBinding]?
    public var handoffContext: String?
    /// Host-local native Pi path reported by the extension; validated before packaging a move.
    public var piSessionFile: String?
    /// The application context Claude's current conversation already holds, so
    /// a reconnect (an app or Claude Code restart) does not send it again.
    public var claudeHeldContext: HeldContext?
    var contextHistory: ApplicationContextHistory?
    var claudeCompaction: ClaudeCompactionState?
    /// The prompt that started Claude's latest turn, as its conversation's history names it (#384).
    var claudeTurnPrompt: ClaudeTurnPrompt?
    var claudePermissionMode: ClaudePermissionMode?
    /// No key has reached its terminal since its last prompt began, which Claude Code writes with its
    /// permission mode (#390). nil when a key has, or it isn't known (a session from before).
    var claudeQuietSincePrompt: Bool?
    var claudeWork: ClaudeWorkRecord?
    /// When ymux ended this agent's process to free memory (#390); nil while it has one, or would
    /// be given one. Its conversation, goal and inbox stay as they are, and `activity` stays Idle.
    public internal(set) var hibernatedAt: Date?
    /// Whether the agent has no process until there's work for it, or the user resumes it.
    public var isHibernated: Bool { hibernatedAt != nil && provider.supportsHibernation && !archived && !isHistoryOnly }
    public var seenDiscussion: SeenDiscussion?
    public var seenReview: SeenReview?
    var readGuides: ReadGuides?
    /// What its permission system denied lately, newest last (#477).
    var deniedCalls: [DeniedCall]?
    /// What Codex asked the user without waiting for the answer, oldest first (CodexQuestions.swift).
    var askedQuestions: [AskedQuestions]?
    var askedProgress: AskedProgress?
    /// Whether a question that Codex didn't wait for is open, also while its goal is finished and shows none.
    var hasOpenAskedQuestions: Bool { askedQuestions?.contains { $0.isOpen && $0.threadID == threadID } == true }
    public var provider: AgentProvider { modelChoice?.provider ?? .codex }
    public var threadStartedAt: Date?
    /// Last selected by the user. Background activity must never reorder manager conversations.
    public var managerLastUsedAt: Date?
    /// User input accepted during a Claude turn, until its next tool result or the next turn.
    var pendingClaudeInput: [String]?
    var claudeInputOffer: ClaudeInputOffer?
    public var manager = false
    public var standalone: Bool? = false
    /// Runs without a terminal: its CLI talks to ymux over its own protocol and Chat UI shows it (HeadlessAgents.swift).
    public var headless: Bool?
    /// Shown in Chat UI.
    public var usesNativeFeed: Bool { provider.usesNativeFeed || headless == true }
    public var isStandalone: Bool { standalone == true }
    /// The sidebar's goal-free quick chat: a standalone session that can hand off to the goal manager.
    public var quickChat: Bool?
    public var isQuickChat: Bool { isStandalone && quickChat == true }
    /// A replaced quick chat awaiting idle cleanup. False preserves a manually unarchived chat.
    public var replacedQuickChat: Bool?
    public var isReplacedQuickChat: Bool {
        isStandalone && !isQuickChat && !isSideChat && !manager && parentID == nil && goalID == nil && coordinatorGoalID == nil
            && (replacedQuickChat ?? (title == "Earlier quick chat"))
    }
    /// A goal's side chat (#114): a standalone session that can read that goal
    /// and sends anything back only when the user asks.
    public var sideChatGoalID: String?
    public var isSideChat: Bool { isStandalone && sideChatGoalID != nil }
    /// The goal's state when the side chat was last opened; part of its instructions.
    public var sideChatOrientation: String?
    /// A discussion note the side chat drafted, waiting for the user to post or discard.
    public var sideChatDraft: String?
    public var canAttachTerminal: Bool { !isHistoryOnly && !threadID.isEmpty && !usesNativeFeed && (provider.terminalHosted || isStandalone || handoffContext != nil || activeTurn != nil || !lastOutcome.isEmpty || !latestOutput.isEmpty) }
    public var goalID: String?
    public var coordinatorGoalID: String?
    public var coordinatorGeneration: Int?
    public var goalArchiveRevision: Int?
    public var parentID: String?
    /// The latest start was initiated by the provider itself (Claude Code, #381).
    var selfStartedTurnID: String?
    public var reportedTurnID: String?
    /// Provider status of `reportedTurnID`; `lastOutcome` is display text that a
    /// terminal disconnect may overwrite.
    public var reportedTurnStatus: String?
    public var workspace: String
    public var readOnly = false
    public var intent = ""
    public var revision = 0
    public var activeTurn: String?
    public var activity = "Idle"
    public var lastOutcome = ""
    public var latestOutput = ""
    public var archived = false
    public var unread = false
    public var x: Double = 180
    public var y: Double = 160
    public var workerGroupWidth: Double?
    public var workerGroupHeight: Double?
    public var updatedAt = Date()
    public var terminalPID: Int32?
    public init(projectID: String, title: String, workspace: String, manager: Bool = false, readOnly: Bool = false) {
        self.projectID = projectID; self.title = title; self.workspace = workspace; self.manager = manager; self.readOnly = readOnly
    }
}
public struct ActionReceipt: Codable, Identifiable, Equatable {
    public var id = UUID().uuidString
    public var sessionID: String
    public var operation: String
    public var state = "Requested"
    public var detail: String
    public var time = Date()
}
public struct CarriedReplies: Codable, Equatable {
    public var goalID: String
    public var messageIDs: [String]
    public var entryIDs: [String]
    public var reviewIDs: [String]
    public var notifiedGap: String?
}
public struct Settings: Codable, Equatable {
    /// Empty until the user chooses a folder.
    public var projectRoot = ""
    /// No longer used. It stays in saved data so an older build can still open it.
    public var gitRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("git").path
    /// Host-local Git clone search roots for goal moves and extra Antigravity workspaces.
    public var repositoryFolders: [String]?
    public var executable = CodexHost.defaultExecutable()
    /// The Codex path to run. See `toolPath`.
    public var codexExecutable: String { Self.toolPath(executable) }
    /// Nil in older workspaces, whose new threads use the Codex default after an app-server restart.
    public var codexClientIdentity: CodexClientIdentity?
    /// A pasted path can bring whitespace with it, and with that the file looks missing (#240).
    public static func toolPath(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var metaProject = ""
    public var model = ""
    public var discussionFontSize: Double?
    public var terminalFontSize: Double?
    public var discussionMaxWidth: Double?
    public var discussionWidth: Double {
        guard let value = discussionMaxWidth, value.isFinite else { return 860 }
        return min(1600, max(480, value))
    }
    public var discussionTextSize: Double { Self.textSize(discussionFontSize, default: 15) }
    public var terminalTextSize: Double { Self.textSize(terminalFontSize, default: 14) }
    public static func textSize(_ value: Double?, default fallback: Double) -> Double {
        guard let value, value.isFinite else { return fallback }
        return min(28, max(10, value))
    }
    /// The Review tab shows diffs side by side (#308) instead of unified, the default.
    /// This Mac's choice for every review, local or on a remote host.
    public var reviewSideBySide: Bool?
    public var reviewsSideBySide: Bool { reviewSideBySide ?? false }
    public var appIcon: String?
    public var theme: String?
    public var customThemes: [WorkspaceTheme]?
    public var piExecutable: String?
    public var agyExecutable: String?
    public var claudeExecutable: String?
    /// The providers whose new agents open in Chat UI (Settings → Models). Read `opensInPanel`.
    public var panelProviders: [AgentProvider]?
    /// Folders the user chose not to trust for Claude Code in Chat UI, so it isn't asked at each start.
    public var declinedFolderTrust: [String]?
    /// Persistent Antigravity ACP auto-approval rules (instant hot-apply + optional settings.json sync).
    public var agyApprovalRules: [AgyApprovalRule]?
    /// Automatically approve Antigravity ACP tool calls in non-read-only sessions
    /// (still enforces read-only sessions and explicit `permissions.deny` rules in settings.json).
    public var agyAutoApprove: Bool?
    public var autoApprovesAgy: Bool { agyAutoApprove ?? false }
    /// Remote hosts this Mac shows beside its own goals (`RemoteHost`). Host-local: they're
    /// this Mac's connections, not workspace data.
    public var remoteHosts: [RemoteHostConfig]?
    /// Explicit host-only Pi choices in Settings → Models, keyed by this Mac’s host config ID.
    public var remotePiModels: [String: [ModelChoice]]?
    public var remoteAgyModels: [String: [ModelChoice]]?
    /// This host only. Never inherited from a connecting Mac’s model preferences.
    public var showUsageLimits: Bool?
    public var modelCatalog: [ModelCapability]?
    public var allowedModels: [ModelChoice]?
    public var defaultModel: ModelChoice?
    /// On a remote host: the Mac's Settings → Models, which it sends (`settings.setModels`,
    /// #273). Nil on a Mac, whose own `allowedModels` and `defaultModel` are those settings.
    public var clientModels: ClientModelSettings?
    /// On a remote host: the Mac that connected last can allow denied calls (#477).
    public var clientAllowsDeniedCalls: Bool?
    public var quickChatProjectID: String?
    public var quickChatModel: ModelChoice?
    public var sideChatModel: ModelChoice?
    /// macOS notifications for goal updates and requests. On unless turned off.
    public var notifyAgentPosts: Bool?
    public var notifiesAgentPosts: Bool { notifyAgentPosts ?? true }
    /// This Mac's notification filter for all hosts. Nil keeps the default of replies and requests.
    public var notifyOnlyRequests: Bool?
    public var notifiesOnlyRequests: Bool { notifyOnlyRequests ?? false }
    /// Ending the processes of idle background agents until there's work for them (#390). On unless
    /// turned off; already hibernated agents still wake as usual then.
    public var hibernateIdleAgents: Bool?
    public var hibernatesIdleAgents: Bool { hibernateIdleAgents ?? true }
    /// Copied into new background goals only. Older settings and goals default to 200k.
    public internal(set) var backgroundFreshLeadThreshold: Int?
    /// Nil preserves the usual background-dependent behavior when the goal moves.
    public internal(set) var backgroundFreshLeadDefault: Bool?
    public var newBackgroundGoalThreshold: Int { backgroundFreshLeadThreshold ?? Goal.freshLeadDefaultThreshold }
    /// The system-wide shortcut that brings ymux forward (#139). Off unless turned on.
    public var globalHotkey: GlobalHotkey?
    public var hotkey: GlobalHotkey { globalHotkey ?? .default }
    /// The keyboard shortcuts the user changed (#519); nil keeps every default. Read `shortcuts`.
    public var keyboardShortcuts: ShortcutOverrides?
    /// A dictation app's paste is sent from the reply box (#428). On unless turned off; off,
    /// the text only goes in the box.
    public var sendDictatedText: Bool?
    public var sendsDictatedText: Bool { sendDictatedText ?? true }
    /// Bundle IDs of the apps whose ⌘V is dictation (#428). Nil is the default list; an empty
    /// list turns it off.
    public var dictationApps: [String]?
    public var dictationAppIDs: [String] { dictationApps ?? DictationPaste.defaultApps }
    /// The user's standing guidance for routing goals (#157), given to the goal manager when its conversation starts.
    public var goalRoutingInstructions: String?
    public init() {}
}
public struct Snapshot: Codable {
    public var storageVersion: Int? = SnapshotFormat.version
    public var migration: CompletedMigration?
    public var settings = Settings()
    public var sessions: [Session] = []
    public var workspaceBindings: [String: [String]] = [:]
    public var projectIcons: [String: String]?
    /// Legacy #298 entries still awaiting migration to PROJECT.md (#546).
    public var archivedProjects: [String: Date]?
    public var receipts: [ActionReceipt] = []
    public var supervisorUpdates: [SupervisorUpdate]? = []
    public var goals: [Goal]? = []
    public var goalOrder: [String]?
    /// The user's sidebar groups (#373), in their order, each with the goals the user put in it
    /// (`SidebarOrder` keys, so a remote host's goals too). Only this Mac's view, like `goalOrder`.
    public var goalGroups: [GoalGroup]?
    /// Where Starred became a group (#373): "local" for this Mac's goals, then each remote host's
    /// ID once its starred goals were moved into the Starred group. Nil before the move.
    public var starredGroupMigration: [String]?
    public var goalPinnedSessionIDs: [String: String]?
    /// Goals ymux creates on a schedule (#225).
    public var scheduledGoals: [ScheduledGoal]?
    public var newGoalDraft: NewGoalDraft?
    /// This Mac's backups of pre-shared remote drafts (#336), keyed by original draft ID.
    public var recoveredNewGoalDrafts: [String: RecoveredNewGoalDraft]?
    public var goalLedgerDrafts: [String: GoalLedgerDraft]?
    /// The default manager stays in its original slot so existing installations and
    /// one-conversation workspaces need no migration. Other discussions use the root session ID.
    public var additionalManagerDiscussions: [String: ManagerDiscussion]?
    public var managerDiscussion: ManagerDiscussion?
    /// Keep recent message receipts across a change of default, even after a restart.
    var closedManagerMessageIDs: [String]?
    /// Quick chat's discussion (#303), the same record for the current quick chat session.
    public var quickChatDiscussion: ManagerDiscussion?
    public var additionalQuickChatDiscussions: [String: ManagerDiscussion]?
    /// Whether the two discussions' earlier entries were checked for Claude Code's own messages
    /// saved as the user's (#381, PromptAuthor.swift). Checked once.
    public var discussionAuthorsChecked: Bool?
    public var toolResults: [String: String] = [:]
    /// Moves of goals to and from other hosts (#307), each host's own record (GoalMoves.swift).
    public var goalMoves: [GoalMove]?
    /// The Mac's record of each remote request for a local task it acted on (#313; LocalTaskRunner.swift).
    public var localTaskRuns: [LocalTaskRun]?
    /// Remote goals whose requests for local tasks start here without asking (#362; LocalTaskTrust.swift).
    /// Set only in this Mac's UI and never sent over the host API.
    public var localTaskTrust: [TrustedLocalTaskGoal]?
    /// Calls in `toolResults`, oldest first, for pruning (#237).
    public var toolResultOrder: [String]?
    public init() {}
}
public struct Attention: Identifiable {
    public var id: String
    public var wireID: Any
    public var method: String
    public var params: Object
    public var sessionID: String
    public var generation: Int
    /// When ymux received the request; ⇧⌘J visits requests oldest first.
    public var receivedAt = Date()
    public var title: String {
        if method == "agy/connectionFailed" { return "Antigravity disconnected" }
        if method == "agy/requestPermission" { return "Approval needed" }
        if method.contains("requestUserInput") || method == Self.codexAsked { return "Question" }
        if method.contains("Approval") { return "Approval needed" }
        return "Input needed"
    }
}
public enum ControlPolicy {
    /// `unconfirmable`: ymux can't learn the session's state (its restore was stopped, #445),
    /// so the idle checks are left out; only retiring it passes that.
    public static func validate(session: Session, expectedRevision: Int, caller: String, unconfirmable: Bool = false) throws {
        guard !session.isStandalone || caller == "human" else { throw YmuxError.message("Standalone sessions are controlled by the user") }
        guard !session.archived && !session.isHistoryOnly else { throw YmuxError.message("Session is archived") }
        guard session.revision == expectedRevision else { throw YmuxError.message("Stale instruction: inspect the session and use its current intent revision") }
        if caller == "manager" && session.manager { throw YmuxError.message("Management tools can dispatch only to workers") }
        if unconfirmable { return }
        guard session.activity == "Idle" else { throw YmuxError.message("Session is not confirmed idle; refresh it before dispatching work") }
        guard session.activeTurn == nil else { throw YmuxError.message("Worker is busy; inspect or interrupt it instead of queueing hidden instructions") }
    }
    public static func safeProjectName(_ name: String) -> Bool {
        !name.isEmpty && name.count < 100 && name.range(of: "^[A-Za-z0-9][A-Za-z0-9_-]*$", options: .regularExpression) != nil
    }
}
