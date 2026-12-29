import Foundation

public struct GoalActionSource: Identifiable, Equatable {
    public let goal: Goal
    public let action: String
    public var id: String { goal.id + ":" + action }
    public init(goal: Goal, action: String) { self.goal = goal; self.action = action }
}

/// Snapshot index is invalidated on every state mutation. UI reads reuse it;
/// attention is intentionally evaluated live rather than cached in this index.
final class GoalHierarchyIndex {
    /// The part made of goals and their order alone, which a change to sessions keeps (`StateCaches`).
    final class Tree {
        let byID: [String: Goal]
        let ordered: [Goal]
        let children: [String: [Goal]]
        init(goals: [Goal], goalOrder: [String]?) {
            byID = Dictionary(goals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let ids = Set(goals.map(\.id)), saved = (goalOrder ?? []).filter { ids.contains($0) }
            let savedIDs = Set(saved), order = saved + goals.map(\.id).filter { !savedIDs.contains($0) }
            let rank = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
            let open = goals.filter { $0.status != "done" }.sorted { (rank[$0.id] ?? 0) < (rank[$1.id] ?? 0) }
            let done = goals.filter { $0.status == "done" }.sorted {
                let a = $0.completedAt ?? $0.updatedAt, b = $1.completedAt ?? $1.updatedAt
                return a == b ? $0.id < $1.id : a > b
            }
            ordered = open + done
            var childMap: [String: [Goal]] = [:]
            for goal in ordered { if let parent = goal.parentGoalID { childMap[parent, default: []].append(goal) } }
            children = childMap
        }
    }
    let tree: Tree
    var byID: [String: Goal] { tree.byID }
    var ordered: [Goal] { tree.ordered }
    var children: [String: [Goal]] { tree.children }
    let workers: [String: [Session]]
    let coordinators: [String: [Session]]
    init(goals: [Goal], goalOrder: [String]?, sessions: [Session], tree: Tree? = nil) {
        self.tree = tree ?? Tree(goals: goals, goalOrder: goalOrder)
        var workerMap: [String: [Session]] = [:], coordinatorMap: [String: [Session]] = [:]
        for session in sessions {
            if let goal = session.goalID { workerMap[goal, default: []].append(session) }
            if let goal = session.coordinatorGoalID { coordinatorMap[goal, default: []].append(session) }
        }
        workers = workerMap; coordinators = coordinatorMap
    }
}

@MainActor extension Coordinator {
    var goalHierarchyIndex: GoalHierarchyIndex { stateCaches.goalHierarchy(goals: state.goals ?? [], goalOrder: state.goalOrder, sessions: state.sessions) }
    public func goalAncestors(_ id: String) -> [Goal]? { view.goalAncestors(id) }
    public func goalChildren(_ id: String) -> [Goal] { view.goalChildren(id) }
    public func goalDescendants(_ id: String) -> [Goal] { view.goalDescendants(id) }
    public func goalFamily(_ goal: Goal) -> [Goal] { view.goalFamily(goal) }
    public func goalRootID(_ id: String) -> String { view.goalRootID(id) }
    public var goalRoots: [Goal] { view.goalRoots }
    public func goalIsEffectivelyActive(_ goal: Goal) -> Bool { view.goalIsEffectivelyActive(goal) }
    public func goalViewStatus(_ goal: Goal) -> String { view.goalViewStatus(goal) }
    public func goalPauseReason(_ goal: Goal) -> String? { view.goalPauseReason(goal) }
    public func goalActionSources(_ goal: Goal) -> [GoalActionSource] { view.goalActionSources(goal) }
    public func goalInputSessions(_ goal: Goal) -> [Session] { view.goalInputSessions(goal) }
    public var unfiledInputSessions: [Session] { view.unfiledInputSessions }
    public func agentCanCompleteGoal(_ goal: Goal) -> Bool { view.agentCanCompleteGoal(goal) }
    public func goalRunsInBackground(_ goal: Goal) -> Bool { view.goalRunsInBackground(goal) }
    func validateGoalCompletion(_ id: String) throws {
        let unfinished = goalDescendants(id).filter { $0.status != "done" }
        guard unfinished.isEmpty else { throw YmuxError.message("Finish or explicitly move unfinished subgoals before completing this goal: " + unfinished.prefix(3).map(\.title).joined(separator: ", ")) }
    }
    func validateGoalParent(_ id: String, parentID: String?) throws {
        guard let parentID else { return }
        guard parentID != id, let parent = state.goals?.first(where: { $0.id == parentID }),
              let ancestors = goalAncestors(parentID), !ancestors.contains(where: { $0.id == id }) else { throw YmuxError.message("Choose an existing parent goal without a cycle") }
        if state.goals?.first(where: { $0.id == id })?.status != "done", parent.status == "done" || ancestors.contains(where: { $0.status == "done" }) {
            throw YmuxError.message("Reopen the parent before adding unfinished subgoals")
        }
    }
    func creationParent(managerID: String, args: Object) throws -> (String?, String) {
        guard let manager = state.sessions.first(where: { $0.id == managerID }) else { throw YmuxError.message("Unknown manager") }
        if let value = args["parent_goal_id"], !(value is String) { throw YmuxError.message("parent_goal_id must be a goal ID string") }
        let requested = args["parent_goal_id"] as? String
        if let requested, !requested.isEmpty, let owned = state.goals?.first(where: { $0.id == requested && $0.managerID == managerID }) {
            guard goalIsEffectivelyActive(owned) else { throw YmuxError.message("Choose an active parent goal") }
            return (requested, "explicit")
        }
        if let assigned = manager.goalID {
            guard let parent = state.goals?.first(where: { $0.id == assigned }), parent.managerID == manager.parentID,
                  goalIsEffectivelyActive(parent), requested == nil || requested == assigned else { throw YmuxError.message("Create subgoals under a goal you own or your explicit active assignment") }
            return (assigned, "assigned_goal")
        }
        guard requested == nil || requested == "" else { throw YmuxError.message("Choose a parent goal you own or were explicitly assigned") }
        return (nil, "explicit")
    }
    public func setGoalParent(_ id: String, parentID: String?, expectedRevision: Int, caller: String = "human") throws {
        guard let i = state.goals?.firstIndex(where: { $0.id == id }), let goal = state.goals?[i], goal.revision == expectedRevision else { throw YmuxError.message("Goal changed; reopen Organize and use its current relationship") }
        let parentID = parentID.flatMap { $0.isEmpty ? nil : $0 }
        if caller != "human" {
            _ = try ownedGoal(id, managerID: caller)
            guard state.sessions.first(where: { $0.id == caller })?.coordinatorGoalID == nil else { throw YmuxError.message("A dedicated coordinator cannot reorganize goal ownership") }
            let assignment = try creationParent(managerID: caller, args: ["parent_goal_id": parentID ?? ""])
            guard assignment.0 == parentID else { throw YmuxError.message("Keep this subgoal under your explicit assignment") }
        }
        try validateGoalParent(id, parentID: parentID)
        let before = state
        // Reorganization cannot turn a human-reviewed root into an agent-closable task.
        state.goals?[i].requiresHumanCompletion = goal.requiresHumanCompletion == true || goal.parentGoalID == nil || parentID == nil
        state.goals?[i].parentGoalID = parentID; state.goals?[i].parentLinkSource = caller == "human" ? "human" : "explicit"
        state.goals?[i].revision += 1; state.goals?[i].updatedAt = Date()
        if let old = goal.parentGoalID { queueGoalReview(old, reason: "A subgoal relationship changed; inspect current children") }
        if let parentID { queueGoalReview(parentID, reason: "A subgoal was linked explicitly; inspect its current status") }
        queueGoalReview(id, reason: "Goal relationship changed; respect the current parent lifecycle")
        do { try persist("goal.parent_changed") } catch { state = before; throw error }
        wakeGoalFamily(id)
    }
    func wakeGoalFamily(_ id: String) {
        guard let goal = state.goals?.first(where: { $0.id == id }) else { return }
        for member in goalFamily(goal) where goalIsEffectivelyActive(member) { wakeInbox(member.managerID) }
    }
    func queueDescendantReviews(_ id: String, reason: String) {
        for child in goalDescendants(id) where goalIsEffectivelyActive(child) { queueGoalReview(child.id, reason: reason) }
    }
}

extension WorkspaceView {
    /// Parentage is explicit goal data, never inferred from the session tree.
    public func goalAncestors(_ id: String) -> [Goal]? {
        guard let goal = goalHierarchyIndex.byID[id] else { return nil }
        var result: [Goal] = [], seen: Set<String> = [id], next = goal.parentGoalID
        while let parentID = next {
            guard seen.insert(parentID).inserted, let parent = goalHierarchyIndex.byID[parentID] else { return nil }
            result.append(parent); next = parent.parentGoalID
        }
        return result
    }
    public func goalChildren(_ id: String) -> [Goal] {
        guard goalAncestors(id) != nil else { return [] }
        return goalHierarchyIndex.children[id] ?? []
    }
    public func goalDescendants(_ id: String) -> [Goal] {
        guard goalAncestors(id) != nil else { return [] }
        let index = goalHierarchyIndex
        var result: [Goal] = [], pending = index.children[id] ?? [], seen: Set<String> = [id], cursor = 0
        while cursor < pending.count {
            let goal = pending[cursor]; cursor += 1
            guard seen.insert(goal.id).inserted else { continue }
            result.append(goal); pending += index.children[goal.id] ?? []
        }
        return result
    }
    public func goalFamily(_ goal: Goal) -> [Goal] { [goal] + goalDescendants(goal.id) }
    public func goalRootID(_ id: String) -> String { goalAncestors(id)?.last?.id ?? id }
    public var goalRoots: [Goal] { prioritizedGoals.filter { $0.parentGoalID == nil || goalAncestors($0.id) == nil } }
    public func goalIsEffectivelyActive(_ goal: Goal) -> Bool {
        // A goal that's moving (#307) runs on neither host until the move ends.
        guard goal.status == "active", goal.move == nil, let ancestors = goalAncestors(goal.id) else { return false }
        return ancestors.allSatisfy { $0.status == "active" && $0.move == nil }
    }
    public func goalViewStatus(_ goal: Goal) -> String {
        if goal.status == "done" { return "done" }
        if goal.status == "snoozed" || goalAncestors(goal.id)?.contains(where: { $0.status != "active" }) == true { return "snoozed" }
        return "active"
    }
    public func goalPauseReason(_ goal: Goal) -> String? {
        guard goal.parentGoalID != nil else { return nil }
        guard let ancestors = goalAncestors(goal.id) else { return "Parent relationship needs repair; goal remains visible." }
        return ancestors.first(where: { $0.status != "active" }).map { "Paused by " + $0.title + " (" + $0.status + ")" }
    }
    public func goalActionSources(_ goal: Goal) -> [GoalActionSource] {
        goalFamily(goal).filter { $0.status != "done" }.flatMap { source in source.humanActions.map { GoalActionSource(goal: source, action: $0) } }
    }
    public func goalInputSessions(_ goal: Goal) -> [Session] {
        guard !attention.isEmpty else { return [] }
        let ids = Set(goalFamily(goal).filter { $0.status != "done" }.flatMap { goalAssociatedSessions($0).map(\.id) })
        return state.sessions.filter { session in !session.archived && ids.contains(session.id) && attention.contains { $0.sessionID == session.id } }
    }
    public var unfiledInputSessions: [Session] {
        let assigned = Set((state.goals ?? []).filter { $0.status != "done" }.flatMap { goalAssociatedSessions($0).map(\.id) })
        return state.sessions.filter { session in !session.archived && !assigned.contains(session.id) && attention.contains { $0.sessionID == session.id } }
    }
    /// The part of the window that lists an agent's requests: its goal's Needs you, its own discussion (the goal
    /// manager, quick chat), or only the agent panel (a side chat, an agent without an open goal).
    public enum RequestPlace { case needsYou, discussion, panel }
    public func requestPlace(_ session: Session) -> RequestPlace {
        if session.isGoalManager || session.isQuickChat { return .discussion }
        return (state.goals ?? []).contains { $0.status != "done" && goalAssociatedSessions($0).contains { $0.id == session.id } } ? .needsYou : .panel
    }
    /// Whether the goal's family runs in the background (#279): its top-level goal has the flag.
    public func goalRunsInBackground(_ goal: Goal) -> Bool {
        let rootID = goalRootID(goal.id)
        let root = rootID == goal.id ? goal : goalHierarchyIndex.byID[rootID] ?? goal
        return root.parentGoalID == nil && root.background == true
    }
    /// Completion permission follows the goal, not the manager/session hierarchy.
    /// A top-level background goal's lead may close it (#279); the usual checks for
    /// evidence, open actions, checks and unread feedback still apply.
    public func agentCanCompleteGoal(_ goal: Goal) -> Bool {
        if goal.parentGoalID == nil, goal.background == true { return true }
        guard goal.requiresHumanCompletion != true, let parent = goal.parentGoalID,
              state.goals?.contains(where: { $0.id == parent }) == true,
              let ancestors = goalAncestors(parent), !ancestors.contains(where: { $0.id == goal.id }), parent != goal.id else { return false }
        return true
    }
}
