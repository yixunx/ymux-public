import Foundation

/// The sidebar's order of every host's goals, which this Mac keeps (#278). It's this Mac's
/// `goalOrder`: a local goal by its ID, a remote host's as `remote/<host ID>/<goal ID>`.
/// Only this Mac's sidebar uses it; a remote host's own order is ignored, and the host API
/// gets only the local IDs (`localIDs`). A goal not in it yet (new, or a remote goal this
/// Mac hasn't seen) goes at the bottom: this Mac's, then each host's in Settings order,
/// each host's in its own order.
public enum SidebarOrder {
    public static let remotePrefix = "remote/"
    /// A goal's key in the order: its ID on this Mac, else its host's ID and its ID.
    public static func key(host: String?, goal: String) -> String { host.map { remotePrefix + $0 + "/" + goal } ?? goal }
    public static func isRemote(_ key: String) -> Bool { key.hasPrefix(remotePrefix) }
    /// The host ID of a remote key; nil for a local goal's.
    public static func host(_ key: String) -> String? {
        guard isRemote(key) else { return nil }
        let rest = key.dropFirst(remotePrefix.count)
        return rest.firstIndex(of: "/").map { String(rest[..<$0]) }
    }
    /// A key's goal ID on its host.
    public static func goalID(_ key: String) -> String { host(key).map { String(key.dropFirst(remotePrefix.count + $0.count + 1)) } ?? key }
    /// The order without remote keys, for anything outside this Mac's sidebar (the host API).
    public static func localIDs(_ order: [String]) -> [String] { order.filter { !isRemote($0) } }

    /// One remote host's goals, in its own order.
    public struct Remote: Equatable {
        public let hostID: String
        public let goalIDs: [String]
        /// The goals the host has starred, once its data is here (cached or fetched); nil
        /// before. Only moving stars into the Starred group reads it (#373).
        public let starredIDs: [String]?
        /// Its side goals (#373): each one's ID and the goal it was spun off from, on the same host.
        public let sideGoals: [String: String]
        public init(hostID: String, goalIDs: [String], starredIDs: [String]? = nil, sideGoals: [String: String] = [:]) {
            self.hostID = hostID; self.goalIDs = goalIDs; self.starredIDs = starredIDs; self.sideGoals = sideGoals
        }
    }

    /// The keys of goals that exist: this Mac's, then each host's that no host before it has
    /// (`MergedSidebar.owned`), in that order.
    /// A local goal in `yielding` (moved away, #307) gives its place to a remote copy of it.
    public static func existing(local: [String], remotes: [Remote], yielding: Set<String> = []) -> [String] {
        let taken = yielding.isEmpty ? [] : yielding.intersection(remotes.flatMap(\.goalIDs))
        let mine = taken.isEmpty ? local : local.filter { !taken.contains($0) }
        var claimed = Set(mine), keys = mine
        for remote in remotes { for id in remote.goalIDs where claimed.insert(id).inserted { keys.append(key(host: remote.hostID, goal: id)) } }
        return keys
    }

    /// The saved order with goals it lacks added at the bottom. Saved keys of goals that
    /// don't exist are dropped unless `keep` says otherwise (a remote host's goal while its
    /// copy is loading or the host is offline); they don't show, but keep their place.
    public static func merged(saved: [String], existing: [String], keep: (String) -> Bool = { _ in false }) -> [String] {
        let exists = Set(existing)
        var seen = Set<String>()
        let kept = saved.filter { (exists.contains($0) || keep($0)) && seen.insert($0).inserted }
        return kept + existing.filter { !seen.contains($0) }
    }
}

/// The sidebar's goals from this Mac and its remote hosts in one list (#274). Each
/// section (the user's groups, Needs you, Working, Waiting, Idle, Snoozed) lists every host's goals
/// in this Mac's order (`SidebarOrder`, #278), so remote goals mix with local ones and
/// move the same way. Subgoals stay under their parent on the same host, and Done is
/// newest first across hosts. Groups are this Mac's (#373), like the order. A goal ID that
/// a host before it already shows is left out, as `HostNavigation.ownedGoalIDs` does
/// (only a copy of the same data would have one).
@MainActor public enum MergedSidebar {
    /// One host's goals: this Mac's first (`id` nil), then the remote hosts in Settings
    /// order. This Mac's projection carries the saved order.
    public struct Host {
        public let projection: WorkspaceProjection
        public let id: String?
        public init(_ projection: WorkspaceProjection, id: String?) { self.projection = projection; self.id = id }
    }
    public struct Node: Equatable, Identifiable {
        public let host: Int
        public let id: String
        /// The goal's key in `SidebarOrder`, which drags and Move Up/Down use.
        public let key: String
        public let children: [Node]?
        /// The goal's listed reviews (#309), rows under it (`OutlineItem`). Done, Background's
        /// closed runs and search results list goals without them.
        public var reviews: [SidebarReview] = []
    }
    /// One section of the status grouping: one of the user's groups (#373; `group`, with
    /// `phase` nil), or a status.
    public struct Section: Equatable, Identifiable {
        public let phase: GoalPhase?
        public let nodes: [Node]
        public var group: GoalGroup? = nil
        public var id: String { group.map { "group:" + $0.id } ?? phase.map { "\($0)" } ?? "" }
    }
    /// One project's section in the project grouping; `projectID` nil is "No project",
    /// which holds every host's goals without one.
    public struct ProjectSection: Equatable, Identifiable {
        public let host: Int
        public let projectID: String?
        public let nodes: [Node]
        public var id: String { projectID.map { "\(host):" + $0 } ?? "none" }
    }

    /// Each host's goal IDs, after the hosts before it took theirs. A goal that moved away
    /// or is still arriving (#307) yields to another host's copy of it.
    public static func owned(_ hosts: [Host]) -> [Set<String>] {
        var claimed = Set<String>()
        var owned = hosts.map { host in
            let mine = Set(host.projection.placements.filter { !$0.value.yields }.keys).subtracting(claimed)
            claimed.formUnion(mine)
            return mine
        }
        for (index, host) in hosts.enumerated() {
            let yielding = Set(host.projection.placements.filter { $0.value.yields }.keys).subtracting(claimed)
            owned[index].formUnion(yielding); claimed.formUnion(yielding)
        }
        return owned
    }

    /// Every shown goal's key in sidebar order.
    public static func order(_ hosts: [Host]) -> [String] {
        guard let local = hosts.first else { return [] }
        let remotes = hosts.dropFirst().compactMap { host in host.id.map { SidebarOrder.Remote(hostID: $0, goalIDs: host.projection.order) } }
        let yielding = Set(local.projection.placements.filter { $0.value.yields }.keys)
        return SidebarOrder.merged(saved: local.projection.savedOrder, existing: SidebarOrder.existing(local: local.projection.order, remotes: remotes, yielding: yielding))
    }

    /// The goals with their host and place, for one rebuild of the sidebar.
    @MainActor private struct Ranked {
        let hosts: [Host]
        let rank: [String: Int]
        /// Each host's goals in sidebar order, open or done.
        let goals: [[GoalPlacement]]
        init(_ hosts: [Host]) {
            var rank: [String: Int] = [:]
            for (offset, key) in MergedSidebar.order(hosts).enumerated() where rank[key] == nil { rank[key] = offset }
            let owned = MergedSidebar.owned(hosts)
            var goals: [[GoalPlacement]] = []
            for (index, host) in hosts.enumerated() {
                let placed: [GoalPlacement] = owned[index].compactMap { host.projection.placements[$0] }
                func position(_ goal: GoalPlacement) -> Int { rank[SidebarOrder.key(host: host.id, goal: goal.id)] ?? Int.max }
                goals.append(placed.sorted { a, b in
                    let pa = position(a), pb = position(b)
                    return pa == pb ? a.id < b.id : pa < pb
                })
            }
            self.hosts = hosts; self.rank = rank; self.goals = goals
        }
        func key(_ host: Int, _ id: String) -> String { SidebarOrder.key(host: hosts[host].id, goal: id) }
        func position(_ key: String) -> Int { rank[key] ?? Int.max }
        func node(_ host: Int, _ id: String, children: [Node]?, reviews: [SidebarReview] = []) -> Node { Node(host: host, id: id, key: key(host, id), children: children, reviews: reviews) }

        /// Roots are goals whose parent isn't in the same list on the same host; children
        /// are in sidebar order.
        func tree(_ goals: [GoalPlacement], host: Int) -> [Node] {
            let ids = Set(goals.map(\.id)), projection = hosts[host].projection
            func make(_ goal: GoalPlacement) -> Node {
                let kids = (projection.children[goal.id] ?? []).filter { ids.contains($0) }
                    .sorted { position(key(host, $0)) < position(key(host, $1)) }.compactMap { projection.placements[$0] }.map(make)
                return node(host, goal.id, children: kids.isEmpty ? nil : kids, reviews: projection.reviews[goal.id] ?? [])
            }
            return goals.filter { $0.parentID.map { !ids.contains($0) } ?? true }.map(make)
        }
        /// Nodes from several hosts, in sidebar order.
        func sorted(_ nodes: [Node]) -> [Node] { nodes.sorted { position($0.key) < position($1.key) } }
    }
    private static func isOpen(_ goal: GoalPlacement) -> Bool { goal.status != "done" && goal.viewStatus != "snoozed" }

    /// The status grouping's open sections in order: the user's groups (#373), each even
    /// when empty, so it can take goals; then Needs you, Working, Waiting and Idle, leaving
    /// out empty ones. A goal in a group keeps its place whatever its status (as in Starred,
    /// #214), and still shows its own status marks; a subgoal shows under its parent, in its
    /// parent's section, unless it's in a group itself. Done and snoozed goals go to Done and
    /// Snoozed and keep their group for when they're back. Goals in Background aren't in
    /// them (#279), unless they're in a group.
    public static func statusSections(_ hosts: [Host]) -> [Section] {
        let ranked = Ranked(hosts), groups = hosts.first?.projection.groups ?? []
        var grouped: [String: [Node]] = [:], roots: [Node] = [], phases: [String: GoalPhase] = [:]
        for (index, goals) in ranked.goals.enumerated() {
            let p = hosts[index].projection, open = goals.filter { isOpen($0) && !p.inBackground($0.id) }
            let shown = shownGroups(hosts, host: index, open.map(\.id))
            for group in groups {
                grouped[group.id, default: []] += ranked.tree(open.filter { shown[$0.id] == group.id && p.inGroup($0.id) }, host: index)
            }
            // `inGroup` covers the projection's own marks; `shown` this Mac's groups. Both agree
            // unless a group changed since the projection's last build, and then a goal shows
            // among the statuses rather than nowhere.
            for node in ranked.tree(open.filter { !(p.inGroup($0.id) && shown[$0.id] != nil) }, host: index) {
                roots.append(node); phases[node.key] = p.placements[node.id]?.phase ?? .idle
            }
        }
        roots = ranked.sorted(roots)
        let statuses: [Section] = [GoalPhase.needsYou, .working, .waiting, .idle].compactMap { phase in
            let nodes = roots.filter { phases[$0.key] == phase }
            return nodes.isEmpty ? nil : Section(phase: phase, nodes: nodes)
        }
        return groups.map { Section(phase: nil, nodes: ranked.sorted(grouped[$0.id] ?? []), group: $0) } + statuses
    }

    /// The group each of a host's goals shows in (`GoalGroups.shownGroup`), by goal ID.
    private static func shownGroups(_ hosts: [Host], host index: Int, _ ids: [String]) -> [String: String] {
        guard let groups = hosts.first?.projection.groups, !groups.isEmpty else { return [:] }
        let membership = GoalGroups.membership(groups), p = hosts[index].projection, hostID = hosts[index].id
        var shown: [String: String] = [:]
        for id in ids {
            if let group = GoalGroups.shownGroup(of: id, membership: membership, key: { SidebarOrder.key(host: hostID, goal: $0) }, parent: { p.placements[$0]?.parentID }) { shown[id] = group }
        }
        return shown
    }
    /// The group a goal shows in, by its host's index and ID; nil when it's in none.
    public static func shownGroup(_ hosts: [Host], host: Int, goal id: String) -> String? {
        guard hosts[host].projection.inGroup(id) else { return nil }
        return shownGroups(hosts, host: host, [id])[id]
    }

    /// Goals in Background (#279): those that run in the background, working or not, while
    /// they don't need you and have no problem (#295), in sidebar order, subgoals under their parent.
    public static func background(_ hosts: [Host]) -> [Node] {
        let ranked = Ranked(hosts)
        return ranked.sorted(ranked.goals.enumerated().flatMap { index, goals in
            let p = hosts[index].projection
            return ranked.tree(goals.filter { p.inBackground($0.id) }, host: index)
        })
    }

    /// How many of Background's goals are at work (#295): its top-level goals whose agents, or
    /// their subgoals' agents, are busy (`GoalPlacement.busy`). Background's header shows it.
    public static func backgroundRunning(_ hosts: [Host]) -> Int {
        background(hosts).filter { hosts[$0.host].projection.placements[$0.id]?.busy == true }.count
    }

    /// Background's closed runs (#295): goals their lead closed in the background without them
    /// ever needing you, most recently finished first across hosts, without nesting. Done
    /// leaves them out.
    public static func backgroundHistory(_ hosts: [Host]) -> [Node] {
        finished(hosts, closedInBackground: true)
    }

    /// Snoozed goals, in sidebar order.
    public static func snoozed(_ hosts: [Host]) -> [Node] {
        let ranked = Ranked(hosts)
        return ranked.sorted(ranked.goals.enumerated().flatMap { index, goals in
            ranked.tree(goals.filter { $0.status != "done" && $0.viewStatus == "snoozed" }, host: index)
        })
    }

    /// Done goals, most recently finished first across hosts, without nesting. Background
    /// runs their lead closed quietly are in `backgroundHistory` instead (#295).
    public static func done(_ hosts: [Host]) -> [Node] {
        finished(hosts, closedInBackground: false)
    }
    private static func finished(_ hosts: [Host], closedInBackground: Bool) -> [Node] {
        let ranked = Ranked(hosts)
        return ranked.goals.enumerated()
            .flatMap { index, goals in goals.filter { $0.status == "done" && $0.closedInBackground == closedInBackground }.map { (index, $0) } }
            .sorted { $0.1.finishedAt > $1.1.finishedAt }
            .map { ranked.node($0.0, $0.1.id, children: nil) }
    }

    /// The project grouping: each host's projects in its order, then one "No project"
    /// section with every host's open goals that have none, all in sidebar order. Goals
    /// in Background have their own section there too (`background`).
    public static func projectSections(_ hosts: [Host]) -> [ProjectSection] {
        let ranked = Ranked(hosts)
        var sections: [ProjectSection] = [], unassigned: [Node] = []
        for (index, goals) in ranked.goals.enumerated() {
            let p = hosts[index].projection, active = goals.filter { $0.status != "done" && !p.inBackground($0.id) }
            for project in p.projects {
                let members = active.filter { $0.projectIDs.first == project.id }
                if !members.isEmpty { sections.append(ProjectSection(host: index, projectID: project.id, nodes: ranked.tree(members, host: index))) }
            }
            unassigned += ranked.tree(active.filter { $0.projectIDs.isEmpty }, host: index)
        }
        if !unassigned.isEmpty { sections.append(ProjectSection(host: 0, projectID: nil, nodes: ranked.sorted(unassigned))) }
        return sections
    }

    /// The Inbox picker offers the goal sections from both sidebar grouping modes.
    public static func inboxScopes(_ hosts: [Host], remoteNames: [String: String] = [:]) -> [InboxSession.Scope] {
        func scope(_ id: String, _ title: String, _ kind: InboxSession.Scope.Kind, _ nodes: [Node]) -> InboxSession.Scope {
            var keys = Set<String>()
            func collect(_ node: Node) {
                keys.insert(node.key)
                node.children?.forEach(collect)
            }
            nodes.forEach(collect)
            return InboxSession.Scope(id: id, title: title, kind: kind, goalKeys: keys)
        }

        var options = statusSections(hosts).compactMap { section -> InboxSession.Scope? in
            if let group = section.group { return scope("group:" + group.id, group.name, .group, section.nodes) }
            if let phase = section.phase { return scope("status:" + section.id, phase.title, .status, section.nodes) }
            return nil
        }
        let background = background(hosts), closed = backgroundHistory(hosts)
        if !background.isEmpty || !closed.isEmpty { options.append(scope("status:background", "Background", .status, background)) }
        if !closed.isEmpty { options.append(scope("status:closedRuns", "Closed runs", .status, closed)) }
        let snoozed = snoozed(hosts), done = done(hosts)
        if !snoozed.isEmpty { options.append(scope("status:snoozed", "Snoozed", .status, snoozed)) }
        if !done.isEmpty { options.append(scope("status:done", "Done", .status, done)) }

        options += projectSections(hosts).compactMap { section in
            guard let id = section.projectID else { return scope("project:none", "No project", .project, section.nodes) }
            let host = hosts[section.host]
            guard let project = host.projection.projects.first(where: { $0.id == id }) else { return nil }
            let key = "project:" + SidebarOrder.key(host: host.id, goal: id)
            let title = host.id.map { project.name + " (" + (remoteNames[$0] ?? $0) + ")" } ?? project.name
            return scope(key, title, .project, section.nodes)
        }
        return options
    }

    /// Goals whose title or detail contains `query`, in sidebar order, without nesting.
    public static func search(_ hosts: [Host], query: String) -> [Node] {
        let ranked = Ranked(hosts)
        return ranked.sorted(ranked.goals.enumerated().flatMap { index, goals in
            goals.filter { $0.title.localizedCaseInsensitiveContains(query) || $0.detail.localizedCaseInsensitiveContains(query) }
                .map { ranked.node(index, $0.id, children: nil) }
        })
    }

    /// The goals that need you, in the order the merged sidebar shows them: the groups
    /// (#373), then Needs you, each a goal and then its subgoals. ⌘J goes down this list. With
    /// one host it's that host's `WorkspaceProjection.needsYouRows`.
    public static func needsYouRows(_ hosts: [Host]) -> [String] {
        var rows: [String] = []
        func visit(_ node: Node) {
            if hosts[node.host].projection.placements[node.id]?.phase == .needsYou { rows.append(node.id) }
            node.children?.forEach(visit)
        }
        for section in statusSections(hosts) where section.group != nil || section.phase == .needsYou { section.nodes.forEach(visit) }
        return rows
    }

    /// Whether a drag out of a group can also order the source beside this status row.
    /// On other rows the drop only removes membership, preserving the goal's natural section.
    public static func areStatusPeersAfterUngrouping(_ source: String, _ target: String, in hosts: [Host]) -> Bool {
        let sourceHost = SidebarOrder.host(source), targetHost = SidebarOrder.host(target)
        guard let sourceProjection = hosts.first(where: { $0.id == sourceHost })?.projection,
              let targetProjection = hosts.first(where: { $0.id == targetHost })?.projection,
              let sourceGoal = sourceProjection.placements[SidebarOrder.goalID(source)],
              let targetGoal = targetProjection.placements[SidebarOrder.goalID(target)],
              isOpen(sourceGoal), isOpen(targetGoal),
              !sourceProjection.inGroup(sourceGoal.id, ignoringMembershipOf: sourceGoal.id),
              !targetProjection.inGroup(targetGoal.id) else { return false }
        let background = sourceProjection.inBackground(sourceGoal.id, ignoringMembershipOf: sourceGoal.id)
        guard background == targetProjection.inBackground(targetGoal.id) else { return false }

        // A visible parent keeps its child under it, even when their phases differ.
        func parentKey(_ goal: GoalPlacement, host: String?, projection: WorkspaceProjection, ignoring ignored: String?) -> String? {
            guard let id = goal.parentID, let parent = projection.placements[id], isOpen(parent),
                  !projection.inGroup(id, ignoringMembershipOf: ignored),
                  projection.inBackground(id, ignoringMembershipOf: ignored) == background else { return nil }
            return SidebarOrder.key(host: host, goal: id)
        }
        let sourceParent = parentKey(sourceGoal, host: sourceHost, projection: sourceProjection, ignoring: sourceGoal.id)
        let targetParent = parentKey(targetGoal, host: targetHost, projection: targetProjection, ignoring: nil)
        guard sourceParent == targetParent else { return false }
        return sourceParent != nil || background || sourceGoal.phase == targetGoal.phase
    }

    /// The keys Move Up/Down moves a goal among, in sidebar order: the open goals with
    /// the same parent (on the same host for a subgoal, any host's for a top-level goal)
    /// that are in its group with it (#373), or in Background with it, or else in its status. Empty for a done goal.
    public static func peers(_ hosts: [Host], host: Int, goal id: String) -> [String] {
        let projection = hosts[host].projection
        guard let goal = projection.placements[id], goal.status != "done" else { return [] }
        if let group = shownGroup(hosts, host: host, goal: id) {
            let key = SidebarOrder.key(host: hosts[host].id, goal: id)
            func siblings(in nodes: [Node]) -> [String]? {
                if nodes.contains(where: { $0.key == key }) { return nodes.map(\.key) }
                return nodes.lazy.compactMap { $0.children.flatMap(siblings) }.first
            }
            let nodes = statusSections(hosts).first { $0.group?.id == group }?.nodes ?? []
            return siblings(in: nodes) ?? []
        }
        let background = projection.inBackground(id), ranked = Ranked(hosts)
        return ranked.goals.enumerated().flatMap { index, goals -> [String] in
            guard goal.parentID == nil || index == host else { return [] }
            let p = hosts[index].projection
            let candidates = goals.filter { $0.status != "done" && $0.parentID == goal.parentID && p.inBackground($0.id) == background }
            let shown = shownGroups(hosts, host: index, candidates.map(\.id))
            return candidates.filter { (!p.inGroup($0.id) || shown[$0.id] == nil) && (background || $0.phase == goal.phase) }
                .map { ranked.key(index, $0.id) }
        }.sorted { ranked.position($0) < ranked.position($1) }
    }
}

/// One row of the goals' outline as the sidebar's `OutlineGroup` lists it (#309, #312): a goal,
/// whose subgoals are its children behind the disclosure caret, or one of the goal's reviews.
/// A review is a row at its goal's own level, after the goal's subgoals, so it shows whether or
/// not they do and no review makes a caret; the sidebar indents it by one level. Reviews follow
/// the subgoals because an outline view lists a row's children right under it: anything
/// between a goal and its subgoals would be behind the same caret.
public struct OutlineItem<Goal>: Identifiable {
    public enum Kind {
        case goal(Goal)
        /// `last`: the goal's last review, the end of the goal's rows, where a drop goes after it.
        case review(Goal, SidebarReview, last: Bool)
    }
    /// The identity of the rendered outline row. Reviews occupy the same slots when
    /// reordered (#451), so the outline keeps its rows, scroll position and layout.
    public enum RowID: Hashable {
        case goal(String)
        case review(goalID: String, position: Int)
    }
    /// The goal's ID, or `review:` and the guide's.
    public let id: String
    public let rowID: RowID
    public let kind: Kind
    /// The goal's subgoals' items; nil for a goal without subgoals and for a review, so neither has a caret.
    public let children: [OutlineItem]?

    public static func items(_ goals: [Goal], id: (Goal) -> String, children: (Goal) -> [Goal]?, reviews: (Goal) -> [SidebarReview]) -> [OutlineItem] {
        goals.flatMap { goal -> [OutlineItem] in
            let goalID = id(goal), listed = reviews(goal)
            let row = OutlineItem(id: goalID, rowID: .goal(goalID), kind: .goal(goal),
                                  children: children(goal).map { items($0, id: id, children: children, reviews: reviews) })
            return [row] + listed.enumerated().map { position, review in
                OutlineItem(id: "review:" + review.id, rowID: .review(goalID: goalID, position: position),
                            kind: .review(goal, review, last: position == listed.count - 1), children: nil)
            }
        }
    }
    /// The rows shown, top to bottom, which is the order ↑ and ↓ go through them (#309):
    /// `expanded` says which goals' subgoals show.
    public static func rows(_ items: [OutlineItem], expanded: (Goal) -> Bool) -> [OutlineItem] {
        items.flatMap { item -> [OutlineItem] in
            guard case .goal(let goal) = item.kind, let children = item.children, expanded(goal) else { return [item] }
            return [item] + rows(children, expanded: expanded)
        }
    }
}
