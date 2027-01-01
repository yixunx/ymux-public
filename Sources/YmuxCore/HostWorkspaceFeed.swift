import Foundation
import YmuxProtocol
#if canImport(Combine)
import Combine
#endif

/// Protocol 2's reads and events for `HostService`: the whole workspace for
/// `workspace.get`, and coalesced `workspace.changed` batches with the discussion events
/// for every goal, in a revision sequence of its own so version 1 subscribers (the phone)
/// never see gaps. Nothing observes the coordinator while no v2 client is subscribed.
@MainActor final class HostWorkspaceFeed {
    let model: Coordinator
    var batchInterval: TimeInterval = 0.1
    private(set) var revision = 0
    private var subscribers: [ObjectIdentifier: HostOutbox] = [:]
    var subscriberCount: Int { subscribers.count }
    private var observation: AnyCancellable?
    let feedLog = HostFeedLog()
    /// Clients that take changes of a feed, and of which agents; the others get every feed whole.
    private var feedReaders: [ObjectIdentifier: Set<String>] = [:]
    // What the last batch (or the baseline) sent.
    private var goals: [String: Goal] = [:]
    private var sessions: [String: HostAPI.WorkspaceSession] = [:]
    private var host: HostAPI.HostStatus?
    private var settings: HostAPI.WorkspaceSettings?
    private var goalOrder: [String] = []
    private var pinned: [String: String] = [:]
    private var projects: [HostAPI.WorkspaceProject] = []
    private var icons: [String: String] = [:]
    private var attention: [HostAPI.WorkspaceAttention] = []
    private var models: [HostAPI.Model] = []
    private var piCatalog: [HostAPI.Model] = []
    private var usageLimits: HostAPI.UsageLimits?
    private var agyCatalog: [HostAPI.Model] = []
    var includeAgy: () -> Bool = { true }
    private func allAgy() -> [HostAPI.Model] { includeAgy() ? (model.state.settings.modelCatalog ?? []).filter { $0.provider == .agy }.flatMap(\.choices).map(HostWorkspaceMapping.model) : [] }
    func enabledModels() -> [ModelChoice] {
        let pi = includePi(), agy = includeAgy()
        return model.availableModelChoices.filter { (agy || $0.provider != .agy) && (pi || $0.provider != .pi) }
    }
    var quickChatState: (Session) -> HostAPI.ManagerState? = { _ in nil }
    var includePi: () -> Bool = { true }
    private func allPi() -> [HostAPI.Model] { includePi() ? (model.state.settings.modelCatalog ?? []).filter { $0.provider == .pi }.flatMap(\.choices).map(HostWorkspaceMapping.model) : [] }
    private var ledgerMarks: [String: (count: Int, lastID: String?)] = [:]
    private var editedEntries: [String: Set<String>] = [:]
    private var batchScheduled = false
    private var lastBatch = Date.distantPast
    /// Main-actor time of each recent batch, in seconds.
    private(set) var batchDurations: [TimeInterval] = []
    /// Request IDs of answered requests, so a resent answer reports what it did.
    private var answered: [String: String] = [:]
    /// Answers on their way to an agent, by request ID, and those it didn't confirm: a repeat must not send them again.
    private var answering: [String: (attentionID: String, task: Task<Void, Error>)] = [:]
    private var unconfirmed: [String] = []

    init(model: Coordinator) { self.model = model }

    func workspace() -> HostAPI.Workspace {
        HostAPI.Workspace(revision: revision, host: HostWorkspaceMapping.hostStatus(model), settings: HostWorkspaceMapping.settings(model),
                          goals: (model.state.goals ?? []).map(HostWorkspaceMapping.goal), sessions: HostWorkspaceMapping.sessions(model, quickChatState: quickChatState),
                          goalOrder: SidebarOrder.localIDs(model.state.goalOrder ?? []), pinnedSessions: model.state.goalPinnedSessionIDs ?? [:], projects: HostWorkspaceMapping.projects(model),
                          projectIcons: model.state.projectIcons ?? [:], attention: model.attention.map(HostWorkspaceMapping.attention),
                          models: enabledModels().map(HostWorkspaceMapping.model), piCatalog: allPi(), agyCatalog: allAgy(), usageLimits: model.usageLimits)
    }

    // MARK: Commands

    func answer(_ p: HostAPI.AttentionAnswer) async throws -> HostAPI.CommandResult {
        guard UUID(uuidString: p.requestID) != nil else { throw HostAPI.Failure(.badRequest, "requestID must be a UUID") }
        if let done = answered[p.requestID] {
            guard done == p.attentionID else { throw HostAPI.Failure(.requestConflict, "requestID \(p.requestID) already answered another request") }
            return HostAPI.CommandResult(outcome: "answered", duplicate: true)
        }
        if let earlier = answering[p.requestID] {
            guard earlier.attentionID == p.attentionID else { throw HostAPI.Failure(.requestConflict, "requestID \(p.requestID) already answers another request") }
            try await earlier.task.value
            return HostAPI.CommandResult(outcome: "answered", duplicate: true)
        }
        guard let request = model.attention.first(where: { $0.id == p.attentionID }) else { return HostAPI.CommandResult(outcome: "gone", duplicate: false) }
        guard let response = p.response.any as? Object else { throw HostAPI.Failure(.badRequest, "response must be a JSON object") }
        let model = self.model, task = Task { @MainActor in try await model.answer(request, response: response) }
        answering[p.requestID] = (p.attentionID, task)
        do { try await task.value }
        catch {
            if error is SessionPromptUnconfirmed {
                unconfirmed.append(p.requestID)
                if unconfirmed.count > 200 { answering[unconfirmed.removeFirst()] = nil }
            } else { answering[p.requestID] = nil }
            throw error
        }
        answering[p.requestID] = nil
        answered[p.requestID] = p.attentionID
        if answered.count > 500 { answered.removeAll() }
        return HostAPI.CommandResult(outcome: "answered", duplicate: false)
    }
    // `goal.setStatus` is `HostService.setStatus`: protocol 1 has it too (feature `goal.setStatus`).
    func setStarred(_ p: HostAPI.GoalStar) throws -> HostAPI.CommandResult {
        guard let goal = model.state.goals?.first(where: { $0.id == p.goalID }) else { throw HostAPI.Failure(.notFound, "No goal \(p.goalID)") }
        let duplicate = (goal.starred == true) == p.starred
        if !duplicate { model.setGoalStarred(p.goalID, p.starred) }
        return HostAPI.CommandResult(outcome: "updated", duplicate: duplicate, goalID: p.goalID)
    }

    // MARK: Subscriptions

    func subscribe(_ outbox: HostOutbox) {
        let key = ObjectIdentifier(outbox)
        guard subscribers[key] == nil else { return }
        if subscribers.isEmpty { startObserving() }
        subscribers[key] = outbox
    }
    func unsubscribe(_ outbox: HostOutbox) {
        feedReaders[ObjectIdentifier(outbox)] = nil
        guard subscribers.removeValue(forKey: ObjectIdentifier(outbox)) != nil, subscribers.isEmpty else { return }
        observation = nil; goals = [:]; sessions = [:]; ledgerMarks = [:]; editedEntries = [:]
    }
    /// The coordinator's hook for in-place discussion edits, while a v2 client listens.
    var observing: Bool { observation != nil }
    func entryChanged(goalID: String, entryID: String) { editedEntries[goalID, default: []].insert(entryID) }

    private func startObserving() {
        record(current())
        observation = model.objectWillChange.sink { [weak self] _ in self?.changed() }
        followFeeds()
    }
    /// Keeps `feedLog` current from the first client that reads a feed on.
    func followFeeds() {
        guard model.liveOutput.onFeedChange == nil else { return }
        // A call can end without any change to a row. Reuse the feed subscription
        // with an empty change at the same revision, outside HostFeedLog.
        model.liveOutput.onMeterChange = { [weak self] id, sample in
            guard let self else { return }
            let revision = self.model.liveOutput.feedState(for: id).revision
            var change = HostAPI.SessionFeedSnapshot(sessionID: id, revision: revision, items: [])
            change.base = revision
            change.meter = sample
            for (key, outbox) in self.subscribers where self.feedReaders[key]?.contains(id) == true {
                outbox.enqueue(HostEventMessage(event: HostAPI.Event.sessionFeedChanged.rawValue, params: change))
            }
        }
        model.liveOutput.onFeedChange = { [weak self] sessionID, state in
            guard let self else { return }
            let change = self.feedLog.note(sessionID, state)
            for (key, outbox) in self.subscribers {
                guard let asked = self.feedReaders[key] else {
                    outbox.enqueue(HostEventMessage(event: HostAPI.Event.sessionFeed.rawValue, params: HostAPI.SessionFeedSnapshot(
                        sessionID: sessionID, revision: state.revision, items: state.items, steps: state.steps.isEmpty ? nil : state.steps, activeStatus: state.activeStatus)))
                    continue
                }
                if asked.contains(sessionID) { outbox.enqueue(HostEventMessage(event: HostAPI.Event.sessionFeedChanged.rawValue, params: change)) }
            }
        }
    }
    func readsChanges(_ outbox: HostOutbox, of sessionID: String) { feedReaders[ObjectIdentifier(outbox), default: []].insert(sessionID) }

    private struct Current {
        var goals: [Goal]; var sessions: [HostAPI.WorkspaceSession]; var host: HostAPI.HostStatus; var settings: HostAPI.WorkspaceSettings
        var goalOrder: [String]; var pinned: [String: String]; var projects: [HostAPI.WorkspaceProject]; var icons: [String: String]
        var attention: [HostAPI.WorkspaceAttention]; var models: [HostAPI.Model]; var piCatalog: [HostAPI.Model]; var agyCatalog: [HostAPI.Model]; var usageLimits: HostAPI.UsageLimits?
    }
    private func current() -> Current {
        Current(goals: model.state.goals ?? [], sessions: HostWorkspaceMapping.sessions(model, quickChatState: quickChatState), host: HostWorkspaceMapping.hostStatus(model),
                settings: HostWorkspaceMapping.settings(model), goalOrder: SidebarOrder.localIDs(model.state.goalOrder ?? []), pinned: model.state.goalPinnedSessionIDs ?? [:],
                projects: HostWorkspaceMapping.projects(model), icons: model.state.projectIcons ?? [:], attention: model.attention.map(HostWorkspaceMapping.attention),
                models: enabledModels().map(HostWorkspaceMapping.model), piCatalog: allPi(), agyCatalog: allAgy(), usageLimits: model.usageLimits)
    }
    private func record(_ c: Current) {
        goals = Dictionary(c.goals.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        sessions = Dictionary(c.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        host = c.host; settings = c.settings; goalOrder = c.goalOrder; pinned = c.pinned; projects = c.projects; icons = c.icons; attention = c.attention; models = c.models; piCatalog = c.piCatalog; agyCatalog = c.agyCatalog; usageLimits = c.usageLimits
        ledgerMarks = Dictionary(c.goals.map { ($0.id, ($0.ledgerEntries?.count ?? 0, $0.ledgerEntries?.last?.id)) }, uniquingKeysWith: { a, _ in a })
    }

    private func changed() {
        guard !batchScheduled else { return }
        batchScheduled = true
        let wait = max(0, lastBatch.addingTimeInterval(batchInterval).timeIntervalSinceNow)
        Task { @MainActor [weak self] in
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            self?.batch()
        }
    }

    /// Sends what changed since the last batch: one `workspace.changed`, then each goal's
    /// new and edited discussion entries.
    func batch() {
        batchScheduled = false
        guard !subscribers.isEmpty else { return }
        let start = ProcessInfo.processInfo.systemUptime
        lastBatch = Date()
        let now = current()
        var change = HostAPI.WorkspaceChanged(revision: 0)
        let liveGoals = Set(now.goals.map(\.id))
        // A goal's summary for the client changes with its stored fields; comparing the
        // stored value (not its DTO) keeps an unchanged goal's cost to an equality check.
        change.goals = now.goals.filter { goals[$0.id] != $0 }.map(HostWorkspaceMapping.goal)
        change.removedGoals = goals.keys.filter { !liveGoals.contains($0) }.sorted()
        let liveSessions = Set(now.sessions.map(\.id))
        change.sessions = now.sessions.filter { sessions[$0.id] != $0 }
        change.removedSessions = sessions.keys.filter { !liveSessions.contains($0) }.sorted()
        if now.host != host { change.host = now.host }
        if now.settings != settings { change.settings = now.settings }
        if now.goalOrder != goalOrder { change.goalOrder = now.goalOrder }
        if now.pinned != pinned { change.pinnedSessions = now.pinned }
        if now.projects != projects { change.projects = now.projects }
        if now.icons != icons { change.projectIcons = now.icons }
        if now.attention != attention { change.attention = now.attention }
        if now.models != models { change.models = now.models }
        if now.piCatalog != piCatalog { change.piCatalog = now.piCatalog }
        if now.usageLimits != usageLimits {
            change.usageLimits = now.usageLimits
            if now.usageLimits == nil { change.usageLimitsCleared = true }
        }
        if now.agyCatalog != agyCatalog { change.agyCatalog = now.agyCatalog }

        var appended: [(String, [HostAPI.Entry])] = []
        for goal in now.goals {
            let entries = goal.ledgerEntries ?? []
            let mark = ledgerMarks[goal.id] ?? (0, nil)
            guard entries.count > mark.count else { continue }
            let from = mark.count > 0 && entries[mark.count - 1].id == mark.lastID ? mark.count : max(0, entries.count - HostService.discussionPageLimit)
            appended.append((goal.id, entries[from...].suffix(HostService.discussionPageLimit).map(HostService.wireEntry)))
        }
        let edited = editedEntries; editedEntries = [:]
        record(now)

        if !change.isEmpty {
            revision += 1; change.revision = revision
            send(HostEventMessage(event: HostAPI.Event.workspaceChanged.rawValue, params: change))
        }
        for (goalID, entries) in appended {
            revision += 1
            send(HostEventMessage(event: HostAPI.Event.discussionAppended.rawValue, params: HostAPI.DiscussionAppended(revision: revision, goalID: goalID, entries: entries)))
        }
        for (goalID, ids) in edited.sorted(by: { $0.key < $1.key }) {
            guard let goal = now.goals.first(where: { $0.id == goalID }) else { continue }
            let appendedIDs = Set(appended.first { $0.0 == goalID }?.1.map(\.id) ?? [])
            let entries = (goal.ledgerEntries ?? []).filter { ids.contains($0.id) && !appendedIDs.contains($0.id) }.map(HostService.wireEntry)
            guard !entries.isEmpty else { continue }
            revision += 1
            send(HostEventMessage(event: HostAPI.Event.discussionChanged.rawValue, params: HostAPI.DiscussionChanged(revision: revision, goalID: goalID, entries: entries)))
        }
        batchDurations.append(ProcessInfo.processInfo.systemUptime - start)
        if batchDurations.count > 1000 { batchDurations.removeFirst(500) }
    }

    private func send<Message: Encodable & Sendable>(_ message: Message) {
        for outbox in subscribers.values { outbox.enqueue(message) }
    }
    func flush() async { for outbox in subscribers.values { await outbox.drain() } }
}
