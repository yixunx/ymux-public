import SwiftUI
import YmuxCore

struct GoalNode: Identifiable {
    let goal: GoalPlacement
    /// The host that has the goal: this Mac's or a remote host (#274).
    let host: any WorkspaceHost
    /// Which host: 0 for this Mac, then the remote hosts in Settings order (`MergedSidebar.Node.host`).
    let hostIndex: Int
    /// The goal's key in this Mac's sidebar order (`SidebarOrder`, #278).
    let key: String
    let children: [GoalNode]?
    /// Its listed reviews (#309), rows under it after its subgoals (`OutlineItem`).
    var reviews: [SidebarReview] = []
    var id: String { goal.id }
}

/// One list of goals, grouped by what they need. Projects are a grouping option,
/// not a separate mode; sessions are reached through their goal or ⌘P.
/// Its rows are an AppKit outline view (`SidebarOutline`) that reads the projections: the
/// rows change only when goals move, and each row redraws only for its own goal's changes,
/// not for every agent event (#121).
///
/// It's Equatable on the selection, so the window redrawing for other changes
/// doesn't rebuild the rows.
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
    let managerAction: (WorkspaceAction) -> Void
    nonisolated static func == (a: Self, b: Self) -> Bool { a.model === b.model && a.selected == b.selected && a.sidebarShown == b.sidebarShown }
    @AppStorage(SidebarGrouping.key) private var grouping = SidebarGrouping.status.rawValue
    @AppStorage(MacAppearance.sections) private var collapsedSections = ""
    @AppStorage(MacAppearance.snoozed) private var showSnoozed = false
    @AppStorage(MacAppearance.done) private var showDone = false
    /// Background starts collapsed: its goals are the ones you don't need to see (#279).
    @AppStorage(MacAppearance.background) private var showBackground = false
    /// Background's closed runs start collapsed (#295).
    @AppStorage(MacAppearance.closedRuns) private var showClosedRuns = false
    @State private var doneLimit = 25
    @State private var closedLimit = 25
    @State private var usage = SidebarUsage()
    @State private var compactToolbar = true
    @State private var drag = GoalSidebarDrag()
    @State private var reviewDrag = ReviewDrag()
    /// Remote hosts' goals share the sections with this Mac's (#274); only adding or removing a host redraws this.
    @ObservedObject private var remotes = RemoteHosts.shared
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        let sections = SidebarSectionState(collapsed: Set(SidebarSections.collapsed(collapsedSections)), snoozed: showSnoozed, done: showDone,
                                           background: showBackground, closedRuns: showClosedRuns, doneLimit: doneLimit, closedLimit: closedLimit)
        SidebarOutline(model: model, remotes: remotes.hosts, destination: $destination, selected: selected, grouping: grouping, sections: sections,
                       memory: memory, theme: theme, inbox: inbox, enterInbox: enterInbox, drag: drag, reviewDrag: reviewDrag,
                       setOpen: setOpen, showMore: { more in if more == .done { doneLimit += 50 } else { closedLimit += 50 } }, managerAction: managerAction)
            // A goal dropped below the rows leaves its group (#375).
            .overlay {
                if grouping == SidebarGrouping.status.rawValue, let local = model as? Coordinator {
                    GoalDropRegion(drag: drag, model: local, goalID: "", visibleIDs: [], allowsUngroup: true, sidebarBlank: true)
                }
            }
            .onReceive(SidebarUsage.changes(local: model as? Coordinator, remotes: remotes.hosts)) { usage.update($0) }
            .onGeometryChange(for: Bool.self) { $0.size.width < 272 } action: { compactToolbar = $0 }
            // Optional items come and go to the left of grouping, which stays in place (#290).
            .toolbar {
                // After the system's sidebar toggle, pushed to the sidebar's trailing edge.
                if sidebarShown {
                    if #available(macOS 26.0, *) { ToolbarSpacer(.flexible) }
                    if usage.visible && compactToolbar {
                        // At 220 pt the traffic lights and sidebar toggle leave 91 pt. Share the
                        // item padding so even 100%, the cloud and grouping fit without overflow.
                        ToolbarItem {
                            HStack(spacing: 3) { toolbarButtons }
                                .buttonStyle(.plain).menuStyle(.borderlessButton)
                                .labelStyle(.iconOnly).controlSize(.small)
                                .frame(maxWidth: 86, alignment: .trailing).fixedSize()
                        }
                    } else {
                        ToolbarItemGroup { toolbarButtons }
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

    @ViewBuilder private var toolbarButtons: some View {
        if usage.visible { UsageToolbarButton(usage: usage, compact: compactToolbar) }
        if !remotes.hosts.isEmpty { RemoteHostsButton(hosts: remotes.hosts) }
        SidebarGroupingMenu(grouping: $grouping)
    }

    /// Shows or hides a section; collapsed ones are remembered across launches.
    private func setOpen(_ section: SidebarSection, _ open: Bool) {
        switch section {
        case .collapsible(let key): collapsedSections = SidebarSections.setting(key, open: open, in: collapsedSections)
        case .snoozed: showSnoozed = open
        case .done: showDone = open
        case .background: showBackground = open
        case .closedRuns: showClosedRuns = open
        }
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
    /// The window's menu uses the mounted outline, including its current expansion state.
    weak var controller: SidebarOutlineController?
    /// The goals whose subgoals show, by `SidebarOrder` key; not kept across launches.
    @Published var expanded: Set<String> = []
}

/// The sections' headers, which the outline's header rows (`SidebarOutline`) and the goal page share.
enum GoalSections {
    static let backgroundSymbol = "rectangle.stack"

    /// A collapsible section's whole header row toggles it, not only the hover arrow
    /// (#146, #217). Every collapsible section in the sidebar uses this header.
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
    static func header(_ title: String, _ count: Int?, color: Color? = nil, theme: WorkspaceTheme) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(color ?? theme.secondaryTextColor)
            if let count { Text("\(count)").foregroundStyle(theme.mutedTextColor) }
        }
    }
}

/// A sidebar row bound to its goal's cell, so the goal's changes redraw this row only.
struct SidebarGoalRow: View {
    let cell: GoalCell
    let model: any WorkspaceHost
    /// This Mac's coordinator, which places every host's goals (#278).
    let orderer: Coordinator?
    let key: String
    let remote: RemoteHost?
    let parentTitle: String?
    let drag: GoalSidebarDrag?
    /// The goals a drop on it is placed among: its siblings.
    let peers: SidebarPeers?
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
                    GoalDropRegion(drag: drag, model: orderer, goalID: key, visibleIDs: [], only: dropOnly, group: group, allowsUngroup: allowsUngroup, peers: peers)
                        .padding(.vertical, -3)
                }
            }
            .sidebarCaptureID("goal:" + goal.id)
            .contentShape(Rectangle())
            .contextMenu { NextGoalMenu(model: model, summary: goal) }
    }
}

/// Each discussion observes its own marks, so a reply only redraws its row.
struct ManagerNavRow: View {
    @LiveModel var model: any WorkspaceHost
    let id: String?
    let action: (WorkspaceAction) -> Void
    var body: some View {
        let view = model.view
        if let manager = view.goalManager(id) {
            let multiple = view.goalManagers.count > 1
            DiscussionNavRow(title: "Goal manager", symbol: "sparkles", running: manager.activeTurn != nil || view.hasBackgroundWork(manager),
                             unseen: view.discussionForManager(manager.id)?.unseenAt != nil, inboxCount: view.managerInboxMessages(for: id).count,
                             description: multiple ? view.managerDescription(manager.id) : nil)
                .contentShape(Rectangle())
                .contextMenu {
                    ManagerMenu(model: model, manager: manager, clearBlocker: model.goalManagerClearBlocker(conversationID: id), clear: {
                        model.ui.perform { try await model.clearGoalManager(requestID: nil, conversationID: manager.id) }
                    }, action: action, sidebar: true)
                }
        }
    }
}

struct QuickChatNavRow: View {
    @LiveModel var model: any WorkspaceHost
    let id: String?
    let action: (WorkspaceAction) -> Void
    var body: some View {
        let view = model.view
        let chat = view.quickChat(id)
        let description = chat.flatMap { view.quickChats.count > 1 ? view.quickChatDescription($0.id) : nil }
        let waiting = chat.map { view.isHeldUp($0.id) } ?? false
        DiscussionNavRow(title: "Quick chat", symbol: waiting ? "hand.raised.fill" : "bubble.left.and.text.bubble.right",
                         running: chat.map { $0.activeTurn != nil || view.hasBackgroundWork($0) } ?? false,
                         unseen: chat.flatMap { view.discussionForQuickChat($0.id)?.unseenAt } != nil,
                         description: description)
            .contentShape(Rectangle())
            .contextMenu {
                QuickChatMenu(model: model, chat: chat, clearBlocker: model.quickChatClearBlocker(conversationID: id), clear: {
                    model.ui.perform { try await model.clearQuickChat(conversationID: chat?.id) }
                }, action: action)
            }
    }
}

struct DiscussionNavRow: View {
    @Environment(\.workspaceTheme) private var theme
    let title: String
    let symbol: String
    let running: Bool
    let unseen: Bool
    var inboxCount = 0
    var description: String?
    private var fullTitle: String { title + (description.map { " (" + $0 + ")" } ?? "") }
    var body: some View {
        HStack(spacing: 0) {
            // Fit wide symbols inside the icon box and start the title in the goal column.
            Image(systemName: symbol).resizable().scaledToFit()
                .frame(width: NextGoalRow.iconWidth, height: 16, alignment: .leading)
                .frame(width: 20)
                .foregroundStyle(running ? theme.workingColor : theme.secondaryTextColor)
                .overlay(alignment: .topTrailing) {
                    if running {
                        Image(systemName: "play.fill").font(.system(size: 7, weight: .bold))
                            .foregroundStyle(theme.workingColor).offset(x: 3, y: -4)
                    }
                }
                .frame(width: NextGoalRow.titleInset, alignment: .leading)
            HStack(spacing: 4) {
                (Text(title) + Text(description.map { " (" + $0 + ")" } ?? "").foregroundColor(theme.secondaryTextColor))
                    .lineLimit(1).truncationMode(.tail).fontWeight(unseen || inboxCount > 0 ? .semibold : nil)
                Spacer(minLength: 4)
                if inboxCount > 0 {
                    Text(inboxCount > 99 ? "99+" : String(inboxCount)).font(.caption).monospacedDigit()
                        .foregroundStyle(theme.unreadColor).frame(minWidth: 14, minHeight: 14)
                        .help("\(inboxCount) messages waiting for the goal manager. Talk to it to have it read them.")
                } else if unseen {
                    Circle().fill(theme.unreadColor).frame(width: 8, height: 8).frame(width: 14, height: 14)
                        .help(title + " answered since you last looked")
                }
            }
        }
        .frame(minHeight: 22)
        .help(description == nil ? (running ? title + " is working" : "") : fullTitle)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(fullTitle)
        .accessibilityValue((inboxCount > 0 ? "\(inboxCount) inbox messages waiting, " : "") + (unseen ? "Unread, " : "") + (running ? "Working" : ""))
    }
}

/// One goal in the sidebar. It shows only its summary, so it redraws only when
/// that summary changes.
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

/// The sidebar sections the user collapsed, one key per line in `nextCollapsedSections`.
extension SidebarSections {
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
