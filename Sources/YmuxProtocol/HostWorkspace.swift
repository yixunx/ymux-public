import Foundation

/// Protocol 2: the workspace a Mac client shows for a remote host (docs/host-api.md,
/// "Workspace (v2)"; docs/architecture.md, "What a remote host sends").
///
/// Version 1 (the phone's) stays as it was: a connection that says hello with `[1]` gets
/// v1 methods and events only. A connection on 2 also gets `workspace.get`, the
/// `workspace.changed` event and the v2 commands, and its own revision sequence. These
/// types are added to only within version 2; a client ignores fields it doesn't know.
extension HostAPI {
    /// A JSON value, for what the host passes through without interpreting it here: an
    /// agent's request parameters (an approval's command, a question's options).
    public enum JSONValue: Codable, Sendable, Equatable {
        case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])
        public init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() { self = .null }
            else if let v = try? c.decode(Bool.self) { self = .bool(v) }
            else if let v = try? c.decode(Double.self) { self = .number(v) }
            else if let v = try? c.decode(String.self) { self = .string(v) }
            else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
            else { self = .object(try c.decode([String: JSONValue].self)) }
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .null: try c.encodeNil()
            case .bool(let v): try c.encode(v)
            case .number(let v): try c.encode(v)
            case .string(let v): try c.encode(v)
            case .array(let v): try c.encode(v)
            case .object(let v): try c.encode(v)
            }
        }
        /// The class of a Boolean in `JSONSerialization` output. Its numbers are NSNumbers of another.
        private static let jsonBoolean: Any.Type = type(of: NSNumber(value: true))
        /// From `JSONSerialization` output (or the host's `Object`).
        public init(any value: Any?) {
            switch value {
            case nil, is NSNull: self = .null
            // The numbers 0 and 1 pass a cast to Bool too, so the value's own type decides.
            case let v as Bool where type(of: value!) == Bool.self || type(of: value!) == Self.jsonBoolean: self = .bool(v)
            case let v as NSNumber: self = .number(v.doubleValue)
            case let v as Int: self = .number(Double(v))
            case let v as Double: self = .number(v)
            case let v as String: self = .string(v)
            case let v as [Any]: self = .array(v.map { JSONValue(any: $0) })
            case let v as [String: Any]: self = .object(v.mapValues { JSONValue(any: $0) })
            default: self = .string(String(describing: value!))
            }
        }
        /// As `JSONSerialization` would give it.
        public var any: Any {
            switch self {
            case .null: return NSNull()
            case .bool(let v): return v
            case .number(let v): return v.rounded() == v && abs(v) < 1e15 ? Int(v) as Any : v
            case .string(let v): return v
            case .array(let v): return v.map(\.any)
            case .object(let v): return v.mapValues(\.any)
            }
        }
    }

    /// A model choice, `provider/model/effort` (the ID `models.list` uses).
    public struct ModelRef: Codable, Sendable, Equatable, Hashable {
        public var provider: String; public var model: String; public var effort: String
        public init(provider: String, model: String, effort: String) { self.provider = provider; self.model = model; self.effort = effort }
        public var id: String { "\(provider)/\(model)/\(effort)" }
    }

    /// `workspace.get`: everything the Mac's pages show of a host, except discussions
    /// beyond each goal's newest entries (read them with `goal.discussion`) and output.
    public struct Workspace: Codable, Sendable, Equatable {
        /// The connection's v2 revision; `workspace.changed` events continue from it.
        public var revision: Int
        public var host: HostStatus
        public var settings: WorkspaceSettings
        public var goals: [WorkspaceGoal]
        public var sessions: [WorkspaceSession]
        /// The sidebar's goal order (goal IDs).
        public var goalOrder: [String]
        /// Goal ID → the session pinned on its page.
        public var pinnedSessions: [String: String]
        public var projects: [WorkspaceProject]
        /// Project ID → icon ID.
        public var projectIcons: [String: String]
        public var attention: [WorkspaceAttention]
        /// The model choices new work can use now, as `models.list`.
        public var models: [Model]
        /// All Pi choices, including disabled ones, for the Mac’s existing Models settings.
        public var piCatalog: [Model]?
        public var agyCatalog: [Model]?
        public var usageLimits: UsageLimits?
        public init(revision: Int, host: HostStatus, settings: WorkspaceSettings, goals: [WorkspaceGoal], sessions: [WorkspaceSession], goalOrder: [String], pinnedSessions: [String: String], projects: [WorkspaceProject], projectIcons: [String: String], attention: [WorkspaceAttention], models: [Model], piCatalog: [Model]? = nil, agyCatalog: [Model]? = nil, usageLimits: UsageLimits? = nil) {
            self.usageLimits = usageLimits
            self.revision = revision; self.host = host; self.settings = settings; self.goals = goals; self.sessions = sessions; self.goalOrder = goalOrder
            self.pinnedSessions = pinnedSessions; self.projects = projects; self.projectIcons = projectIcons; self.attention = attention; self.models = models; self.piCatalog = piCatalog; self.agyCatalog = agyCatalog
        }
    }

    /// The host's own state: its agents' service, what's starting and what's stuck.
    public struct HostStatus: Codable, Sendable, Equatable {
        /// The Codex service's connection text ("Connected", "Disconnected", …) and detail.
        public var connection: String
        public var connectionDetail: String
        public var codexConnected: Bool
        public var claudeInstalled: Bool
        public var piInstalled: Bool?
        public var agyInstalled: Bool?
        public var draining: Bool
        public var busy: Bool
        public var restoringSessionIDs: [String]
        public var waitingSessionIDs: [String]
        /// Session ID → why its Claude agent hasn't connected.
        public var claudeStartProblems: [String: String]
        /// Session ID → its Claude background tasks.
        public var claudeBackgroundTasks: [String: [String]]
        /// Sessions whose Claude Code is about to start a turn by itself (#378); nil for none.
        public var claudeStartingTurns: [String]?
        /// Session restoration's status line while it runs.
        public var restorationStatus: String?
        public init(connection: String, connectionDetail: String, codexConnected: Bool, claudeInstalled: Bool, draining: Bool, busy: Bool, restoringSessionIDs: [String], waitingSessionIDs: [String], claudeStartProblems: [String: String], claudeBackgroundTasks: [String: [String]], restorationStatus: String?, piInstalled: Bool? = nil, agyInstalled: Bool? = nil, claudeStartingTurns: [String]? = nil) {
            self.connection = connection; self.connectionDetail = connectionDetail; self.codexConnected = codexConnected; self.claudeInstalled = claudeInstalled
            self.draining = draining; self.busy = busy; self.restoringSessionIDs = restoringSessionIDs; self.waitingSessionIDs = waitingSessionIDs
            self.claudeStartProblems = claudeStartProblems; self.claudeBackgroundTasks = claudeBackgroundTasks; self.restorationStatus = restorationStatus; self.piInstalled = piInstalled; self.agyInstalled = agyInstalled; self.claudeStartingTurns = claudeStartingTurns
        }
    }

    /// `settings.setModels` (#273): the client's Settings → Models, which the host then
    /// follows for new work. `disabled` are the choices the client turned off; a choice the
    /// client's catalog doesn't have stays on, so a host whose CLIs differ keeps its own
    /// models. `defaultModel` is what work without a choice runs on, when the host can run
    /// it (else the host's own default). Sent on every connection and when they change.
    public struct ModelSettings: Codable, Sendable, Equatable {
        public var disabled: [ModelRef]
        /// Present only with harness.pi; an explicit Pi allowlist, never discovery defaults.
        public var enabledPi: [ModelRef]?
        /// Present with harness.agy. An empty list turns off every Antigravity choice.
        public var enabledAgy: [ModelRef]?
        public var defaultModel: ModelRef?
        /// Feature `session.panel`: the providers whose new agents open in Chat UI.
        public var panelProviders: [String]?
        public init(disabled: [ModelRef], defaultModel: ModelRef?, enabledPi: [ModelRef]? = nil, enabledAgy: [ModelRef]? = nil) { self.disabled = disabled; self.defaultModel = defaultModel; self.enabledPi = enabledPi; self.enabledAgy = enabledAgy }
    }

    /// The settings that are the host's behavior, not a client's appearance.
    public struct WorkspaceSettings: Codable, Sendable, Equatable {
        public var metaProject: String
        public var quickChatProjectID: String?
        public var quickChatModel: ModelRef?
        /// What new work runs on when no model is chosen.
        public var defaultModel: ModelRef?
        public init(metaProject: String, quickChatProjectID: String?, defaultModel: ModelRef?) { self.metaProject = metaProject; self.quickChatProjectID = quickChatProjectID; self.defaultModel = defaultModel }
    }

    public struct WorkspaceProject: Codable, Sendable, Equatable {
        /// The host's path; an opaque ID to the client.
        public var id: String
        public var name: String
        public var suggestedIconID: String?
        /// True when the user archived it (feature `projects.archived`, #298); omitted otherwise.
        public var archived: Bool?
        public init(id: String, name: String, suggestedIconID: String?, archived: Bool? = nil) { self.id = id; self.name = name; self.suggestedIconID = suggestedIconID; self.archived = archived }
    }

    public struct WorkspaceGoal: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        /// The goal's owner (its lead).
        public var managerID: String
        public var automaticOwner: Bool
        public var coordinatorGeneration: Int? = nil
        public var ownerModel: ModelRef?
        public var ownerSetupError: String?
        public var parentGoalID: String?
        public var spunOffFrom: String? = nil
        public var requiresHumanCompletion: Bool
        public var title: String
        public var detail: String
        public var humanActions: [String]
        public var projectIDs: [String]
        public var newProjectRequested: Bool
        public var workState: String
        public var artifacts: [WorkspaceArtifact]
        public var checks: [WorkspaceCheck]
        public var completionEvidence: String
        /// Optional on older hosts. Used by the Mac's next-step attention check.
        public var completionEvidenceAt: Date? = nil
        public var lastUserFeedbackAt: Date? = nil
        public var coordinatorResult: String?
        /// active, snoozed or done.
        public var status: String
        public var completedAt: Date?
        public var snoozedUntil: Date?
        public var unseenUpdateAt: Date?
        public var unseenReplyAt: Date?
        public var starred: Bool
        public var revision: Int
        public var updatedAt: Date
        public var reviewState: String
        public var reviewReason: String
        /// How many entries its discussion has; the newest are in `recentEntries`.
        public var discussionTotal: Int
        /// The discussion's newest entries, oldest first (at most `HostAPI.recentEntryLimit`).
        public var recentEntries: [Entry]
        /// Feature `review`: the goal's guided reviews, each the JSON of a `ReviewGuide` as the
        /// host stores it (YmuxCore). Nil when it has none, or from a host without the feature.
        public var reviewGuides: [JSONValue]? = nil
        /// Optional presentation order for all stored guides (#392); unranked guides follow.
        public var reviewGuideOrder: [String]? = nil
        /// The guide its Review tab shows.
        public var shownReviewGuideID: String? = nil
        /// Feature `goal.background` (#279): the goal runs in the background.
        public var background: Bool? = nil
        /// Feature `goal.background.activity` (#295): a top-level background goal's current problems,
        /// which keep it out of Background, and whether its lead closed it quietly.
        public var backgroundProblems: [BackgroundProblem]? = nil
        /// The outcome of the most recent unresolved scheduled check failure (#353, #385).
        public var checkRetryFailure: String? = nil
        public var checkRetryFailureOccurrence: CheckFailureOccurrence? = nil
        public var checkAskTurnKey: String? = nil
        public var unboundCheckDispatch: Bool? = nil
        public var dismissedBackgroundProblemKeys: [String]? = nil
        public var lastDismissedBackgroundProblemKey: String? = nil
        public var closedInBackground: Bool? = nil
        /// Feature `goal.move` (#307): the goal is leaving for another host, arriving from one, or moved away.
        public var move: MoveMark? = nil
        /// Feature `goal.localTasks` (#313): the goal's requests to the Mac, open ones and recently finished ones.
        public var localTasks: [LocalTask]? = nil
        /// Feature `goal.freshLead` (#314): the goal's Start a Fresh Lead When Idle (nil follows
        /// the default, on for background goals) and its threshold in tokens (nil is 200k).
        public var freshLead: Bool? = nil
        public var freshLeadThreshold: Int? = nil
        /// Feature `goal.actionChoices` (#400): the fixed answers of `humanActions`, by the request's text.
        public var actionChoices: [String: ActionChoices]? = nil
        /// Feature `goal.deniedCalls` (#477): the denied calls that `humanActions` are about, by the request's text.
        public var deniedCallLinks: [String: DeniedCallLink]? = nil
        public init(id: String, managerID: String, automaticOwner: Bool, ownerModel: ModelRef?, ownerSetupError: String?, parentGoalID: String?, requiresHumanCompletion: Bool, title: String, detail: String, humanActions: [String], projectIDs: [String], newProjectRequested: Bool, workState: String, artifacts: [WorkspaceArtifact], checks: [WorkspaceCheck], completionEvidence: String, coordinatorResult: String?, status: String, completedAt: Date?, snoozedUntil: Date?, unseenUpdateAt: Date?, unseenReplyAt: Date?, starred: Bool, revision: Int, updatedAt: Date, reviewState: String, reviewReason: String, discussionTotal: Int, recentEntries: [Entry]) {
            self.id = id; self.managerID = managerID; self.automaticOwner = automaticOwner; self.ownerModel = ownerModel; self.ownerSetupError = ownerSetupError
            self.parentGoalID = parentGoalID; self.requiresHumanCompletion = requiresHumanCompletion; self.title = title; self.detail = detail
            self.humanActions = humanActions; self.projectIDs = projectIDs; self.newProjectRequested = newProjectRequested; self.workState = workState
            self.artifacts = artifacts; self.checks = checks; self.completionEvidence = completionEvidence; self.coordinatorResult = coordinatorResult
            self.status = status; self.completedAt = completedAt; self.snoozedUntil = snoozedUntil; self.unseenUpdateAt = unseenUpdateAt
            self.unseenReplyAt = unseenReplyAt; self.starred = starred; self.revision = revision; self.updatedAt = updatedAt
            self.reviewState = reviewState; self.reviewReason = reviewReason; self.discussionTotal = discussionTotal; self.recentEntries = recentEntries
        }
    }
    /// Identity of a check failure (#385). Unchanged when the host temporarily hides it.
    public struct CheckFailureOccurrence: Codable, Sendable, Equatable {
        public var id: String
        public var leadID: String
        public var turnID: String
        public init(id: String, leadID: String, turnID: String) { self.id = id; self.leadID = leadID; self.turnID = turnID }
        public func matches(leadID: String, turnID: String?) -> Bool { self.leadID == leadID && self.turnID == turnID }
    }

    /// Why a background goal left Background (#295): `kind` is agent_stopped, owner_setup,
    /// delivery_unknown or run_skipped (others may come); `key` names the occurrence.
    public struct BackgroundProblem: Codable, Sendable, Equatable {
        public var kind: String; public var key: String; public var reason: String; public var since: Date
        public init(kind: String, key: String, reason: String, since: Date) { self.kind = kind; self.key = key; self.reason = reason; self.since = since }
    }
    /// How many of each goal's newest discussion entries `workspace.get` and
    /// `workspace.changed` carry; enough for the sidebar and notifications.
    public static let recentEntryLimit = 20

    public struct WorkspaceArtifact: Codable, Sendable, Equatable {
        public var title: String; public var url: String; public var detail: String?
        public var worktree: String?; public var updatedAt: Date?; public var addedAt: Date?
        /// When the entry was marked finished (#316, feature `artifacts.finished`); nil while current.
        public var finishedAt: Date?
        public var pinnedAt: Date?
        public var appSnapshot: String?
        public var appSource: String?
        public init(title: String, url: String, detail: String?, worktree: String?, updatedAt: Date?, addedAt: Date?, finishedAt: Date? = nil, pinnedAt: Date? = nil, appSnapshot: String? = nil, appSource: String? = nil) { self.title = title; self.url = url; self.detail = detail; self.worktree = worktree; self.updatedAt = updatedAt; self.addedAt = addedAt; self.finishedAt = finishedAt; self.pinnedAt = pinnedAt; self.appSnapshot = appSnapshot; self.appSource = appSource }
    }
    public struct WorkspaceCheck: Codable, Sendable, Equatable {
        public var id: String; public var condition: String; public var method: String; public var nextCheck: Date
        public var requestedAt: Date?; public var askCount: Int?
        public var consecutiveAskFailures: Int? = nil
        public var lastAskFailureAt: Date? = nil
        /// The pull request ymux polls for this check, if any.
        public var pullRequestURL: String?
        /// The trigger it waits on (feature `triggers`): its name, and its args as the Triggers tab
        /// shows them ("github.pr · url=…"). `trigger.list` has its state.
        public var trigger: String? = nil
        public init(id: String, condition: String, method: String, nextCheck: Date, requestedAt: Date?, askCount: Int?, pullRequestURL: String?) { self.id = id; self.condition = condition; self.method = method; self.nextCheck = nextCheck; self.requestedAt = requestedAt; self.askCount = askCount; self.pullRequestURL = pullRequestURL }
    }

    /// An agent. Its streaming output isn't here.
    public struct WorkspaceSession: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var projectID: String
        public var title: String
        /// The provider's conversation ID; opaque to the client (empty before it starts).
        public var threadID: String
        public var model: ModelRef?
        public var lastModelUsed: String?
        public var manager: Bool
        public var standalone: Bool
        /// The same summary as quickChat.list, including before the first message.
        /// Older v2 hosts only send the session flag and optional discussion fields.
        public var quickChatState: ManagerState?
        public var quickChatEntries: [Entry]?
        public var quickChatName: String?
        public var quickChatUnseenAt: Date?
        public var quickChatClears: Int?
        public var quickChatConversationID: String?
        public var quickChat: Bool
        public var sideChatGoalID: String?
        public var goalID: String?
        public var coordinatorGoalID: String?
        public var coordinatorGeneration: Int?
        public var parentID: String?
        /// The host's folder for it.
        public var workspace: String
        public var readOnly: Bool
        public var intent: String
        public var revision: Int
        public var activeTurn: String?
        public var activity: String
        public var lastOutcome: String
        public var selfStartedTurnID: String? = nil
        public var reportedTurnID: String? = nil
        public var reportedTurnStatus: String? = nil
        public var archived: Bool
        public var retired: Bool
        public var unread: Bool
        public var handoff: Bool
        public var x: Double; public var y: Double
        public var updatedAt: Date
        /// Feature `goal.freshLead` (#314): the conversation's context in tokens after its latest
        /// model call (nil until measured), and why ymux replaced this lead, if it did.
        public var contextTokens: Int? = nil
        public var replacedReason: String? = nil
        /// Feature `session.panel`: Claude Code, Codex or Pi is using Chat UI (`session.feed`).
        public var panel: Bool? = nil
        /// Feature `goal.deniedCalls` (#477): the calls its permission system denied.
        public var deniedCalls: [DeniedCall]? = nil
        public init(id: String, projectID: String, title: String, threadID: String, model: ModelRef?, lastModelUsed: String?, manager: Bool, standalone: Bool, quickChat: Bool, sideChatGoalID: String?, goalID: String?, coordinatorGoalID: String?, coordinatorGeneration: Int?, parentID: String?, workspace: String, readOnly: Bool, intent: String, revision: Int, activeTurn: String?, activity: String, lastOutcome: String, archived: Bool, retired: Bool, unread: Bool, handoff: Bool, x: Double, y: Double, updatedAt: Date) {
            self.id = id; self.projectID = projectID; self.title = title; self.threadID = threadID; self.model = model; self.lastModelUsed = lastModelUsed
            self.manager = manager; self.standalone = standalone; self.quickChat = quickChat; self.sideChatGoalID = sideChatGoalID; self.goalID = goalID
            self.coordinatorGoalID = coordinatorGoalID; self.coordinatorGeneration = coordinatorGeneration; self.parentID = parentID; self.workspace = workspace
            self.readOnly = readOnly; self.intent = intent; self.revision = revision; self.activeTurn = activeTurn; self.activity = activity
            self.lastOutcome = lastOutcome; self.archived = archived; self.retired = retired; self.unread = unread; self.handoff = handoff; self.x = x; self.y = y; self.updatedAt = updatedAt
        }
    }

    /// An agent's open request for the user: an approval or a question. `params` is the
    /// agent's request as the host received it, for showing it; the host's own wire ID
    /// stays on the host, and the answer goes through `attention.answer`.
    public struct WorkspaceAttention: Codable, Sendable, Equatable, Identifiable {
        public var id: String; public var sessionID: String; public var method: String
        public var params: JSONValue; public var generation: Int; public var receivedAt: Date
        public init(id: String, sessionID: String, method: String, params: JSONValue, generation: Int, receivedAt: Date) { self.id = id; self.sessionID = sessionID; self.method = method; self.params = params; self.generation = generation; self.receivedAt = receivedAt }
    }

    // MARK: Events

    /// `workspace.changed`: what changed since the previous batch. Goals and sessions are
    /// sent whole; the lists below them are sent whole when they changed and are nil when
    /// they didn't. New discussion entries arrive as `goal.discussion.appended` and
    /// `.changed`, in the same revision sequence.
    public struct WorkspaceChanged: Codable, Sendable, Equatable {
        public var revision: Int
        public var goals: [WorkspaceGoal]; public var removedGoals: [String]
        public var sessions: [WorkspaceSession]; public var removedSessions: [String]
        public var host: HostStatus?
        public var settings: WorkspaceSettings?
        public var goalOrder: [String]?
        public var pinnedSessions: [String: String]?
        public var projects: [WorkspaceProject]?
        public var projectIcons: [String: String]?
        public var attention: [WorkspaceAttention]?
        public var models: [Model]?
        public var piCatalog: [Model]?
        public var agyCatalog: [Model]?
        public var usageLimits: UsageLimits?
        public var usageLimitsCleared: Bool?
        public init(revision: Int, goals: [WorkspaceGoal] = [], removedGoals: [String] = [], sessions: [WorkspaceSession] = [], removedSessions: [String] = [], host: HostStatus? = nil, settings: WorkspaceSettings? = nil, goalOrder: [String]? = nil, pinnedSessions: [String: String]? = nil, projects: [WorkspaceProject]? = nil, projectIcons: [String: String]? = nil, attention: [WorkspaceAttention]? = nil, models: [Model]? = nil, piCatalog: [Model]? = nil, agyCatalog: [Model]? = nil, usageLimits: UsageLimits? = nil) {
            self.usageLimits = usageLimits
            self.revision = revision; self.goals = goals; self.removedGoals = removedGoals; self.sessions = sessions; self.removedSessions = removedSessions
            self.host = host; self.settings = settings; self.goalOrder = goalOrder; self.pinnedSessions = pinnedSessions; self.projects = projects
            self.projectIcons = projectIcons; self.attention = attention; self.models = models; self.piCatalog = piCatalog; self.agyCatalog = agyCatalog
        }
        public var isEmpty: Bool {
            goals.isEmpty && removedGoals.isEmpty && sessions.isEmpty && removedSessions.isEmpty && host == nil && settings == nil && goalOrder == nil
                && pinnedSessions == nil && projects == nil && projectIcons == nil && attention == nil && models == nil && piCatalog == nil && agyCatalog == nil && usageLimits == nil && usageLimitsCleared == nil
        }
    }

    // MARK: Commands (v2)

    /// `attention.answer`: answers an agent's request with the response the Mac's approval
    /// or question sheet builds. `answered`, or `gone` when it was already answered or
    /// withdrawn (nothing changed).
    public struct AttentionAnswer: Codable, Sendable, Equatable {
        public var attentionID: String; public var response: JSONValue; public var requestID: String
        public init(attentionID: String, response: JSONValue, requestID: String) { self.attentionID = attentionID; self.response = response; self.requestID = requestID }
    }
    /// `goal.setStatus`: "active" (reopen or resume), "snoozed" with `until`, or "done".
    /// `updated`. Protocol 1 has it too, as feature `goal.setStatus`; `requestID` is a UUID.
    public struct GoalStatusChange: Codable, Sendable, Equatable {
        public var goalID: String; public var status: String; public var until: Date?; public var requestID: String
        /// With `done`: also stop the goal's running lead and workers (feature `goal.stopAgents`, #269).
        public var stopAgents: Bool?
        public init(goalID: String, status: String, until: Date? = nil, requestID: String, stopAgents: Bool? = nil) {
            self.goalID = goalID; self.status = status; self.until = until; self.requestID = requestID; self.stopAgents = stopAgents
        }
    }
    /// `goal.setBackground` (feature `goal.background`, #279): moves a top-level goal into or out
    /// of the background, as the Mac's goal menu does. `updated`, or `duplicate` when it already is.
    public struct GoalBackground: Codable, Sendable, Equatable {
        public var goalID: String; public var background: Bool; public var requestID: String
        public init(goalID: String, background: Bool, requestID: String) { self.goalID = goalID; self.background = background; self.requestID = requestID }
    }
    /// Dismisses the current background problem with this key. Stale keys are harmless.
    public struct BackgroundProblemDismissal: Codable, Sendable, Equatable {
        public var goalID: String; public var key: String; public var requestID: String
        public init(goalID: String, key: String, requestID: String) { self.goalID = goalID; self.key = key; self.requestID = requestID }
    }
    /// Protocol 2. The default for background goals created after this update.
    public struct FreshLeadDefault: Codable, Sendable {
        public var threshold: Int
        public init(threshold: Int) { self.threshold = threshold }
    }

    /// `goal.setFreshLead` (feature `goal.freshLead`, #314): the goal menu's Start a Fresh Lead When
    /// Idle. `updated`, or `duplicate` when the goal already has that setting.
    public struct GoalFreshLead: Codable, Sendable, Equatable {
        /// Older hosts require on. Send threshold only with feature goal.freshLeadThreshold.
        public var goalID: String; public var on: Bool?; public var threshold: Int?; public var requestID: String
        public init(goalID: String, on: Bool? = nil, threshold: Int? = nil, requestID: String) {
            self.goalID = goalID; self.on = on; self.threshold = threshold; self.requestID = requestID
        }
    }
    /// `goal.setGroup` (feature `goal.groups`, #373): `groupID` a `GoalGroupInfo.id`, or nil
    /// for none. `updated`, or `duplicate` when the goal is already there; `not_found` for a
    /// group that no longer exists.
    public struct GoalGroupChange: Codable, Sendable, Equatable {
        public var goalID: String; public var groupID: String?; public var requestID: String
        public init(goalID: String, groupID: String?, requestID: String) { self.goalID = goalID; self.groupID = groupID; self.requestID = requestID }
    }
    /// `goal.setStarred`. `updated`. A Mac with `goal.groups` (#373) doesn't send it.
    public struct GoalStar: Codable, Sendable, Equatable {
        public var goalID: String; public var starred: Bool; public var requestID: String
        public init(goalID: String, starred: Bool, requestID: String) { self.goalID = goalID; self.starred = starred; self.requestID = requestID }
    }
}

extension HostAPI.Workspace {
    /// Applies a `workspace.changed` batch.
    public mutating func merge(_ change: HostAPI.WorkspaceChanged) {
        revision = change.revision
        if !change.goals.isEmpty || !change.removedGoals.isEmpty {
            let removed = Set(change.removedGoals)
            var index = Dictionary(uniqueKeysWithValues: goals.enumerated().map { ($0.element.id, $0.offset) })
            for goal in change.goals {
                if let i = index[goal.id] { goals[i] = goal } else { index[goal.id] = goals.count; goals.append(goal) }
            }
            if !removed.isEmpty { goals.removeAll { removed.contains($0.id) } }
        }
        if !change.sessions.isEmpty || !change.removedSessions.isEmpty {
            let removed = Set(change.removedSessions)
            var index = Dictionary(uniqueKeysWithValues: sessions.enumerated().map { ($0.element.id, $0.offset) })
            for session in change.sessions {
                if let i = index[session.id] { sessions[i] = session } else { index[session.id] = sessions.count; sessions.append(session) }
            }
            if !removed.isEmpty { sessions.removeAll { removed.contains($0.id) } }
        }
        if let v = change.host { host = v }
        if let v = change.settings { settings = v }
        if let v = change.goalOrder { goalOrder = v }
        if let v = change.pinnedSessions { pinnedSessions = v }
        if let v = change.projects { projects = v }
        if let v = change.projectIcons { projectIcons = v }
        if let v = change.attention { attention = v }
        if let v = change.models { models = v }
        if let v = change.piCatalog { piCatalog = v }
        if change.usageLimitsCleared == true { usageLimits = nil }
        else if let v = change.usageLimits { usageLimits = v }
        if let v = change.agyCatalog { agyCatalog = v }
    }
    /// New entries (oldest first) for a goal's recent entries.
    public mutating func append(_ entries: [HostAPI.Entry], to goalID: String) {
        guard let i = goals.firstIndex(where: { $0.id == goalID }) else { return }
        let known = Set(goals[i].recentEntries.map(\.id))
        let fresh = entries.filter { !known.contains($0.id) }
        guard !fresh.isEmpty else { return }
        goals[i].recentEntries = Array((goals[i].recentEntries + fresh).suffix(HostAPI.recentEntryLimit))
        goals[i].discussionTotal += fresh.count
    }
    /// Entries edited or deleted in place.
    public mutating func replace(_ entries: [HostAPI.Entry], in goalID: String) {
        guard let i = goals.firstIndex(where: { $0.id == goalID }) else { return }
        for entry in entries { if let j = goals[i].recentEntries.firstIndex(where: { $0.id == entry.id }) { goals[i].recentEntries[j] = entry } }
    }
}
