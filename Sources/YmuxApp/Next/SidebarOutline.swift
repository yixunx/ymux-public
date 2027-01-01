import AppKit
import SwiftUI
import YmuxCore

/// The sidebar's rows in an AppKit outline view instead of SwiftUI's `List`. Each row is its
/// own small hosting view showing the same SwiftUI row as before, so a goal's change redraws
/// that row only (its view observes the goal's `GoalCell`), as in the list. What the list did
/// on top of that is gone: there, any row's change made SwiftUI compare every row of the list
/// again and lay out the whole window, about 30 ms of the main thread for one goal's mark,
/// which held up the keys typed meanwhile.
///
/// The outline keeps one item per row (`SidebarOutlineItem`) by a stable ID. When the
/// projections change, it builds the rows' description (`SidebarTree`) again and changes only
/// what differs: rows inserted and removed where a section's or a goal's children changed,
/// rows whose description changed shown again, sections and goals expanded or collapsed.
struct SidebarOutline: NSViewRepresentable {
    let model: any WorkspaceHost
    let remotes: [RemoteHost]
    @Binding var destination: Destination?
    let selected: Destination?
    let grouping: String
    let sections: SidebarSectionState
    let memory: SidebarMemory
    let theme: WorkspaceTheme
    let inbox: InboxController
    let enterInbox: () -> Void
    let drag: GoalSidebarDrag
    let reviewDrag: ReviewDrag
    /// Shows or hides a section, as its header's click does.
    let setOpen: (SidebarSection, Bool) -> Void
    /// Done's and Closed runs' Show more.
    let showMore: (SidebarMore) -> Void
    var managerAction: (WorkspaceAction) -> Void = { _ in }

    func makeCoordinator() -> SidebarOutlineController { SidebarOutlineController() }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }
    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.configure(self) }
}

/// A section the user can show or hide: by its key in `nextCollapsedSections` (the statuses,
/// groups, projects, Questions from agents), or one of the sections with a setting of its own.
enum SidebarSection: Hashable {
    case collapsible(String), snoozed, done, background, closedRuns
}

enum SidebarMore: Hashable { case done, closedRuns }

/// Which sections are open, and how many of Done's and Closed runs' goals show.
struct SidebarSectionState: Equatable {
    var collapsed: Set<String>
    var snoozed: Bool
    var done: Bool
    var background: Bool
    var closedRuns: Bool
    var doneLimit: Int
    var closedLimit: Int
    func isOpen(_ section: SidebarSection) -> Bool {
        switch section {
        case .collapsible(let key): return !collapsed.contains(key)
        case .snoozed: return snoozed
        case .done: return done
        case .background: return background
        case .closedRuns: return closedRuns
        }
    }
}

/// What one row shows. Two rows with the same description look the same, so an item whose
/// description didn't change keeps its row as it is.
enum SidebarRow: Equatable {
    /// The top buttons, in one row of their own (#489).
    case navigation(SidebarNavSpec)
    case manager, managerConversation(String), quickChat, chat(String?, String?)
    /// A question from an agent outside any goal.
    case question(Session.Ref)
    case header(SidebarHeader)
    case goal(SidebarGoalSpec)
    case review(SidebarReviewSpec)
    /// An empty group's hint, by group ID (#373).
    case emptyGroup(String)
    case showMore(SidebarMore)

    var destination: Destination? {
        switch self {
        case .manager: return .manager
        case .managerConversation(let id): return .managerConversation(id)
        case .quickChat: return .quickChat
        case .chat(let host, let id): return .chat(host, id)
        case .goal(let goal): return .goal(goal.id)
        case .review(let review): return .review(goal: review.goalID, guide: review.review.id)
        // Its buttons select their pages themselves; the row itself never is.
        case .navigation, .question, .header, .emptyGroup, .showMore: return nil
        }
    }
}

enum SidebarNav: CaseIterable, Hashable {
    case inbox, overview, newGoal, scheduled
    var destination: Destination? {
        switch self {
        case .inbox: return nil
        case .overview: return .overview
        case .newGoal: return .newGoal
        case .scheduled: return .scheduledGoals
        }
    }
}

/// The four top buttons, and which of them is the page the window shows.
struct SidebarNavSpec: Equatable {
    let items = SidebarNav.allCases
    let selected: SidebarNav?
    init(selected: Destination?) {
        self.selected = selected.flatMap { page in SidebarNav.allCases.first { $0.destination == page } }
    }
    /// The pages the keyboard steps through, in order: every button but Inbox.
    var destinations: [Destination] { items.compactMap(\.destination) }
}

struct SidebarHeader: Equatable {
    enum Kind: Equatable {
        case questions, phase(GoalPhase), group(GoalGroup), background(running: Int), closedRuns, snoozed, done
        /// A project's section; `host` indexes this Mac and the remote hosts, as `MergedSidebar.Node.host` does.
        case project(host: Int, Project, archived: Bool)
        case noProject
    }
    let kind: Kind
    let count: Int?
    let section: SidebarSection
    let open: Bool
    /// A goal dropped on it leaves its group (#375).
    var ungroup = false
}

struct SidebarGoalSpec: Equatable {
    let host: Int
    let id: String
    /// Its `SidebarOrder` key.
    let key: String
    /// It moves by its icon and takes drops: not in Done and Closed runs.
    let draggable: Bool
    var dropOnly: GoalDropRegion.Region.Edge?
    /// The group whose top-level row this is (#373).
    var group: String?
    var allowsUngroup = false
}

struct SidebarReviewSpec: Equatable {
    let host: Int
    let goalID: String
    let goalKey: String
    let review: SidebarReview
    let canReorder: Bool
    /// The goal's last review: a drop on it goes after the goal.
    let last: Bool
    let goalDone: Bool
    var group: String?
    var allowsUngroup = false
    let selected: Bool
}

/// One row as the tree builder describes it.
struct SidebarSpec {
    let id: String
    let row: SidebarRow
    var children: [SidebarSpec] = []
    var open = false
    /// The keys of the goals a drop on this row is placed among.
    var peers: [String] = []
}

/// The keys of the goals shown beside a row, which a drop on it is placed among
/// (`GoalDropRegion`). The outline updates them in place, so a goal moving doesn't make every
/// row beside it draw again.
@MainActor final class SidebarPeers {
    var ids: [String] = []
}

@MainActor final class SidebarOutlineItem: NSObject {
    let id: String
    var row: SidebarRow
    var children: [SidebarOutlineItem] = []
    var open = false
    var level = 0
    weak var parent: SidebarOutlineItem?
    let peers = SidebarPeers()
    weak var cell: SidebarCellView?
    /// The row's height, measured for `measuredWidth` (and a goal's row for `measuredGoal`).
    var height: CGFloat?
    var measuredWidth: CGFloat = 0
    var measuredGoal: GoalSummary?
    init(id: String, row: SidebarRow) { self.id = id; self.row = row }
    var isNavigation: Bool { if case .navigation = row { return true }; return false }
}

/// Builds the sidebar's rows from the projections: the same sections, goals, reviews and
/// order the list had. It reads the projections' sections and placements, not the goals'
/// summaries, which their rows observe themselves.
@MainActor struct SidebarTree {
    let model: any WorkspaceHost
    let remotes: [RemoteHost]
    let grouping: String
    let sections: SidebarSectionState
    let expanded: Set<String>
    let selected: Destination?

    private var hosts: [any WorkspaceHost] { [model] + remotes }
    private var sidebarHosts: [MergedSidebar.Host] {
        [MergedSidebar.Host(model.projection, id: nil)] + remotes.map { MergedSidebar.Host($0.projection, id: $0.config.id) }
    }
    private var local: Coordinator? { model as? Coordinator }

    func specs() -> [SidebarSpec] {
        let projection = model.projection
        var specs = [SidebarSpec(id: "navigation", row: .navigation(SidebarNavSpec(selected: selected)))]
        for (index, id) in projection.managerIDs.enumerated() {
            specs.append(SidebarSpec(id: "nav:manager:" + id, row: index == 0 ? .manager : .managerConversation(id)))
        }
        specs.append(SidebarSpec(id: "nav:quickChat", row: .quickChat))
        for id in projection.quickChatIDs.dropFirst() {
            specs.append(SidebarSpec(id: "nav:quickChat:" + id, row: .chat(nil, id)))
        }
        for remote in remotes where remote.hello?.supports(.quickChat) == true {
            let key = "nav:quickChat:" + remote.config.id
            let ids = remote.projection.quickChatIDs
            if ids.isEmpty { specs.append(SidebarSpec(id: key, row: .chat(remote.config.id, nil))) }
            for id in ids {
                specs.append(SidebarSpec(id: key + ":" + id, row: .chat(remote.config.id, id)))
            }
        }
        if !projection.unfiledInputSessions.isEmpty {
            specs.append(header(.questions, nil, .collapsible("questions"),
                                children: projection.unfiledInputSessions.map { SidebarSpec(id: "q:" + $0.id, row: .question($0)) }))
        }
        specs += grouping == "project" ? byProject() : byStatus()
        return specs
    }

    private func header(_ kind: SidebarHeader.Kind, _ count: Int?, _ section: SidebarSection, ungroup: Bool = false, children: [SidebarSpec], peers: [String] = []) -> SidebarSpec {
        let key: String = {
            switch section {
            case .collapsible(let key): return key
            case .snoozed: return "snoozed"
            case .done: return "done"
            case .background: return "background"
            case .closedRuns: return "closedRuns"
            }
        }()
        let open = sections.isOpen(section)
        return SidebarSpec(id: "s:" + key, row: .header(SidebarHeader(kind: kind, count: count, section: section, open: open, ungroup: ungroup)),
                           children: children, open: open, peers: peers)
    }

    private func nodes(_ merged: [MergedSidebar.Node]) -> [GoalNode] {
        let hosts = hosts
        func node(_ n: MergedSidebar.Node) -> GoalNode? {
            let host = hosts[n.host]
            guard let goal = host.projection.placements[n.id] else { return nil }
            return GoalNode(goal: goal, host: host, hostIndex: n.host, key: n.key, children: n.children.map { $0.compactMap(node) }, reviews: n.reviews)
        }
        return merged.compactMap(node)
    }

    private func byStatus() -> [SidebarSpec] {
        let sidebarHosts = sidebarHosts
        var specs: [SidebarSpec] = []
        // The user's groups come first, and their goals stay in them while their status
        // changes (#373; Starred before them, #214).
        for section in MergedSidebar.statusSections(sidebarHosts) {
            let members = nodes(section.nodes)
            if let group = section.group {
                let key = "group:" + group.id
                let children = members.isEmpty ? [SidebarSpec(id: "e:" + group.id, row: .emptyGroup(group.id))] : outline(members, scope: key, group: group.id)
                specs.append(header(.group(group), members.count, .collapsible(key), children: children, peers: members.map(\.key)))
            } else if let phase = section.phase {
                let key = "status:\(phase)"
                specs.append(header(.phase(phase), members.count, .collapsible(key), ungroup: true, children: outline(members, scope: key, allowsUngroup: true)))
            }
        }
        specs += background(allowsUngroup: true)
        let snoozed = nodes(MergedSidebar.snoozed(sidebarHosts))
        if !snoozed.isEmpty {
            specs.append(header(.snoozed, snoozed.count, .snoozed, ungroup: true, children: outline(snoozed, scope: "snoozed", allowsUngroup: true)))
        }
        let done = nodes(MergedSidebar.done(sidebarHosts))
        if !done.isEmpty {
            specs.append(header(.done, done.count, .done, ungroup: true, children: plain(done, scope: "done", limit: sections.doneLimit, more: .done)))
        }
        return specs
    }

    private func byProject() -> [SidebarSpec] {
        var specs: [SidebarSpec] = []
        for section in MergedSidebar.projectSections(sidebarHosts) {
            let members = nodes(section.nodes)
            if let projectID = section.projectID, let project = hosts[section.host].projection.projects.first(where: { $0.id == projectID }) {
                // A remote host's project is its own (a folder on that host), keyed by host.
                let remote = section.host == 0 ? nil : remotes[section.host - 1]
                let key = (remote.map { "remote:" + $0.config.id + ":" } ?? "") + "project:" + project.id
                // An archived project's open goals keep their section (#298); the header says it's archived.
                let archived = hosts[section.host].projection.archivedProjectIDs.contains(project.id)
                specs.append(header(.project(host: section.host, project, archived: archived), members.count, .collapsible(key), children: outline(members, scope: key)))
            } else if section.projectID == nil {
                specs.append(header(.noProject, members.count, .collapsible("noProject"), children: outline(members, scope: "noProject")))
            }
        }
        specs += background(allowsUngroup: false)
        return specs
    }

    /// Goals that run in the background (#279), working or not, until they need you or have a
    /// problem (#295), in both groupings, then the runs their lead closed with nothing for you,
    /// newest first, in a section of their own under it while Background is open (#327).
    private func background(allowsUngroup: Bool) -> [SidebarSpec] {
        let hosts = sidebarHosts
        let members = nodes(MergedSidebar.background(hosts)), closed = nodes(MergedSidebar.backgroundHistory(hosts))
        guard !members.isEmpty || !closed.isEmpty else { return [] }
        var specs = [header(.background(running: MergedSidebar.backgroundRunning(hosts)), members.count, .background, ungroup: allowsUngroup,
                            children: outline(members, scope: "background", allowsUngroup: allowsUngroup))]
        if sections.background && !closed.isEmpty {
            specs.append(header(.closedRuns, closed.count, .closedRuns, children: plain(closed, scope: "closedRuns", limit: sections.closedLimit, more: .closedRuns)))
        }
        return specs
    }

    /// Done's and Closed runs' goals: rows of their own, without subgoals or reviews, that
    /// don't move, the first `limit` of them and then Show more.
    private func plain(_ nodes: [GoalNode], scope: String, limit: Int, more: SidebarMore) -> [SidebarSpec] {
        nodes.prefix(limit).map { node in
            SidebarSpec(id: "g:" + scope + "/" + node.key, row: .goal(SidebarGoalSpec(host: node.hostIndex, id: node.id, key: node.key, draggable: false)))
        } + (nodes.count > limit ? [SidebarSpec(id: "m:" + scope, row: .showMore(more))] : [])
    }

    /// Goals are reordered among the siblings they're shown with, by dragging their icon
    /// (#113), remote ones too: this Mac keeps the order (#278). A goal's reviews (#309) are rows
    /// after it and its subgoals, always shown, with no caret of their own (#312). They move
    /// with their goal. A drop on the row of a goal with reviews puts the dragged goal
    /// before it, and one on its last review after it, so nothing lands between them.
    /// In a group (`group`, #373), a goal from elsewhere dropped on a top-level row joins it there.
    private func outline(_ nodes: [GoalNode], scope: String, group: String? = nil, allowsUngroup: Bool = false) -> [SidebarSpec] {
        specs(OutlineItem.items(nodes, id: \.id, children: \.children, reviews: \.reviews), scope: scope, path: "", top: true, group: group, allowsUngroup: allowsUngroup)
    }

    private func specs(_ items: [OutlineItem<GoalNode>], scope: String, path: String, top: Bool, group: String?, allowsUngroup: Bool) -> [SidebarSpec] {
        let draggable = local != nil
        let peers = items.compactMap { item -> String? in if case .goal(let node) = item.kind { return node.key }; return nil }
        var rows: [SidebarSpec] = []
        var goalIDs: [String: String] = [:]
        for item in items {
            switch item.kind {
            case .goal(let node):
                let id = "g:" + scope + "/" + path + node.key
                goalIDs[node.id] = id
                let row = SidebarGoalSpec(host: node.hostIndex, id: node.id, key: node.key, draggable: draggable, dropOnly: node.reviews.isEmpty ? nil : .before,
                                          group: top ? group : nil, allowsUngroup: allowsUngroup)
                let children = item.children.map { specs($0, scope: scope, path: path + node.key + "/", top: false, group: nil, allowsUngroup: allowsUngroup) } ?? []
                rows.append(SidebarSpec(id: id, row: .goal(row), children: children, open: expanded.contains(node.key), peers: peers))
            case .review(let node, let review, let last):
                // Reviews keep their rows by position when they're reordered (#451).
                guard case .review(_, let position) = item.rowID else { continue }
                let host = node.host
                let row = SidebarReviewSpec(host: node.hostIndex, goalID: node.id, goalKey: node.key, review: review,
                                            canReorder: node.reviews.count > 1 && host.view.hasGoal(node.id) && host.reviewReorderUnavailable == nil,
                                            last: last, goalDone: node.goal.status == "done", group: top ? group : nil, allowsUngroup: allowsUngroup,
                                            selected: selected == .review(goal: node.id, guide: review.id))
                rows.append(SidebarSpec(id: "r:" + (goalIDs[node.id] ?? scope + "/" + path + node.key) + ":\(position)", row: .review(row), peers: peers))
            }
        }
        return rows
    }
}

/// The outline view's data source and delegate, which keeps its rows in step with the
/// projections and the sidebar's settings.
@MainActor final class SidebarOutlineController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    let scroll = NSScrollView()
    let outline = SidebarOutlineView()
    private var inputs: SidebarOutline?
    private var roots: [SidebarOutlineItem] = []
    private var items: [String: SidebarOutlineItem] = [:]
    private var loaded = false
    /// While it expands, collapses or selects rows itself, the outline's notices aren't the user's.
    private var syncing = 0
    /// While the user collapses a row, the selection the outline drops with its children isn't a choice.
    private var collapsing = 0
    /// A projection it read changed; it rebuilds when that projection's rebuild ends.
    private var dirty = false
    private var handlers: [ObjectIdentifier: (projection: WorkspaceProjection, id: Int)] = [:]
    /// How much narrower than the outline a top-level row's cell is, as AppKit lays them out.
    private var inset: CGFloat?
    private lazy var sizer: NSHostingController<AnyView> = {
        let sizer = NSHostingController(rootView: AnyView(EmptyView()))
        sizer.sizingOptions = []
        return sizer
    }()
    private var heightsPending = false
    private var pendingHeights: [SidebarOutlineItem] = []

    override init() {
        super.init()
        let column = NSTableColumn(identifier: .init("main"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        // The rows draw the selection in the theme's color whether or not the sidebar has focus (#213).
        outline.selectionHighlightStyle = .none
        outline.focusRingType = .none
        outline.rowHeight = Self.minimumRowHeight
        outline.usesAutomaticRowHeights = false
        outline.floatsGroupRows = false
        outline.indentationPerLevel = 13
        outline.autoresizesOutlineColumn = false
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.backgroundColor = .clear
        outline.allowsEmptySelection = true
        outline.dataSource = self
        outline.delegate = self
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        outline.onEndLiveResize = { [weak self] in self?.remeasureAll() }
        outline.isFullWidth = { [weak self] row in
            guard let item = self?.outline.item(atRow: row) as? SidebarOutlineItem, case .navigation = item.row else { return false }
            return true
        }
        outline.onArrow = { [weak self] down in self?.arrow(down: down) ?? false }
    }

    static let minimumRowHeight: CGFloat = 28
    private static let estimatedInset: CGFloat = 16
    /// A section header's row, as the list's. AppKit puts the space above it, as it does
    /// above any group row of a source list.
    static let headerHeight: CGFloat = 19

    private var hosts: [any WorkspaceHost] { inputs.map { [$0.model] + $0.remotes } ?? [] }
    private func host(_ index: Int) -> (any WorkspaceHost)? { hosts.indices.contains(index) ? hosts[index] : nil }

    func configure(_ inputs: SidebarOutline) {
        let previous = self.inputs
        self.inputs = inputs
        inputs.memory.controller = self
        observe([inputs.model.projection] + inputs.remotes.map(\.projection))
        if let previous, previous.theme != inputs.theme { restyle() }
        rebuild(regrouped: previous != nil && previous?.grouping != inputs.grouping)
    }

    /// Follows the rebuilds of this Mac's projection and every remote host's.
    private func observe(_ projections: [WorkspaceProjection]) {
        let wanted = Set(projections.map(ObjectIdentifier.init))
        for (key, handler) in handlers where !wanted.contains(key) { handler.projection.removeRebuildHandler(handler.id); handlers[key] = nil }
        for projection in projections where handlers[ObjectIdentifier(projection)] == nil {
            let id = projection.addRebuildHandler { [weak self] in
                guard let self, self.dirty else { return }
                self.dirty = false
                self.rebuild()
            }
            handlers[ObjectIdentifier(projection)] = (projection, id)
        }
    }

    isolated deinit { for handler in handlers.values { handler.projection.removeRebuildHandler(handler.id) } }

    private func rebuild(regrouped: Bool = false) {
        guard let inputs else { return }
        let tree = SidebarTree(model: inputs.model, remotes: inputs.remotes, grouping: inputs.grouping, sections: inputs.sections,
                               expanded: inputs.memory.expanded, selected: inputs.selected)
        // What it reads of the projections changes only in their rebuilds, which end by
        // telling it (`addRebuildHandler`): then it builds the rows again, with the new values.
        let specs = withObservationTracking { tree.specs() } onChange: { [weak self] in
            MainActor.assumeIsolated { self?.dirty = true }
        }
        apply(specs)
        if regrouped, outline.numberOfRows > 0 { outline.scrollRowToVisible(0) }
    }

    // MARK: Applying the rows

    private func apply(_ specs: [SidebarSpec]) {
        var seen = Set<String>()
        var redraw: [SidebarOutlineItem] = []
        var changed: [(item: SidebarOutlineItem, old: [SidebarOutlineItem])] = []
        var flipped: [SidebarOutlineItem] = []
        var order: [SidebarOutlineItem] = []
        let existing = items
        func reconcile(_ spec: SidebarSpec, level: Int) -> SidebarOutlineItem {
            var id = spec.id
            // An ID twice would put one item in two places; the second gets an ID of its own.
            while seen.contains(id) { id += "#" }
            seen.insert(id)
            let item: SidebarOutlineItem
            if let old = existing[id] {
                item = old
                if old.row != spec.row { item.row = spec.row; redraw.append(item) }
            } else {
                item = SidebarOutlineItem(id: id, row: spec.row)
                items[id] = item
            }
            item.level = level
            item.open = spec.open
            if item.peers.ids != spec.peers { item.peers.ids = spec.peers }
            order.append(item)
            let children = spec.children.map { reconcile($0, level: level + 1) }
            for child in children { child.parent = item }
            if children.map(\.id) != item.children.map(\.id) {
                if existing[id] != nil {
                    changed.append((item, item.children))
                    if children.isEmpty != item.children.isEmpty { flipped.append(item) }
                }
                item.children = children
            }
            return item
        }
        let oldRoots = roots
        let newRoots = specs.map { reconcile($0, level: 0) }
        for root in newRoots { root.parent = nil }
        items = items.filter { seen.contains($0.key) }
        roots = newRoots

        syncing += 1; defer { syncing -= 1 }
        if !loaded {
            loaded = true
            outline.reloadData()
        } else {
            outline.beginUpdates()
            if oldRoots.map(\.id) != newRoots.map(\.id) { update(nil, from: oldRoots, to: newRoots) }
            var reloaded = Set<ObjectIdentifier>()
            for (item, old) in changed where items[item.id] === item {
                if outline.row(forItem: item) >= 0 {
                    if outline.isItemExpanded(item) { update(item, from: old, to: item.children) }
                    else if reloaded.insert(ObjectIdentifier(item)).inserted { outline.reloadItem(item, reloadChildren: true) }
                } else if let shown = shownAncestor(of: item), reloaded.insert(ObjectIdentifier(shown)).inserted {
                    // Under a collapsed row: that row's children are loaded again when it opens.
                    outline.reloadItem(shown, reloadChildren: true)
                }
            }
            outline.endUpdates()
            // A goal that got its first subgoal or lost its last one gets or loses its caret.
            for item in flipped where outline.row(forItem: item) >= 0 { outline.reloadItem(item, reloadChildren: false) }
            if !consistent() { outline.reloadData() }
            for item in redraw { show(item) }
        }
        for item in order where !item.children.isEmpty && item.open != outline.isItemExpanded(item) {
            if item.open { outline.expandItem(item) } else { outline.collapseItem(item) }
        }
        syncSelection()
    }

    /// The nearest row on screen above a row that isn't: the collapsed row that hides it.
    private func shownAncestor(of item: SidebarOutlineItem) -> SidebarOutlineItem? {
        var current = item.parent
        while let ancestor = current, outline.row(forItem: ancestor) < 0 { current = ancestor.parent }
        return current
    }

    /// Inserts and removes the rows that differ, so the rows beside them stay as they are.
    private func update(_ parent: SidebarOutlineItem?, from old: [SidebarOutlineItem], to new: [SidebarOutlineItem]) {
        var removed = IndexSet(), inserted = IndexSet()
        for change in new.map(\.id).difference(from: old.map(\.id)) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        if !removed.isEmpty { outline.removeItems(at: removed, inParent: parent, withAnimation: []) }
        if !inserted.isEmpty { outline.insertItems(at: inserted, inParent: parent, withAnimation: []) }
    }

    /// The outline lists the rows the items describe. If an update went wrong, it reloads.
    private func consistent() -> Bool {
        func check(_ parent: SidebarOutlineItem?, _ children: [SidebarOutlineItem]) -> Bool {
            if parent != nil, !outline.isItemExpanded(parent) { return true }
            guard outline.numberOfChildren(ofItem: parent) == children.count else { return false }
            for (index, child) in children.enumerated() {
                guard outline.child(index, ofItem: parent) as? SidebarOutlineItem === child, check(child, child.children) else { return false }
            }
            return true
        }
        let ok = check(nil, roots)
        #if DEBUG
        if !ok { NSLog("ymux sidebar: the outline's rows didn't match; reloaded") }
        #endif
        return ok
    }

    /// Shows an item's new description in its row, if the row is on screen.
    private func show(_ item: SidebarOutlineItem) {
        let row = outline.row(forItem: item)
        guard row >= 0 else { return }
        if let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCellView { cell.show(content(for: item)) }
        item.height = nil
        noteHeight(item)
    }

    private func restyle() {
        let color = selectionColor
        outline.enumerateAvailableRowViews { view, row in
            (view as? SidebarRowView)?.selectionColor = color
            if let item = self.outline.item(atRow: row) as? SidebarOutlineItem, let cell = view.view(atColumn: 0) as? SidebarCellView { cell.show(self.content(for: item)) }
        }
    }

    private var selectionColor: NSColor { NSColor(inputs?.theme.selectionColor ?? .accentColor) }

    // MARK: Selection

    private func syncSelection() {
        guard let inputs else { return }
        var row = -1
        if let selected = inputs.selected {
            for item in items.values where item.row.destination == selected {
                let index = outline.row(forItem: item)
                if index >= 0 { row = index; break }
            }
        }
        guard row != outline.selectedRow else { return }
        syncing += 1; defer { syncing -= 1 }
        if row >= 0 { outline.selectRowIndexes([row], byExtendingSelection: false) } else { outline.deselectAll(nil) }
    }

    /// A click on a row's hosting view: rows that select do, as a click on the list's row did.
    func clicked(_ item: SidebarOutlineItem) {
        guard let destination = item.row.destination else { return }
        if outline.window?.firstResponder !== outline { outline.window?.makeFirstResponder(outline) }
        let row = outline.row(forItem: item)
        if row >= 0, row != outline.selectedRow {
            syncing += 1
            outline.selectRowIndexes([row], byExtendingSelection: false)
            syncing -= 1
        }
        if inputs?.selected != destination { inputs?.destination = destination }
    }

    /// A click on one of the top buttons (#489): the sidebar takes the keys, as a click on a
    /// row does, so ↑ and ↓ go on from that page.
    func select(_ destination: Destination) {
        if outline.window?.firstResponder !== outline { outline.window?.makeFirstResponder(outline) }
        if inputs?.selected != destination { inputs?.destination = destination }
    }

    /// ↑/↓ and Go → Previous/Next Sidebar Item use the same visible rows. Write the
    /// selection binding directly, so a menu shortcut never takes focus from the page.
    @discardableResult
    func arrow(down: Bool) -> Bool {
        guard let inputs, let pages = navigationSpec?.destinations, let navigationRow else { return false }
        let selected = inputs.destination
        let step = down ? 1 : -1
        func showPage(_ page: Destination) {
            inputs.destination = page
            outline.scrollRowToVisible(navigationRow)
        }
        func destination(at row: Int) -> Destination? {
            (outline.item(atRow: row) as? SidebarOutlineItem)?.row.destination
        }

        var row = outline.selectedRow
        if let selected, let index = pages.firstIndex(of: selected) {
            if pages.indices.contains(index + step) {
                showPage(pages[index + step])
                return true
            }
            if !down { outline.scrollRowToVisible(navigationRow); return true }
            row = navigationRow
        } else {
            // A repeated key can arrive before SwiftUI has synced the outline's highlight.
            if let selected, row < 0 || destination(at: row) != selected {
                row = (0..<outline.numberOfRows).first { destination(at: $0) == selected } ?? -1
            }
            // No visible selection (e.g. a collapsed child): start at the near end.
            if row < 0 {
                if down, let first = pages.first { showPage(first); return true }
                row = outline.numberOfRows
            }
        }
        row += step
        while row > navigationRow && row < outline.numberOfRows {
            if let next = destination(at: row) {
                inputs.destination = next
                outline.scrollRowToVisible(row)
                return true
            }
            row += step
        }
        if !down, let last = pages.last { showPage(last) }
        return true
    }

    private var navigationItem: SidebarOutlineItem? { roots.first { if case .navigation = $0.row { return true }; return false } }
    private var navigationSpec: SidebarNavSpec? { if case .navigation(let spec)? = navigationItem?.row { return spec }; return nil }
    private var navigationRow: Int? { navigationItem.map { outline.row(forItem: $0) }.flatMap { $0 >= 0 ? $0 : nil } }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard syncing == 0, collapsing == 0, let inputs else { return }
        guard let item = outline.item(atRow: outline.selectedRow) as? SidebarOutlineItem, let destination = item.row.destination else { return }
        if inputs.selected != destination { inputs.destination = destination }
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { (item as? SidebarOutlineItem)?.row.destination != nil }

    // MARK: Expansion

    func outlineViewItemWillCollapse(_ notification: Notification) { if syncing == 0 { collapsing += 1 } }
    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard syncing == 0 else { return }
        collapsing = max(0, collapsing - 1)
        if let item = notification.userInfo?["NSObject"] as? SidebarOutlineItem { userSet(item, open: false) }
        syncSelection()
    }
    func outlineViewItemDidExpand(_ notification: Notification) {
        guard syncing == 0, let item = notification.userInfo?["NSObject"] as? SidebarOutlineItem else { return }
        userSet(item, open: true)
        syncSelection()
    }
    /// The user opened or closed a row with its caret, or a section with the hover button.
    private func userSet(_ item: SidebarOutlineItem, open: Bool) {
        guard let inputs else { return }
        item.open = open
        switch item.row {
        case .header(let header): inputs.setOpen(header.section, open)
        case .goal(let goal):
            if open { inputs.memory.expanded.insert(goal.key) } else { inputs.memory.expanded.remove(goal.key) }
        default: break
        }
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? SidebarOutlineItem)?.children.count ?? roots.count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { (item as? SidebarOutlineItem)?.children[index] ?? roots[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { !((item as? SidebarOutlineItem)?.children.isEmpty ?? true) }
    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        if case .header = (item as? SidebarOutlineItem)?.row { return true }
        return false
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let view = (outlineView.makeView(withIdentifier: SidebarRowView.identifier, owner: nil) as? SidebarRowView) ?? SidebarRowView()
        view.identifier = SidebarRowView.identifier
        view.selectionColor = selectionColor
        return view
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? SidebarOutlineItem else { return nil }
        let cell = (outlineView.makeView(withIdentifier: SidebarCellView.identifier, owner: nil) as? SidebarCellView) ?? SidebarCellView()
        cell.controller = self
        cell.item = item
        item.cell = cell
        cell.show(content(for: item))
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, didAdd rowView: NSTableRowView, forRow row: Int) {
        // Where AppKit puts the cells, for measuring rows before they're shown: a level's
        // cell is `indentationPerLevel` narrower than the level above's.
        guard inset == nil, let item = outlineView.item(atRow: row) as? SidebarOutlineItem else { return }
        // AppKit lays group headers out separately. Their frameOfCell includes
        // indentation that the rows below them don't have (#493).
        guard !rowView.isGroupRowStyle, !item.isNavigation else { return }
        let frame = outlineView.frameOfCell(atColumn: 0, row: row)
        guard frame.width > 0 else { return }
        let learned = outlineView.bounds.width - frame.width - CGFloat(item.level) * outlineView.indentationPerLevel
        let changed = abs(learned - (inset ?? Self.estimatedInset)) > 0.5
        inset = learned
        if changed { DispatchQueue.main.async { [weak self] in self?.remeasureAll() } }
    }

    // MARK: Heights

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let item = item as? SidebarOutlineItem else { return Self.minimumRowHeight }
        switch item.row {
        case .header: return Self.headerHeight
        case .manager, .managerConversation, .quickChat, .chat: return 30
        case .review, .emptyGroup, .showMore: return Self.minimumRowHeight
        case .goal, .question, .navigation: return measure(item)
        }
    }

    private func cellWidth(for item: SidebarOutlineItem) -> CGFloat {
        if item.isNavigation { return navigationWidth }
        // The first disclosure triangle can change the space AppKit reserves
        // for every goal. Prefer the current cell, unless it's been reused.
        if let cell = item.cell, cell.item === item, cell.window != nil, cell.bounds.width > 0 { return cell.bounds.width }
        return max(40, outline.bounds.width - (inset ?? Self.estimatedInset) - CGFloat(item.level) * outline.indentationPerLevel)
    }

    /// The row's height as SwiftUI lays out its content at the row's width: a title on two
    /// lines makes a taller row (#249), as in the list.
    private func measure(_ item: SidebarOutlineItem) -> CGFloat {
        let width = cellWidth(for: item)
        var goal: GoalSummary?
        if case .goal(let spec) = item.row { goal = host(spec.host)?.projection.cell(spec.id)?.summary }
        if let height = item.height, abs(item.measuredWidth - width) < 0.5, item.measuredGoal == goal { return height }
        let view: AnyView
        switch item.row {
        case .goal(let spec):
            guard let goal else { return Self.minimumRowHeight }
            view = AnyView(NextGoalRow(goal: goal, remote: host(spec.host) as? RemoteHost))
        case .question(let session): view = AnyView(SidebarQuestionLabel(title: session.title))
        case .navigation(let spec):
            guard let grid = navigationGrid(spec) else { return Self.minimumRowHeight }
            view = AnyView(grid)
        default: return Self.minimumRowHeight
        }
        sizer.rootView = AnyView(view.environment(\.workspaceTheme, inputs?.theme ?? .classic))
        let size = sizer.sizeThatFits(in: CGSize(width: width, height: 10_000))
        let height = item.isNavigation ? size.height.rounded(.up) : Self.rowHeight(content: size.height)
        item.height = height; item.measuredWidth = width; item.measuredGoal = goal
        return height
    }

    static func rowHeight(content: CGFloat) -> CGFloat { max(minimumRowHeight, (content + 8).rounded(.up)) }

    /// The top buttons' cell: the row less the highlight's inset on each side (#489).
    private var navigationWidth: CGFloat { max(40, outline.bounds.width - 2 * SidebarNavLayout.horizontalInset) }

    private func navigationGrid(_ spec: SidebarNavSpec) -> SidebarNavGrid? {
        guard let inputs else { return nil }
        return SidebarNavGrid(spec: spec, inbox: inputs.inbox, enterInbox: inputs.enterInbox,
                              select: { [weak self] in self?.select($0) })
    }

    /// A row's content laid itself out at a height its row doesn't fit (its title changed, or
    /// the measure missed its width): the row takes that height.
    func contentHeight(_ height: CGFloat, of item: SidebarOutlineItem) {
        switch item.row {
        case .goal, .question, .navigation: break
        default: return
        }
        // The top buttons take more or fewer rows as the sidebar's width changes: their row
        // follows the grid's own height, padding included.
        let wanted = item.isNavigation ? height.rounded(.up) : Self.rowHeight(content: height)
        guard item.height != wanted else { return }
        item.height = wanted
        item.measuredWidth = cellWidth(for: item)
        if case .goal(let spec) = item.row { item.measuredGoal = host(spec.host)?.projection.cell(spec.id)?.summary }
        noteHeight(item)
    }

    /// Row heights change together on the next turn of the run loop, never in a layout pass.
    private func noteHeight(_ item: SidebarOutlineItem) {
        pendingHeights.append(item)
        guard !heightsPending else { return }
        heightsPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.heightsPending = false
            var rows = IndexSet()
            for item in self.pendingHeights { let row = self.outline.row(forItem: item); if row >= 0 { rows.insert(row) } }
            self.pendingHeights = []
            if !rows.isEmpty { self.updateHeights(rows) }
        }
    }

    // Apply measurement corrections immediately so a row scrolling out of view
    // doesn't go back into the reuse pool halfway through a height animation.
    private func updateHeights(_ rows: IndexSet) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            outline.noteHeightOfRows(withIndexesChanged: rows)
        }
    }

    /// After the sidebar is resized, titles may wrap differently: every row is measured again.
    private func remeasureAll() {
        for item in items.values { item.height = nil }
        if outline.numberOfRows > 0 { updateHeights(IndexSet(integersIn: 0..<outline.numberOfRows)) }
    }

    // MARK: Rows' content

    // A reused host can show two different goals with the same content height.
    // The second still needs its own measurement, e.g. after a change of width.
    private struct ContentHeight: Equatable {
        let item: ObjectIdentifier
        let height: CGFloat
    }

    func content(for item: SidebarOutlineItem) -> AnyView {
        guard let inputs else { return AnyView(EmptyView()) }
        let theme = inputs.theme
        let body: AnyView
        switch item.row {
        case .navigation(let spec):
            guard let grid = navigationGrid(spec) else { return AnyView(EmptyView()) }
            body = AnyView(grid)
        case .manager, .managerConversation:
            let id = item.row.destination?.managerID ?? inputs.model.view.topManager?.id
            body = AnyView(ManagerNavRow(model: inputs.model, id: id, action: inputs.managerAction).sidebarCaptureID("dest:manager"))
        case .quickChat, .chat:
            let page = item.row.destination
            let host: any WorkspaceHost = page?.chatHost.flatMap { id in inputs.remotes.first { $0.config.id == id } } ?? inputs.model
            body = AnyView(QuickChatNavRow(model: host, id: page?.chatID, action: inputs.managerAction).sidebarCaptureID("dest:quickChat")
                .help("A goal-free agent for quick questions"))
        case .question(let session):
            let model = inputs.model
            body = AnyView(Button { model.ui.openConversation(session.id) } label: { SidebarQuestionLabel(title: session.title) }
                .buttonStyle(.plain).sidebarCaptureID("session:" + session.id))
        case .header(let header):
            body = AnyView(SidebarHeaderRow(header: header, model: inputs.model, hosts: hosts, drag: inputs.drag, peers: item.peers,
                                            setOpen: { [weak self] open in self?.inputs?.setOpen(header.section, open) },
                                            open: { [weak self] project in self?.inputs?.destination = .project(project) }))
        case .goal(let spec):
            guard let host = host(spec.host) else { return AnyView(EmptyView()) }
            body = AnyView(SidebarOutlineGoalRow(spec: spec, host: host, orderer: inputs.model as? Coordinator, drag: inputs.drag, peers: item.peers,
                                                 select: { [weak self] in self?.inputs?.destination = .goal(spec.id) }))
        case .review(let spec):
            guard let host = host(spec.host) else { return AnyView(EmptyView()) }
            body = AnyView(SidebarOutlineReviewRow(spec: spec, host: host, model: inputs.model, drag: inputs.drag, reviewDrag: inputs.reviewDrag, peers: item.peers,
                                                   destination: { [weak self] in self?.inputs?.selected }, select: { [weak self] in self?.inputs?.destination = $0 }))
        case .emptyGroup(let group):
            let local = inputs.model as? Coordinator, drag = inputs.drag
            body = AnyView(Text("Drag goals here, or use Move to Group").font(.callout).foregroundStyle(theme.mutedTextColor)
                .overlay { if let local { GoalDropRegion(drag: drag, model: local, goalID: "", visibleIDs: [], header: group) } }
                .sidebarCaptureID("groupEmpty:" + group))
        case .showMore(let more):
            body = AnyView(Button("Show more") { [weak self] in self?.inputs?.showMore(more) }.buttonStyle(.link))
        }
        let isHeader: Bool = { if case .header = item.row { return true }; return false }()
        if isHeader {
            return AnyView(Self.styled(body.font(.system(size: NSFont.smallSystemFontSize, weight: .bold))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading), theme))
        }
        let identity = ObjectIdentifier(item)
        return AnyView(Self.styled(body
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: ContentHeight.self) { ContentHeight(item: identity, height: $0.size.height) } action: { [weak self, weak item] measurement in
                guard let self, let item else { return }
                self.contentHeight(measurement.height, of: item)
            }
            .frame(maxHeight: .infinity), theme))
    }

    /// What the rows had from the window around the list: the theme, its text levels for
    /// .primary, .secondary and .tertiary (#181), and the sidebar's accent, the selection color.
    private static func styled(_ view: some View, _ theme: WorkspaceTheme) -> some View {
        view.foregroundStyle(theme.textColor, theme.secondaryTextColor, theme.mutedTextColor)
            .accentColor(theme.selectionColor)
            .tint(theme.accentColor)
            .environment(\.workspaceTheme, theme)
    }
}

/// The outline view, which says when a live resize ends so wrapped titles are measured again.
final class SidebarOutlineView: NSOutlineView {
    var onEndLiveResize: (() -> Void)?
    /// Rows whose cell spans the row less the highlight's inset, with no room for a caret:
    /// the top buttons' (#489).
    var isFullWidth: ((Int) -> Bool)?
    /// ↑ (false) or ↓ (true) without modifiers; true if it was handled.
    var onArrow: ((Bool) -> Bool)?
    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onEndLiveResize?()
    }

    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        guard row >= 0, row < numberOfRows, isFullWidth?(row) == true else { return super.frameOfCell(atColumn: column, row: row) }
        return rect(ofRow: row).insetBy(dx: SidebarNavLayout.horizontalInset, dy: 0)
    }

    override func keyDown(with event: NSEvent) {
        let arrows: [UInt16: Bool] = [125: true, 126: false]
        if let down = arrows[event.keyCode], event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty, onArrow?(down) == true { return }
        super.keyDown(with: event)
    }

    // Control-click asks only the hit view for a menu before sending mouseDown.
    // Keep it out of the drag handles and the hosting view's selection path.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit != nil, let event = NSApp.currentEvent, event.type == .leftMouseDown,
           event.modifierFlags.contains(.control), event.window === window, menu(for: event) != nil {
            return self
        }
        return hit
    }

    /// Padding and indentation miss the SwiftUI content. Ask the current cell at its
    /// center, where the row's context menu (or a group's AppKit handle) is hit.
    /// Only the lookup moves; AppKit opens the menu at the original click.
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0, let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCellView else { return nil }
        let center = NSPoint(x: cell.bounds.midX, y: cell.bounds.midY)
        guard let lookup = NSEvent.mouseEvent(with: .rightMouseDown, location: cell.convert(center, to: nil),
            modifierFlags: event.modifierFlags, timestamp: event.timestamp, windowNumber: event.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return nil }
        var view = cell.hitTest(cell.convert(center, to: cell.superview))
        while let current = view, current !== cell {
            if let menu = current.menu(for: lookup) { return menu }
            view = current.superview
        }
        return nil
    }
}

/// A row: one hosting view that doesn't size itself, so a row's change lays out that row only.
final class SidebarCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("sidebarCell")
    weak var controller: SidebarOutlineController?
    weak var item: SidebarOutlineItem?
    private let host = SidebarHostingView(rootView: AnyView(EmptyView()))
    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        host.sizingOptions = []
        host.cell = self
        addSubview(host)
    }
    required init?(coder: NSCoder) { nil }

    // A cell can be reused while AppKit is animating a row height change. Resizing
    // the host by the cell's size delta then carries the old row's offset into the
    // new one. Lay it out from the current bounds, including after a width change.
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        if host.frame != bounds { host.frame = bounds }
    }

    func show(_ view: AnyView) { host.rootView = view }

    /// A click anywhere on the row selects it, as in the list; controls in it handle their own clicks.
    fileprivate func clicked() {
        guard let item, let controller else { return }
        controller.clicked(item)
    }
}

final class SidebarHostingView: NSHostingView<AnyView> {
    weak var cell: SidebarCellView?
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount == 1 { cell?.clicked() }
    }
}

/// Draws the selection in the theme's color (#213), as the list's rows did, inset from the
/// sidebar's edges with rounded corners; AppKit's own highlight is off.
final class SidebarRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("sidebarRow")
    var selectionColor: NSColor = .selectedContentBackgroundColor { didSet { if isSelected { needsDisplay = true } } }
    override var isSelected: Bool { didSet { if isSelected != oldValue { needsDisplay = true } } }
    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard isSelected else { return }
        selectionColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 10, dy: 0), xRadius: 5, yRadius: 5).fill()
    }
}

/// A question's label, also measured for its row's height.
struct SidebarQuestionLabel: View {
    @Environment(\.workspaceTheme) private var theme
    let title: String
    var body: some View {
        Label(title, systemImage: "bubble.left.and.exclamationmark.bubble.right").foregroundStyle(theme.attentionColor)
            .labelStyle(SidebarIconLabelStyle())
    }
}

/// How a sidebar list laid out a row's label, which rows outside a list don't get:
/// the symbol at its large scale, and the title closer to it.
struct SidebarIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.imageScale(.large)
            configuration.title
        }
    }
}

/// A section's header. A collapsible section toggles from its whole header row, not only the
/// hover arrow (#146, #217). A group's header also drags, takes goals and has the group's menu
/// (#373); a project's opens its page (#175) and says whether it's archived (#298) or remote.
private struct SidebarHeaderRow: View {
    let header: SidebarHeader
    let model: any WorkspaceHost
    let hosts: [any WorkspaceHost]
    let drag: GoalSidebarDrag
    let peers: SidebarPeers
    let setOpen: (Bool) -> Void
    let open: (String) -> Void
    @Environment(\.workspaceTheme) private var theme

    private var expanded: Binding<Bool> { Binding { header.open } set: { setOpen($0) } }

    var body: some View {
        switch header.kind {
        case .questions:
            GoalSections.toggleHeader("Questions from agents", nil, expanded, theme: theme)
        case .phase(let phase):
            GoalSections.toggleHeader(phase.title, header.count, expanded, color: phase == .needsYou ? theme.attentionColor : nil, theme: theme)
                .overlay { ungroupTarget }
                .sidebarCaptureID("section:\(phase)")
        case .group(let group):
            groupHeader(group)
        case .background(let running):
            GoalSections.toggleHeader("Background", header.count, expanded, theme: theme) { BackgroundRunning(count: running) }
                .overlay { if header.ungroup { ungroupTarget } }
                .sidebarCaptureID("section:background")
                .help("Goals that run in the background, also while they work. They show above when they need you or have a problem.")
        case .closedRuns:
            GoalSections.toggleHeader("Closed runs", header.count, expanded, theme: theme)
                .sidebarCaptureID("section:closedRuns")
                .help("Background runs their lead closed with nothing for you. Runs you closed, or that needed you, are in Done.")
        case .snoozed:
            GoalSections.toggleHeader("Snoozed", header.count, expanded, theme: theme).overlay { ungroupTarget }.sidebarCaptureID("section:snoozed")
        case .done:
            GoalSections.toggleHeader("Done", header.count, expanded, theme: theme).overlay { ungroupTarget }.sidebarCaptureID("section:done")
        case .project(let host, let project, let archived):
            projectHeader(host, project, archived)
        case .noProject:
            GoalSections.toggleHeader("No project", header.count, expanded, theme: theme)
        }
    }

    @ViewBuilder private var ungroupTarget: some View {
        if let local = model as? Coordinator {
            GoalDropRegion(drag: drag, model: local, goalID: "", visibleIDs: [], allowsUngroup: true)
        }
    }

    /// One of the user's groups (#373): its header shows or hides it, drags to move it among
    /// the groups, takes goals dropped on it, and has the group's menu.
    private func groupHeader(_ group: GoalGroup) -> some View {
        let count = header.count ?? 0
        let local = model as? Coordinator
        return GoalSections.header(group.name, count, theme: theme).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            .overlay {
                if let local {
                    GoalDropRegion(drag: drag, model: local, goalID: "", visibleIDs: [], header: group.id, peers: peers).padding(.vertical, -3)
                    GroupHeaderHandle(drag: drag, groupID: group.id, label: "\(group.name), \(count) \(count == 1 ? "goal" : "goals")",
                                      expanded: header.open, menu: { groupMenu(group, local) }) { setOpen(!header.open) }
                }
            }
            .sidebarCaptureID("group:" + group.id)
    }
    private func groupMenu(_ group: GoalGroup, _ local: Coordinator) -> [GroupHeaderHandle.Item?] {
        [GroupHeaderHandle.Item(title: "Rename Group…") { GoalGroupPrompt.shared.present(.rename(group.id)) },
         GroupHeaderHandle.Item(title: "Move Group Up", enabled: local.canMoveGoalGroup(group.id, by: -1)) { local.moveGoalGroup(group.id, by: -1) },
         GroupHeaderHandle.Item(title: "Move Group Down", enabled: local.canMoveGoalGroup(group.id, by: 1)) { local.moveGoalGroup(group.id, by: 1) },
         nil,
         GroupHeaderHandle.Item(title: "New Group…") { GoalGroupPrompt.shared.present(.new(moving: nil)) },
         nil,
         GroupHeaderHandle.Item(title: "Delete Group") { GoalGroupActions.delete(local, group) }]
    }

    /// The whole header row collapses the section, like Snoozed and Done (#175). The project
    /// page opens from the arrow after the count (clear of the sidebar's own hover chevron at
    /// the trailing edge) or the context menu. Project pages are this Mac's, so a remote
    /// project's header has none.
    @ViewBuilder private func projectHeader(_ host: Int, _ project: Project, _ archived: Bool) -> some View {
        let count = header.count ?? 0
        if host > 0, let remote = hosts.indices.contains(host) ? hosts[host] as? RemoteHost : nil {
            GoalSections.toggleHeader(project.name, count, expanded, theme: theme)
                .overlay(alignment: .leading) {
                    HStack(spacing: 4) {
                        GoalSections.header(project.name, count, theme: theme).hidden()
                        RemoteHostMark(host: remote, size: 9)
                        if archived { ArchivedProjectMark() }
                    }
                }
                .sidebarCaptureID("remote:" + remote.config.id + ":project:" + project.id)
        } else {
            GoalSections.toggleHeader(project.name, count, expanded, theme: theme)
                .overlay(alignment: .leading) {
                    HStack(spacing: 4) {
                        GoalSections.header(project.name, count, theme: theme).hidden()
                        Button { open(project.id) } label: { Image(systemName: "arrow.right.circle") }
                            .buttonStyle(.plain).foregroundStyle(theme.secondaryTextColor).help("Open project page").accessibilityLabel("Open \(project.name)")
                        if archived { ArchivedProjectMark() }
                    }
                }
                .contextMenu {
                    Button("Open Project Page") { open(project.id) }
                    Divider()
                    Button(archived ? "Unarchive Project" : "Archive Project") { ProjectArchiveActions.set(model, project.id, archived: !archived) }
                }
                .sidebarCaptureID("project:" + project.id)
        }
    }
}

/// A goal's row, bound to its goal's cell, so the goal's changes redraw this row only.
private struct SidebarOutlineGoalRow: View {
    let spec: SidebarGoalSpec
    let host: any WorkspaceHost
    let orderer: Coordinator?
    let drag: GoalSidebarDrag
    let peers: SidebarPeers
    let select: () -> Void
    var body: some View {
        if let cell = host.projection.cell(spec.id) {
            let movable = spec.draggable && orderer != nil
            SidebarGoalRow(cell: cell, model: host, orderer: orderer, key: spec.key, remote: host as? RemoteHost, parentTitle: nil,
                           drag: movable ? drag : nil, peers: movable ? peers : nil, dropOnly: spec.dropOnly,
                           group: spec.group, allowsUngroup: spec.allowsUngroup, onSelect: select)
        }
    }
}

/// A review's row (#309), under its goal.
private struct SidebarOutlineReviewRow: View {
    let spec: SidebarReviewSpec
    let host: any WorkspaceHost
    /// This Mac's host, which places every host's goals (#278).
    let model: any WorkspaceHost
    let drag: GoalSidebarDrag
    let reviewDrag: ReviewDrag
    let peers: SidebarPeers
    let destination: () -> Destination?
    let select: (Destination) -> Void
    var body: some View {
        let review = spec.review, goalID = spec.goalID
        let target = Destination.review(goal: goalID, guide: review.id)
        let scope = ReviewDrag.Scope(host: host, goalID: goalID)
        let goal = spec.canReorder ? host.view.goal(goalID) : nil
        SidebarReviewRow(review: review, selected: spec.selected).equatable()
            .overlay(alignment: .leading) {
                if let goal {
                    ReviewDragHandle(drag: reviewDrag, source: .init(scope: scope, goal: goal, guideID: review.id, listedOnly: true, rereads: true),
                                     title: review.title, reportError: { model.ui.errorMessage = $0 }, onClick: { select(target) })
                        .frame(width: NextGoalRow.iconWidth, height: 18)
                }
            }
            .overlay {
                if spec.canReorder { ReviewDropRegion(drag: reviewDrag, scope: scope, guideID: review.id) }
            }
            .overlay {
                if spec.last, let orderer = model as? Coordinator, !spec.goalDone {
                    GoalDropRegion(drag: drag, model: orderer, goalID: spec.goalKey, visibleIDs: [], only: .after, group: spec.group, allowsUngroup: spec.allowsUngroup, peers: peers)
                        .padding(.vertical, -3)
                }
            }
            .sidebarCaptureID("review:" + goalID + "/" + review.id)
            .contentShape(Rectangle())
            .contextMenu {
                ReviewRowMenu(model: host, review: review, markDone: {
                    ReviewActions.setDone(host, review.id, true)
                    // Its row goes away, so the selection goes to its goal.
                    if destination() == target { select(.goal(goalID)) }
                }, hide: {
                    ReviewActions.setHidden(host, review.id, true)
                    // As for done: its row goes away, and the goal's Reviews tab lists it (#323).
                    if destination() == target { select(.goal(goalID)) }
                }, showGoal: { select(.goal(goalID)) })
            }
    }
}
