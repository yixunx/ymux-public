import Foundation

/// A host API client (docs/host-api.md, "What the client does"): it connects, says
/// hello, subscribes, fetches the goal list into its cache, keeps the cache current
/// from events, refetches after a gap, and sends queued commands, retrying each with
/// its request ID until the host answers. The iPhone app uses it; `snapshot()` and
/// `init(restoring:)` let an app keep the cache and the queue across launches, so it
/// opens offline with what it last saw and still sends what was written offline.
public actor HostClient {
    public enum ClientError: Error, Equatable { case disconnected, timedOut, inFlight }
    /// Remote terminals' sinks and events that arrived before their sink (HostClientTerminals.swift).
    var terminalSinks: [String: @Sendable (TerminalEvent) -> Void] = [:]
    var terminalEarly: [String: [TerminalEvent]] = [:]
    private var onSessionFeed: (@Sendable (HostAPI.SessionFeedSnapshot) -> Void)?

    /// A command waiting to reach the host. Its request ID makes resending safe.
    public enum Command: Codable, Sendable, Equatable {
        case reply(HostAPI.Reply), replyToAction(HostAPI.ActionReply), completeAction(HostAPI.ActionCompletion)
        case create(HostAPI.NewGoal), markSeen(HostAPI.GoalRef, requestID: String)
        /// Send it only on protocol 2 or to a host that supports `.goalSetStatus` (`HelloResult.supports`).
        case setStatus(HostAPI.GoalStatusChange)
        /// A scheduled goal's Run Now; send it only to a host that supports `.scheduledGoals`.
        case runScheduledGoal(HostAPI.ScheduledGoalRun)
        /// Send it only to a host that supports `.goalBackground`.
        case setBackground(HostAPI.GoalBackground)
        /// Send it only to a host that supports .goalBackgroundDismiss.
        case dismissBackgroundProblem(HostAPI.BackgroundProblemDismissal)
        /// Requires .goalFreshLead and, for threshold edits, .goalFreshLeadThreshold.
        case setFreshLead(HostAPI.GoalFreshLead)
        /// Send it only to a host that supports `.goalGroups` (#373).
        case setGroup(HostAPI.GoalGroupChange)
        // Version 2.
        case answer(HostAPI.AttentionAnswer), setStarred(HostAPI.GoalStar)
        /// Version 2 with feature `review` (HostReview.swift).
        case review(HostAPI.ReviewCommand)
        /// The goal manager (feature `managerDiscussion`, HostManager.swift).
        case messageManager(HostAPI.ManagerMessage), clearManager(HostAPI.ManagerClear)
        public var requestID: String {
            switch self {
            case .reply(let p): p.requestID
            case .replyToAction(let p): p.requestID
            case .completeAction(let p): p.requestID
            case .create(let p): p.requestID
            case .markSeen(_, let id): id
            case .answer(let p): p.requestID
            case .setStatus(let p): p.requestID
            case .runScheduledGoal(let p): p.requestID
            case .setBackground(let p): p.requestID
            case .dismissBackgroundProblem(let p): p.requestID
            case .setFreshLead(let p): p.requestID
            case .setGroup(let p): p.requestID
            case .setStarred(let p): p.requestID
            case .review(let p): p.requestID
            case .messageManager(let p): p.requestID
            case .clearManager(let p): p.requestID
            }
        }
        /// The goal it acts on; nil for a new goal.
        public var goalID: String? {
            switch self {
            case .reply(let p): p.goalID
            case .replyToAction(let p): p.goalID
            case .completeAction(let p): p.goalID
            case .create: nil
            case .markSeen(let p, _): p.goalID
            case .answer: nil
            case .setStatus(let p): p.goalID
            case .runScheduledGoal: nil
            case .setBackground(let p): p.goalID
            case .dismissBackgroundProblem(let p): p.goalID
            case .setFreshLead(let p): p.goalID
            case .setGroup(let p): p.goalID
            case .setStarred(let p): p.goalID
            case .review(let p): p.goalID
            case .messageManager, .clearManager: nil
            }
        }
        var method: HostAPI.Method {
            switch self {
            case .reply: .goalReply
            case .replyToAction: .goalReplyToAction
            case .completeAction: .goalCompleteAction
            case .create: .goalCreate
            case .markSeen: .goalMarkSeen
            case .answer: .attentionAnswer
            case .setStatus: .goalSetStatus
            case .runScheduledGoal: .scheduledGoalRunNow
            case .setBackground: .goalSetBackground
            case .dismissBackgroundProblem: .goalDismissBackgroundProblem
            case .setFreshLead: .goalSetFreshLead
            case .setGroup: .goalSetGroup
            case .setStarred: .goalSetStarred
            case .review(let p): p.method
            case .messageManager(let p): p.quickChat == true ? .quickChatMessage : .managerMessage
            case .clearManager(let p): p.quickChat == true ? .quickChatClear : .managerClear
            }
        }
        var params: any Encodable & Sendable {
            switch self {
            case .reply(let p): p
            case .replyToAction(let p): p
            case .completeAction(let p): p
            case .create(let p): p
            case .markSeen(let p, _): p
            case .answer(let p): p
            case .setStatus(let p): p
            case .runScheduledGoal(let p): p
            case .setBackground(let p): p
            case .dismissBackgroundProblem(let p): p
            case .setFreshLead(let p): p
            case .setGroup(let p): p
            case .setStarred(let p): p
            case .review(let p): p.params
            case .messageManager(let p): p
            case .clearManager(let p): p
            }
        }
    }
    public enum Outcome: Codable, Sendable, Equatable { case done(HostAPI.CommandResult), failed(HostAPI.Failure) }

    /// A watched goal's discussion: the newest page and any older pages loaded, newest first.
    public struct Discussion: Codable, Sendable, Equatable {
        public var entries: [HostAPI.Entry]
        /// The cursor for the next older page; nil once the start is loaded.
        public var before: String?
        public var total: Int
        public init(entries: [HostAPI.Entry], before: String?, total: Int) { self.entries = entries; self.before = before; self.total = total }
    }

    /// The goal manager's discussion (feature `managerDiscussion`): the newest page and any
    /// older pages loaded, newest first, of one manager between two clears.
    public struct ManagerThread: Codable, Sendable, Equatable {
        public var sessionID: String
        public var clears: Int
        public var entries: [HostAPI.Entry]
        public var before: String?
        public var total: Int
        public init(sessionID: String, clears: Int, entries: [HostAPI.Entry], before: String?, total: Int) { self.sessionID = sessionID; self.clears = clears; self.entries = entries; self.before = before; self.total = total }
    }

    /// What `snapshot()` saves: the cache, the unsent queue and recent outcomes.
    public struct Snapshot: Codable, Sendable, Equatable {
        public var hello: HostAPI.HelloResult?
        public var goals: [String: HostAPI.GoalSummary]
        public var details: [String: HostAPI.GoalDetail]
        public var discussions: [String: Discussion]
        public var watched: [String]
        public var queue: [Command]
        public var outcomes: [String: Outcome]
        public var updatedAt: Date?
        public var projects: [HostAPI.Project]
        public var models: [HostAPI.Model]
        /// Version 2's workspace; nil on version 1.
        public var workspace: HostAPI.Workspace?
        /// The host's scheduled goals as last read; nil until read (and in a cache saved before them).
        public var scheduledGoals: [HostAPI.ScheduledGoal]?
        /// Open quick chats. On v2, the workspace supplies the list and the
        /// per-session entries. Only the phone loads a selected thread here.
        public var quickChats: [HostAPI.ManagerState]?
        public var quickChatThread: ManagerThread?
        public var managers: [HostAPI.ManagerState]?
        public var manager: HostAPI.ManagerState?
        public var managerThread: ManagerThread?
        /// The Mac's sidebar groups (feature `goal.groups`, #373); nil from an older host, and in a cache saved before them.
        public var groups: [HostAPI.GoalGroupInfo]?
        public var usageLimits: HostAPI.UsageLimits?
        public init(hello: HostAPI.HelloResult?, goals: [String: HostAPI.GoalSummary], details: [String: HostAPI.GoalDetail], discussions: [String: Discussion],
                    watched: [String], queue: [Command], outcomes: [String: Outcome], updatedAt: Date?, projects: [HostAPI.Project], models: [HostAPI.Model], workspace: HostAPI.Workspace? = nil,
                    scheduledGoals: [HostAPI.ScheduledGoal]? = nil, manager: HostAPI.ManagerState? = nil, managerThread: ManagerThread? = nil, managers: [HostAPI.ManagerState]? = nil, groups: [HostAPI.GoalGroupInfo]? = nil) {
            self.groups = groups
            self.hello = hello; self.goals = goals; self.details = details; self.discussions = discussions; self.watched = watched
            self.queue = queue; self.outcomes = outcomes; self.updatedAt = updatedAt; self.projects = projects; self.models = models; self.workspace = workspace
            self.scheduledGoals = scheduledGoals; self.managers = managers; self.manager = manager; self.managerThread = managerThread
        }
    }

    public private(set) var hello: HostAPI.HelloResult?
    public private(set) var goals: [String: HostAPI.GoalSummary] = [:]
    /// Version 1: the Mac's sidebar groups in order (feature `goal.groups`, #373); nil from an older host.
    public private(set) var groups: [HostAPI.GoalGroupInfo]?
    /// Version 1. Version 2 reports these on the workspace itself.
    public private(set) var usageLimits: HostAPI.UsageLimits?
    public private(set) var details: [String: HostAPI.GoalDetail] = [:]
    public private(set) var discussions: [String: Discussion] = [:]
    public private(set) var projects: [HostAPI.Project] = []
    public private(set) var models: [HostAPI.Model] = []
    /// Version 2: the workspace the Mac shows (`HostWorkspace.swift`). Kept current from
    /// `workspace.changed` and the discussion events; nil on version 1.
    public private(set) var workspace: HostAPI.Workspace?
    /// The host's scheduled goals (feature `scheduledGoals`). There are no events for them:
    /// they're read again on every (re)connect and refresh, after a Run Now, and by
    /// `loadScheduledGoals()`. Nil until first read.
    public private(set) var scheduledGoals: [HostAPI.ScheduledGoal]?
    /// The goal manager (feature `managerDiscussion`): nil until read or when there's none.
    public private(set) var managers: [HostAPI.ManagerState] = []
    public private(set) var quickChats: [HostAPI.ManagerState] = []
    public private(set) var quickChatThread: ManagerThread?
    private var quickChatLoad = 0
    private var pendingChatSelection: String?
    private var managerLoad = 0
    public private(set) var manager: HostAPI.ManagerState?
    /// Its discussion, kept current by the `manager.*` events once read.
    public private(set) var managerThread: ManagerThread?
    /// The version `hello` agreed on (or the cache's, before connecting).
    public var protocolVersion: Int { hello?.protocol ?? 1 }
    /// Version 2 caches a watched goal's whole discussion, up to this many entries.
    public static let watchedDiscussionLimit = 2000
    /// The revision the cache reflects.
    public private(set) var revision = 0
    public private(set) var connected = false
    /// When the cache last matched the host: the last fetch or applied event.
    public private(set) var updatedAt: Date?
    /// Full refetches after connecting (1 each) and after gaps.
    public private(set) var fetches = 0
    public private(set) var queue: [Command] = []
    public private(set) var outcomes: [String: Outcome] = [:]
    /// The outcomes of this run, oldest first; the saved ones are older.
    private var recorded: [String] = []
    /// The command being sent now; it can't be edited or removed.
    public private(set) var inFlight: String?

    var connection: HostConnection?
    private var pending: [String: CheckedContinuation<Data, Error>] = [:]
    private var syncing = false
    private var buffered: [Data] = []
    /// Goals whose discussion is cached, most recently opened last.
    private var watched: [String] = []
    private var flushing = false
    private var onChange: (@Sendable () -> Void)?
    private let timeout: TimeInterval
    private let encoder = HostJSON.encoder()
    let decoder = HostJSON.decoder()
    /// A reconnect refetches the discussions of this many most recently opened goals.
    public static let refetchedDiscussions = 5
    static let outcomeLimit = 200
    /// Bytes a second a large request is given to arrive before it counts as lost.
    static let slowestUpload = 100_000.0

    /// `timeout` is how long a request waits for its response before it counts as lost.
    /// A large request (a reply with images) waits longer: its bytes at 100 KB/s.
    public init(timeout: TimeInterval = 10) { self.timeout = timeout }

    public init(restoring snapshot: Snapshot, timeout: TimeInterval = 10) {
        self.timeout = timeout
        hello = snapshot.hello; goals = snapshot.goals; details = snapshot.details; discussions = snapshot.discussions
        watched = snapshot.watched; queue = snapshot.queue; outcomes = snapshot.outcomes; updatedAt = snapshot.updatedAt
        projects = snapshot.projects; models = snapshot.models; workspace = snapshot.workspace
        scheduledGoals = snapshot.scheduledGoals; manager = snapshot.manager; managerThread = snapshot.managerThread
        quickChats = snapshot.quickChats ?? []; quickChatThread = snapshot.quickChatThread
        groups = snapshot.groups
        usageLimits = snapshot.usageLimits
        managers = snapshot.managers ?? snapshot.manager.map { [$0] } ?? []
    }

    public func snapshot() -> Snapshot {
        var result = Snapshot(hello: hello, goals: goals, details: details, discussions: discussions, watched: watched, queue: queue,
                 outcomes: outcomes, updatedAt: updatedAt, projects: projects, models: models, workspace: workspace, scheduledGoals: scheduledGoals,
                 manager: manager, managerThread: managerThread, managers: managers, groups: groups)
        result.usageLimits = usageLimits
        result.quickChats = quickChats
        result.quickChatThread = quickChatThread
        return result
    }

    /// Everything a UI shows, read in one step so it's consistent.
    public struct State: Sendable { public let snapshot: Snapshot; public let connected: Bool; public let inFlight: String?; public let diagnostics: String }
    public func state() -> State { State(snapshot: snapshot(), connected: connected, inFlight: inFlight, diagnostics: diagnostics) }
    /// Internal state for diagnosing a stuck client.
    public var diagnostics: String {
        "connected=\(connected) syncing=\(syncing) flushing=\(flushing) inFlight=\(inFlight ?? "-") queue=\(queue.count) pending=\(pending.count) revision=\(revision) fetches=\(fetches)"
    }
    /// Whether the host (as last connected) has an ability added after protocol 1.0.
    public func supports(_ feature: HostAPI.Feature) -> Bool { hello?.supports(feature) == true }
    /// Called (off the main actor) after anything visible changes.
    public func setOnChange(_ handler: (@Sendable () -> Void)?) { onChange = handler }
    /// Called when a live native session feed snapshot arrives from the host (`session.feed`).
    public func setOnSessionFeed(_ handler: (@Sendable (HostAPI.SessionFeedSnapshot) -> Void)?) { onSessionFeed = handler }
    /// Reads only the selected inspection tab from the session owner.
    public func inspectSession(_ request: SessionInspectRequest) async throws -> SessionInspection {
        try await call(.sessionInspect, request)
    }
    /// Fetches a session's current structured native timeline (`session.feed`).
    public func sessionFeed(_ sessionID: String, reload: Bool = false) async throws -> HostAPI.SessionFeedSnapshot {
        try await call(.sessionFeed, HostAPI.SessionFeedRequest(sessionID: sessionID, changes: supports(.sessionPanel) ? true : nil,
                                                              reload: reload && supports(.sessionFeedReload) ? true : nil))
    }
    /// The end of an agent's conversation (`session.timeline`), or with `known` what changed since, once something does.
    public func sessionTimeline(goalID: String, sessionID: String, known: HostAPI.SessionFeedSnapshot? = nil) async throws -> HostAPI.SessionFeedSnapshot {
        try await call(.sessionTimeline, HostAPI.SessionTimelineRequest(goalID: goalID, sessionID: sessionID, stream: known?.stream, after: known?.revision, wait: known == nil ? nil : true), timeout: 40)
    }
    /// Switches between Terminal and Chat UI (`session.setPanel`). Claude Code and Pi restart when switching.
    public func setSessionPanel(_ sessionID: String, _ panel: Bool, requestID: String = UUID().uuidString) async throws -> HostAPI.CommandResult {
        try await call(.sessionSetPanel, HostAPI.SessionPanel(sessionID: sessionID, panel: panel, requestID: requestID), timeout: 90)
    }
    /// Interrupts a running session turn (`session.interrupt`).
    public func interruptSession(_ sessionID: String, requestID: String = UUID().uuidString) async throws -> HostAPI.CommandResult {
        try await call(.sessionInterrupt, HostAPI.SessionInterruptRequest(sessionID: sessionID, requestID: requestID))
    }
    /// Answers a native approval or attention request (`attention.answer`, supported on v1 & v2).
    public func answerAttention(attentionID: String, response: HostAPI.JSONValue, requestID: String = UUID().uuidString) async throws -> HostAPI.CommandResult {
        try await call(.attentionAnswer, HostAPI.AttentionAnswer(attentionID: attentionID, response: response, requestID: requestID))
    }
    private func changed() { onChange?() }
    /// An entry changed by this client's own command (`reloadApp`): the goal's (or with an empty
    /// `goalID` the goal manager's) cached copy is replaced.
    func replaceCachedEntry(_ entry: HostAPI.Entry, goalID: String) {
        if goalID.isEmpty {
            if var thread = quickChatThread, let i = thread.entries.firstIndex(where: { $0.id == entry.id }) { thread.entries[i] = entry; quickChatThread = thread }
            if var thread = managerThread, let i = thread.entries.firstIndex(where: { $0.id == entry.id }) { thread.entries[i] = entry; managerThread = thread }
        } else {
            workspace?.replace([entry], in: goalID)
            if var current = discussions[goalID], let i = current.entries.firstIndex(where: { $0.id == entry.id }) { current.entries[i] = entry; discussions[goalID] = current }
        }
        changed()
    }

    /// Connects and brings the cache up to date, then sends queued commands. The phone
    /// speaks version 1; the Mac's remote host asks for `[2, 1]`.
    public func connect(_ connection: HostConnection, client: String = "ymux", protocols: [Int] = [1], features: [HostAPI.Feature]? = nil, terminalAppearance: HostAPI.TerminalAppearance? = nil) async throws {
        self.connection?.close()
        self.connection = connection; connected = true; syncing = true; buffered = []
        changed()
        Task { [weak self] in
            while let line = await connection.receive() { await self?.incoming(line) }
            await self?.closed(connection)
        }
        do {
            let hello: HostAPI.HelloResult = try await call(.hello, HostAPI.Hello(protocols: protocols, client: client, features: features?.map(\.rawValue)))
            if let previous = self.hello, previous.hostID != hello.hostID { reset() }
            self.hello = hello
            // Set appearance before queued goal/session creations can start a Claude PTY.
            if let terminalAppearance { try await setTerminalAppearance(terminalAppearance) }
            let subscribed: HostAPI.Subscribed = try await call(.subscribe, Empty())
            revision = subscribed.revision
            try await refetch()
        } catch {
            connection.close(); closed(connection)
            throw error
        }
        await flush()
    }
    /// Fetches the goal list and recently opened goals again (pull to refresh).
    public func refresh() async throws {
        guard connected, !syncing else { return }
        try await refetch()
    }
    public func disconnect() {
        guard let connection else { return }
        connection.close(); closed(connection)
    }
    /// Forgets a different host's cache (a new pairing).
    private func reset() { goals = [:]; details = [:]; discussions = [:]; watched = []; revision = 0; usageLimits = nil; workspace = nil; scheduledGoals = nil; manager = nil; managers = []; quickChats = []; quickChatThread = nil; pendingChatSelection = nil; quickChatLoad += 1; managerLoad += 1; managerThread = nil }

    /// Opens a goal: caches its detail and newest discussion page, and keeps them current.
    public func watch(_ goalID: String) async throws {
        watched.removeAll { $0 == goalID }; watched.append(goalID)
        if watched.count > 50 {
            for old in watched.prefix(watched.count - 50) { discussions[old] = nil; details[old] = nil }
            watched.removeFirst(watched.count - 50)
        }
        try await refresh(goalID)
    }
    private func refresh(_ goalID: String) async throws {
        if protocolVersion >= 2 { try await refreshWhole(goalID); return }
        let detail: HostAPI.GoalResult = try await call(.goalGet, HostAPI.GoalRef(goalID: goalID))
        details[goalID] = detail.goal
        let page: HostAPI.Discussion = try await call(.goalDiscussion, HostAPI.DiscussionQuery(goalID: goalID))
        mergeNewest(goalID, page)
        if let entry = detail.editedDescription, var current = discussions[goalID],
           let index = current.entries.firstIndex(where: { $0.id == entry.id }), current.entries[index].revision < entry.revision {
            current.entries[index] = entry
            discussions[goalID] = current
        }
        changed()
    }
    /// Version 2: a goal's page shows its whole discussion, so a watched goal caches
    /// every page (up to `watchedDiscussionLimit` entries), newest first.
    private func refreshWhole(_ goalID: String) async throws {
        var page: HostAPI.Discussion = try await call(.goalDiscussion, HostAPI.DiscussionQuery(goalID: goalID, limit: 50))
        var entries = page.entries
        while let before = page.before, entries.count < Self.watchedDiscussionLimit {
            page = try await call(.goalDiscussion, HostAPI.DiscussionQuery(goalID: goalID, before: before, limit: 50))
            entries += page.entries
        }
        discussions[goalID] = Discussion(entries: entries, before: page.before, total: page.total)
        changed()
    }

    /// Fetch older pages only for an explicit link. Stop on deletion, disconnection or a stuck cursor.
    public func loadThrough(_ entryID: String, in goalID: String) async -> Bool {
        while !Task.isCancelled, let discussion = discussions[goalID] {
            if discussion.entries.contains(where: { $0.id == entryID }) { return true }
            guard let before = discussion.before, connected, (try? await loadOlder(goalID)) == true,
                  discussions[goalID]?.before != before else { break }
        }
        return false
    }

    /// Loads the next older page of a watched goal's discussion. False when there's none.
    @discardableResult public func loadOlder(_ goalID: String) async throws -> Bool {
        guard let current = discussions[goalID], let before = current.before else { return false }
        let page: HostAPI.Discussion = try await call(.goalDiscussion, HostAPI.DiscussionQuery(goalID: goalID, before: before, limit: 30))
        var next = current
        let ids = Set(next.entries.map(\.id))
        next.entries += page.entries.filter { !ids.contains($0.id) }
        next.before = page.before; next.total = page.total
        discussions[goalID] = next
        changed()
        return true
    }

    /// A file the goal's discussion links (`assets/…`), read whole in chunks. Needs a
    /// connection and a host with `.goalAttachment`; the caller caches it.
    public func attachment(goalID: String, path: String) async throws -> Data {
        try await goalFile(goalID: goalID, path: path, artifact: nil)
    }

    /// A file URL that a goal links (feature `linkedFiles`), read whole in chunks.
    public func linkedFile(goalID: String, url: URL) async throws -> Data {
        try await goalFile(goalID: goalID, path: url.absoluteString, artifact: nil)
    }

    /// A file the goal manager's discussion links (`assets/…`, feature `manager.attachments`),
    /// read whole in chunks; the caller caches it.
    public func managerAttachment(path: String, conversationID: String? = nil, quick: Bool = false) async throws -> Data {
        var data = Data()
        while true {
            let query = HostAPI.ManagerAttachmentQuery(path: path, offset: data.count, conversationID: conversationID)
            let chunk: HostAPI.AttachmentChunk = try await call(quick ? .quickChatAttachment : .managerAttachment, query, expecting: HostAPI.AttachmentChunk.maximumLength * 4 / 3)
            data += chunk.data
            if chunk.data.isEmpty || data.count >= chunk.size { return data }
        }
    }

    /// A goal's file artifact (feature `artifactFiles`), read whole in chunks.
    public func artifactFile(goalID: String, artifact: String, path: String) async throws -> Data {
        try await goalFile(goalID: goalID, path: path, artifact: artifact)
    }

    private func goalFile(goalID: String, path: String, artifact: String?) async throws -> Data {
        var data = Data()
        while true {
            let query = HostAPI.AttachmentQuery(goalID: goalID, path: path, offset: data.count, artifact: artifact)
            let chunk: HostAPI.AttachmentChunk = try await call(.goalAttachment, query, expecting: HostAPI.AttachmentChunk.maximumLength * 4 / 3)
            data += chunk.data
            if chunk.data.isEmpty || data.count >= chunk.size { return data }
        }
    }

    /// Projects and models for a new goal.
    public func loadChoices() async throws {
        let p: HostAPI.Projects = try await call(.projectsList, Empty())
        let m: HostAPI.Models = try await call(.modelsList, Empty())
        projects = p.projects; models = m.models
        changed()
    }

    /// The goal's agents running now, which Mark as Done asks about (#269); empty for a host
    /// without `.goalRunningAgents`. Needs a connection.
    public func runningAgents(_ goalID: String) async throws -> [HostAPI.RunningAgent] {
        guard supports(.goalRunningAgents) else { return [] }
        let result: HostAPI.RunningAgents = try await call(.goalRunningAgents, HostAPI.GoalRef(goalID: goalID))
        return result.agents
    }

    /// Sends the client's model settings for the host to follow (#273). False, sending
    /// nothing, when the host doesn't have `.modelSettings`. Needs a connection.
    @discardableResult public func setModelSettings(_ settings: HostAPI.ModelSettings) async throws -> Bool {
        guard supports(.modelSettings) else { return false }
        let _: HostAPI.CommandResult = try await call(.settingsSetModels, settings)
        return true
    }

    /// Older hosts keep their own default and never see this method.
    public func setFreshLeadDefault(_ threshold: Int) async throws {
        guard supports(.goalFreshLead), supports(.goalFreshLeadThreshold), protocolVersion >= 2 else { return }
        let _: HostAPI.CommandResult = try await call(.settingsSetFreshLeadThreshold, HostAPI.FreshLeadDefault(threshold: threshold))
    }

    /// Supplies the viewing Mac's terminal background (#337). Old hosts receive nothing.
    @discardableResult public func setTerminalAppearance(_ appearance: HostAPI.TerminalAppearance) async throws -> Bool {
        guard supports(.terminalAppearance) else { return false }
        let _: HostAPI.CommandResult = try await call(.terminalSetAppearance, appearance)
        return true
    }

    /// The phone keeps the two tabs independent. A later selection wins over an
    /// earlier load, including a refresh started by a discussion event.
    public func loadManager(conversationID: String? = nil, quick: Bool = false) async throws {
        guard supports(quick ? .quickChat : .managerDiscussion) else { return }
        if quick { quickChatLoad += 1 } else { managerLoad += 1 }
        let load = quick ? quickChatLoad : managerLoad
        if quick { pendingChatSelection = conversationID }
        defer { if quick && quickChatLoad == load { pendingChatSelection = nil } }
        let available: [HostAPI.ManagerState]
        let multiple = quick || supports(.managerConversations)
        if multiple {
            let list: HostAPI.ManagerList = try await call(quick ? .quickChatList : .managerList, Empty())
            available = list.conversations
        } else {
            let state: HostAPI.ManagerResult = try await call(.managerGet, Empty())
            available = state.manager.map { [$0] } ?? []
        }
        guard load == (quick ? quickChatLoad : managerLoad) else { return }
        let target = available.first { $0.sessionID == conversationID } ?? available.first
        if quick && target == nil {
            quickChats = []; quickChatThread = nil; changed()
            return
        }
        let page: HostAPI.ManagerDiscussion = try await call(quick ? .quickChatDiscussion : .managerDiscussion, HostAPI.ManagerDiscussionQuery(limit: 30, conversationID: multiple ? target?.sessionID : nil))
        guard load == (quick ? quickChatLoad : managerLoad) else { return }
        var thread = ManagerThread(sessionID: page.sessionID, clears: page.clears, entries: page.entries, before: page.before, total: page.total)
        if let current = quick ? quickChatThread : managerThread, current.sessionID == page.sessionID, current.clears == page.clears, let oldest = page.entries.last,
           let overlap = current.entries.firstIndex(where: { $0.id == oldest.id }) {
            thread.entries += current.entries[(overlap + 1)...]
            thread.before = current.before
        }
        if quick { quickChats = available; quickChatThread = thread }
        else { managers = available; manager = target; managerThread = thread }
        changed()
    }

    public func mutateQuickChat(close id: String? = nil, projectID: String? = nil) async throws -> String {
        var mutation = HostAPI.ManagerMutation(requestID: UUID().uuidString, conversationID: id)
        mutation.projectID = projectID
        let result: HostAPI.ManagerResult = try await call(id == nil ? .quickChatNew : .quickChatClose, mutation)
        guard let selected = result.manager?.sessionID else { throw HostAPI.Failure(.notFound, "That quick chat is closed.") }
        return selected
    }
    public func editQuickChat(_ edit: HostAPI.QuickChatEdit) async throws {
        let _: HostAPI.CommandResult = try await call(.quickChatEdit, edit)
    }
    public func sendQuickChat(_ message: HostAPI.ManagerMessage) async throws -> HostAPI.CommandResult {
        try await call(.quickChatMessage, message)
    }
    public func clearQuickChat(_ request: HostAPI.ManagerClear) async throws -> HostAPI.CommandResult {
        try await call(.quickChatClear, request)
    }

    /// New and Close operate immediately while connected. The response selects the
    /// new (or reused) conversation, or the new oldest conversation after closing.
    public func newManagerConversation() async throws {
        let result: HostAPI.ManagerResult = try await call(.managerNew, HostAPI.ManagerMutation(requestID: UUID().uuidString))
        try await loadManager(conversationID: result.manager?.sessionID)
    }
    public func closeManagerConversation(_ id: String) async throws {
        let result: HostAPI.ManagerResult = try await call(.managerClose, HostAPI.ManagerMutation(requestID: UUID().uuidString, conversationID: id))
        try await loadManager(conversationID: result.manager?.sessionID)
    }

    /// Loads the next older page of the goal manager's discussion. False when there's none.
    @discardableResult public func loadOlderManagerEntries(quick: Bool = false) async throws -> Bool {
        guard let current = quick ? quickChatThread : managerThread, let before = current.before else { return false }
        let page: HostAPI.ManagerDiscussion = try await call(quick ? .quickChatDiscussion : .managerDiscussion, HostAPI.ManagerDiscussionQuery(before: before, limit: 30, conversationID: quick || supports(.managerConversations) ? current.sessionID : nil))
        guard var next = quick ? quickChatThread : managerThread, next.sessionID == current.sessionID else { return false }
        guard page.sessionID == next.sessionID, page.clears == next.clears else { try await loadManager(conversationID: next.sessionID, quick: quick); return true }
        let ids = Set(next.entries.map(\.id))
        next.entries += page.entries.filter { !ids.contains($0.id) }
        next.before = page.before; next.total = page.total
        if quick { quickChatThread = next } else { managerThread = next }
        changed()
        return true
    }

    /// Reads the host's scheduled goals again. Does nothing for a host without `.scheduledGoals`.
    public func loadScheduledGoals() async throws {
        guard supports(.scheduledGoals) else { return }
        let list: HostAPI.ScheduledGoals = try await call(.scheduledGoalsList, Empty())
        if list.scheduledGoals != scheduledGoals { scheduledGoals = list.scheduledGoals; changed() }
    }

    /// Queues a command and, when connected, sends it.
    public func send(_ command: Command) async {
        guard outcomes[command.requestID] == nil, !queue.contains(where: { $0.requestID == command.requestID }) else { return }
        queue.append(command)
        changed()
        await flush()
    }
    /// Replaces a queued command that hasn't started sending; it keeps its place.
    public func edit(_ command: Command) throws {
        guard command.requestID != inFlight else { throw ClientError.inFlight }
        guard let i = queue.firstIndex(where: { $0.requestID == command.requestID }) else { return }
        queue[i] = command; changed()
    }
    /// Removes a queued command that hasn't started sending.
    public func remove(_ requestID: String) throws {
        guard requestID != inFlight else { throw ClientError.inFlight }
        queue.removeAll { $0.requestID == requestID }; changed()
    }

    /// Sends queued commands in order. A lost response sends the same request again;
    /// the host recognizes its request ID. A broken connection leaves the rest queued.
    public func flush() async {
        guard !flushing else { return }
        flushing = true; defer { flushing = false; inFlight = nil }
        var attempts = 0
        while connected, !syncing, let command = queue.first {
            inFlight = command.requestID
            do {
                try checkReplyAttachments(command)
                let result: HostAPI.CommandResult = try await call(command.method, command.params)
                record(command, .done(result)); attempts = 0
                // Run Now changed the schedule's last run; there's no event for that.
                if case .runScheduledGoal = command { try? await loadScheduledGoals() }
            } catch let failure as HostAPI.Failure {
                record(command, .failed(failure)); attempts = 0
            } catch ClientError.timedOut {
                attempts += 1
                if attempts >= 5 { return }
            } catch { return }
        }
    }
    /// Recheck after hello, including restored/offline commands queued for a newer host.
    /// Old hosts silently ignore unknown fields; never let them accept only the text.
    private func checkReplyAttachments(_ command: Command) throws {
        let attachments: [HostAPI.Attachment]?
        switch command {
        case .reply(let p): attachments = p.attachments
        case .replyToAction(let p): attachments = p.attachments
        default: return
        }
        guard let attachments, !attachments.isEmpty else { return }
        guard hello?.supports(.attachments) == true else { throw HostAPI.Failure(.rejected, "This host doesn't support attachments. Update ymuxd or remove the attachment links.") }
        if attachments.contains(where: { $0.filename != nil }), hello?.supports(.fileAttachments) != true {
            throw HostAPI.Failure(.rejected, "This host accepts only PNG images. Update ymuxd to send files, or remove the file links.")
        }
    }
    private func record(_ command: Command, _ outcome: Outcome) {
        queue.removeAll { $0.requestID == command.requestID }
        outcomes[command.requestID] = outcome
        recorded.append(command.requestID)
        if outcomes.count > Self.outcomeLimit {
            // Never one just recorded: whoever sent it still waits to read it.
            let known = Set(recorded)
            outcomes[outcomes.keys.first { !known.contains($0) } ?? recorded.removeFirst()] = nil
        }
        changed()
    }

    /// Re-run CLI discovery on the host, then pull its updated workspace. Discovery
    /// may query three CLIs for up to 45 seconds each.
    @discardableResult public func refreshModelCapabilities() async throws -> [String] {
        let result: HostAPI.Models = try await call(.modelsRefresh, Empty(), timeout: 180)
        try await refresh()
        return result.warnings ?? []
    }

    /// Neither operation is queued. Results arrive through the normal revision stream.
    public func refreshUsageLimits() async throws {
        let _: HostAPI.CommandResult = try await call(.usageLimitsRefresh, Empty())
    }

    public func setUsageLimits(_ enabled: Bool) async throws {
        let _: HostAPI.CommandResult = try await call(.settingsSetUsageLimits, HostAPI.UsageSetting(enabled: enabled))
    }

    // MARK: Requests

    struct Empty: Codable, Sendable {}
    private struct Request<P: Encodable>: Encodable { var id: String; var method: String; var params: P }

    /// `expecting`: how many bytes the response may be, for its timeout.
    func call<R: Decodable>(_ method: HostAPI.Method, _ params: any Encodable & Sendable, expecting: Int = 0, timeout requestTimeout: TimeInterval? = nil) async throws -> R {
        guard connected, let connection else { throw ClientError.disconnected }
        let id = UUID().uuidString
        let data = try encoder.encode(Request(id: id, method: method.rawValue, params: AnyHostEncodable(value: params)))
        let line = String(decoding: data, as: UTF8.self)
        let reply: Data = try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            connection.send(line)
            let timeout = max(requestTimeout ?? timeout, Double(data.count + expecting) / Self.slowestUpload)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                await self?.expire(id)
            }
        }
        if let failure = try decoder.decode(HostIncomingHeader.self, from: reply).error { throw failure }
        return try decoder.decode(HostResultEnvelope<R>.self, from: reply).result
    }
    private func expire(_ id: String) { pending.removeValue(forKey: id)?.resume(throwing: ClientError.timedOut) }

    private func incoming(_ line: String) {
        let data = Data(line.utf8)
        guard let header = try? decoder.decode(HostIncomingHeader.self, from: data) else { return }
        if let id = header.id { pending.removeValue(forKey: id)?.resume(returning: data); return }
        guard let event = header.event else { return }
        if terminalEvent(event, data) { return }
        if event == HostAPI.Event.sessionFeed.rawValue || event == HostAPI.Event.sessionFeedChanged.rawValue {
            if let snapshot = try? decoder.decode(HostEventEnvelope<HostAPI.SessionFeedSnapshot>.self, from: data).params {
                onSessionFeed?(snapshot)
            }
            return
        }
        if syncing { buffered.append(data); return }
        apply(data)
    }

    private func closed(_ ended: HostConnection) {
        guard connection === ended else { return }
        connected = false; syncing = false; connection = nil
        terminalsDisconnected()
        for continuation in pending.values { continuation.resume(throwing: ClientError.disconnected) }
        pending = [:]
        changed()
    }

    // MARK: Cache

    private struct Revisioned: Decodable { var revision: Int }

    /// Applies one event in revision order. A repeated or old one is ignored; a jump
    /// means events were lost, so the cache is fetched again.
    private func apply(_ data: Data) {
        guard let header = try? decoder.decode(HostIncomingHeader.self, from: data), let event = header.event,
              let next = try? decoder.decode(HostEventEnvelope<Revisioned>.self, from: data).params.revision else { return }
        guard next > revision else { return }
        guard next == revision + 1 else {
            syncing = true; buffered = [data]
            Task { [weak self] in try? await self?.refetch() }
            return
        }
        switch HostAPI.Event(rawValue: event) {
        case .workspaceChanged:
            guard let change = try? decoder.decode(HostEventEnvelope<HostAPI.WorkspaceChanged>.self, from: data).params else { return }
            workspace?.merge(change)
            if !change.sessions.isEmpty || !change.removedSessions.isEmpty {
                quickChats = workspace?.sessions.compactMap(\.quickChatState) ?? []
            }
        case .goalsChanged:
            guard let change = try? decoder.decode(HostEventEnvelope<HostAPI.GoalsChanged>.self, from: data).params else { return }
            for goal in change.changed {
                goals[goal.id] = goal
                if details[goal.id] != nil { details[goal.id]?.summary = goal }
            }
            for id in change.removed { goals[id] = nil }
            if change.usageLimitsCleared == true { usageLimits = nil }
            else if let v = change.usageLimits { usageLimits = v }
            if let changed = change.groups { groups = changed }
        case .discussionAppended:
            guard let appended = try? decoder.decode(HostEventEnvelope<HostAPI.DiscussionAppended>.self, from: data).params else { return }
            if var current = discussions[appended.goalID] {
                let ids = Set(current.entries.map(\.id))
                let fresh = appended.entries.filter { !ids.contains($0.id) }
                current.entries.insert(contentsOf: fresh.reversed(), at: 0); current.total += fresh.count
                discussions[appended.goalID] = current
            }
            workspace?.append(appended.entries, to: appended.goalID)
        case .discussionChanged:
            guard let change = try? decoder.decode(HostEventEnvelope<HostAPI.DiscussionChanged>.self, from: data).params else { break }
            workspace?.replace(change.entries, in: change.goalID)
            guard var current = discussions[change.goalID] else { break }
            for entry in change.entries { if let i = current.entries.firstIndex(where: { $0.id == entry.id }) { current.entries[i] = entry } }
            discussions[change.goalID] = current
        case .quickChatListChanged:
            // Remote Macs already receive these records through workspace.changed.
            guard workspace == nil, let list = try? decoder.decode(HostEventEnvelope<HostAPI.ManagerList>.self, from: data).params, supports(.quickChat) else { break }
            let oldID = quickChatThread?.sessionID
            let previous = quickChats.first { $0.sessionID == oldID }
            quickChats = list.conversations
            let target = quickChats.first { $0.sessionID == (pendingChatSelection ?? oldID) } ?? quickChats.first
            if let target, target.sessionID != oldID || target.clears != previous?.clears {
                quickChatThread = ManagerThread(sessionID: target.sessionID, clears: target.clears, entries: [], before: nil, total: target.total)
            } else if target == nil { quickChatThread = nil }
            if let target, target.sessionID != oldID || target.clears != previous?.clears || target.lastEntryID != previous?.lastEntryID || target.total != previous?.total {
                let load = quickChatLoad
                Task { [weak self] in await self?.refreshQuickChat(target.sessionID, load: load) }
            }
        case .managerListChanged:
            guard let list = try? decoder.decode(HostEventEnvelope<HostAPI.ManagerList>.self, from: data).params else { return }
            managers = list.conversations
            if let displayed = managers.first(where: { $0.sessionID == manager?.sessionID }) {
                manager = displayed
            } else {
                manager = managers.first
                managerThread = nil
                // Closing a secondary conversation doesn't replay the default's discussion.
                let load = managerLoad
                Task { [weak self] in await self?.reloadDefaultIfNeeded(load) }
            }
        case .managerChanged:
            guard let change = try? decoder.decode(HostEventEnvelope<HostAPI.ManagerChanged>.self, from: data).params else { return }
            if managers.count < 2 { managers = change.manager.map { [$0] } ?? [] }
            if managers.count < 2 || manager?.sessionID == change.manager?.sessionID { manager = change.manager }
        case .managerDiscussionCleared, .managerConversationCleared:
            guard let cleared = try? decoder.decode(HostEventEnvelope<HostAPI.ManagerDiscussionCleared>.self, from: data).params else { return }
            guard cleared.sessionID == manager?.sessionID else { break }
            managerThread = ManagerThread(sessionID: cleared.sessionID, clears: cleared.clears, entries: [], before: nil, total: 0)
        case .managerDiscussionAppended, .managerConversationAppended:
            guard let appended = try? decoder.decode(HostEventEnvelope<HostAPI.ManagerDiscussionAppended>.self, from: data).params else { return }
            guard appended.sessionID == manager?.sessionID else { break }
            if var current = managerThread, current.sessionID == appended.sessionID, current.clears == appended.clears {
                let ids = Set(current.entries.map(\.id))
                let fresh = appended.entries.filter { !ids.contains($0.id) }
                current.entries.insert(contentsOf: fresh.reversed(), at: 0); current.total += fresh.count
                managerThread = current
            } else {
                // Not the discussion the cache holds (the cleared event was missed): start from these.
                managerThread = ManagerThread(sessionID: appended.sessionID, clears: appended.clears, entries: appended.entries.reversed(), before: nil, total: appended.entries.count)
            }
        case .terminalOutput, .terminalEnded, .sessionFeed, .sessionFeedChanged, nil: break  // out-of-band events never get here
        }
        revision = next; updatedAt = Date()
        changed()
    }

    private func refreshQuickChat(_ id: String, load: Int) async {
        if quickChatLoad == load { try? await loadManager(conversationID: id, quick: true) }
    }

    private func reloadDefaultIfNeeded(_ load: Int) async {
        if managerLoad == load, managerThread == nil, manager != nil { try? await loadManager() }
    }

    /// Fetches the goal list and recent watched goals, replaces the cache, then applies
    /// the events that arrived meanwhile and are newer than the list.
    private func refetch() async throws {
        syncing = true; fetches += 1
        do {
            if protocolVersion >= 2 {
                let fetched: HostAPI.Workspace = try await call(.workspaceGet, Empty())
                workspace = fetched
                quickChats = fetched.sessions.compactMap(\.quickChatState)
                let ids = Set(fetched.goals.map(\.id))
                for goalID in Array(discussions.keys) where !ids.contains(goalID) { discussions[goalID] = nil }
                for goalID in watched.suffix(Self.refetchedDiscussions) where ids.contains(goalID) { try? await refresh(goalID) }
                revision = fetched.revision; updatedAt = Date()
            } else {
                let list: HostAPI.GoalsList = try await call(.goalsList, Empty())
                goals = Dictionary(uniqueKeysWithValues: list.goals.map { ($0.id, $0) })
                groups = list.groups
                usageLimits = list.usageLimits
                for goalID in watched.suffix(Self.refetchedDiscussions) where goals[goalID] != nil || details[goalID] != nil {
                    try? await refresh(goalID)
                }
                revision = list.revision; updatedAt = Date()
                // The phone's Scheduled and Manager tabs; the Mac's remote host doesn't show them.
                try? await loadScheduledGoals()
                try? await loadManager(conversationID: manager?.sessionID)
                try? await loadManager(conversationID: quickChatThread?.sessionID, quick: true)
            }
        } catch { syncing = false; buffered = []; throw error }
        syncing = false
        let waiting = buffered; buffered = []
        for data in waiting { if !syncing { apply(data) } else { buffered.append(data) } }
        changed()
        if !syncing { await flush() }
    }

    /// The newest page replaces the top of the cached discussion. Older loaded pages
    /// stay when the page reaches them; otherwise the cache restarts from this page.
    private func mergeNewest(_ goalID: String, _ page: HostAPI.Discussion) {
        guard let current = discussions[goalID], let oldest = page.entries.last,
              let overlap = current.entries.firstIndex(where: { $0.id == oldest.id }) else {
            discussions[goalID] = Discussion(entries: page.entries, before: page.before, total: page.total)
            return
        }
        discussions[goalID] = Discussion(entries: page.entries + current.entries[(overlap + 1)...], before: current.before, total: page.total)
    }
}
