import Foundation

public struct NavigationTarget: Identifiable, Equatable {
    /// A page is a fixed sidebar destination; its `targetID` is `overviewPage`, `managerPage`, `quickChatPage` or `scheduledGoalsPage`.
    public enum Kind: String { case project, goal, session, page }
    public var kind: Kind
    public var targetID: String
    public var title: String
    public var subtitle: String
    public var iconSymbol: String
    /// A goal's phase title (Needs you, Working, Waiting, Idle, Snoozed, Done).
    public var status: String?
    /// The remote host a goal or agent is on (`RemoteHostConfig.id`); nil for this Mac's (step 6c).
    public var hostID: String?
    /// Not the host: a goal's ID is the same wherever it's shown, so it's one recent.
    public var id: String { kind.rawValue + ":" + targetID }
    public init(kind: Kind, targetID: String, title: String, subtitle: String, iconSymbol: String? = nil, status: String? = nil, hostID: String? = nil) {
        self.kind = kind; self.targetID = targetID; self.title = title; self.subtitle = subtitle; self.status = status; self.hostID = hostID
        self.iconSymbol = iconSymbol ?? (kind == .project ? "folder" : kind == .session ? "terminal" : kind == .page ? "rectangle.stack" : "scope")
    }
    public static let overviewPage = "overview", managerPage = "manager", quickChatPage = "quickChat", scheduledGoalsPage = "scheduledGoals"
    public static let scheduledGoalsIcon = "calendar.badge.clock"
    /// What the switcher shows beside a result.
    public var kindLabel: String {
        switch kind {
        case .project: "Project"
        case .goal: status ?? "Goal"
        case .session: "Agent"
        case .page: "Page"
        }
    }
}

/// Built when the switcher opens or its catalog changes. Keystrokes only search
/// these normalized strings; they never discover folders or persist workspace state.
public struct NavigationSearchIndex {
    private struct Entry { var target: NavigationTarget; var title: String; var context: String }
    private var entries: [Entry]
    public init(_ targets: [NavigationTarget]) {
        entries = targets.map { Entry(target: $0, title: Self.normalize($0.title), context: $0.kind == .project ? "" : Self.normalize($0.subtitle)) }
    }
    public func search(_ query: String, limit: Int = 80) -> (targets: [NavigationTarget], total: Int) {
        let query = Self.normalize(query).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return (Array(entries.prefix(max(0, limit))).map(\.target), entries.count) }
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
        var matches: [(Int, Int)] = []
        for (index, entry) in entries.enumerated() {
            var score = 0
            for token in tokens {
                let title = Self.score(token, in: entry.title)
                let context = Self.score(token, in: entry.context).map { $0 + 60 }
                guard let best = [title, context].compactMap({ $0 }).min() else { score = -1; break }
                score += best
            }
            if score >= 0 { matches.append((entry.title == query ? -1 : score, index)) }
        }
        matches.sort { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
        return (matches.prefix(max(0, limit)).map { entries[$0.1].target }, matches.count)
    }
    private static func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
    private static func score(_ needle: String, in text: String) -> Int? {
        if text == needle { return 0 }
        if text.hasPrefix(needle) { return 10 }
        if text.contains(needle) { return 30 }
        var position = needle.startIndex, skipped = 0
        for character in text {
            if character == needle[position] {
                position = needle.index(after: position)
                if position == needle.endIndex { return 100 + min(skipped, 50) + min(text.count - needle.count, 50) }
            } else { skipped += 1 }
        }
        return nil
    }
}

@MainActor extension Coordinator {
    public func sidebarGoals(status: String, owner: String, query: String, hierarchy: String) -> [Goal] {
        let source = hierarchy == "all" || !query.isEmpty ? prioritizedGoals : goalRoots
        return source.filter { goal in
            (status == "all" || goalViewStatus(goal) == status || !goalInputSessions(goal).isEmpty) &&
            (owner.isEmpty || goalFamily(goal).contains { $0.managerID == owner || $0.originManagerID == owner }) &&
            (query.isEmpty || goal.title.localizedCaseInsensitiveContains(query))
        }
    }
    /// Children are visible through their root in the tree. Collapsed groups and
    /// paging are expanded by the view and do not require clearing filters.
    public func sidebarCanRevealGoal(_ id: String, status: String, owner: String, query: String, hierarchy: String) -> Bool {
        let row = hierarchy == "top" && query.isEmpty ? goalRootID(id) : id
        return sidebarGoals(status: status, owner: owner, query: query, hierarchy: hierarchy).contains { $0.id == row }
    }
    public func navigationTargets() -> [NavigationTarget] { view.navigationTargets() }
    public func switcherTargets(recent: [String] = [], current: String? = nil) -> [NavigationTarget] { view.switcherTargets(recent: recent, current: current) }
    public func goals(inProject id: String) -> [Goal] { view.goals(inProject: id) }
}

extension WorkspaceView {
    public func navigationTargets() -> [NavigationTarget] {
        let names = Dictionary(projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let icons = Dictionary(projects.map { project in
            (project.id, ProjectIcon.named(state.projectIcons?[project.id]) ?? ProjectIcon.named(project.suggestedIconID) ?? ProjectIcon.suggest(name: project.name))
        }, uniquingKeysWith: { first, _ in first })
        let projects = projects.map { projectTarget($0, icon: icons[$0.id]) }
        let goals = orderedGoals.sorted { lhs, rhs in
            func rank(_ goal: Goal) -> Int { goalViewStatus(goal) == "done" ? 2 : goalViewStatus(goal) == "snoozed" ? 1 : 0 }
            return rank(lhs) < rank(rhs)
        }.map { goal in
            let context = goalProjectIDs(goal).map { names[$0] ?? URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: " · ")
            return NavigationTarget(kind: .goal, targetID: goal.id, title: goal.title, subtitle: goalViewStatus(goal) == "active" ? context : "\(goalViewStatus(goal).capitalized) · \(context)", iconSymbol: goalProjectIDs(goal).first.flatMap { icons[$0]?.symbol } ?? goalIcon(goal).symbol, status: phase(of: goal).title)
        }
        return projects + goals
    }
    /// The projects a picker offers (#298): those not archived, or with `archived` the archived
    /// ones, which say so. ⌘P (`navigationTargets`) keeps both, so an archived project's page
    /// stays one search away.
    public func projectTargets(archived: Bool = false) -> [NavigationTarget] {
        projects.filter { isProjectArchived($0.id) == archived }.map { projectTarget($0, icon: nil) }
    }
    private func projectTarget(_ project: Project, icon: ProjectIcon?) -> NavigationTarget {
        let icon = icon ?? ProjectIcon.named(state.projectIcons?[project.id]) ?? ProjectIcon.named(project.suggestedIconID) ?? ProjectIcon.suggest(name: project.name)
        return NavigationTarget(kind: .project, targetID: project.id, title: project.name, subtitle: isProjectArchived(project.id) ? "Archived · " + project.path : project.path, iconSymbol: icon.symbol)
    }
    /// ⌘P: projects, goals, the fixed pages and live agents. With an empty query,
    /// `recent` target IDs (most recent first) are listed first. The app lists remote
    /// hosts' goals too (`HostNavigation.switcherTargets`).
    public func switcherTargets(recent: [String] = [], current: String? = nil) -> [NavigationTarget] {
        NavigationRecents.order(switcherCandidates(), recent: recent, current: current)
    }
    /// ⌘P's targets on this host, before recents are moved up.
    public func switcherCandidates() -> [NavigationTarget] {
        var pages = [NavigationTarget(kind: .page, targetID: NavigationTarget.overviewPage, title: "Overview", subtitle: "Every agent on one canvas", iconSymbol: "square.grid.3x1.below.line.grid.1x2")]
        if topManager != nil { pages.append(NavigationTarget(kind: .page, targetID: NavigationTarget.managerPage, title: "Goal manager", subtitle: "Routes requests across projects", iconSymbol: "sparkles")) }
        pages.append(NavigationTarget(kind: .page, targetID: NavigationTarget.quickChatPage, title: "Quick chat", subtitle: "A goal-free agent for quick questions", iconSymbol: "bubble.left.and.text.bubble.right"))
        pages.append(NavigationTarget(kind: .page, targetID: NavigationTarget.scheduledGoalsPage, title: "Scheduled goals", subtitle: "Goals ymux creates at times you choose", iconSymbol: NavigationTarget.scheduledGoalsIcon))
        return navigationTargets() + pages + agentTargets()
    }
    /// ⌘P's live agents: name, phase and the goal (or project) each works in.
    public func agentTargets() -> [NavigationTarget] {
        let goalTitles = Dictionary((state.goals ?? []).map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        let names = Dictionary(projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return state.sessions.filter { !$0.archived && !$0.isHistoryOnly }.map { session -> NavigationTarget in
            let goalID = session.coordinatorGoalID ?? session.goalID ?? session.sideChatGoalID
            let place = goalID.flatMap { goalTitles[$0] } ?? names[session.projectID] ?? URL(fileURLWithPath: session.projectID).lastPathComponent
            let name = session.isQuickChat ? "Quick chat · " + quickChatDescription(session.id) : session.coordinatorGoalID == nil && !session.isSideChat ? session.title : agentName(session) + " · " + session.title
            return NavigationTarget(kind: .session, targetID: session.id, title: name, subtitle: phase(of: session).title + " · " + place)
        }
    }
    public func goals(inProject id: String) -> [Goal] {
        orderedGoals.filter { goalProjectIDs($0).contains(id) }
    }
}
