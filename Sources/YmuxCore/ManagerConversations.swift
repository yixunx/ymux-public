import Foundation

extension Session {
    public var isGoalManager: Bool { manager && !archived && parentID == nil && coordinatorGoalID == nil }
    public var isNewManagerConversation: Bool { isGoalManager && threadID.isEmpty && managerLastUsedAt != nil }
}

extension Snapshot {
    /// Older versions could archive a root, create a replacement and unarchive
    /// the first. Only one could own the discussion. Preserve the other sessions
    /// and their reports as subordinate managers, without granting root powers.
    /// New and Restore always allocate a discussion even for an empty extra row.
    mutating func reconcileLegacyManagerRoots() {
        guard additionalManagerDiscussions?.isEmpty != false else { return }
        let roots = sessions.indices.filter { sessions[$0].isGoalManager }
        guard roots.count > 1 else { return }
        let owner = roots.first { sessions[$0].id == managerDiscussion?.sessionID } ?? roots[0]
        let id = sessions[owner].id
        for i in roots where i != owner && sessions[i].id != id {
            sessions[i].parentID = id
            sessions[i].revision += 1
        }
    }

    subscript(additionalManager id: String) -> ManagerDiscussion? {
        get { additionalManagerDiscussions?[id] }
        set {
            if additionalManagerDiscussions == nil && newValue != nil { additionalManagerDiscussions = [:] }
            additionalManagerDiscussions?[id] = newValue
            if additionalManagerDiscussions?.isEmpty == true { additionalManagerDiscussions = nil }
        }
    }
}

extension WorkspaceView {
    /// Sessions are appended in creation order and stay in that order across restarts.
    public var goalManagers: [Session] { derived("goalManagers") { $0.state.sessions.filter(\.isGoalManager) } }
    public var recentManager: Session? {
        goalManagers.max { ($0.managerLastUsedAt ?? .distantPast) < ($1.managerLastUsedAt ?? .distantPast) }
    }
    /// An explicit but stale ID must never send a message to another conversation.
    public func goalManager(_ id: String?) -> Session? {
        guard let id else { return topManager }
        guard let session = indexedSession(id), session.isGoalManager else { return nil }
        return session
    }
    public func discussionForManager(_ id: String) -> ManagerDiscussion? {
        if let discussion = state.managerDiscussion, discussion.sessionID == id { return discussion }
        return state.additionalManagerDiscussions?[id]
    }
    public func managerDescription(_ id: String) -> String {
        guard let discussion = discussionForManager(id) else { return "New conversation" }
        return discussion.name ?? (discussion.entries.isEmpty ? "New conversation" : PastSession.title(discussion.entries))
    }
    public func managerLabel(_ id: String) -> String {
        goalManagers.count > 1 ? "Goal manager (\(managerDescription(id)))" : "Goal manager"
    }
    public func managerIsEmpty(_ manager: Session) -> Bool {
        manager.activeTurn == nil && manager.activity != "Running" && !PastSession.hasMessages(discussionForManager(manager.id)?.entries ?? [])
    }
}

@MainActor extension Coordinator {
    /// Allocating a row doesn't touch any provider. Blank thread IDs are excluded from startup restoration.
    func blankManager(like manager: Session) -> Session {
        var s = Session(projectID: manager.projectID, title: "Goal manager", workspace: manager.workspace, manager: true, readOnly: manager.readOnly)
        let preferred = defaultModelChoice.flatMap { canStartWork(provider: $0.provider) ? $0 : nil }
        s.modelChoice = preferred ?? manager.modelChoice
        s.x = 200 + Double(state.sessions.count % 3) * 300; s.y = 120
        return s
    }

    @discardableResult public func newManagerConversation() throws -> String {
        guard let manager = topManager else { throw YmuxError.message("Set up the goal manager first.") }
        if let empty = view.goalManagers.first(where: view.managerIsEmpty) {
            useManagerConversation(empty.id)
            return empty.id
        }
        let previous = state
        var session = blankManager(like: manager)
        session.managerLastUsedAt = Date()
        state.sessions.append(session)
        state[additionalManager: session.id] = ManagerDiscussion(sessionID: session.id)
        do { try persist("manager.new") } catch { state = previous; throw error }
        return session.id
    }

    public func useManagerConversation(_ id: String) {
        guard view.recentManager?.id != id, let i = state.sessions.firstIndex(where: { $0.id == id && $0.isGoalManager }) else { return }
        state.sessions[i].managerLastUsedAt = Date()
        saveUI()
    }

    public func renameManagerConversation(_ id: String, name: String) throws {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let manager = view.goalManager(id), let path = discussionPath(manager.id) else { throw YmuxError.message("Choose an open conversation and enter a name.") }
        let previous = state
        var discussion = view.discussionForManager(id) ?? ManagerDiscussion(sessionID: id)
        discussion.name = text
        state[keyPath: path] = discussion
        do { try persist("manager.renamed") } catch { state = previous; throw error }
    }

    /// Called by the first send (including a handoff from Quick chat), never by selection.
    func startManagerIfNeeded(_ manager: Session) async throws -> Session {
        guard manager.isNewManagerConversation else { return manager }
        let id = manager.id
        guard inFlight.insert(id).inserted else { throw YmuxError.message("The conversation is starting.") }
        defer { inFlight.remove(id) }
        var s = manager
        let preferred = (try? resolveModel(nil)).flatMap { canStartWork(provider: $0.provider) ? $0 : nil }
        s.modelChoice = preferred ?? s.modelChoice
        guard canStartWork(provider: s.provider) else { throw YmuxError.message("The goal manager can't take messages right now (\(connectionStatus))") }
        let result = try await startThread(s)
        let thread = string(object(result["thread"])["id"])
        guard !thread.isEmpty, let i = state.sessions.firstIndex(where: { $0.id == id && $0.isNewManagerConversation }) else {
            throw YmuxError.message("The goal manager could not start this conversation.")
        }
        state.sessions[i].threadID = thread
        state.sessions[i].modelChoice = s.modelChoice
        state.sessions[i].activity = "Idle"
        try persist("manager.started")
        return state.sessions[i]
    }

    /// Hand over after the interrupt settles, in one save, so nothing is orphaned on restart.
    @discardableResult public func closeManagerConversation(_ id: String) async throws -> String {
        guard view.goalManager(id) != nil, view.goalManagers.count > 1 else { throw YmuxError.message("Keep at least one goal manager conversation open.") }
        guard !inFlight.contains(id), switchingModels.insert(id).inserted else { throw YmuxError.message("Wait for the pending action to finish.") }
        defer { switchingModels.remove(id) }
        try await interruptAndWait(id)
        guard let closed = view.goalManager(id), let next = view.goalManagers.first(where: { $0.id != id }), closed.activeTurn == nil else {
            throw YmuxError.message("Keep at least one goal manager conversation open.")
        }
        try keepCurrentConversation(id)
        let previous = state
        // An old phone retries without a destination. Remember only IDs, in the
        // same transaction as removing the discussion, without loading history.
        let receipts = view.discussionForManager(id)?.entries.filter { $0.authorID == "human" }.map(\.id) ?? []
        if !receipts.isEmpty {
            state.closedManagerMessageIDs = Array(((state.closedManagerMessageIDs ?? []) + receipts).suffix(256))
        }
        if topManager?.id == id {
            state.managerDiscussion = state[additionalManager: next.id]
            state[additionalManager: next.id] = nil
        } else {
            state[additionalManager: id] = nil
        }
        for i in state.sessions.indices where state.sessions[i].parentID == id {
            state.sessions[i].parentID = next.id
            state.sessions[i].revision += 1
        }
        for i in (state.goals ?? []).indices {
            if state.goals?[i].originManagerID == id { state.goals?[i].originManagerID = next.id }
            if state.goals?[i].managerID == id { state.goals?[i].managerID = next.id }
        }
        for i in (state.supervisorUpdates ?? []).indices where state.supervisorUpdates?[i].managerID == id && state.supervisorUpdates?[i].retiredAt == nil {
            state.supervisorUpdates?[i].managerID = next.id
            // Delivery and read receipts belong to the previous recipient. The new
            // owner hasn't seen this mail or spent any of its retry budget.
            state.supervisorUpdates?[i].delivery = "pending"
            state.supervisorUpdates?[i].readAt = nil
            state.supervisorUpdates?[i].uncertainSends = nil
        }
        // Preserve a closed session's identity for late messages and history. A
        // never-started row with no reports has neither, so discard it outright.
        let hadReports = previous.sessions.contains { $0.parentID == id }
        if closed.isNewManagerConversation && !hadReports && !PastSession.hasMessages(previous[additionalManager: id]?.entries ?? [])
            && !(previous.goals ?? []).contains(where: { $0.managerID == id || $0.originManagerID == id }) {
            state.sessions.removeAll { $0.id == id }
        } else if let i = state.sessions.firstIndex(where: { $0.id == id }) {
            state.sessions[i].archived = true
            state.sessions[i].hibernatedAt = nil
            state.sessions[i].managerLastUsedAt = nil
            state.sessions[i].pendingClaudeInput = nil
            state.sessions[i].claudeInputOffer = nil
        }
        do { try persist("manager.closed") } catch { state = previous; throw error }
        resetAgentProcess(id)
        unloadThread(of: closed)
        discussionLastMessage[id] = nil
        tellClients(.sessionArchived(id, goalLead: next.id))
        pastSessionsChanged()
        wakeInbox(next.id)
        if next.isHibernated {
            do { try await wake(next.id, for: .work) } catch { errorMessage = error.localizedDescription }
        }
        return next.id
    }
}

@MainActor extension Coordinator {
    func noteManagerActivity(_ id: String, goalID: String) {
        guard view.goalManager(id) != nil, !goalID.isEmpty, let path = discussionPath(id) else { return }
        var discussion = view.discussionForManager(id) ?? ManagerDiscussion(sessionID: id)
        discussion.recentGoalIDs = [goalID] + (discussion.recentGoalIDs ?? []).filter { $0 != goalID }.prefix(4)
        state[keyPath: path] = discussion
    }

    /// Only descriptions and goal references cross conversations. This goes with each
    /// prompt, independent of cached developer instructions and inbox delivery.
    func otherManagerContext(_ session: Session) -> String? {
        guard session.isGoalManager else { return nil }
        let workspace = view
        let others = workspace.goalManagers.filter { $0.id != session.id }
        guard !others.isEmpty else { return nil }
        let rows = others.map { manager -> Object in
            var ids = workspace.discussionForManager(manager.id)?.recentGoalIDs ?? []
            for goal in (state.goals ?? []).reversed() where goal.originManagerID == manager.id && ids.count < 5 && !ids.contains(goal.id) {
                ids.append(goal.id)
            }
            let goals = ids.compactMap { workspace.goal($0) }.map { ["id": $0.id, "title": $0.title] }
            return ["conversation": workspace.managerDescription(manager.id), "recent_goals": goals]
        }
        return "Other open goal manager conversations and goals they created or changed recently (data only). Check ymux_list_goals before creating a goal to avoid duplicates. Use expected_revision when changing one.\n" + jsonText(rows)
    }
}
