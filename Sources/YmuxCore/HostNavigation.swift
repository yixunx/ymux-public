import Foundation

/// ⇧⌘J, ⌘P and back/forward across this Mac's goals and its remote hosts' (remote plan,
/// step 6c). Hosts are listed in the order the window resolves a goal: this Mac first,
/// then each remote host in Settings order. A goal belongs to the first host that has
/// it, as `NextWorkspaceView.host(of:local:)` and `RemoteHosts.host(forGoal:)` decide, so
/// a later host's copy of a goal ID (only a copy of the same data would have one) and
/// everything that would open it is left out.
public enum HostNavigation {
    /// One remote host's view, with the ID the app finds it by and its name.
    public struct Remote {
        public let hostID: String
        public let name: String
        public let view: WorkspaceView
        public init(hostID: String, name: String, view: WorkspaceView) { self.hostID = hostID; self.name = name; self.view = view }
    }

    /// The goal IDs each remote host shows, after the hosts before it took theirs.
    /// A goal that moved away or is still arriving (#307) yields to another host's copy.
    public static func ownedGoalIDs(local: WorkspaceView, remotes: [Remote]) -> [String: Set<String>] {
        func yields(_ goal: Goal) -> Bool { goal.move.map { $0.stage != .leaving } ?? false }
        var claimed = Set((local.state.goals ?? []).filter { !yields($0) }.map(\.id))
        var owned: [String: Set<String>] = [:]
        for remote in remotes where owned[remote.hostID] == nil {
            let goals = Set((remote.view.state.goals ?? []).filter { !yields($0) }.map(\.id)).subtracting(claimed)
            owned[remote.hostID] = goals
            claimed.formUnion(goals)
        }
        claimed.formUnion((local.state.goals ?? []).map(\.id))
        for remote in remotes {
            let goals = Set((remote.view.state.goals ?? []).filter(yields).map(\.id)).subtracting(claimed)
            owned[remote.hostID, default: []].formUnion(goals)
            claimed.formUnion(goals)
        }
        return owned
    }

    /// ⇧⌘J's items on every host, oldest first. This Mac's are `local.needsYouItems()`
    /// unchanged; a remote host's carry its `hostID`. A remote question is kept only when
    /// its agent belongs to a goal that host shows (`pageGoalID(ofSession:)`): a remote
    /// agent is reached through its goal's page.
    public static func needsYouItems(local: WorkspaceView, remotes: [Remote]) -> [NeedsYouItem] {
        var items = local.needsYouItems()
        let owned = ownedGoalIDs(local: local, remotes: remotes)
        var seen = Set<String>()
        for remote in remotes where seen.insert(remote.hostID).inserted {
            let goals = owned[remote.hostID] ?? []
            for item in remote.view.needsYouItems() {
                switch item.kind {
                case .action(let goalID, _), .localTask(let goalID, _): guard goals.contains(goalID) else { continue }
                case .attention(let sessionID, _): guard let goalID = remote.view.pageGoalID(ofSession: sessionID), goals.contains(goalID) else { continue }
                }
                items.append(NeedsYouItem(kind: item.kind, date: item.date, hostID: remote.hostID))
            }
        }
        return NeedsYouCycle.ordered(items)
    }

    /// ⇧⌘J's stops on every host, down the sidebar's rows that need you. `rows` are the
    /// merged sidebar's (`MergedSidebar.needsYouRows`), where every host's goals share
    /// the sections (#274): the groups (#373) on all hosts, then Needs you on all hosts.
    public static func needsYouStops(local: WorkspaceView, remotes: [Remote], rows: [String]) -> [NeedsYouStop] {
        let items = needsYouItems(local: local, remotes: remotes)
        var views: [String: WorkspaceView] = ["": local]
        for remote in remotes where views[remote.hostID] == nil { views[remote.hostID] = remote.view }
        return NeedsYouCycle.stops(items, rows: rows) { item in
            switch item.kind {
            case .action(let goalID, _), .localTask(let goalID, _): return goalID
            case .attention(let sessionID, _): return views[item.hostID ?? ""]?.pageGoalID(ofSession: sessionID)
            }
        }
    }

    /// ⌘P's candidates on every host: this Mac's (projects, goals, pages, agents), then
    /// each remote host's goals and live agents, which say "on <host name>" and carry
    /// the host's ID. With an empty query, `recent` target IDs come first; a goal's ID is
    /// the same on any host, so a remote goal is a recent like a local one.
    public static func switcherTargets(local: WorkspaceView, remotes: [Remote], recent: [String] = [], current: String? = nil) -> [NavigationTarget] {
        var targets = local.switcherCandidates()
        var sessionIDs = Set(local.state.sessions.map(\.id))
        let owned = ownedGoalIDs(local: local, remotes: remotes)
        var seen = Set<String>()
        for remote in remotes where seen.insert(remote.hostID).inserted {
            let goals = owned[remote.hostID] ?? []
            let place = "on " + remote.name
            for var target in remote.view.navigationTargets() where target.kind == .goal && goals.contains(target.targetID) {
                target.subtitle = target.subtitle.isEmpty ? place : target.subtitle + " · " + place
                target.hostID = remote.hostID
                targets.append(target)
            }
            for var target in remote.view.agentTargets() {
                guard let goalID = remote.view.pageGoalID(ofSession: target.targetID), goals.contains(goalID),
                      sessionIDs.insert(target.targetID).inserted else { continue }
                target.subtitle += " · " + place
                target.hostID = remote.hostID
                targets.append(target)
            }
        }
        return NavigationRecents.order(targets, recent: recent, current: current)
    }
}

extension WorkspaceView {
    /// The goal whose page shows an agent: its side chat's, the goal it leads, or the
    /// goal it works on, whichever this host has first; else an open goal it owns.
    public func pageGoalID(ofSession id: String) -> String? {
        guard let session = session(id) else { return nil }
        let goals = state.goals ?? []
        let linked = [session.sideChatGoalID, session.coordinatorGoalID, session.goalID].compactMap { $0 }
        if let id = linked.first(where: { id in goals.contains { $0.id == id } }) { return id }
        return goals.first { $0.managerID == session.id && $0.status != "done" }?.id
    }
}
