import Foundation

public struct HumanActionCompletion: Codable, Identifiable, Equatable {
    public var id = UUID().uuidString
    public var action: String
    public var completedAt: Date
    public init(action: String, completedAt: Date) { self.action = action; self.completedAt = completedAt }
}

@MainActor extension Coordinator {
    public var orderedGoals: [Goal] { view.orderedGoals }
    public func needsHumanAction(_ goal: Goal) -> Bool { view.needsHumanAction(goal) }
    nonisolated public static let goalGroups = ["Your action", "Active", "Waiting", "Snoozed", "Done"]
    public var prioritizedGoals: [Goal] { view.prioritizedGoals }
    public func goalGroup(_ goal: Goal) -> String { view.goalGroup(goal) }
    public func goalSessionIDs(_ goalID: String) -> Set<String> { view.goalSessionIDs(goalID) }
    public func pinnedSessionID(for goalID: String) -> String? { view.pinnedSessionID(for: goalID) }
    public func pinSession(_ sessionID: String?, forGoal goalID: String) throws {
        guard state.goals?.contains(where: { $0.id == goalID }) == true else { throw YmuxError.message("Goal no longer exists") }
        if let sessionID, !goalCanvasSessions(goalID).contains(where: { $0.id == sessionID }) {
            throw YmuxError.message("Choose an unarchived session in this goal's canvas")
        }
        let before = state.goalPinnedSessionIDs
        var pins = before ?? [:]; pins[goalID] = sessionID
        state.goalPinnedSessionIDs = pins.isEmpty ? nil : pins
        do { try persist("goal.session_pin_changed") } catch { state.goalPinnedSessionIDs = before; throw error }
    }
    public func renameGoal(_ id: String, title: String, expectedRevision: Int) throws {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 200 else { throw YmuxError.message("Goal title must contain 1–200 characters") }
        guard let i = state.goals?.firstIndex(where: { $0.id == id }), state.goals?[i].revision == expectedRevision else { throw YmuxError.message("Goal changed; reopen Rename and use its current title") }
        let before = state.goals
        appendGoalLedgerEvent(id, body: "Renamed goal to: " + title)
        state.goals?[i].title = title; state.goals?[i].revision += 1; state.goals?[i].updatedAt = Date()
        do { try persist("goal.renamed_by_user") } catch { state.goals = before; throw error }
    }
    /// Artifacts page Edit: replaces one entry, keeping its place. Changing the
    /// name, link or description updates its time.
    public func editGoalArtifact(_ goalID: String, artifactID: String, title: String, link: String, detail: String, expectedRevision: Int) throws {
        guard let i = state.goals?.firstIndex(where: { $0.id == goalID }), let goal = state.goals?[i], goal.revision == expectedRevision,
              let index = goal.artifacts?.firstIndex(where: { $0.id == artifactID }) else { throw YmuxError.message("Goal changed; reopen Edit to see its current artifacts") }
        let old = goal.artifacts![index]
        var item = old
        if old.kind == .app {
            guard old.isNamed(by: link) else { throw YmuxError.message("An app edit can only change its title and description. Keep its app path or ID.") }
            item.title = try GoalArtifact.checkedTitle(title)
            item.detail = try GoalArtifact.detail(detail)
        } else {
            item = try GoalArtifact.make(title: title, url: old.worktree == nil ? link : "", worktree: old.worktree == nil ? "" : link, detail: detail, updatedAt: old.updatedAt)
        }
        guard !goal.artifacts!.enumerated().contains(where: { $0.offset != index && $0.element.hasSameTarget(as: item) }) else { throw YmuxError.message("Another artifact already has this link") }
        if item.worktree != nil, item.worktree == old.worktree { item.url = old.url }
        item.addedAt = old.addedAt; item.finishedAt = old.finishedAt; item.pinnedAt = old.pinnedAt
        guard item != old else { return }
        item.updatedAt = Date(); item.addedAt = old.addedAt ?? old.updatedAt
        let before = state.goals
        state.goals?[i].artifacts?[index] = item; state.goals?[i].revision += 1; state.goals?[i].updatedAt = Date()
        do { try persist("goal.artifact_edited_by_user") } catch { state.goals = before; throw error }
    }
    /// Artifacts page Mark as Finished / Mark as Unfinished (#316): moves entries into or
    /// out of the collapsed Finished section. Entries already in that state are left as they are.
    public func setGoalArtifactsFinished(_ goalID: String, artifactIDs: [String], finished: Bool, expectedRevision: Int, now: Date = Date()) throws {
        guard let i = state.goals?.firstIndex(where: { $0.id == goalID }), state.goals?[i].revision == expectedRevision,
              let artifacts = state.goals?[i].artifacts, artifactIDs.allSatisfy({ id in artifacts.contains { $0.id == id } }) else { throw YmuxError.message("Goal changed; check its current artifacts") }
        let ids = Set(artifactIDs)
        guard artifacts.contains(where: { ids.contains($0.id) && $0.isFinished != finished }) else { return }
        let before = state.goals
        state.goals?[i].artifacts = artifacts.map { artifact in
            var artifact = artifact
            if ids.contains(artifact.id), artifact.isFinished != finished { artifact.finishedAt = finished ? now : nil }
            return artifact
        }
        state.goals?[i].revision += 1; state.goals?[i].updatedAt = now
        do { try persist(finished ? "goal.artifact_finished_by_user" : "goal.artifact_unfinished_by_user") } catch { state.goals = before; throw error }
    }
    /// Artifacts page Delete. The app removes a worktree's folder first (`GitWorktree.remove`).
    public func deleteGoalArtifact(_ goalID: String, artifactID: String, expectedRevision: Int) throws {
        guard let i = state.goals?.firstIndex(where: { $0.id == goalID }), state.goals?[i].revision == expectedRevision,
              state.goals?[i].artifacts?.contains(where: { $0.id == artifactID }) == true else { throw YmuxError.message("Goal changed; check its current artifacts") }
        let before = state.goals
        state.goals?[i].artifacts?.removeAll { $0.id == artifactID }; state.goals?[i].revision += 1; state.goals?[i].updatedAt = Date()
        do { try persist("goal.artifact_deleted_by_user") } catch { state.goals = before; throw error }
        if let snapshot = before?[i].artifacts?.first(where: { $0.id == artifactID })?.appSnapshot {
            discardUnusedApps([snapshot], goalID: goalID)
        }
    }
    /// Every host's goals in this Mac's sidebar order (`SidebarOrder`, #278): a local goal
    /// by its ID, a remote one by its host and ID. Goals not saved yet are at the bottom.
    /// A saved remote goal that no host shows now keeps its place while its host is in
    /// Settings (its copy may be loading, or the host offline), so it comes back where it
    /// was; removing the host drops them.
    public var sidebarOrder: [String] { sidebarGoals().order }
    /// `sidebarOrder`, and the keys of the goals that exist now.
    func sidebarGoals() -> (order: [String], existing: [String]) {
        let configured = Set((state.settings.remoteHosts ?? []).map(\.id))
        let existing = SidebarOrder.existing(local: orderedGoals.map(\.id), remotes: remoteSidebarGoals?() ?? [],
                                             yielding: Set(orderedGoals.filter { $0.move.map { $0.stage != .leaving } ?? false }.map(\.id)))
        return (SidebarOrder.merged(saved: state.goalOrder ?? [], existing: existing) { SidebarOrder.host($0).map(configured.contains) ?? false }, existing)
    }
    /// Saves the place of goals the order doesn't have yet (the bottom), so a remote goal
    /// keeps the place it got when this Mac first saw it, as a new goal does (#278).
    /// A remote host's side goal seen here for the first time joins its source's group (#373).
    public func recordSidebarOrder() {
        let saved = Set(state.goalOrder ?? [])
        for remote in remoteSidebarGoals?() ?? [] {
            for (id, source) in remote.sideGoals.sorted(by: { $0.key < $1.key }) {
                let key = SidebarOrder.key(host: remote.hostID, goal: id)
                if !saved.contains(key) { addSideGoal(key, spunOffFrom: SidebarOrder.key(host: remote.hostID, goal: source)) }
            }
        }
        let order = sidebarOrder
        guard order != (state.goalOrder ?? []) else { return }
        state.goalOrder = order
        persistInBackground("goals.sidebar_order_recorded")
    }
    /// Moves a goal (by its `sidebarOrder` key) one place among the keys it's shown with.
    public func moveGoal(_ id: String, direction: Int, among visibleIDs: [String]) throws {
        guard state.goals?.first(where: { $0.id == id })?.status != "done" else { return }
        guard direction == -1 || direction == 1, let index = visibleIDs.firstIndex(of: id), visibleIDs.indices.contains(index + direction) else { return }
        let target = visibleIDs[index + direction]
        var order = sidebarOrder
        guard order.contains(id), target != id, order.contains(target) else { throw YmuxError.message("Goal list changed; retry the move") }
        order.removeAll { $0 == id }
        let targetIndex = order.firstIndex(of: target)!
        order.insert(id, at: targetIndex + (direction > 0 ? 1 : 0))
        let before = state.goalOrder; state.goalOrder = order
        do { try persist("goals.reordered") } catch { state.goalOrder = before; throw error }
    }
    /// Puts goals that just started needing you (`sidebarOrder` keys: a remote host's too,
    /// #278) after every other goal, so each is last among the siblings it's shown with.
    /// Saved in the background: it isn't a change the user made and nothing rolls back if
    /// the save fails.
    @discardableResult public func sendToBottom(_ ids: [String]) -> Bool {
        let moving = Set(ids), current = sidebarOrder
        let order = current.filter { !moving.contains($0) } + current.filter(moving.contains)
        guard order != current else { return false }
        state.goalOrder = order
        persistInBackground("goals.entered_needs_you")
        return true
    }
    /// Dropping on a row's top or bottom half places the goal before or after it among
    /// that row's siblings, any host's (`sidebarOrder` keys, #278). Only placements that
    /// change the visible order are offered.
    public func canPlaceGoal(_ id: String, relativeTo targetID: String, after: Bool, among visibleIDs: [String]) -> Bool {
        let visibleSet = Set(visibleIDs)
        guard id != targetID, visibleSet.contains(id), visibleSet.contains(targetID) else { return false }
        for key in [id, targetID] where !SidebarOrder.isRemote(key) {
            guard let goal = state.goals?.first(where: { $0.id == key }), goal.status != "done" else { return false }
        }
        let goals = sidebarGoals(), existing = Set(goals.existing)
        guard existing.contains(id), existing.contains(targetID) else { return false }
        let visible = goals.order.filter(visibleSet.contains)
        return Self.placing(id, relativeTo: targetID, after: after, in: visible) != visible
    }
    /// Persist only on drop; hovering and cancelled drags never change saved order.
    @discardableResult public func placeGoal(_ id: String, relativeTo targetID: String, after: Bool, among visibleIDs: [String]) throws -> Bool {
        guard canPlaceGoal(id, relativeTo: targetID, after: after, among: visibleIDs) else { return false }
        let before = state.goalOrder
        state.goalOrder = Self.placing(id, relativeTo: targetID, after: after, in: sidebarOrder)
        do { try persist("goals.reordered") } catch { state.goalOrder = before; throw error }
        return true
    }
    nonisolated static func placing(_ id: String, relativeTo targetID: String, after: Bool, in order: [String]) -> [String] {
        var order = order
        order.removeAll { $0 == id }
        guard let index = order.firstIndex(of: targetID) else { return order }
        order.insert(id, at: index + (after ? 1 : 0))
        return order
    }
    /// The on-demand manager changes one complete sibling/priority group at a time.
    /// Snapshot comparison protects newer user ordering and group membership.
    func reorderGoals(managerID: String, args: Object) throws -> Object {
        guard view.goalManager(managerID) != nil else { throw YmuxError.message("Only the top-level goal manager can reorder goals") }
        guard let desired = args["goal_ids"] as? [String], let expected = args["expected_order"] as? [String],
              desired.count >= 2, Set(desired).count == desired.count,
              Set(expected).count == expected.count, Set(expected) == Set(desired),
              let first = state.goals?.first(where: { $0.id == desired.first }), first.status != "done" else {
            throw YmuxError.message("Pass at least two distinct unfinished goal_ids and their current expected_order")
        }
        let group = goalGroup(first), parent = first.parentGoalID
        let current = orderedGoals.filter { $0.parentGoalID == parent && goalGroup($0) == group }.map(\.id)
        guard Set(current) == Set(desired) else { throw YmuxError.message("Include every goal in one current sibling/sidebar group. Read all goal-summary pages and retry; completed goals cannot be reordered.") }
        if current == desired { return ["changed": false, "goal_ids": current, "sidebar_group": group] }
        guard current == expected else { throw YmuxError.message("Goal order changed. Read the current sidebar_order values and reconsider the ordering before retrying.") }
        var iterator = desired.makeIterator()
        let ids = Set(desired), before = state.goalOrder
        // The other goals, remote ones too (#278), keep their places.
        state.goalOrder = sidebarOrder.map { ids.contains($0) ? iterator.next()! : $0 }
        do { try persist("goals.reordered_by_manager") } catch { state.goalOrder = before; throw error }
        return ["changed": true, "goal_ids": desired, "sidebar_group": group]
    }
    public func completeHumanAction(_ goalID: String, action: String, now: Date = Date(), requestID: String? = nil) throws {
        try ensureGoalNotMoving(goalID)
        guard let i = state.goals?.firstIndex(where: { $0.id == goalID }), let goal = state.goals?[i], goal.status != "done" else { throw YmuxError.message("Choose an unfinished goal") }
        // Review events and unrelated edits advance the goal revision without changing this action.
        // Match the current quoted action, as Reply does; removed/replaced items still fail closed.
        guard let actionIndex = goal.humanActions.firstIndex(of: action) else { throw YmuxError.message("This action is no longer open. Review the current goal actions.") }
        guard goal.automaticOwner == true || state.sessions.contains(where: { $0.id == goal.managerID && $0.manager && !$0.archived }) else { throw YmuxError.message("This goal needs an active manager before you can complete its action") }
        let before = state
        activateGoalForFeedback(goalID, userFeedbackAt: now)
        let entryID = appendHumanLedgerEntry(goalID, action: action, reply: nil, now: now, entryID: requestID)
        state.goals?[i].humanActions.remove(at: actionIndex)
        state.goals?[i].pruneActionChoices()
        appendHumanGoalMessage(goal, action: action, reply: nil, entryID: entryID, now: now)
        state.goals?[i].revision += 1; state.goals?[i].updatedAt = now
        queueGoalReview(goalID, reason: "User reports completing: " + action)
        do { try persist("goal.human_action_completed") } catch { state = before; throw error }
        if goal.status == "active" { wakeInbox(goal.managerID) }
        if goal.automaticOwner == true { scheduleGoalWork(goalID) }
    }
    /// Rewrites an open action in place, for when you've done part of it and the
    /// next step changed (#159). It's still yours, so nothing reaches the lead now:
    /// the discussion records the change, and the revision bump makes a lead
    /// holding the old list re-read the goal before it can update it.
    public func editHumanAction(_ goalID: String, action: String, to newAction: String, now: Date = Date()) throws {
        let trimmed = newAction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2000 else { throw YmuxError.message("An action must contain 1–2,000 characters") }
        let text = LedgerMarkdown.linkingLocalPaths(trimmed)
        guard let i = state.goals?.firstIndex(where: { $0.id == goalID }), var goal = state.goals?[i], goal.status != "done" else { throw YmuxError.message("Choose an unfinished goal") }
        guard let index = goal.humanActions.firstIndex(of: action) else { throw YmuxError.message("This action is no longer open. Review the current goal actions.") }
        if text == action { return }
        guard !goal.humanActions.contains(text) else { throw YmuxError.message("This goal already has that action") }
        let before = state
        initializeLedger(&goal, now: now)
        var entry = GoalLedgerEntry(author: "You", authorID: "human", kind: "actions", body: "Changed this action to:", actions: [text], quotedAction: action, createdAt: now)
        // Its fixed answers (#400) stay with it.
        if let choices = goal.humanActionChoices?[action] { entry.actionChoices = [text: choices]; goal.humanActionChoices?[text] = choices }
        // So does the denied call it asks about (#477).
        if let link = goal.deniedCallLinks?[action] { goal.deniedCallLinks?[text] = link }
        goal.ledgerEntries?.append(entry)
        goal.humanActions[index] = text
        goal.pruneActionChoices()
        goal.revision += 1; goal.updatedAt = now
        state.goals?[i] = goal
        do { try persist("goal.human_action_edited") } catch { state = before; throw error }
    }
}

extension WorkspaceView {
    public var orderedGoals: [Goal] { goalHierarchyIndex.ordered }
    public func needsHumanAction(_ goal: Goal) -> Bool {
        // A remote lead's request for a local task waits for the user's approval on the Mac (#313).
        goal.status != "done" && (!goalActionSources(goal).isEmpty || !goalInputSessions(goal).isEmpty || !pendingLocalTasks(goal).isEmpty)
    }
    public var prioritizedGoals: [Goal] {
        var groups: [String: [Goal]] = [:]
        for goal in orderedGoals { groups[goalGroup(goal), default: []].append(goal) }
        return Coordinator.goalGroups.flatMap { groups[$0] ?? [] }
    }
    public func goalGroup(_ goal: Goal) -> String {
        if goal.status == "done" { return "Done" }
        if goalViewStatus(goal) == "snoozed" { return "Snoozed" }
        if needsHumanAction(goal) { return "Your action" }
        if goal.automaticOwner == true { return goalWorkState(goal) == .external ? "Waiting" : "Active" }
        if goalWork(goal).isEmpty && (goalAttention(goal) != nil || !goal.checks.isEmpty) { return "Waiting" }
        return "Active"
    }
    public func goalSessionIDs(_ goalID: String) -> Set<String> {
        guard let goal = state.goals?.first(where: { $0.id == goalID }) else { return [] }
        return Set([goal.managerID] + goalWorkers(goalID).map(\.id))
    }
    /// A navigation preference only: pinning never changes ownership or dispatches work.
    public func pinnedSessionID(for goalID: String) -> String? {
        guard let id = state.goalPinnedSessionIDs?[goalID],
              goalCanvasSessions(goalID).contains(where: { $0.id == id }) else { return nil }
        return id
    }
}
