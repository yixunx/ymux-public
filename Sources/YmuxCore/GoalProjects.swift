import Foundation

@MainActor extension Coordinator {
    public func goalProjectIDs(_ goal: Goal) -> [String] { view.goalProjectIDs(goal) }
    func validatedGoalProjects(_ ids: [String]) throws -> [String] {
        guard ids.count <= 20, Set(ids).count == ids.count,
              ids.allSatisfy({ id in projects.contains { $0.id == id } }) else {
            throw YmuxError.message("Choose up to 20 distinct catalog projects, with the primary first; leave empty for automatic routing")
        }
        return ids
    }
    public func setGoalProjects(_ id: String, projectIDs: [String], expectedRevision: Int) throws {
        guard let i = state.goals?.firstIndex(where: { $0.id == id }), state.goals?[i].revision == expectedRevision else {
            throw YmuxError.message("Goal changed; reopen Projects and review its current associations")
        }
        let ids = try validatedGoalProjects(projectIDs), before = state
        guard state.goals?[i].projectIDs != ids else { return }
        var updated = state.goals![i]
        updated.projectIDs = ids; updated.revision += 1; updated.updatedAt = Date()
        let stagedLedgerMove = try stageLedgerMove(for: &updated)
        unarchiveProjects(ids, keeping: state.goals?[i].projectIDs ?? [])
        state.goals?[i] = updated
        recordGoalProjectChange(id)
        if stagedLedgerMove != nil { resetLedgerExportState(for: id) }
        do { try persist("goal.projects_changed") } catch {
            state = before
            if let stagedLedgerMove { rollbackLedgerMove(stagedLedgerMove) }
            throw error
        }
        if let stagedLedgerMove { commitLedgerMove(stagedLedgerMove) }
        goalProjectsDidChange(id)
    }
    func goalExecutionProjectID(_ goal: Goal) -> String? { view.goalExecutionProjectID(goal) }
    func ownerMatchesGoalProject(_ owner: Session, _ goal: Goal) -> Bool { view.ownerMatchesGoalProject(owner, goal) }
    func ownerIsBeingReplaced(_ owner: Session, _ goal: Goal) -> Bool { view.ownerIsBeingReplaced(owner, goal) }
    func validateGoalSessionProject(_ session: Session) throws {
        guard let id = session.coordinatorGoalID, let goal = state.goals?.first(where: { $0.id == id }) else { return }
        guard goal.managerID == session.id, goal.coordinatorGeneration == session.coordinatorGeneration,
              ownerMatchesGoalProject(session, goal) else {
            throw YmuxError.message(ownerIsBeingReplaced(session, goal) ? "This lead is being replaced with a new conversation. Continue in the goal's discussion after the new lead starts." : "The goal's primary project changed. Continue in its discussion after the owner is replaced.")
        }
    }
    func recordGoalProjectChange(_ id: String) {
        guard let i = state.goals?.firstIndex(where: { $0.id == id }), let goal = state.goals?[i] else { return }
        let ids = goalProjectIDs(goal)
        let message = ids.isEmpty ? "Project assignment cleared; the owner will choose a project before starting work." : "Goal projects: " + ids.map(goalProjectName).joined(separator: ", ") + " (primary first)."
        var updated = goal
        initializeLedger(&updated)
        updated.ledgerEntries?.append(GoalLedgerEntry(author: "ymux", authorID: "ymux", kind: "status", body: message))
        state.goals?[i] = updated
        if goalWorkState(goal) == .agent { queueGoalReview(id, reason: "Project associations changed; read the discussion before continuing") }
    }
    func goalProjectsDidChange(_ id: String) {
        guard let goal = state.goals?.first(where: { $0.id == id }) else { return }
        tellClients(.goalProjectsChanged(id))
        if let old = state.sessions.first(where: { $0.id == goal.managerID }), !ownerMatchesGoalProject(old, goal) {
            finishInboxWait(old.id, reason: "Primary project changed. End this turn; ymux will replace the owner in the new project and retain the goal discussion.")
        }
        scheduleGoalWork(id)
    }
    public func notesProjectPath(for session: Session) -> String { view.notesProjectPath(for: session) }
    public func goalProjectName(_ id: String) -> String { view.goalProjectName(id) }
}

extension WorkspaceView {
    public func goalProjectIDs(_ goal: Goal) -> [String] { goal.projectIDs ?? [] }
    /// An explicit empty list is unassigned, independent of associated workers.
    /// Until routing chooses a primary project, use the configured manager home.
    func goalExecutionProjectID(_ goal: Goal) -> String? {
        if let primary = goalProjectIDs(goal).first { return primary }
        if !state.settings.metaProject.isEmpty { return state.settings.metaProject }
        if let home = topManager?.projectID { return home }
        return projects.first { $0.name == "0_meta" || $0.name == "meta" }?.id
    }
    /// Whether `owner` is still the goal's lead: it is in the primary project and no
    /// manager asked to replace it (#152).
    func ownerMatchesGoalProject(_ owner: Session, _ goal: Goal) -> Bool {
        guard let id = goalExecutionProjectID(goal), !ownerIsBeingReplaced(owner, goal) else { return false }
        return owner.projectID == id && owner.workspace == id
    }
    func ownerIsBeingReplaced(_ owner: Session, _ goal: Goal) -> Bool {
        goal.ownerReplacementGeneration != nil && goal.ownerReplacementGeneration == owner.coordinatorGeneration
    }
    /// The project (and Obsidian workspace) for an agent. A lead still in a former
    /// primary project waits to be replaced; its goal's current project opens (#143).
    public func notesProjectPath(for session: Session) -> String {
        guard let id = session.coordinatorGoalID, let goal = state.goals?.first(where: { $0.id == id }) else { return session.projectID }
        let ids = goalProjectIDs(goal)
        return ids.isEmpty || ids.contains(session.projectID) ? session.projectID : ids[0]
    }
    public func goalProjectName(_ id: String) -> String {
        projects.first(where: { $0.id == id })?.name ?? URL(fileURLWithPath: id).lastPathComponent
    }
}
