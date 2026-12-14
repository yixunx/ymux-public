import Foundation

/// A sidebar group the user made (#373): a name and the goals the user put in it. Groups are
/// this Mac's view of every host's goals, like the sidebar order (`SidebarOrder`, #278): a
/// goal is in at most one group, by its `SidebarOrder` key, so a remote host's goal is
/// `remote/<host ID>/<goal ID>` and the host is never asked. A group lists its open goals in
/// sidebar order (`goalOrder`), so `goals` is membership, not order. Groups change only what
/// the sidebar shows: a goal's actions, notifications, unread marks, owner and status are
/// its own, and its subgoals show under it as before.
public struct GoalGroup: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    /// The `SidebarOrder` keys of the goals in it.
    public var goals: [String]
    public init(id: String = UUID().uuidString, name: String, goals: [String] = []) { self.id = id; self.name = name; self.goals = goals }
}

public enum GoalGroups {
    /// Starred became a group of this name (#373), with this ID, so stars a remote host
    /// reports later join it while it exists.
    public static let starredName = "Starred"
    public static let starredID = "starred"
    /// `Snapshot.starredGroupMigration`'s mark for this Mac's own goals.
    public static let localMark = "local"
    public static let maximumNameLength = 100

    /// Each member key's group: the first group that lists it.
    public static func membership(_ groups: [GoalGroup]) -> [String: String] {
        var map: [String: String] = [:]
        for group in groups { for key in group.goals where map[key] == nil { map[key] = group.id } }
        return map
    }
    /// The trimmed name, or nil when it's empty or too long.
    public static func validName(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.count > maximumNameLength ? nil : trimmed
    }
    /// The group a goal shows in: its own, else its nearest parent's on the same host, so a
    /// family stays together as it did in Starred (#214). `parent` gives a goal's parent ID,
    /// `key` a goal's `SidebarOrder` key.
    public static func shownGroup(of id: String, membership: [String: String], key: (String) -> String, parent: (String) -> String?) -> String? {
        var current: String? = id, seen = Set<String>()
        while let goal = current, seen.insert(goal).inserted {
            if let group = membership[key(goal)] { return group }
            current = parent(goal)
        }
        return nil
    }
}

@MainActor extension Coordinator {
    /// The user's sidebar groups in their order (#373).
    public var goalGroups: [GoalGroup] { tracking.access(.goalGroups); return state.goalGroups ?? [] }
    /// The group a goal (by `SidebarOrder` key) is in itself; nil when it's in none.
    public func goalGroupID(ofKey key: String) -> String? { goalGroups.first { $0.goals.contains(key) }?.id }
    /// The keys of every goal in a group, for the sidebar's placement of each host's goals.
    public var groupedGoalKeys: Set<String> { Set(goalGroups.flatMap(\.goals)) }
    /// The IDs of a remote host's goals that are in a group, for its projection.
    public func groupedGoalIDs(host: String) -> Set<String> { Set(groupedGoalKeys.filter { SidebarOrder.host($0) == host }.map(SidebarOrder.goalID)) }

    /// The group a goal shows in (`GoalGroups.shownGroup`): its own, else its nearest parent's.
    public func shownGoalGroupID(ofKey key: String) -> String? {
        if let group = goalGroupID(ofKey: key) { return group }
        let host = SidebarOrder.host(key), id = SidebarOrder.goalID(key)
        let goals: [Goal]
        if let host { goals = remoteHosts?().first { $0.config.id == host }?.view.state.goals ?? [] } else { goals = state.goals ?? [] }
        let parents = Dictionary(goals.map { ($0.id, $0.parentGoalID) }, uniquingKeysWith: { a, _ in a })
        return GoalGroups.shownGroup(of: id, membership: GoalGroups.membership(goalGroups), key: { SidebarOrder.key(host: host, goal: $0) }, parent: { parents[$0] ?? nil })
    }

    /// For a goal started from another one (#373 part 1): puts `key` in the group `source`
    /// shows in, so a goal split off a grouped goal stays with it. Both are `SidebarOrder`
    /// keys. Does nothing when the source is in no group or `key` is already in one; returns
    /// whether it added it.
    @discardableResult public func addGoal(_ key: String, toGroupOf source: String) -> Bool {
        guard goalGroupID(ofKey: key) == nil, let group = shownGoalGroupID(ofKey: source),
              let index = state.goalGroups?.firstIndex(where: { $0.id == group }) else { return false }
        state.goalGroups?[index].goals.append(key)
        saveGroups()
        return true
    }

    /// A side goal (`Goal.spunOffFrom`, #373) joins the group its source goal shows in, right
    /// after the source in the sidebar order, when this Mac first sees it: at creation for this
    /// Mac's goals (the composer's and leads' alike), and for a remote host's when it first
    /// appears (`recordSidebarOrder`), wherever it was opened. Nothing happens when the source
    /// is in no group or the side goal is already in one, and taking it out later sticks.
    @discardableResult public func addSideGoal(_ key: String, spunOffFrom source: String) -> Bool {
        guard addGoal(key, toGroupOf: source) else { return false }
        let order = sidebarOrder
        if order.contains(key), order.contains(source) {
            state.goalOrder = Self.placing(key, relativeTo: source, after: true, in: order)
            persistInBackground("goals.reordered")
        }
        return true
    }

    /// New Group: added after the others, or at `index`. A name another group has is refused.
    @discardableResult public func createGoalGroup(named name: String, at index: Int? = nil) throws -> GoalGroup {
        let name = try checkedGroupName(name, excluding: nil)
        let group = GoalGroup(name: name)
        var groups = goalGroups
        groups.insert(group, at: min(max(0, index ?? groups.count), groups.count))
        state.goalGroups = groups
        saveGroups()
        return group
    }
    public func renameGoalGroup(_ id: String, to name: String) throws {
        guard let index = state.goalGroups?.firstIndex(where: { $0.id == id }) else { throw YmuxError.message("That group no longer exists") }
        let name = try checkedGroupName(name, excluding: id)
        guard state.goalGroups?[index].name != name else { return }
        state.goalGroups?[index].name = name
        saveGroups()
    }
    /// Deletes the group; its goals go back to the status sections.
    public func deleteGoalGroup(_ id: String) {
        guard let groups = state.goalGroups, groups.contains(where: { $0.id == id }) else { return }
        let rest = groups.filter { $0.id != id }
        state.goalGroups = rest.isEmpty ? nil : rest
        saveGroups()
    }
    /// Puts a goal (by `SidebarOrder` key) in a group, out of any other, or in none (`nil`).
    public func setGoalGroup(_ key: String, to groupID: String?) throws {
        if let groupID, !goalGroups.contains(where: { $0.id == groupID }) { throw YmuxError.message("That group no longer exists") }
        guard updateGoalGroup(key, to: groupID) else { return }
        saveGroups()
    }

    @discardableResult private func updateGoalGroup(_ key: String, to groupID: String?) -> Bool {
        guard goalGroupID(ofKey: key) != groupID || goalGroups.filter({ $0.goals.contains(key) }).count > 1 else { return false }
        state.goalGroups = goalGroups.map { group in
            var group = group
            group.goals.removeAll { $0 == key }
            if group.id == groupID { group.goals.append(key) }
            return group
        }
        pruneGoalGroups()
        return true
    }

    /// Whether a group header dragged onto another one's top or bottom half moves it.
    public func canMoveGoalGroup(_ id: String, relativeTo targetID: String, after: Bool) -> Bool {
        let ids = goalGroups.map(\.id)
        guard id != targetID, ids.contains(id), ids.contains(targetID) else { return false }
        return Self.placing(id, relativeTo: targetID, after: after, in: ids) != ids
    }
    public func moveGoalGroup(_ id: String, relativeTo targetID: String, after: Bool) {
        guard canMoveGoalGroup(id, relativeTo: targetID, after: after) else { return }
        let ids = Self.placing(id, relativeTo: targetID, after: after, in: goalGroups.map(\.id))
        let byID = Dictionary(goalGroups.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        state.goalGroups = ids.compactMap { byID[$0] }
        saveGroups()
    }
    /// Move Group Up/Down: one place.
    public func canMoveGoalGroup(_ id: String, by offset: Int) -> Bool {
        guard let index = goalGroups.firstIndex(where: { $0.id == id }) else { return false }
        return goalGroups.indices.contains(index + offset) && offset != 0
    }
    public func moveGoalGroup(_ id: String, by offset: Int) {
        guard canMoveGoalGroup(id, by: offset), let index = goalGroups.firstIndex(where: { $0.id == id }) else { return }
        moveGoalGroup(id, relativeTo: goalGroups[index + offset].id, after: offset > 0)
    }

    /// Drag to a group, or remove an explicit membership with a nil group. A row
    /// specifies an anchor and its siblings; a group header appends to its visible goals.
    /// Removing without an anchor preserves order and lets the sidebar place the goal.
    public func canDropGoal(_ key: String, intoGroup groupID: String?, relativeTo targetKey: String?, after: Bool, among visibleIDs: [String]) -> Bool {
        if let targetKey, shownGoalGroupID(ofKey: targetKey) != groupID { return false }
        if let groupID {
            guard goalGroups.contains(where: { $0.id == groupID }) else { return false }
            if shownGoalGroupID(ofKey: key) == groupID {
                guard let targetKey else { return false }
                return canPlaceGoal(key, relativeTo: targetKey, after: after, among: visibleIDs)
            }
        } else if goalGroupID(ofKey: key) == nil {
            return false
        }
        let existing = sidebarGoals().existing
        guard existing.contains(key), isOpenSidebarGoal(key) else { return false }
        guard let targetKey else { return true }
        return targetKey != key && visibleIDs.contains(targetKey) && existing.contains(targetKey)
            && isOpenSidebarGoal(targetKey)
    }

    @discardableResult public func dropGoal(_ key: String, intoGroup groupID: String?, relativeTo targetKey: String?, after: Bool, among visibleIDs: [String]) throws -> Bool {
        guard canDropGoal(key, intoGroup: groupID, relativeTo: targetKey, after: after, among: visibleIDs) else { return false }
        if let groupID, shownGoalGroupID(ofKey: key) == groupID, let targetKey {
            return try placeGoal(key, relativeTo: targetKey, after: after, among: visibleIDs)
        }
        let previousGroups = state.goalGroups, previousOrder = state.goalOrder
        updateGoalGroup(key, to: groupID)
        let order = sidebarOrder
        let target = targetKey ?? (groupID == nil ? nil : visibleIDs.last { $0 != key && order.contains($0) })
        if let target {
            let visible = order.filter { $0 == key || visibleIDs.contains($0) }
            let insertAfter = targetKey == nil || after
            if Self.placing(key, relativeTo: target, after: insertAfter, in: visible) != visible {
                state.goalOrder = Self.placing(key, relativeTo: target, after: insertAfter, in: order)
            }
        }
        do { try persist("goal_groups.changed") } catch {
            state.goalGroups = previousGroups
            state.goalOrder = previousOrder
            throw error
        }
        return true
    }

    private func isOpenSidebarGoal(_ key: String) -> Bool {
        let id = SidebarOrder.goalID(key)
        if let host = SidebarOrder.host(key) {
            let goals = remoteHosts?().first { $0.config.id == host }?.view.state.goals
            return goals?.first { $0.id == id }?.status != "done"
        }
        return state.goals?.first { $0.id == id }.map { $0.status != "done" } ?? false
    }

    /// Starred becomes a group (#373): this Mac's starred goals, and each remote host's once
    /// its data is here (`SidebarOrder.Remote.starredIDs`), go in a group named Starred, once
    /// for each. A goal already in a group stays there. The stars themselves stay, so an
    /// older ymux still shows them, but nothing reads them after this.
    public func migrateStarredGoalsToGroups() {
        var done = state.starredGroupMigration ?? []
        var keys: [String] = []
        if !done.contains(GoalGroups.localMark) {
            keys += (state.goals ?? []).filter { $0.starred == true }.map(\.id)
            done.append(GoalGroups.localMark)
        }
        for remote in remoteSidebarGoals?() ?? [] where !done.contains(remote.hostID) {
            guard let starred = remote.starredIDs else { continue }
            keys += starred.map { SidebarOrder.key(host: remote.hostID, goal: $0) }
            done.append(remote.hostID)
        }
        guard done != (state.starredGroupMigration ?? []) else { return }
        state.starredGroupMigration = done
        let grouped = groupedGoalKeys, rank = Dictionary(sidebarOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let adding = keys.filter { !grouped.contains($0) }.sorted { (rank[$0] ?? Int.max) < (rank[$1] ?? Int.max) }
        if !adding.isEmpty {
            var groups = goalGroups
            if let index = groups.firstIndex(where: { $0.id == GoalGroups.starredID }) { groups[index].goals += adding }
            else { groups.insert(GoalGroup(id: GoalGroups.starredID, name: uniqueStarredName(groups), goals: adding), at: 0) }
            state.goalGroups = groups
        }
        persistInBackground("goal_groups.starred_migrated")
    }

    private func uniqueStarredName(_ groups: [GoalGroup]) -> String {
        let names = Set(groups.map { $0.name.lowercased() })
        var name = GoalGroups.starredName, n = 2
        while names.contains(name.lowercased()) { name = "\(GoalGroups.starredName) \(n)"; n += 1 }
        return name
    }
    private func checkedGroupName(_ name: String, excluding id: String?) throws -> String {
        guard let name = GoalGroups.validName(name) else { throw YmuxError.message("A group name has 1–\(GoalGroups.maximumNameLength) characters") }
        if goalGroups.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) { throw YmuxError.message("There's already a group named \(name)") }
        return name
    }
    /// Drops the keys of goals that no longer exist: a local goal that was deleted, or a
    /// remote host's goal once the host is out of Settings. A remote goal that its host
    /// doesn't show now (loading, or offline) keeps its group, as it keeps its place in the
    /// order (#278). A done goal keeps its group, so Reopen brings it back there.
    func pruneGoalGroups() {
        guard let groups = state.goalGroups else { return }
        let local = Set((state.goals ?? []).map(\.id)), configured = Set((state.settings.remoteHosts ?? []).map(\.id))
        var seen = Set<String>()
        let pruned = groups.map { group in
            var group = group
            group.goals = group.goals.filter { key in
                guard seen.insert(key).inserted else { return false }
                return SidebarOrder.host(key).map(configured.contains) ?? local.contains(key)
            }
            return group
        }
        if pruned != groups { state.goalGroups = pruned }
    }
    /// A goal that moved to or from another host (#307) keeps its group under its new key.
    func renameGroupedGoalKey(from old: String, to new: String) {
        guard old != new, let groups = state.goalGroups, groups.contains(where: { $0.goals.contains(old) }) else { return }
        state.goalGroups = groups.map { group in
            var group = group
            group.goals = group.goals.compactMap { $0 == new ? nil : $0 == old ? new : $0 }
            return group
        }
    }
    private func saveGroups() { persistInBackground("goal_groups.changed") }
}
