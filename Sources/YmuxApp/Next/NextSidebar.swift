import SwiftUI
import YmuxCore

struct GoalNode: Identifiable {
    let goal: GoalPlacement
    /// The host that has the goal: this Mac's or a remote host (#274).
    let host: any WorkspaceHost
    /// The goal's key in this Mac's sidebar order (`SidebarOrder`, #278).
    let key: String
    let children: [GoalNode]?
    /// Its listed reviews (#309), rows under it after its subgoals (`OutlineItem`).
    var reviews: [SidebarReview] = []
    var id: String { goal.id }
}

/// One list of goals, grouped by what they need. Projects are a grouping option,
/// not a separate mode; sessions are reached through their goal or ⌘P.
/// It reads the coordinator's projection: the list itself changes only when a goal
/// moves, and each row redraws only for its own goal's changes, not for every
/// agent event (#121).
///
/// It's Equatable on the selection, so the window redrawing for other changes
/// doesn't rebuild and re-diff the whole list (#121).
struct NextSidebar: View, Equatable {
    let model: any WorkspaceHost
    @Binding var destination: Destination?
    /// The selection when this was created; a binding alone can't tell SwiftUI it changed.
    let selected: Destination?
    /// Hide sidebar-only controls when the split view collapses this column (#334).
    var sidebarShown = true
    /// What it keeps while Inbox mode replaces it: which goals' subgoals are open.
    @ObservedObject var memory: SidebarMemory
    let inbox: InboxController
    let enterInbox: () -> Void
    nonisolated static func == (a: Self, b: Self) -> Bool { a.model === b.model && a.selected == b.selected && a.sidebarShown == b.sidebarShown }
    /// The filter field's text.
    @State private var query = ""
    /// The filter the rows show: `query`, a moment later when the rows switch between the goals
    /// and the filter results, while the list holds no selection (`holdingSelection`).
    @State private var shownQuery = ""
    @State private var holdingSelection = false
    @AppStorage(SidebarGrouping.key) private var grouping = SidebarGrouping.status.rawValue
    @AppStorage("nextCollapsedSections") private var collapsedSections = ""
    @State private var drag = GoalSidebarDrag()
    @State private var viewport = SidebarSelectionStyle.Viewport()
    /// Remote hosts' goals share the sections with this Mac's (#274); only adding or removing a host redraws this.
    @ObservedObject private var remotes = RemoteHosts.shared
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        let projection = model.projection
        let groups = grouping == SidebarGrouping.status.rawValue ? projection.groups : []
        let listIdentity = SidebarListIdentity(grouping: grouping, groupIDs: groups.map(\.id),
                                               membership: GoalGroups.membership(groups))
        List(selection: Binding(get: { holdingSelection ? nil : destination }, set: { if !holdingSelection { destination = $0 } })) {
            Section {
                InboxNavRow(inbox: inbox, model: model, enter: enterInbox)
                navLabel("Overview", "square.grid.3x1.below.line.grid.1x2").sidebarCaptureID("dest:overview").selectable(Destination.overview, selected: selected, theme: theme)
                if projection.hasTopManager {
                    DiscussionNavRow(title: "Goal manager", symbol: "sparkles", running: projection.managerRunning, unseen: projection.managerUnseen, inboxCount: projection.managerInboxCount)
                        .sidebarCaptureID("dest:manager").selectable(Destination.manager, selected: selected, theme: theme)
                }
                // A tagged row, so the whole row selects it and it stays highlighted (#129).
                navLabel("New goal", "square.and.pencil").sidebarCaptureID("dest:newGoal").selectable(Destination.newGoal, selected: selected, theme: theme).help("New goal (⌘N)")
                DiscussionNavRow(title: "Quick chat", symbol: "bubble.left.and.text.bubble.right", running: projection.quickChatRunning, unseen: projection.quickChatUnseen).sidebarCaptureID("dest:quickChat").selectable(Destination.quickChat, selected: selected, theme: theme)
                    .help("A goal-free agent for quick questions")
                ScheduledGoalsNavRow(model: model)
                    .sidebarCaptureID("dest:scheduledGoals").selectable(Destination.scheduledGoals, selected: selected, theme: theme)
            }
            if !projection.unfiledInputSessions.isEmpty {
                Section(isExpanded: SidebarSections.binding("questions", $collapsedSections)) {
                    ForEach(projection.unfiledInputSessions) { session in
                        Button { model.ui.openConversation(session.id) } label: {
                            Label(session.title, systemImage: "bubble.left.and.exclamationmark.bubble.right").foregroundStyle(theme.attentionColor)
                        }.buttonStyle(.plain).sidebarCaptureID("session:" + session.id)
                    }
                } header: { GoalSections.toggleHeader("Questions from agents", nil, SidebarSections.binding("questions", $collapsedSections), theme: theme) }
            }
            GoalSections(model: model, remotes: remotes.hosts, destination: $destination, selected: selected, query: shownQuery, grouping: grouping, expanded: $memory.expanded, drag: drag)
        }
        .overlay {
            if grouping == SidebarGrouping.status.rawValue, shownQuery.isEmpty, let local = model as? Coordinator {
                GoalDropRegion(drag: drag, model: local, goalID: "", visibleIDs: [], allowsUngroup: true, sidebarBlank: true)
            }
        }
        // AppKit can keep stale rows after re-parenting goals (#309, #443).
        // Review reordering updates the existing rows, so it keeps this outline.
        .id(viewport.preservingPosition(for: listIdentity))
        // Keep the filter field and its focus as results replace the list's rows (#312).
        // Let go of the AppKit selection during the switch; our selection background stays drawn.
        .onChange(of: query) { _, text in
            guard text.isEmpty != shownQuery.isEmpty else { shownQuery = text; return }
            holdingSelection = true
            DispatchQueue.main.async {
                shownQuery = query
                DispatchQueue.main.async { holdingSelection = false }
            }
        }
        .listStyle(.sidebar)
        .background(SidebarSelectionStyle(selected: selected, identity: listIdentity, viewport: viewport))
        .searchable(text: $query, placement: .sidebar, prompt: "Filter goals")
        // The sidebar's own toolbar items, at the top right of the sidebar (#290): the remote
        // hosts' connection while Settings has any, then the grouping, which stays in place.
        .toolbar {
            // After the system's sidebar toggle, pushed to the sidebar's trailing edge.
            if sidebarShown {
                if #available(macOS 26.0, *) { ToolbarSpacer(.flexible) }
                ToolbarItemGroup {
                    if !remotes.hosts.isEmpty { RemoteHostsButton(hosts: remotes.hosts) }
                    SidebarGroupingMenu(grouping: $grouping)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if model.projection.agentsOff {
                Text("Snapshot · agents off").font(.caption).foregroundStyle(theme.secondaryTextColor)
                    .help("A copy of your goals for trying this interface. Nothing here reaches your agents or your vault.")
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
        .modifier(SidebarSheetHosts(model: model))
    }

    /// Symbols differ in size and baseline, and automatic row heights follow them,
    /// so the fixed rows got uneven spacing (#107). An empty box of one size,
    /// with the symbol drawn over it, gives every row the same layout.
    private func navLabel(_ title: String, _ symbol: String) -> some View {
        Label { Text(title) } icon: { Color.clear.frame(width: 20, height: 16).overlay(Image(systemName: symbol).foregroundStyle(theme.secondaryTextColor)) }.frame(minHeight: 22)
    }

}

/// Sheets and prompts goals' menus show, which the sidebar column hosts (Inbox mode's card too, #376).
struct SidebarSheetHosts: ViewModifier {
    let model: any WorkspaceHost
    @ObservedObject private var remotes = RemoteHosts.shared
    func body(content: Content) -> some View {
        content
            .modifier(NextGoalSheetHost(model: model))
            .modifier(GoalMoveSheetHost())
            .modifier(GoalGroupPromptModifier(model: model as? Coordinator))
            .modifier(LocalTaskTrustPromptHost())
            // Sheets for a remote goal's menu actions act on its host.
            .background { ForEach(remotes.hosts, id: \.config.id) { host in Color.clear.modifier(NextGoalSheetHost(model: host)) } }
    }
}

/// What the sidebar keeps while Inbox mode shows its card in its place (#376).
@MainActor final class SidebarMemory: ObservableObject {
    /// The goals whose subgoals show, by `SidebarOrder` key; not kept across launches.
    @Published var expanded: Set<String> = []
}

/// Goes into Inbox mode (#376): how many things need you, and the way in.
struct InboxNavRow: View {
    @ObservedObject var inbox: InboxController
    @LiveModel var model: any WorkspaceHost
    let enter: () -> Void
    @ObservedObject private var remotes = RemoteHosts.shared
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        // Remote goals' changes redraw the count too.
        let _ = remotes.hosts.map { $0.projection.goals.count }
        let count = (model as? Coordinator).map { RemoteHosts.shared.inboxItems(local: $0).filter { !$0.waitsForLead }.count } ?? 0
        Button(action: enter) {
            Label {
                HStack(spacing: 4) {
                    Text("Inbox")
                    Spacer(minLength: 4)
                    if count > 0 { Text(count > 99 ? "99+" : String(count)).font(.caption).monospacedDigit().foregroundStyle(theme.attentionColor).frame(minWidth: 14, minHeight: 14) }
                }
            } icon: { Color.clear.frame(width: 20, height: 16).overlay(Image(systemName: "tray").foregroundStyle(theme.secondaryTextColor)) }.frame(minHeight: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("One thing at a time: what needs you, next to its goal (⇧⌘I)")
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton).accessibilityIdentifier("inbox-entry")
        .sidebarCaptureID("dest:inbox")
    }
}

/// Every host's goals: by status or project, or the search's matches. Remote hosts'
/// goals share the sections with this Mac's (`MergedSidebar`, #274) in the order this Mac
/// keeps for all of them (`SidebarOrder`, #278); their rows carry the host's mark on the icon.
struct GoalSections: View {
    let model: any WorkspaceHost
    let remotes: [RemoteHost]
    @Binding var destination: Destination?
    let selected: Destination?
    let query: String
    let grouping: String
    /// The goals whose subgoals show (`NextSidebar.expandedGoals`).
    @Binding var expanded: Set<String>
    @AppStorage("nextShowSnoozed") private var showSnoozed = false
    @AppStorage("nextShowDone") private var showDone = false
    /// Background starts collapsed: its goals are the ones you don't need to see (#279).
    @AppStorage("nextShowBackground") private var showBackground = false
    static let backgroundSymbol = "rectangle.stack"
    @AppStorage("nextCollapsedSections") private var collapsedSections = ""
    @State private var doneLimit = 25
    /// Background's closed runs start collapsed (#295).
    @AppStorage("nextShowClosedRuns") private var showClosedRuns = false
    @State private var closedLimit = 25
    let drag: GoalSidebarDrag
    @State private var reviewDrag = ReviewDrag()
    @Environment(\.workspaceTheme) private var theme

    /// This Mac first, then the remote hosts in Settings order; `MergedSidebar.Node.host` indexes it.
    private var hosts: [any WorkspaceHost] { [model] + remotes }
    private var sidebarHosts: [MergedSidebar.Host] {
        [MergedSidebar.Host(model.projection, id: nil)] + remotes.map { MergedSidebar.Host($0.projection, id: $0.config.id) }
    }
    private func remote(_ host: Int) -> RemoteHost? { host == 0 ? nil : remotes[host - 1] }

    var body: some View {
        if !query.isEmpty { searchResults }
        else if grouping == "project" { byProject }
        else { byStatus }
    }

    private func nodes(_ merged: [MergedSidebar.Node]) -> [GoalNode] {
        let hosts = hosts
        func node(_ n: MergedSidebar.Node) -> GoalNode? {
            let host = hosts[n.host]
            guard let goal = host.projection.placements[n.id] else { return nil }
            return GoalNode(goal: goal, host: host, key: n.key, children: n.children.map { $0.compactMap(node) }, reviews: n.reviews)
        }
        return merged.compactMap(node)
    }

    @ViewBuilder private var byStatus: some View {
        let sidebarHosts = sidebarHosts
        // The user's groups come first, and their goals stay in them while their status
        // changes (#373; Starred before them, #214).
        ForEach(MergedSidebar.statusSections(sidebarHosts)) { section in
            let members = nodes(section.nodes)
            if let group = section.group {
                groupSection(group, members)
            } else if let phase = section.phase {
                // Every collapsible section toggles from its whole header row (#217).
                let key = "\(phase)"
                Section(isExpanded: expansion("status:" + key)) { outline(members, allowsUngroup: true) } header: {
                    toggleHeader(phase.title, members.count, expansion("status:" + key), color: phase == .needsYou ? theme.attentionColor : nil)
                        .overlay { ungroupTarget }
                        .sidebarCaptureID("section:" + key)
                }
            }
        }
        backgroundSection(allowsUngroup: true)
        let snoozed = nodes(MergedSidebar.snoozed(sidebarHosts))
        if !snoozed.isEmpty {
            Section(isExpanded: $showSnoozed) { outline(snoozed, allowsUngroup: true) } header: {
                toggleHeader("Snoozed", snoozed.count, $showSnoozed).overlay { ungroupTarget }.sidebarCaptureID("section:snoozed")
            }
        }
        let done = nodes(MergedSidebar.done(sidebarHosts))
        if !done.isEmpty {
            Section(isExpanded: $showDone) {
                ForEach(done.prefix(doneLimit)) { row($0).selectable(Destination.goal($0.id), selected: selected, theme: theme) }
                if done.count > doneLimit { Button("Show more") { doneLimit += 50 }.buttonStyle(.link) }
            } header: {
                toggleHeader("Done", done.count, $showDone).overlay { ungroupTarget }.sidebarCaptureID("section:done")
            }
        }
    }

    @ViewBuilder private var byProject: some View {
        ForEach(MergedSidebar.projectSections(sidebarHosts)) { section in
            let members = nodes(section.nodes)
            if let projectID = section.projectID, let project = hosts[section.host].projection.projects.first(where: { $0.id == projectID }) {
                let remote = remote(section.host)
                // A remote host's project is its own (a folder on that host), keyed by host.
                let key = (remote.map { "remote:" + $0.config.id + ":" } ?? "") + "project:" + project.id
                // An archived project's open goals keep their section (#298); the header says it's archived.
                let archived = hosts[section.host].projection.archivedProjectIDs.contains(project.id)
                // The whole header row collapses the section, like Snoozed and Done (#175).
                // The project page opens from the arrow after the count (clear of the
                // sidebar's own hover chevron at the trailing edge) or the context menu.
                // Project pages are this Mac's, so a remote project's header has none.
                Section(isExpanded: expansion(key)) {
                    outline(members)
                } header: {
                    if let remote {
                        toggleHeader(project.name, members.count, expansion(key))
                            .overlay(alignment: .leading) {
                                HStack(spacing: 4) {
                                    header(project.name, members.count).hidden()
                                    RemoteHostMark(host: remote, size: 9)
                                    if archived { ArchivedProjectMark() }
                                }
                            }
                            .sidebarCaptureID(key)
                    } else {
                        toggleHeader(project.name, members.count, expansion(key))
                            .overlay(alignment: .leading) {
                                HStack(spacing: 4) {
                                    header(project.name, members.count).hidden()
                                    Button { destination = .project(project.id) } label: { Image(systemName: "arrow.right.circle") }
                                        .buttonStyle(.plain).foregroundStyle(theme.secondaryTextColor).help("Open project page").accessibilityLabel("Open \(project.name)")
                                    if archived { ArchivedProjectMark() }
                                }
                            }
                            .contextMenu {
                                Button("Open Project Page") { destination = .project(project.id) }
                                Divider()
                                Button(archived ? "Unarchive Project" : "Archive Project") { ProjectArchiveActions.set(model, project.id, archived: !archived) }
                            }
                            .sidebarCaptureID("project:" + project.id)
                    }
                }
            } else if section.projectID == nil {
                Section(isExpanded: expansion("noProject")) { outline(members) } header: { toggleHeader("No project", members.count, expansion("noProject")) }
            }
        }
        backgroundSection()
    }

    /// Goals that run in the background (#279), working or not, until they need you or have a
    /// problem (#295), in both groupings, then the runs their lead closed with nothing for you,
    /// newest first, in a section of their own under it while Background is open. The header counts
    /// the goals and, collapsed or not, how many of them are at work, with the running mark
    /// (`backgroundRunning`).
    ///
    /// Closed runs is a section, not a `DisclosureGroup` row (#327): one expandable row that isn't a
    /// section header makes the outline view leave room for a disclosure triangle before every row,
    /// so all rows moved 9 pt right of the section titles, and the row's own triangle and body
    /// font looked unlike the headers around it.
    @ViewBuilder private func backgroundSection(allowsUngroup: Bool = false) -> some View {
        let hosts = sidebarHosts
        let members = nodes(MergedSidebar.background(hosts)), closed = nodes(MergedSidebar.backgroundHistory(hosts))
        if !members.isEmpty || !closed.isEmpty {
            let running = MergedSidebar.backgroundRunning(hosts)
            Section(isExpanded: $showBackground) {
                outline(members, allowsUngroup: allowsUngroup)
            } header: {
                Self.toggleHeader("Background", members.count, $showBackground, theme: theme) { BackgroundRunning(count: running) }
                    .overlay { if allowsUngroup { ungroupTarget } }
                    .sidebarCaptureID("section:background")
                    .help("Goals that run in the background, also while they work. They show above when they need you or have a problem.")
            }
            if showBackground && !closed.isEmpty {
                Section(isExpanded: $showClosedRuns) {
                    ForEach(closed.prefix(closedLimit)) { row($0).selectable(Destination.goal($0.id), selected: selected, theme: theme) }
                    if closed.count > closedLimit { Button("Show more") { closedLimit += 50 }.buttonStyle(.link) }
                } header: {
                    toggleHeader("Closed runs", closed.count, $showClosedRuns)
                        .sidebarCaptureID("section:closedRuns")
                        .help("Background runs their lead closed with nothing for you. Runs you closed, or that needed you, are in Done.")
                }
            }
        }
    }

    @ViewBuilder private var ungroupTarget: some View {
        if let local = model as? Coordinator {
            GoalDropRegion(drag: drag, model: local, goalID: "", visibleIDs: [], allowsUngroup: true)
        }
    }

    /// One of the user's groups (#373): its header shows or hides it, drags to move it among
    /// the groups, takes goals dropped on it, and has the group's menu. An empty group says
    /// how to fill it.
    @ViewBuilder private func groupSection(_ group: GoalGroup, _ members: [GoalNode]) -> some View {
        let expanded = expansion("group:" + group.id)
        let local = model as? Coordinator
        Section(isExpanded: expanded) {
            if members.isEmpty {
                Text("Drag goals here, or use Move to Group").font(.callout).foregroundStyle(theme.mutedTextColor)
                    .overlay { if let local { GoalDropRegion(drag: drag, model: local, goalID: "", visibleIDs: [], header: group.id) } }
                    .sidebarCaptureID("groupEmpty:" + group.id)
            } else {
                outline(members, group: group.id)
            }
        } header: {
            header(group.name, members.count).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                .overlay {
                    if let local {
                        GoalDropRegion(drag: drag, model: local, goalID: "", visibleIDs: members.map(\.key), header: group.id).padding(.vertical, -3)
                        GroupHeaderHandle(drag: drag, groupID: group.id, label: "\(group.name), \(members.count) \(members.count == 1 ? "goal" : "goals")",
                                          expanded: expanded.wrappedValue, menu: groupMenu(group, local)) { withAnimation { expanded.wrappedValue.toggle() } }
                    }
                }
                .sidebarCaptureID("group:" + group.id)
        }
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

    /// Whether a section is open; collapsed ones are remembered by key across launches.
    private func expansion(_ key: String) -> Binding<Bool> { SidebarSections.binding(key, $collapsedSections) }

    @ViewBuilder private var searchResults: some View {
        let matches = nodes(MergedSidebar.search(sidebarHosts, query: query))
        Section(matches.isEmpty ? "No matching goals" : "\(matches.count) matching") {
            ForEach(matches) { row($0, showParent: true).selectable(Destination.goal($0.id), selected: selected, theme: theme) }
        }
    }

    /// Goals are reordered among the siblings they're shown with, by dragging their icon
    /// (#113), remote ones too: this Mac keeps the order (#278). A goal's reviews (#309) are rows
    /// after it and its subgoals, always shown, with no caret of their own (#312). They move
    /// with their goal. A drop on the row of a goal with reviews puts the dragged goal
    /// before it, and one on its last review after it, so nothing lands between them.
    /// In a group (`group`, #373), a goal from elsewhere dropped on a top-level row joins it there.
    private func outline(_ nodes: [GoalNode], group: String? = nil, allowsUngroup: Bool = false) -> some View {
        var peers: [String: [String]] = [:]
        func visit(_ level: [GoalNode]) {
            let keys = level.map(\.key)
            for node in level { peers[node.key] = keys; node.children.map(visit) }
        }
        visit(nodes)
        let top = Set(nodes.map(\.key))
        return GoalOutline(items: OutlineItem.items(nodes, id: \.id, children: \.children, reviews: \.reviews), expanded: $expanded) { node in
            row(node, peers: peers[node.key], group: top.contains(node.key) ? group : nil, allowsUngroup: allowsUngroup)
                .selectable(Destination.goal(node.id), selected: selected, theme: theme)
        } review: { node, review, last in
            reviewRow(node, review, dropPeers: last ? peers[node.key] : nil, group: top.contains(node.key) ? group : nil, allowsUngroup: allowsUngroup)
        }
    }

    /// A review's row (#309), under its goal.
    private func reviewRow(_ node: GoalNode, _ review: SidebarReview, dropPeers: [String]?, group: String?, allowsUngroup: Bool) -> some View {
        let host = node.host, target = Destination.review(goal: node.id, guide: review.id)
        let scope = ReviewDrag.Scope(host: host, goalID: node.id)
        let goal = host.view.state.goals?.first { $0.id == node.id }
        let canReorder = node.reviews.count > 1 && goal != nil && host.reviewReorderUnavailable == nil
        return SidebarReviewRow(review: review, selected: selected == target).equatable()
            .overlay(alignment: .leading) {
                if canReorder, let goal {
                    ReviewDragHandle(drag: reviewDrag, source: .init(scope: scope, goal: goal, guideID: review.id, listedOnly: true),
                               title: review.title, reportError: { model.ui.errorMessage = $0 }, onClick: { destination = target })
                        .frame(width: NextGoalRow.iconWidth, height: 18)
                }
            }
            .overlay {
                if canReorder {
                    ReviewDropRegion(drag: reviewDrag, scope: scope, guideID: review.id)
                }
            }
            .overlay {
                if let dropPeers, let orderer = model as? Coordinator, node.goal.status != "done" {
                    GoalDropRegion(drag: drag, model: orderer, goalID: node.key, visibleIDs: dropPeers, only: .after, group: group, allowsUngroup: allowsUngroup).padding(.vertical, -3)
                }
            }
            .sidebarCaptureID("review:" + node.id + "/" + review.id)
            .contextMenu {
                ReviewRowMenu(model: host, review: review, markDone: {
                    ReviewActions.setDone(host, review.id, true)
                    // Its row goes away, so the selection goes to its goal.
                    if selected == target { destination = .goal(node.id) }
                }, hide: {
                    ReviewActions.setHidden(host, review.id, true)
                    // As for done: its row goes away, and the goal's Reviews tab lists it (#323).
                    if selected == target { destination = .goal(node.id) }
                }, showGoal: { destination = .goal(node.id) })
            }
            .selectable(target, selected: selected, theme: theme)
    }

    /// A collapsible section's whole header row toggles it, not only the hover arrow
    /// (#146, #217). Every collapsible section in the sidebar uses this header.
    private func toggleHeader(_ title: String, _ count: Int?, _ expanded: Binding<Bool>, color: Color? = nil) -> some View {
        Self.toggleHeader(title, count, expanded, color: color, theme: theme)
    }
    static func toggleHeader(_ title: String, _ count: Int?, _ expanded: Binding<Bool>, color: Color? = nil, theme: WorkspaceTheme) -> some View {
        toggleHeader(title, count, expanded, color: color, theme: theme) { EmptyView() }
    }
    /// With `trailing` after the count, such as Background's running goals (#295).
    static func toggleHeader<Trailing: View>(_ title: String, _ count: Int?, _ expanded: Binding<Bool>, color: Color? = nil, theme: WorkspaceTheme, @ViewBuilder trailing: () -> Trailing) -> some View {
        let extra = trailing()
        return Button { withAnimation { expanded.wrappedValue.toggle() } } label: {
            HStack(spacing: 4) { header(title, count, color: color, theme: theme); extra }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).help(expanded.wrappedValue ? "Hide" : "Show")
    }
    private func header(_ title: String, _ count: Int?, color: Color? = nil) -> some View { Self.header(title, count, color: color, theme: theme) }
    static func header(_ title: String, _ count: Int?, color: Color? = nil, theme: WorkspaceTheme) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(color ?? theme.secondaryTextColor)
            if let count { Text("\(count)").foregroundStyle(theme.mutedTextColor) }
        }
    }

    @ViewBuilder private func row(_ node: GoalNode, showParent: Bool = false, peers: [String]? = nil, group: String? = nil, allowsUngroup: Bool = false) -> some View {
        let host = node.host, goal = node.goal
        if let cell = host.projection.cell(goal.id) {
            let parent = showParent ? goal.parentID.flatMap { host.projection.placements[$0]?.title } : nil
            let orderer = model as? Coordinator
            SidebarGoalRow(cell: cell, model: host, orderer: orderer, key: node.key, remote: host as? RemoteHost, parentTitle: parent,
                           drag: peers == nil || orderer == nil ? nil : drag, peers: peers, dropOnly: node.reviews.isEmpty ? nil : .before,
                           group: group, allowsUngroup: allowsUngroup) { destination = .goal(goal.id) }
        }
    }
}

/// The goals' outline (#312): `OutlineGroup`'s rows, a goal with subgoals behind its caret,
/// collapsed until opened, and its reviews after them (`OutlineItem`), with the expansion held
/// above the list (`NextSidebar.expandedGoals`) instead of in it.
private struct GoalOutline<GoalRow: View, ReviewRow: View>: View {
    let items: [OutlineItem<GoalNode>]
    @Binding var expanded: Set<String>
    @ViewBuilder let goal: (GoalNode) -> GoalRow
    @ViewBuilder let review: (GoalNode, SidebarReview, Bool) -> ReviewRow
    var body: some View {
        ForEach(items, id: \.rowID) { item in
            switch item.kind {
            case .goal(let node):
                if let children = item.children {
                    DisclosureGroup(isExpanded: Binding(get: { expanded.contains(node.key) }, set: { open in
                        if open { expanded.insert(node.key) } else { expanded.remove(node.key) }
                    })) {
                        GoalOutline(items: children, expanded: $expanded, goal: goal, review: review)
                    } label: { goal(node) }
                } else {
                    goal(node)
                }
            case .review(let node, let review, let last): self.review(node, review, last)
            }
        }
    }
}

/// A sidebar row bound to its goal's cell, so the goal's changes redraw this row only.
private struct SidebarGoalRow: View {
    let cell: GoalCell
    let model: any WorkspaceHost
    /// This Mac's coordinator, which places every host's goals (#278).
    let orderer: Coordinator?
    let key: String
    let remote: RemoteHost?
    let parentTitle: String?
    let drag: GoalSidebarDrag?
    let peers: [String]?
    /// With reviews under it (#309), a drop on the row goes before the goal.
    var dropOnly: GoalDropRegion.Region.Edge?
    /// The group whose top-level row this is (#373).
    var group: String? = nil
    var allowsUngroup = false
    let onSelect: () -> Void
    var body: some View {
        let goal = cell.summary
        NextGoalRow(goal: goal, parentTitle: parentTitle, drag: drag, dragKey: key, remote: remote, onSelect: onSelect)
            .equatable()
            .overlay {
                if let peers, let drag, let orderer {
                    GoalDropRegion(drag: drag, model: orderer, goalID: key, visibleIDs: peers, only: dropOnly, group: group, allowsUngroup: allowsUngroup)
                        .padding(.vertical, -3)
                }
            }
            .sidebarCaptureID("goal:" + goal.id)
            .contextMenu { NextGoalMenu(model: model, summary: goal) }
    }
}

/// One goal in the sidebar. It shows only its summary, so it redraws only when
/// that summary changes.
/// The Goal manager's (#280) and Quick chat's (#303) sidebar rows, marked as a goal's row is
/// (`NextGoalRow`): the icon in the working color with a play mark while it works, and an
/// unread dot and a semibold title when it answered since you looked.
/// Scheduled goals, with the number of script triggers waiting for the user's approval. It
/// observes the host itself, since the Equatable sidebar doesn't redraw for that count.
private struct ScheduledGoalsNavRow: View {
    @LiveModel var model: any WorkspaceHost
    @ObservedObject private var remotes = RemoteHosts.shared
    var body: some View {
        let pending = model.pendingTriggerCount + remotes.hosts.map(\.pendingTriggerCount).reduce(0, +)
        DiscussionNavRow(title: "Scheduled goals", symbol: NavigationTarget.scheduledGoalsIcon, running: false, unseen: false, inboxCount: pending,
                         countHelp: "\(pending) trigger\(pending == 1 ? "" : "s") waiting for your approval")
            .help(pending > 0 ? "Goals ymux creates at times you choose, and \(pending) trigger\(pending == 1 ? "" : "s") waiting for your approval" : "Goals ymux creates at times you choose")
    }
}

private struct DiscussionNavRow: View {
    @Environment(\.workspaceTheme) private var theme
    let title: String
    let symbol: String
    let running: Bool
    let unseen: Bool
    var inboxCount = 0
    /// The count's tooltip; the goal manager's inbox by default.
    var countHelp: String?
    var body: some View {
        Label {
            HStack(spacing: 4) {
                Text(title).fontWeight(unseen || inboxCount > 0 ? .semibold : nil)
                Spacer(minLength: 4)
                if inboxCount > 0 {
                    Text(inboxCount > 99 ? "99+" : String(inboxCount)).font(.caption).monospacedDigit()
                        .foregroundStyle(theme.unreadColor).frame(minWidth: 14, minHeight: 14)
                        .help(countHelp ?? "\(inboxCount) messages waiting for the goal manager. Talk to it to have it read them.")
                } else if unseen {
                    Circle().fill(theme.unreadColor).frame(width: 8, height: 8).frame(width: 14, height: 14)
                        .help(title + " answered since you last looked")
                }
            }
        } icon: {
            Color.clear.frame(width: 20, height: 16).overlay(
                Image(systemName: symbol).foregroundStyle(running ? AnyShapeStyle(theme.workingColor) : AnyShapeStyle(theme.secondaryTextColor))
                    .overlay(alignment: .topTrailing) {
                        if running { Image(systemName: "play.fill").font(.system(size: 7, weight: .bold)).foregroundStyle(theme.workingColor).offset(x: 5, y: -4) }
                    })
        }
        .frame(minHeight: 22)
        .help(running ? title + " is working" : "")
        .accessibilityElement(children: .combine)
        .accessibilityValue((inboxCount > 0 ? "\(inboxCount) inbox messages waiting, " : "") + (unseen ? "Unread, " : "") + (running ? "Working" : ""))
    }
}

struct NextGoalRow: View, Equatable {
    @Environment(\.workspaceTheme) private var theme
    let goal: GoalSummary
    var parentTitle: String?
    var drag: GoalSidebarDrag?
    /// What the drag moves: the goal's `SidebarOrder` key (#278).
    var dragKey: String?
    /// The remote host that has the goal; nil for this Mac's (#274).
    var remote: RemoteHost?
    var onSelect: () -> Void = {}
    nonisolated static func == (a: Self, b: Self) -> Bool { a.goal == b.goal && a.parentTitle == b.parentTitle && a.drag === b.drag && a.dragKey == b.dragKey && a.remote === b.remote }
    var body: some View {
        let phase = goal.phase
        HStack(spacing: Self.iconSpacing) {
            // The icon says an agent is working; the right edge shows only what is for you (#249).
            ProjectIconView(icon: goal.icon).foregroundStyle(goal.showsRunning ? AnyShapeStyle(theme.workingColor) : AnyShapeStyle(theme.secondaryTextColor)).frame(width: Self.iconWidth)
                .overlay(alignment: .topTrailing) {
                    if goal.showsRunning {
                        Image(systemName: "play.fill").font(.system(size: 7, weight: .bold)).foregroundStyle(theme.workingColor).offset(x: 5, y: -4)
                    }
                }
                // Which host has the goal: a cloud on the icon's lower corner (#274).
                .overlay(alignment: .bottomTrailing) {
                    if let remote { RemoteHostMark(host: remote, size: 9, halo: true).offset(x: 6, y: 5) }
                }
                .overlay {
                    if let drag, goal.status != "done" { GoalDragHandle(drag: drag, goalID: dragKey ?? goal.id, title: goal.title, onClick: onSelect) }
                }
            VStack(alignment: .leading, spacing: 1) {
                // A background goal outside Background, or done, says so with a quiet glyph after its
                // title (#279), inline so it doesn't take a column from the title.
                (Text(goal.title).fontWeight(goal.unseenUpdate && !goal.quietInBackground ? .semibold : nil)
                    + (goal.showsBackgroundMark ? Text("  ") + Text(Image(systemName: GoalSections.backgroundSymbol)).font(.caption2).foregroundColor(theme.secondaryTextColor).accessibilityLabel(Text("")) : Text("")))
                    .lineLimit(2)
                if let parentTitle {
                    Text("in " + parentTitle).font(.caption).foregroundStyle(theme.secondaryTextColor).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            trailing(goal.sidebarMarks, phase)
        }
        // On the row, because the drag handle covers the icon.
        .help(goal.showsRunning ? "An agent is working" : goal.showsBackgroundMark ? "Runs in the background" : "")
        .accessibilityElement(children: .combine)
        .accessibilityValue((goal.unseenUpdate && !goal.quietInBackground ? "Unread, " : "") + (phase == .needsYou && goal.running ? "Needs you, agent working" : phase.title) + (goal.background ? ", runs in the background" : ""))
    }
    static let iconWidth: CGFloat = 18
    static let iconSpacing: CGFloat = 8
    /// Where the title starts in the row: a review's name under its goal starts here too (#319).
    static let titleInset = iconWidth + iconSpacing
    /// The width of a column of marks at a row's right edge: a dot's or a clock's (#312).
    static let markColumn: CGFloat = 14
    /// The marks at the right, in the columns `SidebarMarks` gives them (#312): the status column
    /// at the edge (the needs-you count, the unread dot or a lone clock, all centered on one x),
    /// the warning left of it, and a clock beside a dot leftmost. A row takes only the columns of
    /// marks it shows, so titles keep the width they had in v0.204.0.
    private func trailing(_ marks: SidebarMarks, _ phase: GoalPhase) -> some View {
        HStack(spacing: 3) {
            if marks.clockBeside { clock(phase) }
            if let note = marks.warning {
                // A background goal's problem says why it left Background (#295).
                Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(theme.attentionColor).help(note)
                    .frame(width: Self.markColumn)
            }
            switch marks.status {
            case .count:
                let badge = NeedsYouBadge(count: goal.needsYouCount, shade: goal.needsYouShade, since: goal.waitingSince)
                SidebarStatusMark(count: badge, mark: badge.fixedSize())
            case .dot:
                // The discussion's posts only: each review has its own row and dot (#309).
                SidebarStatusMark(mark: Circle().fill(theme.unreadColor).frame(width: 8, height: 8)
                    .help("New agent posts in the discussion you haven't looked at yet"))
            case .clock: SidebarStatusMark(mark: clock(phase))
            case .none: if marks.columns > 0 { Color.clear.frame(width: Self.markColumn, height: 14) }
            }
        }
    }
    private func clock(_ phase: GoalPhase) -> some View {
        phase.mark.help(goal.nextCheck.map { "Next check " + $0.formatted(date: .omitted, time: .shortened) } ?? "Waiting")
    }
}

/// A mark in the sidebar's status column (#312). Counts, dots and lone clocks are centered on one
/// x: the middle of a one-digit count, which sits flush with the edge as in v0.204.0. A dot or a
/// clock still takes 14 pt and a count its own width, as in v0.204.0, so titles keep their width;
/// only where a dot, a clock or a longer count is drawn moves.
struct SidebarStatusMark<Mark: View>: View {
    /// A needs-you count, whose own width the mark takes; nil for a dot or a clock.
    var count: NeedsYouBadge?
    let mark: Mark
    var body: some View {
        Group {
            if let count { count.hidden() } else { Color.clear.frame(width: NextGoalRow.markColumn, height: 14) }
        }.overlay(alignment: .trailing) {
            NeedsYouBadge(count: 1).fixedSize().hidden().overlay { mark }
        }
    }
}

private extension View {
    /// Tags a sidebar row and draws its selected background in the theme's selection
    /// color. The list itself only takes the theme color for its emphasized selection,
    /// so while the sidebar lacks focus it drew the system grey (#213).
    func selectable(_ destination: Destination, selected: Destination?, theme: WorkspaceTheme) -> some View {
        tag(destination).listRowBackground(selected == destination ? RoundedRectangle(cornerRadius: 5).fill(theme.selectionColor).padding(.horizontal, 10) : nil)
    }
}

private struct SidebarListIdentity: Hashable {
    let grouping: String
    let groupIDs: [String]
    let membership: [String: String]
}

/// Turns off the list's own selection highlight, so the row backgrounds above draw
/// the selection in the theme's color whether or not the sidebar has focus (#213).
/// AppKit's unfocused highlight is a fixed grey, drawn over any row background.
private struct SidebarSelectionStyle: NSViewRepresentable {
    /// Re-applies the style whenever the selection changes, in case the list resets it.
    let selected: Destination?
    /// Re-applies the style when the list changes underneath the same selected goal.
    let identity: SidebarListIdentity
    let viewport: Viewport
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            // The nearest list around this background view is the sidebar's.
            var ancestor = view.superview
            while let current = ancestor {
                if let outline = WorkspaceKeyboard.descendants(current).lazy.compactMap({ $0 as? NSOutlineView }).first {
                    if outline.selectionHighlightStyle != .none { outline.selectionHighlightStyle = .none }
                    if let scroll = outline.enclosingScrollView { viewport.attach(to: scroll) }
                    return
                }
                ancestor = current.superview
            }
        }
    }

    /// Capture the old outline's position before SwiftUI applies the new list identity.
    @MainActor final class Viewport {
        private weak var clip: NSClipView?
        private var identity: SidebarListIdentity?
        private var savedOrigin: NSPoint?
        func preservingPosition(for identity: SidebarListIdentity) -> SidebarListIdentity {
            guard self.identity != identity else { return identity }
            savedOrigin = self.identity?.grouping == identity.grouping ? savedOrigin ?? clip?.bounds.origin : nil
            self.identity = identity
            return identity
        }

        func attach(to scroll: NSScrollView) {
            let next = scroll.contentView
            guard next !== clip else { return }
            clip = next
            if let savedOrigin {
                let bounds = NSRect(origin: savedOrigin, size: next.bounds.size)
                next.scroll(to: next.constrainBoundsRect(bounds).origin)
                scroll.reflectScrolledClipView(next)
            }
            savedOrigin = nil
        }
    }
}

/// The sidebar sections the user collapsed, one key per line in `nextCollapsedSections`.
enum SidebarSections {
    static func collapsed(_ stored: String) -> [String] { stored.split(separator: "\n").map(String.init) }
    static func setting(_ key: String, open: Bool, in stored: String) -> String {
        (collapsed(stored).filter { $0 != key } + (open ? [] : [key])).joined(separator: "\n")
    }
    static func binding(_ key: String, _ stored: Binding<String>) -> Binding<Bool> {
        Binding { !collapsed(stored.wrappedValue).contains(key) } set: { open in stored.wrappedValue = setting(key, open: open, in: stored.wrappedValue) }
    }
}

/// Background's header tail while its goals work (#295): "· 2 running" after the count, with
/// the running mark goal rows use, in the working color. Nothing while none works.
struct BackgroundRunning: View {
    @Environment(\.workspaceTheme) private var theme
    let count: Int
    var body: some View {
        if count > 0 {
            HStack(spacing: 3) {
                Text("·").foregroundStyle(theme.mutedTextColor)
                Image(systemName: "play.fill").font(.system(size: 7, weight: .bold))
                Text("\(count) running")
            }
            .foregroundStyle(theme.workingColor)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(count) running")
            .help(count == 1 ? "A background goal is working" : "\(count) background goals are working")
        }
    }
}

/// The archive box after an archived project's name in the project grouping (#298).
struct ArchivedProjectMark: View {
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        Image(systemName: "archivebox").font(.caption2).foregroundStyle(theme.secondaryTextColor)
            .help("Archived project: left out of New goal and quick chat. Its goals keep working.")
            .accessibilityLabel("Archived")
    }
}

/// Archive and Unarchive from the project page and the project grouping's header menu (#298).
@MainActor enum ProjectArchiveActions {
    static func set(_ model: any WorkspaceHost, _ id: String, archived: Bool) {
        do { try model.setProjectArchived(id, archived: archived) } catch { model.ui.errorMessage = error.localizedDescription }
    }
}
