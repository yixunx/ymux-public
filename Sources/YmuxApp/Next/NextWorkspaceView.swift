import SwiftUI
import AppKit
import Combine
import YmuxCore
import YmuxMac
import YmuxCanvas

enum Destination: Hashable {
    case goal(String), overview, manager, managerConversation(String), quickChat, chat(String?, String?), scheduledGoals, project(String), newGoal
    /// The original page remains the shortcut for the oldest open conversation.
    var managerID: String? {
        if case .managerConversation(let id) = self { return id }
        return nil
    }
    var isQuickChat: Bool { if case .chat = self { return true }; return self == .quickChat }
    var chatHost: String? { if case .chat(let host, _) = self { return host }; return nil }
    var chatID: String? { if case .chat(_, let id) = self { return id }; return nil }
    /// The host picker owns remote conversations. Only the highlight and
    /// sidebar keyboard navigation share the local Quick chat row.
    var sidebarDestination: Destination { chatHost == nil ? self : .quickChat }
    var isManager: Bool { self == .manager || managerID != nil }
    /// A review under its goal in the sidebar (#309): the goal's ID and the guide's.
    case review(goal: String, guide: String)
    /// The goal a goal or a review belongs to.
    var goalID: String? {
        switch self {
        case .goal(let id), .review(let id, _): return id
        default: return nil
        }
    }
}

/// Scroll views can draw into the safe area behind the transparent toolbar (#473).
/// Clip the page inside the Inbox bar's inset, leaving the theme background full size.
struct WorkspaceDetail<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View { ZStack { content }.clipped() }
}

/// Keep the wide toolbar's order, but overflow Ask aside or Hide before the status change.
struct WorkspaceStatusActions<Secondary: View>: ToolbarContent {
    let compact: Bool
    let done: Bool
    let help: String
    let action: () -> Void
    @ViewBuilder let secondary: () -> Secondary

    var body: some ToolbarContent {
        let other = ToolbarItemGroup(placement: .primaryAction) { secondary() }
        // Like the page title, an overflowed button needs a new ID when its width changes.
        let status = ToolbarItem(id: compact ? "workspace-status-icon" : "workspace-status-title", placement: .primaryAction) {
            let title = done ? "Reopen" : "Mark as Done"
            let button = Button(action: action) {
                Label(title, systemImage: done ? "arrow.uturn.backward.circle" : "checkmark.circle")
            }.help(help).accessibilityLabel(title)
            if compact { button.labelStyle(.iconOnly) } else { button.labelStyle(.titleAndIcon) }
        }
        if #available(macOS 26.1, *) {
            other.visibilityPriority(.low)
            status
        } else if compact {
            // Older toolbars overflow from the trailing edge.
            status
            other
        } else {
            other
            status
        }
    }
}

/// The goal-centred workspace: goals in the sidebar, the selected goal in the
/// middle, and the selected agent's terminal in a collapsible inspector.
struct NextWorkspaceView: View {
    @ObservedObject var commands: WorkspaceCommands
    /// This window's own selection and role (#166).
    @ObservedObject var workspace: WorkspaceWindow
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    @ObservedObject var terminals: TerminalPool
    /// Inbox mode (#376): the window's one thing at a time; the sidebar column shows it instead of the goals.
    @ObservedObject var inbox: InboxController
    private struct InboxOrigin {
        let place: NavigationPlace
        let columns: NavigationSplitViewVisibility
        let sidebarSelection: Destination?
        let localSelection: WorkspaceUIState.WindowSelection
        let remoteHostID: String?
        let remoteSelection: WorkspaceUIState.WindowSelection?
        let conversationTab: ConversationTab
        let inspectorShown: Bool
        let agentPanel: AgentPanelMemory
    }
    @State private var inboxOrigin: InboxOrigin?
    @AppStorage("nextInboxScope") private var inboxScopeID = ""
    @State private var inboxScopes: [InboxSession.Scope] = []
    /// The destination observer must keep the saved selections and panel when Back leaves Inbox.
    @State private var restoringInboxOrigin = false
    @State private var restoredSidebarSelection = false
    @State private var destination: Destination?
    /// The sidebar's highlighted row. It becomes `destination` at once for a single
    /// move, but while the arrow keys step quickly through goals, only the row they
    /// stop on is opened, so passing goals don't each load a page and a terminal (#138).
    @State private var sidebarSelection: Destination?
    @State private var lastSidebarMove: TimeInterval = 0
    @State private var pendingSelection: Task<Void, Never>?
    /// Counts goal picks, so only the latest one's in-place switch goes on (#270).
    @State private var showRequest = 0
    @State private var detailWidth = WorkspaceLayout.detailMinWidth
    @State private var goalTabsWidth: CGFloat = 310
    @State private var tab: GoalTab = .discussion
    @State private var discussionReveal: GoalDiscussionReveal?
    /// The goal manager's (#280) or quick chat's tab; either page opens on its discussion.
    @State private var conversationTab: ConversationTab = .discussion
    @State private var pastSessions = PastSessionsBrowsers()
    @State private var clearingConversations: Set<String> = []
    @State private var panelManagerID: String?
    @State private var renamingQuickChatOn: (any WorkspaceHost)?
    private var pageChat: Session? { pageModel.view.quickChat(destination?.chatID) }
    private func chatDestination(_ id: String?, on host: any WorkspaceHost) -> Destination {
        if let remote = host as? RemoteHost { return .chat(remote.config.id, id) }
        return id == nil || id == host.view.quickChat?.id ? .quickChat : .chat(nil, id)
    }
    @State private var renamingManager: String?
    @State private var managerName = ""
    private var pageManager: Session? { model.view.goalManager(destination?.managerID) }
    private func managerDestination(_ id: String?) -> Destination {
        guard let id, id != model.view.topManager?.id else { return .manager }
        return .managerConversation(id)
    }
    private func selectPanelManager(_ id: String) {
        model.useManagerConversation(id)
        panelManagerID = id
    }
    private func selectInspectorManager(_ id: String) {
        model.useManagerConversation(id)
        if destination?.isManager == true { destination = managerDestination(id) }
        else { model.ui.openConversation(id) }
    }
    /// The tab each goal was left on in this window, which it opens on again (#197).
    @State private var goalTabs = GoalTabMemory()
    // The window hosts SwiftUI in an NSHostingView, which has no scene, so SceneStorage would drop writes.
    // Each window has its own; the primary window's is remembered.
    @State private var showInspector = UserDefaults.standard.object(forKey: "nextInspector") as? Bool ?? true
    /// Reviews open with the panel collapsed; other pages get it back as they left it (#318).
    @State private var agentPanel = AgentPanelMemory(shown: UserDefaults.standard.object(forKey: "nextInspector") as? Bool ?? true)
    @State private var columns: NavigationSplitViewVisibility = WorkspaceLayout.sidebarShown ? .all : .detailOnly
    // Read once: pane widths start where the user left them (WorkspaceLayout.swift).
    @State private var sidebarWidth = WorkspaceLayout.width(WorkspaceLayout.sidebarKey, default: 280, min: 220)
    @State private var inspectorWidth = WorkspaceLayout.width(WorkspaceLayout.inspectorKey, default: 420, min: 300)
    @State private var obsidian = ObsidianWorkspaceSync()
    /// The page's agent, or the goal manager beside the page (#398). Any move to another page, or
    /// to another Inbox item, brings the page's agent back.
    @State private var panelSelection = AgentPanelSelection()
    private var agentPanelMode: AgentPanelMode { panelSelection.mode }
    /// New goal is a sidebar destination like any other, so it's highlighted while open (#129).
    private var composing: Bool { destination == .newGoal }
    // Read contrast above the split view so all three hosted columns use the same value.
    @Environment(\.colorSchemeContrast) private var contrast
    private func headerTint(_ pane: WorkspacePane) -> some View {
        PaneHeaderTint(state: commands.keyboard.state, pane: pane, increasedContrast: contrast == .increased)
    }

    /// The agent panel: its own header in the title bar strip, then the inspector.
    private var inspectorPanel: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                HStack {
                    // The status of where the panel's agents run: a remote goal's host, else this Mac's Codex (#275).
                    if agentPanelMode == .agent, let remote = pageModel as? RemoteHost { RemoteLinkLine(host: remote) }
                    else { NextConnectionIndicator(model: model, openSession: { openSession($0, attention: nil) }).buttonStyle(.borderless).labelStyle(.titleAndIcon).font(.callout) }
                    Spacer()
                    inspectorToggle.buttonStyle(.borderless).labelStyle(.iconOnly).font(.title3)
                }
                .padding(.horizontal, 14)
                .frame(height: max(geometry.safeAreaInsets.top, 38))
                .background { headerTint(.agent) }
                if agentPanelMode != .agent {
                    AgentPanelModeBar(mode: agentPanelMode, agentName: pageAgentName, offersNewGoal: inboxItemOnPage) { mode in
                        switch mode {
                        case .agent: panelSelection.select(.agent)
                        case .goalManager: commands.send(.goalManagerPanel)
                        case .newGoal: openNewGoalPanel()
                        case .app: break
                        }
                    }
                }
                Group {
                    switch agentPanelMode {
                    case .app(let controller):
                        InlineAppPanel(controller: controller).id(ObjectIdentifier(controller))
                    // This Mac's goal manager, whatever host the page is on.
                    case .goalManager:
                        if let manager = model.view.goalManager(panelManagerID) ?? model.view.topManager {
                            GoalManagerPanel(model: model, terminals: terminals, conversationID: manager.id, select: selectPanelManager,
                                             about: inboxAbout, clear: { try await runClearConversation(.goalManager, id: manager.id) })
                                .id(manager.id)
                        }
                    // The Mac owns the draft, also for a side goal of a remote goal.
                    case .newGoal:
                        NewGoalHostChooser(local: model, draftUI: model.ui, onCreated: panelCreated, opensGoal: false, detach: detachSideGoal, note: newGoalNote)
                            .accessibilityElement(children: .contain).accessibilityIdentifier("new-goal-panel")
                    case .agent:
                        if let remote = pageModel as? RemoteHost { RemoteAgentPanel(host: remote) } else { NextAgentInspector(model: model, terminals: terminals, selectManager: selectInspectorManager) }
                    }
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .keyboardRegion(.agent)
            .ignoresSafeArea(.container, edges: .top)
        }
    }
    /// A remote goal's conversation requests (a double-clicked canvas card), which show the
    /// agent panel as this Mac's do (#275). This view doesn't observe remote hosts.
    private var remoteConversationRequests: AnyPublisher<Int, Never> {
        guard let remote = Self.host(of: destination, local: localView) else { return Empty().eraseToAnyPublisher() }
        return remote.ui.$conversationRequest.dropFirst().eraseToAnyPublisher()
    }
    /// The project a remote goal's page selects (another of the goal's projects, say),
    /// which the primary window's Obsidian workspace follows (#292).
    private var remoteProjectPaths: AnyPublisher<String?, Never> {
        guard let remote = Self.host(of: destination, local: localView) else { return Empty().eraseToAnyPublisher() }
        return remote.ui.$selectedProjectPath.dropFirst().eraseToAnyPublisher()
    }
    /// The primary window's Obsidian workspace follows the project it shows: a remote goal's
    /// synced copy in this Mac's vault (#292), else this Mac's selection. A remote project
    /// this Mac doesn't have switches nothing. `remoteProjectPath` is the remote goal's
    /// project when it's changing (a `@Published` value is sent before it's stored).
    private func followObsidian(remoteProjectPath: String?? = nil) {
        guard workspace.isPrimary && workspace.isActive else { return }
        PerfMarks.mark("obsidian.begin")
        if let remote = Self.host(of: destination, local: localView) {
            obsidian.select(remoteProjectPath: remoteProjectPath ?? remote.ui.selectedProjectPath, vaults: RemoteHosts.shared.obsidianVaults)
        } else { obsidian.select(projectPath: model.ui.selectedProjectPath) }
        PerfMarks.mark("obsidian.end")
    }
    private var goal: Goal? { if case .goal(let id) = destination { return pageModel.view.goal(id) }; return nil }
    /// What the window itself shows of the page's goal. Its body reads this, not the goal, so
    /// a post or an agent's change redraws the page and the title, not the whole window.
    private struct GoalHead: Equatable {
        let id: String
        let title: String
        let status: String
    }
    private var goalHead: GoalHead? {
        guard case .goal(let id) = destination else { return nil }
        return pageModel.view.derived("goalHead", id) { $0.goal(id).map { GoalHead(id: $0.id, title: $0.title, status: $0.status) } }
    }
    /// The review the window shows (#309), with its goal.
    private var review: (goal: Goal, guide: ReviewGuide)? {
        guard case .review(let goalID, let guideID) = destination, let goal = pageModel.view.goal(goalID),
              let guide = goal.reviewGuides?.first(where: { $0.id == guideID }) else { return nil }
        return (goal, guide)
    }
    /// The host of what the window shows: a remote goal's host (step 6b), else this Mac's.
    /// Not observed here: the page observes its own host, so a remote host's changes
    /// redraw only the page that shows them.
    private var pageModel: any WorkspaceHost { Self.host(of: destination, local: localView) ?? model }
    /// A goal this Mac has is this Mac's, should a remote host have one with the same ID
    /// (only a copy of the same data would).
    private var localView: WorkspaceView { model.view }
    static func host(of destination: Destination?, local: WorkspaceView? = nil) -> RemoteHost? {
        if let host = destination?.chatHost { return RemoteHosts.shared.host(id: host) }
        guard let id = destination?.goalID, RemoteHosts.shared.hosts.isEmpty == false else { return nil }
        // This Mac's goal unless it moved away (or is still arriving) and a host has it (#307).
        // Whether it's moving here, nil without it: the window redraws when that changes, not with every change to the goal.
        if let local, let arriving = local.derived("goalArriving", id, { $0.goal(id).map { $0.move.map { $0.stage != .leaving } ?? false } }) {
            guard arriving else { return nil }
            return RemoteHosts.shared.host(forGoal: id, live: true)
        }
        return RemoteHosts.shared.host(forGoal: id)
    }

    var body: some View {
        GeometryReader { geometry in
            workspace(width: geometry.size.width)
                .environment(\.workspaceBannerHeight, geometry.safeAreaInsets.bottom)
        }
    }

    private func splitView(width: CGFloat) -> some View {
        let theme = workspaceView.state.settings.workspaceTheme
        // AppKit needs finite maxima. Let the window and pane minimums bound resizing.
        return NavigationSplitView(columnVisibility: $columns) {
            Group {
                if inbox.active {
                    InboxRail(model: model, inbox: inbox, workspace: workspace, pageTitle: inboxPageTitle, onReview: { if case .review(_, let guide)? = destination { return $0.reviewGuideID == guide }; return false }, open: showInboxItem,
                              openReview: { openInboxReview($0, $1) }, showDiscussion: { if let id = $0.goalID { showGoalDiscussion(id) } }, reply: reply, exit: exitInbox,
                              scopes: inboxScopes, selectScope: selectInboxScope, panelMode: agentPanelMode, showGoalManager: { commands.send(.goalManagerPanel) }, newGoal: { model.ui.openNewGoal() },
                              openGoal: { NotificationCenter.default.post(name: .openGoalOnAnyHost, object: $0) })
                        .modifier(SidebarSheetHosts(model: model))
                } else {
                    NextSidebar(model: model, destination: $sidebarSelection, selected: sidebarSelection, sidebarShown: columns != .detailOnly, memory: commands.sidebarMemory,
                                inbox: inbox, enterInbox: { commands.send(.inboxToggle) }, managerAction: commands.send).equatable()
                }
            }
                .keyboardRegion(.sidebar)
                .overlay { headerTint(.sidebar) }
                .savesWidth(WorkspaceLayout.sidebarKey, min: 220)
                .navigationSplitViewColumnWidth(min: 220, ideal: sidebarWidth, max: max(220, width))
                .scrollContentBackground(.hidden)
                .background(theme.sidebarColor)
                // The sidebar list draws its selected row in the accent color; the theme's
                // accent is for actions, so the list gets the selection color (#181).
                .accentColor(theme.selectionColor)
        } detail: {
            // One view whatever the page: `detail` switches between pages, and a switch
            // from a goal to a review made SwiftUI replace the agent panel's split view
            // item; a show or hide still animating then crashed in AppKit (#322).
            WorkspaceDetail { detail }
                // Collapsed (⌃⌘S), Inbox mode is a bar over the page instead of the sidebar's card.
                .safeAreaInset(edge: .top, spacing: 0) { if inbox.active, columns == .detailOnly {
                    InboxBar(inbox: inbox, pageTitle: inboxPageTitle, reply: reply, openReview: { openInboxReview($0, $1) }, showDiscussion: { if let id = $0.goalID { showGoalDiscussion(id) } }, exit: exitInbox,
                             scopes: inboxScopes, selectScope: selectInboxScope)
                } }
                .environment(\.inboxHidden, inboxHidden)
                .environment(\.agentPanelSelection, panelSelection)
                .frame(minWidth: WorkspaceLayout.detailMinWidth, maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth = $0 }
                .background(theme.backgroundColor)
                .overlay { headerTint(.main) }
                .toolbarBackground(theme.backgroundColor, for: .windowToolbar)
                .toolbarBackground(.visible, for: .windowToolbar)
                // Their own body: the subtitle reads the goal's agents, which change all the time.
                .modifier(PageTitles(title: { title }, subtitle: { subtitle }))
                .toolbar { toolbar }
                .inspector(isPresented: $showInspector) {
                    // The hosted window merges inspector toolbar items into the main toolbar, so the
                    // panel draws its own header in the title bar strip above it, like the sidebar's toggle.
                    inspectorPanel
                    .modifier(AgentPanelAppearance(model: agentPanelMode == .agent ? pageModel : model,
                                                   mode: agentPanelMode, managerID: panelManagerID, theme: theme))
                    .savesWidth(WorkspaceLayout.inspectorKey, min: 300)
                    .inspectorColumnWidth(min: 300, ideal: inspectorWidth, max: max(300, width))
                }
        }
        .tint(theme.accentColor)
        .accentColor(theme.accentColor)
        // The theme's text levels for .primary, .secondary and .tertiary styles (#181).
        .foregroundStyle(theme.textColor, theme.secondaryTextColor, theme.mutedTextColor)
        .environment(\.workspaceKeyboard, commands.keyboard)
        .onAppear {
            // A new window starts on Overview with no agent; the first shows the restored goal.
            if destination == nil { destination = workspace.isPrimary ? model.ui.selectedGoalID.map { .goal($0) } : .overview }
            sidebarSelection = destination
            commands.destination = destination; commands.tab = tab; commands.inspectorShown = showInspector
            commands.sidebarShown = columns != .detailOnly
            recordCurrentPlace()
            inbox.openCurrent = {
                // Each item opens with its own agent in the panel (#398).
                panelSelection.select(.agent)
                if let item = inbox.current { showInboxItem(item) }
                showInboxPage()
                inbox.session?.opened()
                recordCurrentPlace()
            }
            commands.keyboard.escape = {
                if agentPanelMode != .agent { panelSelection.select(.agent); return true }
                if inbox.active { exitInbox(); return true }
                // Back to the list from a past conversation (#479).
                if conversationTab == .pastSessions, let past = pastSessions(on: destination), past.reading != nil { past.reading = nil; return true }
                return false
            }
            // ⌘R on the manager's or quick chat's other tabs returns to the Discussion and its reply box (#345).
            commands.keyboard.revealsReply = { conversationTab != .discussion && (destination?.isQuickChat == true || destination?.isManager == true && model.view.topManager != nil) }
        }
        .onDisappear {
            if inbox.active { exitInbox() }
            panelSelection.dismissApp()
            inbox.openCurrent = nil
            commands.keyboard.escape = nil
            commands.keyboard.revealsReply = nil
        }
        .onChange(of: tab) { _, value in
            commands.keyboard.clearLocalHistory()
            commands.tab = value
            if case .goal(let id) = destination { goalTabs.shown(id, tab: value.rawValue) }
            recordCurrentPlace()
        }
        .onChange(of: showInspector && agentPanelMode == .goalManager) { _, shown in
            commands.managerPanelShown = shown
        }
        .onChange(of: agentPanelMode) { _, mode in
            if mode.app != nil { showAgentPanel() }
        }
        .onChange(of: showInspector) { _, value in
            if !value { commands.keyboard.clearLocalHistory(); panelSelection.dismissApp() }
            commands.inspectorShown = value
            // The panel shown or hidden on a review is for that review only (#318).
            if !Self.isReview(destination) { saveInspectorPreference(value) }
        }
        .onChange(of: columns) { _, value in commands.sidebarShown = value != .detailOnly; if workspace.isPrimary, !inbox.active { WorkspaceLayout.sidebarShown = value != .detailOnly } }
    }

    private var currentChatIDs: [String] { destination?.isQuickChat == true ? pageModel.view.quickChats.map(\.id) : [] }

    private func workspace(width: CGFloat) -> some View {
        splitView(width: width)
        .onReceive(commands.actions) { handle($0) }
        .onChange(of: currentChatIDs) { before, ids in
            guard let page = destination, page.isQuickChat else { return }
            guard chatHost(page.chatHost) != nil else { destination = .overview; return }
            let target = page.chatID.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
            let next = chatDestination(target, on: pageModel)
            if page != next { destination = next }
            else if let target, page.chatID == nil, before.first != ids.first { pageModel.ui.openConversation(target) }
        }
        .onChange(of: model.view.goalManagers.map(\.id)) { before, after in
            if let id = panelManagerID, !after.contains(id) { panelManagerID = after.first }
            guard destination?.isManager == true else { return }
            let oldID = destination?.managerID ?? before.first
            if let oldID, after.contains(oldID) { destination = managerDestination(oldID) }
            else if let id = after.first {
                destination = .manager
                model.ui.openConversation(id)
                model.useManagerConversation(id)
                conversationTab = .discussion
            }
        }
        .onChange(of: sidebarSelection) { _, value in
            let restored = restoredSidebarSelection
            restoredSidebarSelection = false
            if !restored, !inbox.active { selectFromSidebar(value) }
        }
        .onChange(of: destination) { old, value in
            if let request = discussionReveal, value != .goal(request.goalID) { discussionReveal = nil }
            commands.keyboard.clearLocalHistory()
            PerfMarks.mark("destination")
            panelSelection.select(.agent)
            pendingSelection?.cancel(); pendingSelection = nil
            let restored = restoringInboxOrigin
            restoringInboxOrigin = false
            if !restored { updateInspector(leaving: old, opening: value) }
            // Each goal comes back on the tab it was left on; one not shown yet
            // starts on Discussion (#197, #229).
            var shownTab = tab
            if case .goal(let id) = value {
                // Where this goal is among the rows that need you, for ⇧⌘J after you answer it.
                commands.keyboard.needsYouRows = RemoteHosts.shared.needsYouRows(local: model.projection)
                shownTab = goalTab(id)
                if shownTab != tab { tab = shownTab }
                goalTabs.shown(id, tab: shownTab.rawValue)
            }
            if !restored, sidebarSelection != value { sidebarSelection = value }
            commands.destination = value
            showInboxPage()
            recordCurrentPlace()
            if !restored {
                switch value {
                case .goal(let id): workspace.selectGoal(id, on: pageModel); PerfMarks.mark("selected")
                case .review(let id, _): workspace.selectGoal(id, on: pageModel)
                case .manager, .managerConversation:
                    conversationTab = .discussion
                    if let id = model.view.goalManager(value?.managerID)?.id {
                        model.useManagerConversation(id)
                        model.ui.openConversation(id)
                    }
                case .quickChat, .chat:
                    conversationTab = .discussion
                    let host = hostModel(of: value)
                    if let id = host.view.quickChat(value?.chatID)?.id { host.ui.openConversation(id) }
                    else if value?.chatID == nil, host.view.quickChatProject != nil, host.view.canStartQuickChat {
                        host.ui.perform { _ = try await host.ui.openQuickChat() }
                    }
                default: break
                }
            }
            // Into or out of a remote goal: this Mac's selection doesn't change, so it's followed here.
            if Self.host(of: old, local: localView) != nil || pageModel is RemoteHost { followObsidian() }
        }
        // Requests to open a goal or agent are for the active window (#166).
        .onChange(of: model.ui.goalDiscussionRequest) { _, _ in
            if workspace.isActive, let id = model.ui.selectedGoalID, destination != .goal(id) { destination = .goal(id) }
        }
        // Beside an Inbox item, in the agent panel (#398); else the New Goal page.
        .onChange(of: model.ui.newGoalRequest) { _, _ in
            guard workspace.isActive else { return }
            if inboxItemOnPage { openNewGoalPanel() } else { destination = .newGoal }
        }
        // Side goals (#373) and local tasks (#313) link to discussions on any host.
        .onReceive(NotificationCenter.default.publisher(for: .openGoalOnAnyHost)) { note in
            if workspace.isActive, let id = note.object as? String {
                let host: any WorkspaceHost = Self.host(of: .goal(id), local: localView) ?? model
                guard GoalActions.goal(host, id) != nil else { model.ui.errorMessage = "That goal is no longer available."; return }
                showGoalDiscussion(id)
                discussionReveal = (note.userInfo?["entry"] as? String).map {
                    GoalDiscussionReveal(goalID: id, target: .init(entryID: $0), fromLink: true)
                }
            }
        }
        // A trigger link opens the Triggers tab of Scheduled goals at its card.
        .onReceive(NotificationCenter.default.publisher(for: .openTrigger)) { _ in
            if workspace.isActive { open(.scheduledGoals, focus: nil) }
        }
        // A review link (#188) opens the review's own item (#309), on whichever host has it.
        .onReceive(NotificationCenter.default.publisher(for: .openReviewGuide)) { note in
            // From the goal's Reviews tab (#323), opening leaves the review as listed or not.
            if workspace.isActive, let id = note.object as? String { openReview(id, focus: true, keepListing: note.userInfo?[ReviewLinks.keepListing] != nil) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .reviewsDeleted)) { note in
            guard let ids = note.object as? Set<String> else { return }
            inbox.session?.removeDeletedReviews(ids)
            if case .review(let goalID, let guideID) = destination, ids.contains(guideID) {
                goalTabs.shown(goalID, tab: GoalTab.reviews.rawValue)
                destination = .goal(goalID)
            } else if case .review(_, let guideID) = sidebarSelection, ids.contains(guideID) {
                pendingSelection?.cancel(); pendingSelection = nil
                sidebarSelection = destination
            }
        }
        .onChange(of: model.ui.conversationRequest) { _, _ in if workspace.isActive { showAgentPanel() } }
        .onReceive(RemoteHosts.shared.$hosts) { hosts in
            if let id = destination?.chatHost, !hosts.contains(where: { $0.config.id == id }) { destination = .quickChat }
        }
        .onReceive(remoteConversationRequests) { _ in if workspace.isActive { showAgentPanel() } }
        // Only the primary window's own selection switches Obsidian workspaces.
        .onChange(of: model.ui.selectedProjectPath) { _, _ in followObsidian() }
        .onReceive(remoteProjectPaths) { path in followObsidian(remoteProjectPath: path) }
        .onChange(of: workspaceView.state.settings.workspaceTheme) { _, _ in
            TerminalRuntime.shared.applyAppearance(workspaceView.state.settings); model.saveUI()
        }
        .sheet(item: Binding(get: { commands.createRole.map { CreationRole(value: $0) } }, set: { commands.createRole = $0?.value })) { role in if let local = model as? Coordinator { NewSessionView(model: local, manager: role.value == "manager") } }  // a host-local tool (its project folder)
        // Read here, in the body, so a new error redraws the window.
        .alert("Rename Conversation", isPresented: Binding(get: { renamingManager != nil }, set: { if !$0 { renamingManager = nil } })) {
            TextField("Description", text: $managerName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                guard let id = renamingManager else { return }
                if let host = renamingQuickChatOn {
                    let name = managerName
                    host.ui.perform { try await host.renameQuickChatConversation(id, name: name) }
                    return
                }
                do { try model.renameManagerConversation(id, name: managerName) }
                catch { model.ui.errorMessage = error.localizedDescription }
            }.disabled(managerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("ymux", isPresented: Binding(get: { [shown = !WindowPresentation.staysBehind && windowError != nil] in shown }, set: { if !$0 { clearErrors() } })) { Button("OK") { clearErrors() } } message: { Text(windowError ?? "") }
        #if DEBUG || YMUX_PROBE
        .task { if CaptureHarness.out != nil { await captureRun() } }
        #endif
    }

    /// A move within 250 ms of the previous one is browsing: it opens once the
    /// selection rests for twice that gap (60–150 ms), so a held key (30 ms repeat)
    /// opens its last goal soon after release. Any other move opens immediately.
    private func selectFromSidebar(_ value: Destination?) {
        pendingSelection?.cancel(); pendingSelection = nil
        guard value != destination else { return }
        let now = ProcessInfo.processInfo.systemUptime, gap = now - lastSidebarMove
        lastSidebarMove = now
        guard gap < 0.25 else { show(value); return }
        pendingSelection = Task { @MainActor in
            try? await Task.sleep(for: .seconds(min(0.15, max(0.06, gap * 2))))
            if !Task.isCancelled, sidebarSelection == value { show(value) }
        }
    }

    /// Goes to a goal picked in the sidebar. From one goal's discussion to another's, the
    /// next goal's page goes into the discussion first and the window follows once WebKit has
    /// shown it, so the title, panels and discussion change in the same frame (#270).
    /// Anything else, or a discussion that can't switch in place, changes at once.
    private func show(_ value: Destination?) {
        showRequest += 1
        guard case .goal(let id)? = value, case .goal(let current)? = destination, current != id, tab == .discussion, goalTab(id) == .discussion,
              ObjectIdentifier(hostModel(of: value)) == ObjectIdentifier(pageModel), !(pageModel is RemoteHost),
              let goal = pageModel.view.goal(id) else { destination = value; return }
        let request = showRequest
        let entries = pageModel.view.goalLedger(id)
        let discussion = GoalDiscussion(entries: entries, openActions: goal.humanActions)
        let thread = NextThreadHTML.thread(pageModel, goal: goal, entries: entries, discussion: discussion)
        PerfMarks.mark("web.prepare")
        let started = commands.discussion.show(identity: id, thread: thread, entryCount: discussion.entryCount, assets: pageModel.goalLedgerURL(id)?.deletingLastPathComponent(), host: pageModel) {
            // A later pick, or a move elsewhere meanwhile, wins.
            if request == showRequest, sidebarSelection == value { destination = value }
        }
        if !started { destination = value }
    }

    @ViewBuilder private var detail: some View {
        // A goal page marks its own regions; Overview is all canvas.
        if !composing, destination == .overview || destination?.goalID != nil { detailContent }
        else { detailContent.keyboardRegion(.discussion, prefersContent: false) }
    }
    /// The composer hands back the new goal, including its side-goal origin.
    private func didCreateGoal(_ goal: Goal) { showGoalDiscussion(goal.id) }

    private func showGoalDiscussion(_ id: String) {
        goalTabs.shown(id, tab: GoalTab.discussion.rawValue)
        destination = .goal(id); tab = .discussion
    }

    @ViewBuilder private var detailContent: some View {
        if composing {
            NewGoalHostChooser(local: model, draftUI: model.ui, onCreated: didCreateGoal)
        } else {
            switch destination {
            // One page for every goal of a host, so a switch keeps its views (#268); the page
            // starts each goal's state over itself (`NextGoalPage.PerGoal`).
            case .goal(let id):
                let pending = inbox.session?.pending
                let pendingAction = pending?.goalID == id && pending?.completes == true ? pending?.action : nil
                NextGoalPage(model: pageModel, terminals: terminals, goalID: id, tab: $tab,
                             discussionReveal: $discussionReveal, pendingDoneAction: pendingAction)
                    .environment(\.inboxItemID, inboxItemOnPage ? inbox.current?.id : nil)
                    .id(ObjectIdentifier(pageModel))
            case .review(let goalID, let guideID):
                NextReviewItemPage(model: pageModel, goalID: goalID, guideID: guideID).id(guideID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .keyboardRegion(.review)
            case .overview: NextCanvas(model: model, scope: .all)
            case .manager, .managerConversation:
                let id = pageManager?.id
                NextManagerPage(model: model, conversationID: id, tab: $conversationTab, past: pastSessions.goalManager,
                                clear: { try await runClearConversation(.goalManager, id: id) }, restored: showRestored)
                    .id(id)
            case .quickChat, .chat:
                let id = pageChat?.id ?? destination?.chatID
                let host = pageModel
                NextQuickChatPage(conversationID: id, detailWidth: detailWidth, action: commands.send, model: host, tab: $conversationTab, past: pastSessions.quickChat(on: destination?.chatHost),
                                  clear: { try await host.clearQuickChat(conversationID: id) }, restored: showRestored)
                    .id(quickChatDraftKey(id, host: destination?.chatHost))
            case .scheduledGoals: NextScheduledGoalsPage(model: model)
            case .project(let id): NextProjectPage(model: model, projectID: id, destination: $destination)
            case .newGoal, nil:
                ContentUnavailableView {
                    Label("No goal selected", systemImage: "text.bubble")
                } description: { Text("Pick a goal from the sidebar, or start a new one.") } actions: {
                    Button("New Goal") { model.ui.openNewGoal() }.buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func pastSessions(on destination: Destination?) -> PastSessionsBrowser? {
        destination?.isManager == true ? pastSessions.goalManager : destination?.isQuickChat == true ? pastSessions.quickChat(on: destination?.chatHost) : nil
    }
    /// A restored conversation is the current one: show it, ready for a reply.
    private func showRestored() {
        if destination?.isManager == true { destination = managerDestination(model.view.recentManager?.id) }
        else if let id = pastSessions.quickChat(on: destination?.chatHost).restoredID { destination = chatDestination(id, on: pageModel) }
        conversationTab = .discussion
        commands.keyboard.focus(.reply)
    }

    private var title: String {
        switch destination {
        case .goal: return goalHead?.title ?? "Goal"
        case .review: return review.map { NextReviewPage.name($0.guide) } ?? "Review"
        case .overview: return "Overview"
        case .manager, .managerConversation:
            if model.view.goalManagers.count > 1, let id = pageManager?.id { return model.view.managerDescription(id) }
            return "Goal manager"
        case .quickChat, .chat:
            if pageModel.view.quickChats.count > 1, let id = pageChat?.id { return pageModel.view.quickChatDescription(id) }
            return "Quick chat"
        case .scheduledGoals: return "Scheduled goals"
        case .project(let id): return workspaceView.projects.first { $0.id == id }?.name ?? "Project"
        case .newGoal: return "New Goal"
        case nil: return "ymux"
        }
    }
    private var subtitle: String {
        if destination?.isManager == true, let manager = pageManager {
            let status = manager.isNewManagerConversation ? "Not started" : workspaceView.phase(of: manager).title
            let prefix = workspaceView.goalManagers.count > 1 ? "Goal manager · " : ""
            return prefix + [status, manager.modelChoice?.model ?? manager.provider.title].joined(separator: " · ")
        }
        if destination?.isQuickChat == true, let chat = pageChat {
            let view = pageModel.view
            return [(pageModel as? RemoteHost)?.config.name, view.phase(of: chat).title, view.projects.first { $0.id == chat.projectID }?.name].compactMap { $0 }.joined(separator: " · ")
        }
        // A review says whose it is (#309).
        if let review {
            var parts = ["Review", review.goal.title]
            if review.guide.removedAt != nil { parts.append("Done") } else if review.guide.hiddenAt != nil { parts.append("Hidden") }
            if let remote = pageModel as? RemoteHost { parts.append(remote.config.name + (remote.isConnected ? "" : " · offline")) }
            return parts.joined(separator: " · ")
        }
        guard case .goal(let id) = destination else { return "" }
        // One query, so the title redraws when the line changes, not with every agent.
        guard var parts = pageModel.view.derived("goalSubtitle", id, { view in Self.subtitle(view, id) }) else { return "" }
        if let remote = pageModel as? RemoteHost { parts.append(remote.config.name + (remote.isConnected ? "" : " · offline")) }
        return parts.joined(separator: " · ")
    }
    static func subtitle(_ view: WorkspaceView, _ id: String) -> [String]? {
        guard let goal = view.goal(id) else { return nil }
        var parts: [String] = []
        if let owner = view.goalOwner(goal) { parts.append(owner.modelChoice?.model ?? "Codex") }
        let projects = view.goalProjectIDs(goal).map { view.goalProjectName($0) }
        if let first = projects.first { parts.append(projects.count > 1 ? "\(first) +\(projects.count - 1)" : first) }
        return parts
    }

    /// What the window shows: an action's failure on this window's hosts first, then the local host's own problem.
    private var windowError: String? { model.ui.errorMessage ?? pageModel.ui.errorMessage ?? model.view.hostError }
    private func clearErrors() { model.ui.errorMessage = nil; pageModel.ui.errorMessage = nil; if model.ui.errorMessage == nil { model.errorMessage = nil } }

    private func setStatus(_ goalID: String, _ status: String) { GoalActions.setStatus(pageModel, goalID, status) }

    private func clearConversationBlocker(_ kind: SessionDiscussionKind, id: String? = nil) -> String? {
        let managerID = id ?? pageManager?.id
        if clearingConversations.contains(kind == .goalManager ? managerID ?? "" : id ?? pageChat?.id ?? "quickChat") { return "The conversation is being cleared." }
        switch kind {
        case .goalManager: return model.goalManagerClearBlocker(conversationID: managerID)
        case .quickChat: return pageModel.quickChatClearBlocker(conversationID: id ?? pageChat?.id)
        }
    }

    private func clearConversationButton(_ kind: SessionDiscussionKind, blocker: String?) -> some View {
        Button { clearConversation(kind) } label: { Label("Clear conversation", systemImage: "eraser") }
            .labelStyle(.iconOnly)
            .help("Clear conversation")
            .accessibilityLabel("Clear conversation")
            .disabled(blocker != nil)
    }

    private func clearConversation(_ kind: SessionDiscussionKind) {
        guard clearConversationBlocker(kind) == nil else { return }
        let id = kind == .goalManager ? pageManager?.id : pageChat?.id
        let host = pageModel
        host.ui.perform { try await runClearConversation(kind, id: id, host: host) }
    }

    private func runClearConversation(_ kind: SessionDiscussionKind, id: String? = nil, host: (any WorkspaceHost)? = nil) async throws {
        if let blocker = clearConversationBlocker(kind, id: id) { throw YmuxError.message(blocker) }
        let key = id ?? ""
        clearingConversations.insert(key)
        defer { clearingConversations.remove(key) }
        switch kind {
        case .goalManager: try await model.clearGoalManager(requestID: nil, conversationID: id)
        case .quickChat: try await (host ?? pageModel).clearQuickChat(conversationID: id)
        }
    }

    private func newConversationButton(_ action: WorkspaceAction?) -> some View {
        Button("New conversation", systemImage: "plus") {
            if let action { commands.send(action) }
        }
        .labelStyle(.iconOnly)
        .disabled(action == nil)
        .help(Shortcuts.help("New conversation", .newManagerConversation))
        .accessibilityLabel("New conversation")
    }

    // The middle pane can reach 380 pt even in a wide window with both side panes open.
    private var compactGoalTabs: Bool { detailWidth < 480 }
    private var showsConversationTabs: Bool { destination?.isQuickChat == true || destination?.isManager == true && workspaceView.topManager != nil }
    private var toolbarLayout: (titleWidth: CGFloat, compactStatus: Bool) {
        let goal = goalHead
        if showsConversationTabs {
            // Keep the tabs, then the conversation actions beside a readable title, or their overflow chevron.
            let available = detailWidth - goalTabsWidth - 48 - 40
            let budget = available >= 160 ? available - 80 : available - 36
            return (min(360, max(20, (budget / 16).rounded(.down) * 16)), false)
        }
        if goal == nil {
            guard let guide = review?.guide, guide.hiddenAt == nil, guide.removedAt == nil else { return (360, false) }
        }

        // Priority alone can't fit a 122 pt button where a 33 pt icon used to be.
        // Reserve the measured tabs, margins and chevron, then the status button.
        let available = detailWidth - (goal == nil ? 0 : goalTabsWidth) - 48
        var labeledWidth: CGFloat = goal?.status == "done" ? 84 : 128
        if #unavailable(macOS 26.1), goal == nil || (goal?.status != "done" && !pageModel.view.isRemote) {
            // With no visibility priority, the leading icon must also fit in the wide layout.
            labeledWidth += 36
        }
        // Prefer the icon to reducing the page title below 80 pt.
        let compact = available < labeledWidth + 80
        let budget = available - (compact ? 36 : labeledWidth)
        return (min(360, max(20, (budget / 16).rounded(.down) * 16)), compact)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        let layout = toolbarLayout
        WorkspaceTitle(heading: { title }, caption: { subtitle }, captionInHelp: goalHead != nil, maxWidth: layout.titleWidth)
        if let goal = goalHead {
            let tabs = ToolbarItem(placement: .principal) {
                // At the tightest widths, AppKit sizes every segment for the longest label.
                // Keep the counts in help there so all four tab names still fit.
                GoalTabPicker(host: pageModel, goalID: goal.id, showsCounts: detailWidth >= 440, tab: $tab)
                    .transformEnvironment(\.controlSize) { if compactGoalTabs { $0 = .small } }
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { goalTabsWidth = $0 }
            }
            if #available(macOS 26.1, *) { tabs.visibilityPriority(.high) } else { tabs }
        }
        if showsConversationTabs {
            let tabs = ToolbarItem(placement: .principal) {
                Picker("View", selection: $conversationTab) {
                    ForEach(ConversationTab.all(destination?.isManager == true ? .goalManager : .quickChat), id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    .transformEnvironment(\.controlSize) { if compactGoalTabs { $0 = .small } }
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { goalTabsWidth = $0 }
            }
            if #available(macOS 26.1, *) { tabs.visibilityPriority(.high) } else { tabs }
        }
        // Goal actions sit at the middle pane's trailing edge, away from the centred tabs (#108).
        if #available(macOS 26.0, *) { ToolbarSpacer(.flexible, placement: .primaryAction) }
        ToolbarItemGroup(placement: .primaryAction) {
            if destination?.isManager == true, let manager = pageManager {
                newConversationButton(.newManagerConversation)
                let blocker = clearConversationBlocker(.goalManager)
                if manager.id == workspaceView.topManager?.id {
                    clearConversationButton(.goalManager, blocker: blocker)
                } else {
                    Button("Close conversation", systemImage: "xmark.circle") {
                        model.ui.perform { try await model.closeManagerConversation(manager.id) }
                    }
                    .labelStyle(.iconOnly)
                    .help(Shortcuts.help("Close conversation", .closeManagerConversation))
                    .accessibilityLabel("Close conversation")
                }
                Menu {
                    ManagerMenu(model: model, manager: manager, clearBlocker: blocker, clear: { clearConversation(.goalManager) }, action: commands.send)
                } label: { Label("Goal manager", systemImage: "ellipsis.circle") }
                    .menuIndicator(.hidden).help("Goal manager actions").accessibilityLabel("Goal manager actions")
            }
            if destination?.isQuickChat == true, let host = chatHost(destination?.chatHost) {
                let blocker = clearConversationBlocker(.quickChat)
                newConversationButton(.newQuickChat(on: host, chat: pageChat))
                if let chat = pageChat, chat.id != host.view.quickChat?.id {
                    Button("Close conversation", systemImage: "xmark.circle") {
                        host.ui.perform { try await host.closeQuickChatConversation(chat.id) }
                    }.labelStyle(.iconOnly).help(Shortcuts.help("Close conversation", .closeManagerConversation))
                } else { clearConversationButton(.quickChat, blocker: blocker) }
                Menu {
                    QuickChatMenu(model: host, chat: pageChat, clearBlocker: blocker, clear: { clearConversation(.quickChat) }, action: commands.send)
                } label: { Label("Quick chat", systemImage: "ellipsis.circle") }
                    .menuIndicator(.hidden).help("Quick chat actions").accessibilityLabel("Quick chat actions")
            }
        }
        if let review {
            if review.guide.removedAt != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { ReviewActions.setDone(pageModel, review.guide.id, false) } label: { Label("Bring Back", systemImage: "arrow.uturn.backward.circle") }
                        .labelStyle(.titleAndIcon)
                        .help("List this review under its goal in the sidebar again")
                }
            } else if review.guide.hiddenAt != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { reviewHide() } label: { Label("Show in Sidebar", systemImage: "eye") }
                        .labelStyle(.titleAndIcon)
                        .disabled(pageModel.reviewHideUnavailable != nil)
                        .help(pageModel.reviewHideUnavailable ?? "List this review under its goal in the sidebar again")
                }
            } else {
                WorkspaceStatusActions(compact: layout.compactStatus, done: false,
                    help: "Mark this review as done\(Shortcuts.hint(.toggleGoalDone)): it leaves the sidebar until the lead gives you new code to review or asks a question. The goal's menu brings it back.",
                    action: reviewDone) {
                    Button { reviewHide() } label: { Label("Hide", systemImage: "eye.slash") }.labelStyle(.iconOnly)
                        .disabled(pageModel.reviewHideUnavailable != nil)
                        .help(pageModel.reviewHideUnavailable ?? "Hide this review from the sidebar: it stays in the goal's Reviews tab, also when the lead saves a new version or replies, until you show it again")
                }
            }
        }
        if let goal = goalHead {
            let done = goal.status == "done"
            WorkspaceStatusActions(compact: layout.compactStatus, done: done,
                help: Shortcuts.help(done ? "Reopen this goal" : "Mark this goal as done", .toggleGoalDone),
                action: { setStatus(goal.id, done ? "active" : "done") }) {
                if !done, !pageModel.view.isRemote {
                    Button {
                        showInspector = true
                        model.ui.perform { _ = try await model.ui.openSideChat(goal.id) }
                    } label: { Label("Ask aside", systemImage: "text.bubble") }
                        .labelStyle(.iconOnly)
                        .help(Shortcuts.help("Open this goal's side chat: quick questions without involving its agents", .askAside))
                }
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if let goal = goalHead {
                ToolbarGoalMenu(model: pageModel, goalID: goal.id, inbox: inbox)
            }
            // While the panel is open, its toggle lives in the panel's own title bar.
            if !showInspector { inspectorToggle }
        }
    }

    private var inspectorToggle: some View {
        // Its shortcut is the View menu's.
        Button { showInspector.toggle() } label: { Label("Agent", systemImage: "sidebar.right") }
            .help(Shortcuts.help("Show or hide the agent panel", .toggleInspector))
    }

    // MARK: Keyboard and menu actions

    private static func isReview(_ destination: Destination?) -> Bool {
        if case .review = destination { return true }
        return false
    }

    private func updateInspector(leaving old: Destination?, opening new: Destination?) {
        setInspectorForNavigation(agentPanel.moved(fromReview: Self.isReview(old), toReview: Self.isReview(new), shown: showInspector))
    }

    /// Navigation changes the panel at once; the Agent button and ⌥⌘I still animate it (#321).
    private func setInspectorForNavigation(_ shown: Bool) {
        guard shown != showInspector else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { showInspector = shown }
    }

    private func saveInspectorPreference(_ value: Bool) {
        if workspace.isPrimary, WorkspaceLayout.enabled { UserDefaults.standard.set(value, forKey: "nextInspector") }
    }

    /// Shows the agent panel, and keeps it shown on the page it's on, even one
    /// just reached from a review, whose panel would otherwise come back (#318).
    private func showAgentPanel() {
        // An opening animation could finish after Back collapsed the panel on a review.
        setInspectorForNavigation(true)
        if !Self.isReview(destination) { agentPanel.shownElsewhere() }
    }

    private func goalTab(_ goalID: String) -> GoalTab {
        let tab = GoalTab(rawValue: goalTabs.tab(for: goalID)) ?? .discussion
        // The Reviews tab is there only while the goal has reviews (#323).
        guard tab == .reviews else { return tab }
        return hostModel(of: .goal(goalID)).view.goal(goalID)?.reviewGuides?.isEmpty == false ? tab : .discussion
    }
    /// The host that shows a destination: a remote goal's host, else this Mac's.
    private func hostModel(of destination: Destination?) -> any WorkspaceHost { Self.host(of: destination, local: workspaceView) ?? model }

    /// A history entry for a destination (#190): a goal with its tab, a review (#309)
    /// with what its page shows.
    private func currentPlace() -> NavigationPlace {
        switch destination {
        case .goal(let id): return NavigationPlace(destination, tab: commands.destination == destination ? tab : goalTab(id))
        case .review(_, let guide):
            let memory = ReviewMemory.shared
            return NavigationPlace(destination, review: .init(guideID: guide, view: memory.pages[guide]?.view ?? memory.startView(guide)))
        default: return NavigationPlace(destination)
        }
    }

    private func recordCurrentPlace() { commands.keyboard.visited(currentPlace()) }

    static func canShowHistoryPlace(_ place: NavigationPlace, local: any WorkspaceHost, inbox: InboxController) -> Bool {
        func hostForGoal(_ id: String) -> any WorkspaceHost { host(of: .goal(id), local: local.view) ?? local }
        if let item = place.inboxItem {
            guard inbox.canRevisit(item), let host = inbox.host(item) else { return false }
            let itemGoal: String?
            if case .attention(let session, _) = item.kind { itemGoal = host.view.pageGoalID(ofSession: session) }
            else { itemGoal = item.goalID }
            if let itemGoal, hostForGoal(itemGoal) !== host { return false }
        }
        switch place.destination {
        case .goal(let id): return hostForGoal(id).view.hasGoal(id)
        case .review(let id, let guide):
            let view = hostForGoal(id).view
            guard let review = view.goal(id)?.reviewGuides?.first(where: { $0.id == guide }) else { return false }
            if review.removedAt == nil { return true }
            // An open request can link a done guide and show it in the Inbox without reopening it.
            guard let item = place.inboxItem, item.reviewGuides.contains(guide), let action = item.doneAction else { return false }
            return view.inboxActionIsOpen(item, action: action)
        case .manager: return local.view.topManager != nil
        case .managerConversation(let id): return local.view.goalManager(id) != nil
        case .chat(let host, let id):
            if let host { return RemoteHosts.shared.host(id: host)?.view.quickChat(id) != nil }
            return local.view.quickChat(id) != nil
        case .project(let id): return local.view.projects.contains { $0.id == id }
        default: return true
        }
    }

    private func showHistoryPlace(_ target: NavigationPlace) {
        if case .review(_, let guide) = target.destination, let review = target.review {
            ReviewMemory.shared.update(guide) { $0.view = review.view }
        }
        if case .goal(let id) = target.destination, let goalTab = target.tab {
            goalTabs.shown(id, tab: goalTab.rawValue)
            tab = self.goalTab(id)
        }
        destination = target.destination
        commands.keyboard.focusIfLost(target.region)
    }

    private func moveInHistory(forward: Bool) {
        recordCurrentPlace()
        let keyboard = commands.keyboard
        switch keyboard.history.go(forward: forward, where: { Self.canShowHistoryPlace($0, local: model, inbox: inbox) }) {
        case .page(let target):
            if inbox.active { inbox.revisit(target.inboxItem, forward: forward) }
            showHistoryPlace(target)
            showInboxPage()
            if inbox.active, let item = inbox.current {
                switch item.kind {
                case .action(let goal, let action) where target.destination == .goal(goal) && target.tab == .discussion && inbox.session?.currentOutcome == nil:
                    stageRequest(goal, action: action)
                case .attention(let session, _):
                    if let host = inbox.host(item), host.view.pageGoalID(ofSession: session) == target.destination?.goalID {
                        if let goal = target.destination?.goalID { workspace.selectGoal(goal, on: host) }
                        workspace.selectSession(session, on: host)
                        if !Self.isReview(target.destination) { showAgentPanel() }
                    }
                default: break
                }
            }
        case .leaveInbox(let origin):
            exitInbox(returningTo: origin ?? NavigationPlace(.overview))
        case nil: NSSound.beep()
        }
    }

    /// Opens a review's item (#309) from a link or ⌥⌘4, on whichever host has the guide: this
    /// Mac's, else the first remote host's that shows its goal. A link to a review marked done
    /// brings it back, as before (#248), unless it's opened from the goal's Reviews tab
    /// (`keepListing`, #323). A hidden review stays hidden: only the reviewer shows it again.
    private func openReview(_ guideID: String, focus: Bool, keepListing: Bool = false) {
        let hosts: [any WorkspaceHost] = [model] + RemoteHosts.shared.hosts
        // The host whose copy of the goal the window shows (`host(of:)`): a goal this Mac
        // has is this Mac's unless it moved away (#307).
        let found = hosts.lazy.compactMap { host -> (any WorkspaceHost, ReviewGuide)? in
            guard let guide = host.view.reviewGuide(guideID) else { return nil }
            let shows: any WorkspaceHost = Self.host(of: .goal(guide.goalID), local: localView) ?? model
            return shows === host ? (host, guide) : nil
        }.first
        guard let (host, guide) = found else {
            guard !WindowPresentation.staysBehind else { NSLog("ymux: review unavailable"); return }
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Review unavailable"
            alert.informativeText = "This review was deleted or is no longer available."
            alert.addButton(withTitle: "OK")
            if let window = workspace.window, window.isVisible { alert.beginSheetModal(for: window) }
            else { alert.runModal() }
            return
        }
        if guide.removedAt != nil, !keepListing { ReviewActions.setDone(host, guideID, false) }
        let target = Destination.review(goal: guide.goalID, guide: guideID)
        if destination != target { destination = target }
        if focus { commands.keyboard.focus(.review) }
    }

    /// Marks the review shown done and goes to its goal, since its sidebar item goes away (#309).
    private func reviewDone() {
        guard case .review(let goalID, let guideID) = destination else { return }
        ReviewActions.setDone(pageModel, guideID, true)
        destination = .goal(goalID)
    }

    /// Hides the review shown from the sidebar and goes to its goal's Reviews tab, which lists
    /// it switched off (#323); a hidden one is shown again, and the page stays.
    private func reviewHide() {
        guard case .review(let goalID, let guideID) = destination, let guide = pageModel.view.reviewGuide(guideID) else { return }
        if guide.hiddenAt != nil { ReviewActions.setHidden(pageModel, guideID, false); return }
        // A remote host's change arrives later; one that can't hide says why (the error) and nothing moves.
        guard pageModel.reviewHideUnavailable == nil else { ReviewActions.setHidden(pageModel, guideID, true); return }
        ReviewActions.setHidden(pageModel, guideID, true)
        guard pageModel.view.reviewGuide(guideID)?.hiddenAt != nil || pageModel is RemoteHost else { return }
        goalTabs.shown(goalID, tab: GoalTab.reviews.rawValue)
        destination = .goal(goalID)
    }

    private func handle(_ action: WorkspaceAction) {
        let keyboard = commands.keyboard
        if case .history(let forward) = action, keyboard.moveLocally(forward: forward) { return }
        keyboard.bringForward()
        switch action {
        // On a review (#309), Discussion, Canvas and Artifacts are its goal's tabs.
        case .focus(let region) where [.discussion, .canvas, .artifacts].contains(region) && review != nil:
            guard case .review(let goalID, _) = destination else { return }
            let goalTab: GoalTab = region == .canvas ? .canvas : region == .artifacts ? .artifacts : .discussion
            goalTabs.shown(goalID, tab: goalTab.rawValue)
            tab = goalTab; destination = .goal(goalID)
            keyboard.focus(region)
        case .focus(let region):
            switch region {
            case .sidebar:
                columns = .all
                if inbox.focusList() { keyboard.cancelFocus(); return }
            case .discussion: if goal != nil { tab = .discussion }
            case .canvas: if goal != nil { tab = .canvas } else if destination != .overview { destination = .overview }
            case .artifacts: if goal != nil { tab = .artifacts } else { NSSound.beep(); return }
            // ⌥⌘4: a goal's first review (#309), or the review page shown.
            case .review:
                if let goal {
                    guard let first = goal.listedReviewGuides.first else { NSSound.beep(); return }
                    openReview(first.id, focus: false)
                } else if review == nil { NSSound.beep(); return }
            case .agent: showInspector = true
            case .reply:
                // Only Discussion has the reply box (#345).
                if destination?.isManager == true || destination?.isQuickChat == true { conversationTab = .discussion }
                // ⌘R again in a goal's reply box: answer its next request (#228).
                if keyboard.replyBoxFocused, let goal { GoalActions.cycleReplyTarget(pageModel, goal.id); return }
            }
            keyboard.focus(region)
        case .openTarget(let target):
            switch target.kind {
            case .goal: open(.goal(target.targetID), focus: .discussion)
            case .project: open(.project(target.targetID), focus: .discussion)
            case .session:
                if let hostID = target.hostID { openRemoteSession(target.targetID, on: hostID, attention: nil) }
                else { openSession(target.targetID, attention: nil) }
            case .page:
                switch target.targetID {
                case NavigationTarget.managerPage: open(.manager, focus: .discussion)
                case NavigationTarget.quickChatPage: open(.quickChat, focus: .discussion)
                case NavigationTarget.scheduledGoalsPage: open(.scheduledGoals, focus: .discussion)
                default: open(.overview, focus: .canvas)
                }
            }
        case .openNotification(let goalID, let entryID):
            // In Inbox mode the goal's request comes with it (#388).
            let view = hostModel(of: .goal(goalID)).view
            let entry = entryID.flatMap { id in view.goalLedger(goalID).first { $0.id == id && $0.deletedAt == nil } }
            let followed = inbox.active && inbox.follow(goalID: goalID, entry: entry, view: view)
            if followed, destination != .goal(goalID) || tab != .discussion { return }
            guard let entry else {
                if !followed { open(.goal(goalID), focus: .discussion) }
                return
            }
            if !followed { openDiscussion(goalID); keyboard.focus(.discussion) }
            let goal = view.goal(goalID)
            let current = inbox.active ? [inbox.current].compactMap { $0 } : []
            let chosen = view.inboxItem(notifiedBy: entry, goalID: goalID, among: current)?.doneAction
            let action = ([chosen].compactMap { $0 } + entry.actions).first { goal?.humanActions.contains($0) == true }
            discussionReveal = .init(goalID: goalID, target: .init(entryID: entry.id, action: action))
        case .history(let forward): moveInHistory(forward: forward)
        case .needsYou(let forward):
            // In Inbox mode ⇧⌘J goes on to the next thing (#376) and ⇧⌘K back (#380).
            if inbox.active {
                if forward { inbox.next() } else if inbox.canGoBack { inbox.previous() } else { NSSound.beep() }
                return
            }
            // Down the sidebar's rows that need you, one goal at a time, on this Mac and
            // every remote host (step 6c), whose goals share the sections (#274), each
            // opened on its host at its oldest request.
            let stops = RemoteHosts.shared.needsYouStops(local: workspaceView, localProjection: model.projection)
            var anchor = keyboard.needsYouAnchor
            if case .goal(let id) = destination { anchor = id }
            guard let index = NeedsYouCycle.step(stops.map(\.key), anchor: anchor, previous: keyboard.needsYouRows, forward: forward) else { NSSound.beep(); return }
            let item = stops[index].item
            keyboard.needsYouAnchor = stops[index].key
            keyboard.needsYouRows = stops.map(\.key)
            switch item.kind {
            case .action(let goalID, let action): openRequest(goalID, action: action)
            case .attention(let sessionID, let attentionID):
                if let hostID = item.hostID { openRemoteSession(sessionID, on: hostID, attention: attentionID) }
                else { openSession(sessionID, attention: attentionID) }
            case .localTask(let goalID, let taskID): openLocalTask(goalID, taskID)
            }
        case .inboxToggle: if inbox.active { exitInbox() } else { enterInbox() }
        case .inboxSnooze:
            guard let item = inbox.current, !inbox.isAway, let id = item.goalID, let host = inbox.host(item) else { NSSound.beep(); return }
            GoalActions.present(.snooze, host, id, inbox: inbox)
        case .toggleSidebar: columns = columns == .detailOnly ? .all : .detailOnly
        case .toggleInspector: showInspector.toggle()
        case .goalManagerPage:
            // Inbox replaces the sidebar. Restore it, then use the same selection
            // binding as its Goal manager button, including selectFromSidebar.
            if inbox.active { exitInbox() }
            sidebarSelection = managerDestination(model.view.recentManager?.id)
            if columns != .detailOnly { keyboard.focus(.sidebar) }
        case .newManagerConversation:
            guard model.view.topManager != nil else { commands.createRole = "manager"; return }
            if inbox.active { exitInbox() }
            do {
                let id = try model.newManagerConversation()
                conversationTab = .discussion
                open(managerDestination(id), focus: .reply)
            } catch { model.ui.errorMessage = error.localizedDescription }
        case .switchQuickChat(let hostID, let id):
            guard let host = chatHost(hostID) else { model.ui.errorMessage = "This host is no longer available."; return }
            guard id == nil || host.view.quickChat(id) != nil else { model.ui.errorMessage = "This quick chat is closed."; return }
            open(chatDestination(id ?? host.view.quickChat?.id, on: host), focus: nil)
        case .newQuickChat(let hostID, let project):
            guard let host = chatHost(hostID) else { return }
            host.ui.perform {
                let id = try await host.newQuickChatConversation(projectID: project)
                conversationTab = .discussion
                open(chatDestination(id, on: host), focus: .reply)
            }
        case .renameQuickChat(let hostID, let id):
            guard let host = chatHost(hostID) else { return }
            renamingQuickChatOn = host
            managerName = host.view.quickChatDescription(id)
            renamingManager = id
        case .renameManager(let id):
            renamingQuickChatOn = nil
            managerName = model.view.managerDescription(id)
            renamingManager = id
        case .managerInPanel(let id):
            selectPanelManager(id)
            panelSelection.select(.goalManager)
            showAgentPanel()
        case .goalManagerPanel:
            guard let manager = model.view.recentManager else { commands.createRole = "manager"; return }
            selectPanelManager(manager.id)
            panelSelection.select(.goalManager)
            showAgentPanel()
        case .askAside:
            guard let goal, goal.status != "done", !pageModel.view.isRemote else { return }
            showInspector = true
            model.ui.perform { _ = try await model.ui.openSideChat(goal.id) }
        case .reviewDone: reviewDone()
        case .reviewHide: reviewHide()
        }
    }

    // MARK: Inbox mode (#376)

    private func enterInbox() {
        guard let local = model as? Coordinator else { NSSound.beep(); return }
        let scopes = RemoteHosts.shared.inboxScopes(local: local)
        let scope = scopes.first { $0.id == inboxScopeID }
        inboxScopes = scopes
        if scope == nil && !inboxScopeID.isEmpty { inboxScopeID = "" }
        // A buffered sidebar pick should neither interrupt the Inbox nor overwrite its origin.
        pendingSelection?.cancel(); pendingSelection = nil
        showRequest += 1
        let place = currentPlace(), remote = pageModel as? RemoteHost
        inboxOrigin = InboxOrigin(place: place, columns: columns, sidebarSelection: sidebarSelection,
                                  localSelection: workspace.selection(on: model), remoteHostID: remote?.config.id,
                                  remoteSelection: remote?.ui.windowSelection, conversationTab: conversationTab,
                                  inspectorShown: showInspector, agentPanel: agentPanel)
        commands.keyboard.history.enterInbox(from: place)
        inbox.enter(local: local, scope: scope)
        if inbox.current == nil, Self.isReview(destination) { updateInspector(leaving: destination, opening: destination) }
        // The card is how it starts; ⌃⌘S collapses it to a bar.
        if columns == .detailOnly { columns = .all }
    }

    private func selectInboxScope(_ id: String) {
        guard let session = inbox.session, let local = model as? Coordinator, (session.scope?.id ?? "") != id else { return }
        let scopes = RemoteHosts.shared.inboxScopes(local: local)
        let scope = scopes.first { $0.id == id }
        inboxScopes = scopes
        inboxScopeID = scope?.id ?? ""
        inbox.exit()
        inbox.enter(local: local, scope: scope)
    }

    private func exitInbox() { exitInbox(returningTo: nil) }

    private func exitInbox(returningTo target: NavigationPlace?) {
        let origin = inboxOrigin
        inboxOrigin = nil
        if target == nil {
            recordCurrentPlace()
            commands.keyboard.history.exitInbox(at: currentPlace(), normalizing: { $0.withoutInboxItem })
        }
        inbox.exit()
        if let origin { columns = origin.columns }
        if let target {
            if let origin, target == origin.place {
                restoringInboxOrigin = destination != target.destination
                // A buffered sidebar pick can highlight a different row from the page.
                restoredSidebarSelection = sidebarSelection != origin.sidebarSelection && origin.sidebarSelection != target.destination
                sidebarSelection = origin.sidebarSelection
                conversationTab = origin.conversationTab
                setInspectorForNavigation(origin.inspectorShown)
                agentPanel = origin.agentPanel
                // Back can restore the preference without changing the visible panel.
                saveInspectorPreference(Self.isReview(target.destination) ? origin.agentPanel.elsewhere : origin.inspectorShown)
                workspace.restoreSelection(origin.localSelection, on: model)
                if let id = origin.remoteHostID, let remote = RemoteHosts.shared.host(id: id), let selection = origin.remoteSelection {
                    remote.ui.restore(selection)
                }
            } else {
                sidebarSelection = target.destination
            }
            showHistoryPlace(target)
            recordCurrentPlace()
        } else if columns != .detailOnly {
            commands.keyboard.focusIfLost(.sidebar)
        }
    }
    /// The Inbox item on the page, for a message to the goal manager beside it (#398).
    private var inboxAbout: GoalManagerAbout? {
        guard inbox.active, !inbox.isAway, let item = inbox.current, let goalID = item.goalID, let host = inbox.host(item),
              let goal = host.view.goal(goalID) else { return nil }
        return GoalManagerAbout(goalID: goalID, goalTitle: goal.title, hostName: (host as? RemoteHost)?.config.name, request: item.doneAction)
    }
    /// The requests the Inbox card lists, which the goal page's Needs-you panel leaves out (#376, #399).
    private var inboxHidden: InboxHidden? {
        let mode: InboxPanel.Mode = inbox.active ? (columns == .detailOnly ? .bar : .card) : .off
        return InboxPanel.hidden(mode, rows: inbox.session?.rows.map(\.item) ?? [], paused: inbox.isAway)
    }
    /// The Inbox item is on the page, so a new goal is written beside it (#398).
    private var inboxItemOnPage: Bool { inbox.active && inbox.current != nil && !inbox.isAway }
    /// The item a draft was made an ordinary goal for, so opening the panel again leaves it so.
    @State private var detachedFor: String?
    /// Why New goal beside the item isn't a side goal, when its host can't make one.
    @State private var newGoalNote: String?
    /// New goal in the agent panel, beside the Inbox item (#398): a side goal of the item's goal,
    /// unless the draft already is one, or was made an ordinary goal for this item.
    private func openNewGoalPanel() {
        if let item = inbox.current, item.id != detachedFor, let goalID = item.goalID, let host = inbox.host(item),
           let goal = host.view.goal(goalID) {
            let local = RemoteHosts.shared.localModel ?? model
            // On the goal's own host; a remote host whose ymux can't make side goals gets an ordinary one, and a note.
            do { newGoalNote = try local.ui.startNewGoal(besideGoal: goalID, projectIDs: host.view.goalProjectIDs(goal), on: host) }
            catch { model.ui.errorMessage = error.localizedDescription; return }
        } else if inbox.current?.id != detachedFor { newGoalNote = nil }
        panelSelection.select(.newGoal)
        showAgentPanel()
    }
    private func detachSideGoal() {
        let local = RemoteHosts.shared.localModel ?? model
        do { try local.ui.detachNewSideGoal(); detachedFor = inbox.current?.id }
        catch { model.ui.errorMessage = error.localizedDescription }
    }
    /// Made from the panel: the item stays, the panel shows its agent again, and the block under the card says so.
    private func panelCreated(_ goal: Goal) {
        panelSelection.select(.agent)
        detachedFor = nil
        if let item = inbox.current { inbox.created = .init(goalID: goal.id, title: goal.title, side: goal.spunOffFrom != nil, itemID: item.id) }
    }
    /// The name of the agent the panel shows for the page, for the way back to it.
    private var pageAgentName: String? {
        guard let session = workspace.selected(pageModel) else { return nil }
        return session.coordinatorGoalID == nil ? session.title : pageModel.view.agentName(session)
    }
    /// What the window shows, for the card while its item is paused.
    private var inboxPageTitle: (title: String, goal: String?) { (title, review?.goal.title) }
    /// Open requests for reading. Reply and the Needs-you shortcut outside Inbox still go straight to the editor.
    private func showInboxItem(_ item: InboxItem) {
        func read(_ goalID: String) {
            openDiscussion(goalID)
            commands.keyboard.focus(.discussion)
        }
        // One that's over is only shown: nothing is staged to answer it.
        let over = inbox.current?.id == item.id && inbox.session?.currentOutcome != nil
        switch item.kind {
        case .action(let goalID, _) where over: read(goalID)
        case .attention(let session, _) where over:
            if let goalID = inbox.host(item)?.view.pageGoalID(ofSession: session) { read(goalID) }
            else if item.hostID == nil { openSession(session, attention: nil) }
        case .action(let goalID, let action):
            stageRequest(goalID, action: action)
            revealInboxRequest(goalID, action: action)
            read(goalID)
        case .attention(let session, let id):
            if let hostID = item.hostID { openRemoteSession(session, on: hostID, attention: id) } else { openSession(session, attention: id) }
        case .localTask(let goalID, let taskID):
            LocalTaskDisclosure.shared.expanded = taskID
            read(goalID)
        case .problem(let goalID, _): read(goalID)
        case .review(_, let guideID, _): openInboxReview(item, guideID)
        // The first time it's the discussion, where the lead says what they are: no review is chosen
        // for the user, and none is marked seen.
        case .reviews(let goalID, _):
            if let guide = inbox.session?.lastViewedReview(item) { openInboxReview(item, guide) }
            else { read(goalID) }
        }
    }
    /// Opens a review of the item where the user left off, or on what its lead asks or replied.
    private func openInboxReview(_ item: InboxItem, _ guideID: String) {
        guard let goalID = item.goalID else { return }
        if let host = inbox.host(item), let goal = host.view.goal(goalID), let guide = host.view.reviewGuide(guideID),
           host.view.reviewOpensOnComments(goal, guide) { ReviewMemory.shared.update(guideID) { $0.view = .comments } }
        // The first Inbox item can open the review already on screen, without a destination change.
        if destination == .review(goal: goalID, guide: guideID) { updateInspector(leaving: destination, opening: destination) }
        openReview(guideID, focus: true, keepListing: true)
    }
    /// Tells Inbox mode what the window shows.
    private func showInboxPage() {
        guard inbox.active else { return }
        if case .review(let goalID, let guide)? = destination { inbox.show(.init(goalID: goalID, reviewGuideID: guide)) }
        else { inbox.show(.init(goalID: destination?.goalID)) }
    }
    private func openDiscussion(_ goalID: String) {
        goalTabs.shown(goalID, tab: GoalTab.discussion.rawValue)
        tab = .discussion
        if destination != .goal(goalID) { destination = .goal(goalID) }
    }
    /// As the Needs-you panel's Reply does: the request becomes the reply target, on its own host.
    private func openRequest(_ goalID: String, action: String) {
        stageRequest(goalID, action: action)
        revealInboxRequest(goalID, action: action)
        let alreadyOpen = destination == .goal(goalID)
        openDiscussion(goalID)
        if alreadyOpen, workspace.isActive { NotificationCenter.default.post(name: .composerReply, object: goalID) }
        commands.keyboard.focus(.reply)
    }
    /// In a card that lists the goal's requests (#399), the page goes to the message that posted the chosen one.
    private func revealInboxRequest(_ goalID: String, action: String) {
        guard inbox.active, inbox.isGrouped,
              let entry = hostModel(of: .goal(goalID)).view.goalLedger(goalID).last(where: { $0.actions.contains(action) }) else { return }
        discussionReveal = .init(goalID: goalID, target: .init(entryID: entry.id, action: action))
    }
    private func stageRequest(_ goalID: String, action: String) {
        let host = hostModel(of: .goal(goalID))
        var draft = host.goalLedgerDraft(goalID)
        if draft.action != action {
            draft.action = action
            host.stageGoalLedgerDraft(goalID, draft: draft)
        }
    }
    private func openLocalTask(_ goalID: String, _ taskID: String) {
        LocalTaskDisclosure.shared.expanded = taskID
        openDiscussion(goalID)
    }
    /// Reply in the discussion to an item's request (the card's button).
    private func reply(_ item: InboxItem) { if case .action(let goalID, let action) = item.kind { openRequest(goalID, action: action) } }

    private func open(_ target: Destination, focus: FocusRegion?) {
        var focus = focus
        // Opening a goal shows the tab it was left on, focused (#197, #229).
        if case .goal(let id) = target, focus == .discussion {
            tab = goalTab(id)
            focus = switch tab { case .discussion, .reviews: .discussion; case .canvas: .canvas; case .artifacts: .artifacts }
        }
        if case .review = target, focus == .discussion { focus = .review }
        if destination != target { destination = target }
        if let focus { commands.keyboard.focus(focus) }
    }

    /// Selects an agent in its goal (if it has one), shows the agent panel and
    /// focuses its live question, or its terminal.
    private func chatHost(_ id: String?) -> (any WorkspaceHost)? {
        if let id { return RemoteHosts.shared.host(id: id) }
        return model
    }

    private func openSession(_ id: String, attention: String?) {
        if workspaceView.quickChat(id) != nil { open(chatDestination(id, on: model), focus: .discussion); return }
        guard let session = workspaceView.session(id) else { NSSound.beep(); return }
        let goalID = [session.sideChatGoalID, session.coordinatorGoalID, session.goalID].compactMap { $0 }.first { id in workspaceView.hasGoal(id) }
        if let goalID {
            workspace.selectGoal(goalID, on: model)
            if destination != .goal(goalID) { destination = .goal(goalID) }
        }
        workspace.selectSession(id, on: model)
        showAgentPanel()
        if let request = attention ?? workspaceView.attention.first(where: { $0.sessionID == id })?.id { commands.keyboard.focusAttention(request) }
        else { commands.keyboard.focus(.agent) }
    }

    /// The same for an agent on a remote host (step 6c): it opens the agent's goal,
    /// selects the agent on that host and focuses its question in the remote agent
    /// panel, which lists the goal's agents and their questions. Only a goal that
    /// host shows (not one this Mac or an earlier host has too) is opened.
    private func openRemoteSession(_ id: String, on hostID: String, attention: String?) {
        if let host = RemoteHosts.shared.host(id: hostID), host.view.quickChat(id) != nil {
            open(chatDestination(id, on: host), focus: .discussion)
            return
        }
        guard let host = RemoteHosts.shared.host(id: hostID), let goalID = host.view.pageGoalID(ofSession: id),
              Self.host(of: .goal(goalID), local: workspaceView) === host else { NSSound.beep(); return }
        workspace.selectGoal(goalID, on: host)
        if destination != .goal(goalID) { destination = .goal(goalID) }
        workspace.selectSession(id, on: host)
        showAgentPanel()
        if let request = attention ?? host.view.attention.first(where: { $0.sessionID == id })?.id { commands.keyboard.focusAttention(request) }
        else { commands.keyboard.focus(.agent) }
    }
}

/// App-wide connection state, shown in the agent panel's title bar with details on click.
/// The window's title and subtitle, from their own body (`NextWorkspaceView`).
private struct PageTitles: ViewModifier {
    let title: () -> String
    let subtitle: () -> String
    func body(content: Content) -> some View { content.navigationTitle(title()).navigationSubtitle(subtitle()) }
}

/// Read the subtitle (including the goal's agents) in the title's own body.
struct WorkspaceTitle: ToolbarContent {
    let heading: () -> String
    let caption: () -> String
    let captionInHelp: Bool
    let maxWidth: CGFloat

    var body: some ToolbarContent {
        let heading = heading(), caption = caption()
        // AppKit can keep a custom item's previous width, even when it overflows.
        // A different page often has the same budget but a different fitting size.
        let id = "workspace-title-\(Int(maxWidth))-\(heading.hashValue)-\(caption.hashValue)"
        ToolbarItem(id: id, placement: .navigation) {
            VStack(alignment: .leading, spacing: 0) {
                Text(heading).font(.headline).lineLimit(1).truncationMode(.tail)
                if !caption.isEmpty {
                    Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }.frame(maxWidth: maxWidth, alignment: .leading).help(captionInHelp && !caption.isEmpty ? heading + "\n" + caption : heading)
        }
    }
}

struct NextConnectionIndicator: View {
    @LiveModel var model: any WorkspaceHost
    /// Shows an agent the popover names.
    var openSession: (String) -> Void = { _ in }
    private var workspaceView: WorkspaceView { model.view }
    @State private var showing = false
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        let problem = workspaceView.hostDraining || !workspaceView.connectionDetail.isEmpty
        Button { showing.toggle() } label: {
            // A borderless button would draw its title in the accent; this is status, not an action.
            let status = workspaceView.connectionStatus
            Label { Text(status == "Connected" ? "Codex connected" : status).monospacedDigit().foregroundStyle(.secondary) } icon: {
                Image(systemName: model.view.host.codexConnected && !problem ? "bolt.horizontal.circle" : "bolt.horizontal.circle.fill")
                    .foregroundStyle(problem ? theme.attentionColor : model.view.host.codexConnected ? theme.secondaryTextColor : theme.dangerColor)
            }
        }
        .help("Codex: " + workspaceView.connectionStatus)
        #if DEBUG || YMUX_PROBE
        .task { await ConnectionCapture.run(model: model) { showing = $0 } }
        #endif
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 8) {
                Text(workspaceView.sessionRestoration == nil ? (workspaceView.connection.hasPrefix("Codex") ? workspaceView.connection : "Codex " + workspaceView.connection.lowercased()) : workspaceView.connectionStatus).font(.headline)
                if let progress = workspaceView.sessionRestoration {
                    ProgressView(value: Double(progress.restored + progress.failed), total: Double(max(1, progress.total)))
                    if progress.failed > 0 { Text(progress.failureDescription).font(.callout).foregroundStyle(theme.attentionColor) }
                }
                if let version = model.view.host.codexVersion { Text(version).font(.caption).foregroundStyle(.secondary) }
                if !workspaceView.connectionDetail.isEmpty { Text(workspaceView.connectionDetail).font(.callout).textSelection(.enabled) }
                if workspaceView.hostDraining { drainingTurns }
                notRestored
                Button(model.view.host.codexInstanceID == nil ? "Start Codex" : "Reconnect") { model.ui.perform { try await model.connect() } }.disabled(workspaceView.isConnecting)
            }.padding(16).frame(width: 320, alignment: .leading)
        }
    }
}

extension NextConnectionIndicator {
    /// The running turns a restart drain waits for, each with its agent and Interrupt (#445),
    /// the subagent it is and when it last did something (#462).
    @ViewBuilder private var drainingTurns: some View {
        if let since = workspaceView.drainingSince {
            Text("Stopping for \(since, style: .relative)").font(.caption).foregroundStyle(.secondary)
        }
        let blocking = workspaceView.turnsBlockingDrain
        if blocking.isEmpty {
            Text(workspaceView.drainTurnsKnown ? "No turn is running. Codex should restart in a moment." : "No ymux agent has a running turn. Codex may be waiting for another client's turn.").font(.callout).foregroundStyle(.secondary)
        } else {
            Divider()
            Text(blocking.count == 1 ? "Codex restarts when this turn ends:" : "Codex restarts when these \(blocking.count) turns end:").font(.callout)
            // Codex can run many subagents at once.
            if blocking.count > 6 { ScrollView { blockingTurns(blocking) }.frame(height: 320) } else { blockingTurns(blocking) }
            if blocking.contains(where: { $0.session == nil }) {
                Text("ymux can't stop another client's turn. Stop it there, or wait.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private func blockingTurns(_ blocking: [WorkspaceView.BlockingTurn]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocking) { row in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        if let session = row.session {
                            Button(row.title) { showing = false; openSession(session.id) }
                                .buttonStyle(.link).lineLimit(1).help("Show this agent")
                        } else {
                            Text(row.title).font(.callout).lineLimit(1)
                        }
                        Group {
                            if let subagent = row.turn.subagent { Text("Subagent \(subagent)").help(subagent) }
                            else if row.session == nil, !row.turn.workspace.isEmpty { Text((row.turn.workspace as NSString).abbreviatingWithTildeInPath).help(row.turn.workspace) }
                            if let active = row.turn.lastActivity { Text("Last activity \(active, style: .relative) ago") }
                        }.font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    if row.session != nil {
                        Button("Interrupt") { model.ui.perform { try await model.interruptBlockingTurn(row.id) } }
                            .help("Stop this turn so Codex can restart")
                    }
                }
            }
        }
    }
    /// Agents ymux stopped restoring after repeated failures, with Try Again (#445).
    @ViewBuilder private var notRestored: some View {
        let stopped = workspaceView.state.sessions.filter { !$0.archived && workspaceView.restoreFailures[$0.id]?.stopped == true }
        if !stopped.isEmpty {
            Divider()
            Text(stopped.count == 1 ? "Not restored:" : "Not restored (\(stopped.count)):").font(.callout)
            ForEach(stopped) { session in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Button(session.title.isEmpty ? "Untitled agent" : session.title) { showing = false; openSession(session.id) }
                            .buttonStyle(.link).lineLimit(1).help("Show this agent; you can archive it from its menu")
                        Spacer()
                        Button("Try Again") { model.ui.perform { _ = try await model.refresh(session.id) } }
                            .disabled(!workspaceView.canStartWork)
                    }
                    Text(workspaceView.restoreFailures[session.id]?.reason ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                }
            }
        }
    }
}

/// The toolbar's Goal menu. It reads the goal's sidebar cell in its own body, so a change to
/// the goal (its agents' status, a post) redraws this button, not the window around it.
private struct ToolbarGoalMenu: View {
    @LiveModel var model: any WorkspaceHost
    let goalID: String
    let inbox: InboxController
    var body: some View {
        Menu { NextGoalMenu(model: model, summary: model.projection.cell(goalID)?.summary ?? model.projection.goals[goalID], inbox: inbox) } label: { Label("Goal", systemImage: "ellipsis.circle") }
            .menuIndicator(.hidden).help("Goal actions").accessibilityLabel("Goal actions")
    }
}

/// Goal actions shared by the sidebar context menu and the toolbar. It shows the
/// goal's summary and reads the live goal when an action runs (#121).
struct NextGoalMenu: View {
    @LiveModel var model: any WorkspaceHost
    let summary: GoalSummary?
    var inbox: InboxController? = nil
    var body: some View {
        if let goal = summary {
            // Sidebar groups (#373) replaced Star (#214), and come first because they're used most (#271).
            // A done goal keeps its group for when it's reopened, so it can still leave it.
            if goal.status != "done" || GoalGroupActions.local(model)?.goalGroupID(ofKey: GoalGroupActions.key(model, goal.id)) != nil {
                GoalGroupMenu(model: model, goalID: goal.id); Divider()
            }
            if goal.hasLead {
                Button("Show lead agent") { GoalActions.showLead(model, goal.id) }
            } else if goal.status == "active" && !goal.automaticOwner {
                Button("Give this goal its own lead agent") { GoalActions.delegate(model, goal.id) }.disabled(!model.view.canStartNewWork)
            }
            if goal.status == "active" {
                Button("Ask for an update") { GoalActions.requestUpdate(model, goal.id) }.disabled(goal.reviewSending)
            }
            // The discussion's posts; each review is read on its own row (#309).
            if goal.unseenUpdate {
                Button("Mark as Read") { model.markGoalUpdatesSeen(goal.id) }
            }
            let doneReviews = ReviewActions.done(model, goalID: goal.id)
            if !doneReviews.isEmpty, goal.status != "done" {
                Menu("Bring Back a Review") {
                    ForEach(doneReviews) { guide in Button(NextReviewPage.name(guide)) { ReviewActions.setDone(model, guide.id, false) } }
                }
            }
            Button("New Side Goal…") { GoalActions.newSideGoal(model, goal.id) }
            if goal.hasCatalogProject, let project = goal.projectIDs.first {
                Button("New goal in this project") { GoalActions.newGoal(model, inProject: project) }
            }
            if !goal.projectIDs.isEmpty {
                Button("Open in Obsidian") { GoalActions.openInObsidian(model, goal.id) }
            }
            if goal.status != "done" {
                Divider()
                Button("Move Up") { GoalActions.move(model, goal, -1) }.disabled(!GoalActions.canMove(model, goal, -1))
                Button("Move Down") { GoalActions.move(model, goal, 1) }.disabled(!GoalActions.canMove(model, goal, 1))
            }
            Divider()
            Button("Rename…") { GoalActions.present(.rename, model, goal.id) }
            Button("Copy Link") { GoalActions.copyLink(model, goal.id) }
            Button("Projects…") { GoalActions.present(.projects, model, goal.id) }
            Button("Move under another goal…") { GoalActions.present(.parent, model, goal.id) }
            // Moving the goal to another host (#307).
            GoalMoveMenuItems(model: model, goal: goal)
            if goal.hasCatalogProject {
                Button("Change icon…") { GoalActions.present(.icon, model, goal.id) }
            }
            Divider()
            if goal.status == "done" { Button("Reopen") { GoalActions.setStatus(model, goal.id, "active") } }
            else {
                if goal.status == "snoozed" { Button("Resume now") { GoalActions.setStatus(model, goal.id, "active") } }
                else { NextSnoozeMenu(model: model, goalID: goal.id, inbox: inbox) }
                // Background goals stay out of the way until they work or need you (#279); subgoals follow their top-level goal.
                if goal.parentID == nil {
                    if goal.background { Button("Move out of Background") { GoalActions.setBackground(model, goal.id, false) } }
                    else { Button("Move to Background") { GoalActions.setBackground(model, goal.id, true) } }
                }
                // A new conversation for the lead when the goal goes idle with a large context (#314); on by default in the background.
                if goal.automaticOwner && model.canSetGoalFreshLead {
                    FreshLeadMenuItems(model: model, goalID: goal.id)
                }
                // A remote goal's requests may start on this Mac without asking (#362).
                LocalTaskTrustMenuItem(model: model, goal: goal)
                Button("Mark as Done") { GoalActions.setStatus(model, goal.id, "done") }
            }
        }
    }
}

/// Snooze ▸ in the sidebar row's menu and the goal page's ⋯ menu (#331): common times,
/// each snoozing at once, and Custom… for the sheet. The menu bar's Goal → Snooze lists the same.
struct NextSnoozeMenu: View {
    let model: any WorkspaceHost
    let goalID: String
    let inbox: InboxController?
    var body: some View {
        Menu("Snooze") { SnoozeMenuItems(model: model, goalID: goalID, inbox: inbox) }
    }
}
/// When to snooze a goal until.
struct SnoozeMenuItems: View {
    let model: any WorkspaceHost
    let goalID: String
    var inbox: InboxController? = nil
    var body: some View {
        ForEach(SnoozeOptions.options()) { option in Button(option.title) { GoalActions.snooze(model, goalID, option, inbox: inbox) } }
        Divider()
        Button("Custom…") { GoalActions.present(.snooze, model, goalID, inbox: inbox) }
    }
}

/// Menus can't own sheets reliably, so goal sheets are hosted once at the root.
@MainActor final class NextGoalSheets: ObservableObject {
    /// `renameReview`: one of the goal's reviews (#320), by `guideID`.
    enum Kind: String { case rename, projects, parent, icon, snooze, finish, renameReview }
    /// `host`: shown only by that host's sheet host, when it matters which one acts.
    struct Request: Identifiable {
        let kind: Kind
        let goal: Goal
        var host: ObjectIdentifier?
        var guideID: String? = nil
        var inbox: InboxController? = nil
        var id: String { kind.rawValue + goal.id + (guideID ?? "") }
    }
    static let shared = NextGoalSheets()
    @Published var request: Request?
    func present(_ kind: Kind, _ goal: Goal, host: (any WorkspaceHost)? = nil, guideID: String? = nil, inbox: InboxController? = nil) {
        request = Request(kind: kind, goal: goal, host: host.map { ObjectIdentifier($0) }, guideID: guideID, inbox: inbox)
    }
}

struct NextGoalSheetHost: ViewModifier {
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    @ObservedObject private var sheets = NextGoalSheets.shared
    private var request: Binding<NextGoalSheets.Request?> {
        Binding(get: { sheets.request.flatMap { $0.host == nil || $0.host == ObjectIdentifier(model) ? $0 : nil } }, set: { sheets.request = $0 })
    }
    func body(content: Content) -> some View {
        content.sheet(item: request) { request in
            switch request.kind {
            case .rename: NextRenameSheet(model: model, goal: request.goal)
            case .projects: GoalProjectsSheet(model: model, goal: request.goal)
            case .parent: GoalParentSheet(model: model, goal: request.goal)
            case .icon: if let id = workspaceView.goalProjectIDs(request.goal).first { ProjectIconPicker(model: model, projectID: id) }
            case .snooze: NextSnoozeSheet(model: model, goal: request.goal, inbox: request.inbox)
            case .finish: NextFinishGoalSheet(model: model, goal: request.goal)
            case .renameReview: NextReviewRenameSheet(model: model, goalID: request.goal.id, guideID: request.guideID ?? "")
            }
        }
    }
}

/// Names a review (#320). The field starts with its name; emptied, or set back to the automatic
/// name, it follows the lead's title (or the automatic name) again.
private struct NextReviewRenameSheet: View {
    @LiveModel var model: any WorkspaceHost
    let goalID: String
    let guideID: String
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var error: String?
    @Environment(\.workspaceTheme) private var theme
    private var guide: ReviewGuide? { model.view.state.goals?.first { $0.id == goalID }?.reviewGuides?.first { $0.id == guideID } }
    var body: some View {
        Form {
            TextField("Name", text: $name, prompt: Text(guide?.automaticName ?? ""))
            if let guide {
                Text("Shown in the sidebar and the window title. Leave it empty to use " + Self.automatic(guide) + ".")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                LabeledContent("Checkout", value: guide.checkout).help(guide.worktree)
            }
            if let error { Text(error).foregroundStyle(theme.dangerColor) }
        }
        .formStyle(.grouped).frame(width: 420)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Rename") { do { try model.renameReviewGuide(guideID, to: name); dismiss() } catch { self.error = error.localizedDescription } }
                    .keyboardShortcut(.defaultAction).disabled(guide == nil)
            }
        }
        .onAppear { name = guide?.name ?? "" }
    }
    /// What an empty name shows, in words.
    static func automatic(_ guide: ReviewGuide) -> String {
        if let title = guide.title { return "the lead's name for it, “\(title)”" }
        let name = guide.automaticName
        return name == guide.checkout ? "its checkout and branch, “\(name)”" : "its first step's title, “\(name)”"
    }
}

private struct NextRenameSheet: View {
    @LiveModel var model: any WorkspaceHost
    let goal: Goal
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var error: String?
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        Form {
            TextField("Title", text: $title)
            if let error { Text(error).foregroundStyle(theme.dangerColor) }
        }
        .formStyle(.grouped).frame(width: 420)
        .dimLightSheet(theme)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Rename") { do { try model.renameGoal(goal.id, title: title, expectedRevision: goal.revision); dismiss() } catch { self.error = error.localizedDescription } }
                    .keyboardShortcut(.defaultAction).disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear { title = goal.title }
    }
}

/// Snooze ▸ Custom… (#331): the calendar is open from the start, with the time beside it.
/// It starts at tomorrow 9 AM; Return snoozes and Esc cancels.
private struct NextSnoozeSheet: View {
    @Environment(\.workspaceTheme) private var theme
    @LiveModel var model: any WorkspaceHost
    let goal: Goal
    let inbox: InboxController?
    @Environment(\.dismiss) private var dismiss
    @State private var until = SnoozeOptions.options().first { $0.kind == .tomorrowMorning }?.date ?? Date().addingTimeInterval(86400)
    @State private var opened = Date()
    var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 20) {
                    DatePicker("Date", selection: $until, in: Calendar.current.startOfDay(for: opened)..., displayedComponents: .date)
                        .datePickerStyle(.graphical).labelsHidden()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Time").font(.callout).foregroundStyle(.secondary)
                        DatePicker("Time", selection: $until, displayedComponents: .hourAndMinute)
                            .datePickerStyle(.stepperField).labelsHidden()
                    }
                    Spacer(minLength: 0)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(until > Date() ? "Until " + until.formatted(.dateTime.weekday(.wide).month(.wide).day().hour().minute()) + "." : "Choose a time in the future.")
                        .font(.callout)
                    Text("New work pauses for this goal and its subgoals. Anything already running finishes.").font(.callout).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped).frame(width: 380)
        .dimLightSheet(theme)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Snooze") {
                    if inbox?.snooze(goalID: goal.id, on: model, until: until) == true { dismiss(); return }
                    do { try model.setGoalStatus(goal.id, status: "snoozed", until: until); dismiss() }
                    catch { model.ui.errorMessage = error.localizedDescription }
                }
                    .keyboardShortcut(.defaultAction).disabled(until <= opened)
            }
        }
    }
}

#if DEBUG || YMUX_PROBE
extension NextWorkspaceView {
    /// Moving a goal (#307), on `ymux-probe --goal-move-fixture` data whose remote host is a local
    /// ymuxd: the goal before, the sheet, the banner while it waits, the goal on the host, the sheet
    /// back and the goal home again. `YMUX_CAPTURE_LIGHT` takes them in the light appearance.
    func captureMove(_ model: Coordinator, out: URL) async {
        typealias H = CaptureHarness
        var log: [String] = []
        func step(_ text: String) { log.append(Date().formatted(date: .omitted, time: .standard) + " " + text); try? (log.joined(separator: "\n") + "\n").write(to: out.appendingPathComponent("move.log"), atomically: true, encoding: .utf8) }
        func done() { try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8) }
        let light = ProcessInfo.processInfo.environment["YMUX_CAPTURE_LIGHT"] != nil
        // ymux's own theme, which remote goals' pages follow too (#305).
        if light { model.state.settings.theme = "catppuccin-latte" }
        let suffix = light ? "_light" : "_dark"
        NSApp.windows.first { $0.frame.width > 600 }?.setContentSize(NSSize(width: 1440, height: 900))
        for _ in 0..<60 where !(RemoteHosts.shared.hosts.first.map { $0.isConnected && $0.hello?.supports(.goalMove) == true } ?? false) { await H.wait(1) }
        guard let host = RemoteHosts.shared.hosts.first, host.isConnected, let mover = RemoteHosts.shared.mover,
              let goal = model.view.state.goals?.first(where: { $0.parentGoalID == nil && $0.status == "active" }) else { step("FAIL no connected host or goal"); done(); return }
        step("host \(host.config.name) connected; goal \(goal.title)")
        destination = .goal(goal.id); tab = .discussion; await H.wait(2); await H.shot("move_01_goal" + suffix)
        // The menu's items, as a context menu would list them.
        let summary = model.projection.goals[goal.id]
        step("menu offers Move to \(host.config.name)…: \(summary.map { $0.parentID == nil && $0.status != "done" && $0.move == nil } ?? false)")
        GoalMoveSheets.shared.request = .init(goalID: goal.id, title: goal.title, from: nil, to: host)
        await H.wait(4); await H.shot("move_02_sheet_to_host" + suffix, sheet: true)
        GoalMoveSheets.shared.request = nil; await H.wait(1)
        // A delivery whose outcome is unknown stops the move, so the banner shows the question.
        if let worker = model.view.goalWorkers(goal.id).first, let i = model.state.sessions.firstIndex(where: { $0.id == worker.id }) {
            model.state.sessions[i].activity = "Unknown"; model.state.sessions[i].lastOutcome = "Outcome unknown after quit; refresh before sending more work"
        }
        guard let out1 = try? mover.moveToRemote(goal.id, host: host, interrupt: false, fullRepositories: []) else { step("FAIL move"); done(); return }
        for _ in 0..<30 where mover.progress[out1]?.decision == nil { await H.wait(0.5) }
        await H.wait(1); await H.shot("move_03_banner_decision" + suffix)
        step("decision: \(mover.progress[out1]?.decision ?? [])")
        mover.moveAnyway(out1)
        for _ in 0..<120 where model.goalMove(out1)?.peerActivated != true { await H.wait(0.5) }
        step("moved: \(model.goalMove(out1)?.stage.rawValue ?? "-") activated=\(model.goalMove(out1)?.peerActivated == true)")
        for _ in 0..<20 where host.view.state.goals?.first(where: { $0.id == goal.id })?.move != nil { await H.wait(0.5) }
        destination = .overview; await H.wait(1); destination = .goal(goal.id); await H.wait(3); await H.shot("move_04_on_host" + suffix)
        try? host.postGoalLedgerReply(goal.id, text: "Keep the changelog short.")
        await H.wait(3)
        GoalMoveSheets.shared.request = .init(goalID: goal.id, title: goal.title, from: host, to: nil)
        await H.wait(4); await H.shot("move_05_sheet_to_mac" + suffix, sheet: true)
        GoalMoveSheets.shared.request = nil; await H.wait(1)
        guard let back = try? mover.moveToLocal(goal.id, host: host, interrupt: true, fullRepositories: []) else { step("FAIL move back"); done(); return }
        var shotProgress = false
        for _ in 0..<240 where model.goalMove(back)?.stage != .active || mover.progress[back] != nil {
            if !shotProgress, mover.progress[back] != nil, model.view.state.goals?.contains(where: { $0.id == goal.id && $0.move?.stage == .arriving }) != true {
                destination = .goal(goal.id); await H.wait(0.3); await H.shot("move_06_banner_progress" + suffix); shotProgress = true
            }
            await H.wait(0.25)
        }
        step("back: \(model.goalMove(back)?.stage.rawValue ?? "-")")
        destination = .overview; await H.wait(1); destination = .goal(goal.id); await H.wait(3); await H.shot("move_07_back_on_mac" + suffix)
        step("entries marked as written on the host: \(model.view.goalLedger(goal.id).filter { $0.authorID.hasPrefix("host:") }.count)")
        done()
    }

    /// A remote goal asking this Mac for steps (#313, #332), on `ymux-probe --local-task-fixture` data
    /// whose remote host is a local ymuxd with two pending requests: both on the remote goal's page
    /// (1440×900 and 1180×760, the second request's details open), Run on This Mac on the first (as
    /// the card's button does it) beside the pending one, then the second as a result that failed to
    /// send, ⇧⌘J to the pending one, declining it (#333) and the page once both ended. Each shot logs how tall the discussion is. The run is cancelled at the end, so the local
    /// goal's agent stops. `YMUX_CAPTURE_LIGHT` takes them light.
    func captureLocalTask(_ model: Coordinator, out: URL) async {
        typealias H = CaptureHarness
        var log: [String] = []
        func step(_ text: String) { log.append(Date().formatted(date: .omitted, time: .standard) + " " + text); try? (log.joined(separator: "\n") + "\n").write(to: out.appendingPathComponent("local-task.log"), atomically: true, encoding: .utf8) }
        func done() { try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8) }
        let light = ProcessInfo.processInfo.environment["YMUX_CAPTURE_LIGHT"] != nil
        if light { model.state.settings.theme = "catppuccin-latte" }
        let suffix = light ? "_light" : "_dark"
        let window = NSApp.windows.first { $0.frame.width > 600 }
        window?.setContentSize(NSSize(width: 1440, height: 900))
        // The discussion's web view against the page below the toolbar: what the panels above it leave.
        func measure(_ name: String) {
            guard let window, let content = window.contentView else { return }
            func find(_ view: NSView) -> NSView? {
                if let web = NSClassFromString("WKWebView"), view.isKind(of: web), view.frame.height > 100 { return view }
                for sub in view.subviews { if let hit = find(sub) { return hit } }
                return nil
            }
            guard let web = find(content) else { step("\(name): no discussion view"); return }
            let frame = web.convert(web.bounds, to: nil), page = window.contentLayoutRect
            let above = page.maxY - frame.maxY
            step(String(format: "%@: window %.0f×%.0f, page below the toolbar %.0f pt, discussion %.0f pt (%.0f%%), panels above it %.0f pt (%.0f%%)", name,
                        window.frame.width, window.frame.height, page.height, frame.height, 100 * frame.height / page.height, above, 100 * above / page.height))
        }
        func shot(_ name: String) async { await H.shot(name + suffix); measure(name) }
        func pending(_ host: RemoteHost) -> [(Goal, LocalTask)] {
            (host.view.state.goals ?? []).flatMap { goal in (goal.localTasks ?? []).filter { $0.state == .pending }.map { (goal, $0) } }
        }
        for _ in 0..<90 where !(RemoteHosts.shared.hosts.first.map { $0.isConnected && $0.hello?.supports(.goalLocalTasks) == true && pending($0).count >= 2 } ?? false) { await H.wait(1) }
        guard let host = RemoteHosts.shared.hosts.first, let runner = RemoteHosts.shared.localTasks, pending(host).count >= 2 else { step("FAIL no connected host with two pending requests"); done(); return }
        let requests = pending(host).sorted { $0.1.createdAt < $1.1.createdAt }
        let (goal, task) = requests[0], long = requests[1].1
        step("host \(host.config.name) connected; goal \(goal.title); requests \(requests.map(\.1.title))")
        step("phase: \(host.view.phase(of: goal).title); pending \(host.view.pendingLocalTasks(goal).count); claimed \(host.view.claimedLocalTasks(goal).count); needs-you items: \(host.view.needsYouItems().count)")
        destination = .goal(goal.id); tab = .discussion; await H.wait(3); await shot("local_task_01_two_requests")
        LocalTaskDisclosure.shared.expanded = long.id; await H.wait(1.5); await shot("local_task_02_details_open")
        LocalTaskDisclosure.shared.expanded = nil
        window?.setContentSize(NSSize(width: 1180, height: 760)); await H.wait(2); await shot("local_task_03_narrow")
        LocalTaskDisclosure.shared.expanded = long.id; await H.wait(1.5); await shot("local_task_04_narrow_details_open")
        LocalTaskDisclosure.shared.expanded = nil
        window?.setContentSize(NSSize(width: 1440, height: 900))
        guard let project = runner.suggestedProject(for: task, on: host) else { step("FAIL no suggested project"); done(); return }
        let haiku = model.availableModelChoices.first { $0.provider == .claude && $0.model.contains("haiku") }
        step("suggested project \(project.name); model \(haiku?.id ?? "default")")
        do { try runner.runOnThisMac(task, host: host, projectID: project.id, model: runner.suggestedModel(for: task) ?? haiku) } catch { step("FAIL run: \(error)"); done(); return }
        for _ in 0..<60 where !(host.view.state.goals?.first(where: { $0.id == goal.id })?.localTasks?.first(where: { $0.id == task.id })?.state == .claimed) { await H.wait(0.5) }
        guard let localID = runner.run(host: host.config.id, task: task.id)?.localGoalID else { step("FAIL no local goal"); done(); return }
        step("claimed; local goal \(localID); phase there: \(host.view.phase(of: host.view.state.goals!.first { $0.id == goal.id }!).title)")
        destination = .overview; await H.wait(1); destination = .goal(goal.id); await H.wait(3); await shot("local_task_05_running_and_pending")
        // The second as I'll Do It Myself whose result didn't reach the host: the record as the runner
        // leaves it after a failed call (no loop runs for it here, so it stays failed for the shot).
        var failed = LocalTaskRun(hostID: host.config.id, hostName: host.config.name, taskID: long.id, remoteGoalID: goal.id, remoteGoalTitle: goal.title, title: long.title, stage: .reporting)
        failed.by = "user"; failed.result = "Endpoint we_8Kd2 on API version 2026-09-01; the test delivery returned 200."
        failed.error = "\(host.config.name) answered: database is locked."
        model.state.localTaskRuns = (model.state.localTaskRuns ?? []) + [failed]
        destination = .overview; await H.wait(1); destination = .goal(goal.id); await H.wait(3); await shot("local_task_06_running_and_failed_send")
        model.state.localTaskRuns?.removeAll { $0.id == failed.id }
        // ⇧⌘J (Go → Next Needs You) through the window's own handler: it stops at the pending request and opens it.
        LocalTaskDisclosure.shared.expanded = nil; destination = .overview; await H.wait(1)
        for _ in 0..<4 where destination != .goal(goal.id) { handle(.needsYou(forward: true)); await H.wait(1) }
        step("⇧⌘J: on the goal \(destination == .goal(goal.id)); opened request \(LocalTaskDisclosure.shared.expanded == long.id ? "the pending one" : LocalTaskDisclosure.shared.expanded ?? "none")")
        await H.wait(2); await shot("local_task_07_cmd_j_opens_it")
        // What the page, Needs you and the sidebar say about a goal (#333).
        func state(_ label: String) {
            guard let g = host.view.state.goals?.first(where: { $0.id == goal.id }) else { return }
            host.projection.applyIfStale()
            let row = host.projection.goals[g.id]
            let needs = host.view.needsYouItems().filter { if case .localTask(let id, _) = $0.kind { return id == g.id }; return false }.count
            step("\(label): rows \(runner.shownRows(g, on: host).map { "\($0.task.title.prefix(20))=\($0.status)" }); requests \((g.localTasks ?? []).map { "\($0.title.prefix(20)):\($0.state.rawValue)" }); "
                 + "pending \(host.view.pendingLocalTasks(g).count); claimed \(host.view.claimedLocalTasks(g).count); needs-you items \(needs); sidebar \(row.map { "\($0.phase.title) count \($0.needsYouCount)" } ?? "-")")
        }
        // Decline the pending one, as its Decline button does (#333).
        do { try runner.decline(long, host: host, reason: "Not now; I'll register it myself.") } catch { step("FAIL decline: \(error)") }
        await H.wait(0.3); state("declining"); await shot("local_task_08_declining")
        for _ in 0..<60 where !(runner.run(host: host.config.id, task: long.id)?.stage.isFinal == true && host.view.state.goals?.first(where: { $0.id == goal.id })?.localTasks?.first(where: { $0.id == long.id })?.state == .declined) { await H.wait(0.5) }
        await H.wait(1); state("declined"); await shot("local_task_09_declined")
        // Stop the local goal's agent: the shots don't need its result.
        do { try runner.cancel(task, host: host) } catch { step("cancel: \(error)") }
        for _ in 0..<60 where runner.run(host: host.config.id, task: task.id)?.stage.isFinal != true { await H.wait(0.5) }
        step("run: \(runner.run(host: host.config.id, task: task.id)?.stage.rawValue ?? "-") \(runner.run(host: host.config.id, task: task.id)?.outcome ?? "")")
        for _ in 0..<20 where host.view.state.goals?.first(where: { $0.id == goal.id })?.localTasks?.first(where: { $0.id == task.id })?.state != .cancelled { await H.wait(0.5) }
        destination = .overview; await H.wait(1); destination = .goal(goal.id); await H.wait(2); state("all ended"); await shot("local_task_10_all_ended")
        done()
    }

    /// `YMUX_CAPTURE_LOCAL_TASK_REOPEN` (#333): the same data opened again, as after quitting and
    /// relaunching: the remote goal's page once the host has connected, and what it says.
    func captureLocalTaskReopen(_ model: Coordinator, out: URL) async {
        typealias H = CaptureHarness
        var log: [String] = []
        func step(_ text: String) { log.append(text); try? (log.joined(separator: "\n") + "\n").write(to: out.appendingPathComponent("local-task.log"), atomically: true, encoding: .utf8) }
        NSApp.windows.first { $0.frame.width > 600 }?.setContentSize(NSSize(width: 1440, height: 900))
        for _ in 0..<60 where !(RemoteHosts.shared.hosts.first.map { $0.isConnected && !($0.view.state.goals ?? []).isEmpty } ?? false) { await H.wait(1) }
        await H.wait(3)
        guard let host = RemoteHosts.shared.hosts.first, let runner = RemoteHosts.shared.localTasks,
              let goal = host.view.state.goals?.first(where: { $0.localTasks != nil }) else { step("FAIL no host or goal"); try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8); return }
        host.projection.applyIfStale()
        step("after relaunch: rows \(runner.shownRows(goal, on: host).count); requests \((goal.localTasks ?? []).map { "\($0.title.prefix(20)):\($0.state.rawValue)" }); records \(runner.runs.map { "\($0.title.prefix(20)):\($0.stage.rawValue)" }); "
             + "pending \(host.view.pendingLocalTasks(goal).count); claimed \(host.view.claimedLocalTasks(goal).count); sidebar \(host.projection.goals[goal.id].map { "\($0.phase.title) count \($0.needsYouCount)" } ?? "-")")
        destination = .goal(goal.id); tab = .discussion; await H.wait(3); await H.shot("local_task_11_after_relaunch_dark")
        try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
    }

    /// Trusting a remote goal's local tasks (#362), on `ymux-probe --local-task-fixture --agent-stub`
    /// data (no agent runs on either side). `YMUX_CAPTURE_LOCAL_TASK_TRUST` names a script that has the
    /// remote lead ask for one more step (`ymux-probe --local-task-request`, with ymuxd stopped) and
    /// prints its ID. Run and Trust on the first request (as its button does, through the confirmation),
    /// the trusted goal's earlier request still waiting, a new request starting by itself, the local
    /// goal it became, its result going back, the ⋯ menu's items, Settings → Remote Hosts, then Stop
    /// Trusting and a request that waits for the user again. The local goals are finished the way their
    /// lead would (`ymux_update_goal`). `trust.log` says what happened at each step.
    func captureLocalTaskTrust(_ model: Coordinator, out: URL, script: String) async {
        typealias H = CaptureHarness
        var log: [String] = [], failures = 0
        func step(_ text: String) { log.append(Date().formatted(date: .omitted, time: .standard) + " " + text); try? (log.joined(separator: "\n") + "\n").write(to: out.appendingPathComponent("trust.log"), atomically: true, encoding: .utf8) }
        func check(_ ok: Bool, _ text: String) { if !ok { failures += 1 }; step((ok ? "PASS " : "FAIL ") + text) }
        func done() { step("FAILURES \(failures)"); try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8) }
        let window = NSApp.windows.first { $0.frame.width > 600 }
        window?.setContentSize(NSSize(width: 1440, height: 900))
        func pending(_ host: RemoteHost) -> [(Goal, LocalTask)] {
            (host.view.state.goals ?? []).flatMap { goal in (goal.localTasks ?? []).filter { $0.state == .pending }.map { (goal, $0) } }
        }
        for _ in 0..<90 where !(RemoteHosts.shared.hosts.first.map { $0.isConnected && $0.hello?.supports(.goalLocalTasks) == true && pending($0).count >= 2 } ?? false) { await H.wait(1) }
        guard let host = RemoteHosts.shared.hosts.first, let runner = RemoteHosts.shared.localTasks, pending(host).count >= 2 else { step("FAIL no connected host with two pending requests"); done(); return }
        let requests = pending(host).sorted { $0.1.createdAt < $1.1.createdAt }
        let goal = requests[0].0, first = requests[0].1, long = requests[1].1
        func page() -> Goal? { host.view.state.goals?.first { $0.id == goal.id } }
        func remote(_ id: String) -> LocalTask? { page()?.localTasks?.first { $0.id == id } }
        func state(_ label: String) {
            guard let g = page() else { return }
            host.projection.applyIfStale()
            let needs = host.view.needsYouItems().filter { if case .localTask(let id, _) = $0.kind { return id == g.id }; return false }.count
            step("\(label): requests \((g.localTasks ?? []).map { "\($0.title.prefix(24)):\($0.state.rawValue)" }); records \(runner.runs.map { "\($0.title.prefix(24)):\($0.stage.rawValue)\($0.automatic == true ? "(auto)" : "")" }); "
                 + "trusted \(runner.isTrusted(host: host.config.id, goal: g.id)); pending \(host.view.pendingLocalTasks(g).count); claimed \(host.view.claimedLocalTasks(g).count); needs-you items \(needs); sidebar \(host.projection.goals[g.id].map { "\($0.phase.title) count \($0.needsYouCount)" } ?? "-")")
        }
        // What the app would notify of and send to the bottom as needing you, from here on.
        var entered: [String] = [], notified: [String] = []
        let previousEntered = host.onEnteredNeedsYou
        host.onEnteredNeedsYou = { keys in entered += keys; previousEntered?(keys) }
        _ = host.addAgentPostListener { g, entry in
            guard let note = GoalNotification(goal: g, entry: entry, background: host.view.goalRunsInBackground(g)) else { return }
            let skipped = runner.startedAutomatically(goal: g, entry: entry, host: host.config.id)
            notified.append(entry.body.prefix(60) + (skipped ? " [not notified: started automatically]" : " [notifies: \(note.body)]"))
        }
        /// The local goal's lead closing it with its result, through its own tool.
        func finishAsLead(_ id: String, _ text: String) {
            guard let g = model.state.goals?.first(where: { $0.id == id }) else { step("FAIL no local goal \(id)"); return }
            do {
                let lead = g.managerID
                guard !lead.isEmpty else { throw YmuxError.message("no lead yet") }
                _ = try model.updateGoal(managerID: lead, args: ["goal_id": id, "expected_revision": g.revision, "ledger_message": text, "completion_evidence": text, "status": "done"])
                step("local goal closed by its lead's ymux_update_goal")
            } catch {
                // The stub lead never registered: close it the same way by hand.
                let i = model.state.goals!.firstIndex { $0.id == id }!
                model.state.goals![i].ledgerEntries = (model.state.goals![i].ledgerEntries ?? []) + [GoalLedgerEntry(author: "Lead", authorID: "local-lead", kind: "message", body: text)]
                model.state.goals![i].completionEvidence = text; model.state.goals![i].status = "done"; model.state.goals![i].completedAt = Date()
                try? model.persist("capture.local_goal_done")
                step("local goal closed directly (\(error.localizedDescription))")
            }
        }
        /// The remote lead asks for one more step; the Mac reconnects to the restarted ymuxd.
        func ask(_ title: String) async -> String? {
            let id: String? = await Task.detached {
                let process = Process(), output = Pipe()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh"); process.arguments = [script, title]
                process.standardOutput = output; process.standardError = output
                guard (try? process.run()) != nil else { return nil }
                process.waitUntilExit()
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                return text.split(separator: "\n").last.map(String.init).flatMap { UUID(uuidString: $0) != nil ? $0 : nil }
            }.value
            step("the remote lead asked for “\(title)”: \(id ?? "FAILED")")
            host.reconnectNow()
            return id
        }
        func back() async { destination = .overview; await H.wait(1); destination = .goal(goal.id); tab = .discussion; await H.wait(3) }

        // 1. The first request open: Run and Trust… beside Run on This Mac.
        state("start")
        destination = .goal(goal.id); tab = .discussion; await H.wait(3)
        LocalTaskDisclosure.shared.expanded = first.id; await H.wait(1.5); await H.shot("trust_01_request_open_dark")
        // 2. Run and Trust…, as its button asks: the confirmation, then the user's go-ahead.
        guard let project = runner.suggestedProject(for: first, on: host) else { step("FAIL no suggested project"); done(); return }
        let model1 = runner.suggestedModel(for: first)
        step("project \(project.name); model \(model1?.id ?? "default"); models here \(model.availableModelChoices.map(\.id))")
        LocalTaskTrustPrompt.shared.ask(goalID: goal.id, title: goal.title, host: host) { try runner.runOnThisMac(first, host: host, projectID: project.id, model: model1) }
        await H.wait(2); await H.shot("trust_02_confirm_run_and_trust_dark", sheet: true)
        step("confirmation: \(LocalTaskTrustPrompt.shared.request.map(LocalTaskTrustPrompt.message) ?? "none shown")")
        if let request = LocalTaskTrustPrompt.shared.request { LocalTaskTrustPrompt.shared.request = nil; LocalTaskTrustPrompt.confirm(request) }
        await H.wait(1)
        for _ in 0..<60 where remote(first.id)?.state != .claimed { await H.wait(0.5) }
        check(runner.isTrusted(host: host.config.id, goal: goal.id), "the goal is trusted after Run and Trust")
        check(runner.run(host: host.config.id, task: first.id)?.automatic == nil, "the approved request isn't marked automatic")
        check(runner.trust(host: host.config.id, goal: goal.id)?.asked[long.id] == .existing, "the request it already had waits for the user")
        state("after Run and Trust")
        // 3. The trusted mark, and the earlier request's note.
        LocalTaskDisclosure.shared.expanded = long.id; await back(); LocalTaskDisclosure.shared.expanded = long.id; await H.wait(1.5)
        await H.shot("trust_03_trusted_earlier_request_waits_dark")
        LocalTaskDisclosure.shared.expanded = nil
        // The first one's result, then the earlier request declined (the user's choice) to leave the goal clear.
        if let id = runner.run(host: host.config.id, task: first.id)?.localGoalID { finishAsLead(id, "The webhook signing secret is whsec_test_9f2c.") }
        for _ in 0..<60 where runner.run(host: host.config.id, task: first.id)?.stage != .delivered { await H.wait(0.5) }
        check(runner.run(host: host.config.id, task: first.id)?.stage == .delivered, "the approved request's result went back")
        do { try runner.decline(long, host: host, reason: "I'll register it myself.") } catch { step("decline: \(error)") }
        for _ in 0..<60 where remote(long.id)?.state != .declined { await H.wait(0.5) }
        await H.wait(1); state("before the new request"); entered = []; notified = []

        // 4. A new request: it starts by itself.
        guard let auto = await ask("Read the webhook signing secret again") else { done(); return }
        for _ in 0..<120 where remote(auto) == nil { await H.wait(0.25) }
        let atFirstSight = runner.run(host: host.config.id, task: auto)
        check(atFirstSight?.automatic == true, "it had an automatic record when it first appeared on this Mac (stage \(atFirstSight?.stage.rawValue ?? "none"))")
        state("first sight")
        for _ in 0..<60 where !(remote(auto)?.state == .claimed && runner.run(host: host.config.id, task: auto)?.stage == .running) { await H.wait(0.5) }
        await H.wait(1); state("running")
        check(remote(auto)?.state == .claimed, "claimed on ymuxd's view")
        check(!entered.contains { $0.hasSuffix(goal.id) }, "the goal never entered Needs you (entered: \(entered))")
        check(!notified.contains { $0.contains("[notifies") }, "its line doesn't notify: \(notified)")
        await back(); await H.shot("trust_04_started_automatically_dark")
        // 5. The local goal it became.
        guard let localID = runner.run(host: host.config.id, task: auto)?.localGoalID, let local = model.state.goals?.first(where: { $0.id == localID }) else { step("FAIL no local goal"); done(); return }
        check(local.background == true && local.localTaskFor?.automatic == true && local.detail.contains("started this one automatically"), "a background goal marked as started automatically")
        step("local goal: project \(local.projectIDs ?? []), model \(local.ownerModelChoice?.id ?? "default"), background \(local.background == true)")
        destination = .goal(localID); tab = .discussion; await H.wait(3); await H.shot("trust_05_local_goal_dark")
        finishAsLead(localID, "The webhook signing secret is whsec_test_9f2c.")
        for _ in 0..<60 where !(runner.run(host: host.config.id, task: auto)?.stage == .delivered && remote(auto)?.state == .done) { await H.wait(0.5) }
        check(remote(auto)?.state == .done && remote(auto)?.by == "agent", "its result reached the remote lead")
        await back(); state("result back"); await H.shot("trust_06_result_back_dark")
        // 6. The ⋯ menu's items (rendered as controls in a window of their own: a menu can't be captured here).
        let menuWindow = AuxiliaryWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        menuWindow.title = "Goal menu items"; menuWindow.isReleasedWhenClosed = false
        func showMenu(_ name: String) async {
            host.projection.applyIfStale()
            menuWindow.contentView = NSHostingView(rootView: VStack(alignment: .leading, spacing: 6) { NextGoalMenu(model: host, summary: host.projection.goals[goal.id]) }
                .padding(16).frame(width: 420, alignment: .leading))
            menuWindow.orderBack(nil); await H.wait(1); await H.shot(name, window: "Goal menu items")
        }
        await showMenu("trust_07_menu_items_trusted_dark")
        // 7. Settings → Remote Hosts lists it.
        NextSettingsWindow.shared.show(model: model, tab: .remoteHosts); await H.wait(2)
        step("windows: \(NSApp.windows.filter(\.isVisible).map(\.title))")
        await H.shot("trust_08_settings_remote_hosts_dark", window: "Settings")
        NSApp.windows.first { $0.title == "Settings" }?.close()
        // 8. Stop Trusting (the page's button), then the menu's item and its confirmation unchecked.
        do { try runner.untrustGoal(host: host.config.id, goal: goal.id) } catch { step("untrust: \(error)") }
        check(!runner.isTrusted(host: host.config.id, goal: goal.id), "Stop Trusting")
        await showMenu("trust_09_menu_items_untrusted_dark")
        LocalTaskTrustPrompt.shared.ask(goalID: goal.id, title: goal.title, host: host)
        await H.wait(2); await H.shot("trust_10_confirm_from_menu_dark", sheet: true)
        LocalTaskTrustPrompt.shared.request = nil; await H.wait(1)
        menuWindow.orderOut(nil)
        // 9. The next request waits for the user again.
        entered = []; notified = []
        guard let manual = await ask("Read the signing secret once more") else { done(); return }
        for _ in 0..<120 where remote(manual) == nil { await H.wait(0.25) }
        await H.wait(2); state("after untrusting")
        check(runner.run(host: host.config.id, task: manual) == nil && remote(manual)?.state == .pending, "it waits for approval")
        check(notified.contains { $0.contains("[notifies") }, "its line notifies: \(notified)")
        await back(); LocalTaskDisclosure.shared.expanded = manual; await H.wait(1.5); await H.shot("trust_11_untrusted_request_waits_dark")
        LocalTaskDisclosure.shared.expanded = nil
        do { try runner.decline(page()!.localTasks!.first { $0.id == manual }!, host: host, reason: "Done with the demo.") } catch { step("decline: \(error)") }
        for _ in 0..<40 where remote(manual)?.state != .declined { await H.wait(0.5) }
        host.onEnteredNeedsYou = previousEntered
        done()
    }

    /// Reviews as sidebar items (#309), on `ymux-probe --review-sidebar-fixture` data whose remote
    /// host is a local ymuxd: reviews under their goals, one open (this Mac's, a subgoal's, the
    /// remote host's), the unread marks, a collapsed parent (#312), ↓ through goals and reviews
    /// (logged), marking a review done, a goal dropped through the sidebar's own drag code with
    /// its reviews, and the project grouping. `YMUX_CAPTURE_LIGHT` takes them in a light theme.
    /// The sidebar settings it changes are put back at the end.
    /// `YMUX_CAPTURE_REVIEW_LINES=1` (#448): the first goal's first review, its header and Summary,
    /// then All files, with the code and test line counts and their tooltip in `review-lines.log`.
    func captureReviewLines(_ model: Coordinator, out: URL) async {
        typealias H = CaptureHarness
        NSApp.windows.first { $0.frame.width > 600 }?.setContentSize(NSSize(width: 1440, height: 900))
        guard let goal = model.view.state.goals?.first(where: { !($0.reviewGuides ?? []).isEmpty }), let guide = goal.reviewGuides?.first else {
            try? "FAIL no review\n".write(to: out.appendingPathComponent("review-lines.log"), atomically: true, encoding: .utf8); return
        }
        destination = .review(goal: goal.id, guide: guide.id); await H.wait(5)
        await H.shot("448_summary")
        let p = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        let log = "header: \(p.lineSplit.text)\ntooltip: \(p.lineSplit.detail)\n\(ReviewLineSplit.method)\n"
            + p.source.diff.files.indices.map { "file \(p.source.diff.files[$0].path): \(p.lineSplit.fileText($0) ?? "")" }.joined(separator: "\n") + "\n"
        try? log.write(to: out.appendingPathComponent("review-lines.log"), atomically: true, encoding: .utf8)
        ReviewMemory.shared.update(guide.id) { $0.view = .all }; await H.wait(3)
        await H.shot("448_all_files")
        try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
    }

    /// `YMUX_CAPTURE_POST_COMMENTS=1` (#452) on `--review-sidebar-fixture … --post-comments` data:
    /// the sync review's comments to post on its Summary, Comments and a step, in the theme
    /// `YMUX_CAPTURE_LIGHT` picks. `post-comments.log` says what each step saw.
    func capturePostComments(_ model: Coordinator, out: URL) async {
        typealias H = CaptureHarness
        var log: [String] = []
        func step(_ text: String) { log.append(text); try? (log.joined(separator: "\n") + "\n").write(to: out.appendingPathComponent("post-comments.log"), atomically: true, encoding: .utf8) }
        func done() { try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8) }
        let light = ProcessInfo.processInfo.environment["YMUX_CAPTURE_LIGHT"] != nil
        if light { model.state.settings.theme = "catppuccin-latte" }
        let suffix = light ? "_light" : "_dark"
        NSApp.windows.first { $0.frame.width > 600 }?.setContentSize(NSSize(width: 1440, height: 900))
        guard let goal = model.view.state.goals?.first(where: { $0.title.hasPrefix("Fix the sidebar") }), let guide = goal.reviewGuides?.first(where: { $0.pullRequest != nil }),
              let version = guide.latest else { step("FAIL no review with a pull request"); done(); return }
        func current() -> ReviewGuide? { model.view.reviewGuide(guide.id) }
        func toPost() -> Int { current()?.comments.filter(\.awaitsPosting).count ?? -1 }
        step("review \(guide.name): \(toPost()) to post")
        destination = .review(goal: goal.id, guide: guide.id); await H.wait(5)
        await H.shot("452_01_summary" + suffix)
        ReviewMemory.shared.update(guide.id) { $0.view = .comments }; await H.wait(3)
        await H.shot("452_02_comments" + suffix)
        if let sync = version.steps.last {
            ReviewMemory.shared.update(guide.id) { $0.view = .step(sync.id) }; await H.wait(3)
            await H.shot("452_03_step" + suffix)
        }
        // After #452: the To post panel's actions, through the functions its buttons call.
        let memory = ReviewMemory.shared
        guard let lead = model.view.state.sessions.first(where: { $0.id == goal.managerID }) else { step("FAIL no lead"); done(); return }
        ReviewMemory.shared.update(guide.id) { $0.view = .comments }
        do { try await model.requestReviewProofread(guideID: guide.id, commentIDs: []) } catch { step("FAIL proofread: \(error.localizedDescription)") }
        await H.wait(3)
        step("proofreading pending: \(current()?.comments.filter { $0.proofreadPending() }.count ?? -1) of \(toPost())")
        await H.shot("452_04_proofreading" + suffix)
        // The lead answers each in its thread, as ymux_reply_review_comment does.
        for comment in Coordinator.commentsToPost(current()!) {
            let text = comment.textToPost.contains("might reads better")
                ? "One fix: “might reads” → “might read”. Suggested:\n\n> nit: with `inout` every caller has to pass `&store`. Returning the new store might read better."
                : "Reads well; no changes."
            do { try await ProbeReviewGuides.reply(model, lead: lead, commentID: comment.id, text: text) } catch { step("FAIL reply: \(error.localizedDescription)") }
        }
        await H.wait(3)
        step("after the lead's replies: pending \(current()?.comments.filter { $0.proofreadPending() }.count ?? -1), replies allowed \(current()?.comments.filter(\.canReplyWhileKept).count ?? -1)")
        await H.shot("452_05_suggestions" + suffix)
        if let typo = current()?.comments.first(where: { $0.textToPost.contains("might reads better") }) {
            try? await model.editReviewComment(guideID: guide.id, commentID: typo.id, text: typo.textToPost.replacingOccurrences(of: "might reads better", with: "might read better"))
        }
        // Post…: reading the pull request, then the confirmation.
        memory.posts[guide.id] = .checking; await H.wait(1.5)
        await H.shot("452_06_checking" + suffix)
        do {
            let plan = try await model.prepareReviewPost(guideID: guide.id)
            memory.posts[guide.id] = nil
            step("plan: \(plan.items.count) items, \(plan.lineCount) on lines, \(plan.bodyCount) in the body, commit \(plan.commit.prefix(7)), login \(plan.login ?? "-")")
            for item in plan.items { step("  \(item.target ?? "body") · \(item.location)\(item.note.map { " · " + $0 } ?? "")") }
            memory.postPlans[guide.id] = ShownReviewPostPlan(plan: plan); await H.wait(2.5)
            await H.shot("452_07_confirm" + suffix, sheet: true)
            await H.shot("452_07_confirm_window" + suffix)
            memory.postPlans[guide.id] = nil
            memory.posts[guide.id] = .posting(plan.items.count); await H.wait(1.5)
            await H.shot("452_08_posting" + suffix)
            let result = try await model.postReviewComments(plan)
            memory.posts[guide.id] = .posted(count: plan.items.count, url: result.url, found: result.found)
            step("posted: \(result.posted) url \(result.url ?? "-") found \(result.found); to post now \(toPost())")
        } catch { memory.posts[guide.id] = .failed(error.localizedDescription); step("FAIL post: \(error.localizedDescription)") }
        await H.wait(3)
        await H.shot("452_09_posted" + suffix)
        ReviewMemory.shared.update(guide.id) { $0.view = .summary }; await H.wait(2)
        await H.shot("452_10_posted_summary" + suffix)
        // GitHub refuses: nothing posted, the comment stays on the list.
        if let stub = ProcessInfo.processInfo.environment["YMUX_GH_EXECUTABLE"] {
            memory.posts[guide.id] = nil
            _ = try? await model.postReviewComment(guideID: guide.id, version: version.number, stepID: nil, anchor: nil, text: "One more thought: the save counter could be a UInt.", keep: true)
            FileManager.default.createFile(atPath: (stub as NSString).deletingLastPathComponent + "/gh/fail-post", contents: Data())
            do {
                let plan = try await model.prepareReviewPost(guideID: guide.id)
                _ = try await model.postReviewComments(plan)
                step("FAIL the refused post went through")
            } catch { memory.posts[guide.id] = .failed(error.localizedDescription); step("refused: \(error.localizedDescription); to post now \(toPost())") }
            await H.wait(2)
            await H.shot("452_11_failed" + suffix)
            memory.posts[guide.id] = nil
        }
        // The remote host's review: posted with the host's gh.
        if let remote = RemoteHosts.shared.hosts.first {
            for _ in 0..<60 where !(remote.isConnected && (remote.view.state.goals ?? []).contains { $0.reviewGuides?.first?.pullRequest != nil }) { await H.wait(1) }
            if let tls = remote.view.state.goals?.first(where: { $0.reviewGuides?.first?.pullRequest != nil }), let remoteGuide = tls.reviewGuides?.first {
                destination = .review(goal: tls.id, guide: remoteGuide.id); await H.wait(6)
                step("remote: unavailable \(remote.reviewPostUnavailable ?? "no"), to post \(Coordinator.commentsToPost(remoteGuide).count)")
                await H.shot("452_12_remote" + suffix)
                do {
                    try await remote.requestReviewProofread(guideID: remoteGuide.id, commentIDs: [])
                    let plan = try await remote.prepareReviewPost(guideID: remoteGuide.id)
                    memory.postPlans[remoteGuide.id] = ShownReviewPostPlan(plan: plan); await H.wait(2.5)
                    await H.shot("452_13_remote_confirm" + suffix, sheet: true)
                    memory.postPlans[remoteGuide.id] = nil
                    let result = try await remote.postReviewComments(plan)
                    memory.posts[remoteGuide.id] = .posted(count: plan.items.count, url: result.url, found: result.found)
                    step("remote posted: \(result.posted) url \(result.url ?? "-"); to post now \(remote.view.reviewGuide(remoteGuide.id).map { Coordinator.commentsToPost($0).count } ?? -1)")
                } catch { step("FAIL remote: \(error.localizedDescription)") }
                await H.wait(3)
                await H.shot("452_14_remote_posted" + suffix)
            } else { step("FAIL no remote review with a pull request") }
        }
        step("done")
        done()
    }

    func captureReviews(_ model: Coordinator, out: URL) async {
        typealias H = CaptureHarness
        var log: [String] = []
        func step(_ text: String) { log.append(text); try? (log.joined(separator: "\n") + "\n").write(to: out.appendingPathComponent("reviews.log"), atomically: true, encoding: .utf8) }
        func done() { try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8) }
        let window = NSApp.windows.first { $0.frame.width > 600 }
        // Each shot with the sidebar's rows checked (`sidebarRowCheck`).
        func shot(_ name: String) async {
            await H.shot(name)
            let check = Self.sidebarRowCheck(window)
            step("rows \(name): \(check.summary)" + (check.clean ? "" : "  <-- BROKEN\n" + check.rows.map { "    " + $0 }.joined(separator: "\n")))
        }
        let defaults = UserDefaults.standard, keys = [SidebarGrouping.key, "nextCollapsedSections"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) } } }
        defaults.set("status", forKey: SidebarGrouping.key); defaults.removeObject(forKey: "nextCollapsedSections")
        let light = ProcessInfo.processInfo.environment["YMUX_CAPTURE_LIGHT"] != nil
        if light { model.state.settings.theme = "catppuccin-latte" }
        let suffix = light ? "_light" : "_dark"
        window?.setContentSize(NSSize(width: 1440, height: 900))
        for _ in 0..<60 where !(RemoteHosts.shared.hosts.first.map { $0.isConnected && !($0.view.state.goals ?? []).isEmpty } ?? false) { await H.wait(1) }
        guard let remote = RemoteHosts.shared.hosts.first, remote.isConnected else { step("FAIL the remote host didn't connect"); done(); return }
        func local(_ prefix: String) -> Goal? { model.view.state.goals?.first { $0.title.hasPrefix(prefix) } }
        guard let fix = local("Fix the sidebar"), let notes = local("Write the 2.5"), let plan = local("Plan the Q1"), let ship = local("Ship remote"), let api = local("Port the review"), let tidy = local("Tidy the build"),
              let tls = remote.view.state.goals?.first(where: { $0.title.hasPrefix("Upgrade") }), let serverGuide = tls.reviewGuides?.first,
              let app = fix.reviewGuides?.first, let cache = fix.reviewGuides?.last, let apiGuide = api.reviewGuides?.first else { step("FAIL fixture goals missing"); done(); return }
        step("remote \(remote.config.name) connected; remote reviews \(remote.projection.reviews[tls.id]?.map(\.title) ?? [])")
        func unread() -> String {
            model.projection.applyIfStale()
            let goals = [fix, notes, plan, ship, api].map { "\($0.title.prefix(12)):\(model.projection.goals[$0.id]?.showsUnreadDot == true ? "dot" : "-")" }
            let reviews = model.projection.reviews.values.flatMap { $0 }.sorted { $0.title < $1.title }.map { "\($0.title):\($0.unseen ? "dot" : "-")" }
            return "goals " + goals.joined(separator: " ") + " | reviews " + reviews.joined(separator: " ")
        }

        destination = .goal(plan.id); tab = .discussion; await H.wait(3)
        step("unread at start: " + unread()); await shot("rs_01_sidebar" + suffix)
        destination = .review(goal: fix.id, guide: app.id); await H.wait(4); await shot("rs_02_review_open" + suffix)
        step("title \(title) · \(subtitle)")
        // The subgoal's review: its parent expanded.
        await Self.setSidebarExpanded(window, goal: ship.id, true)
        destination = .review(goal: api.id, guide: apiGuide.id); await H.wait(4); await shot("rs_03_subgoal_review" + suffix)
        step("after opening the subgoal's review: " + unread())
        destination = .review(goal: tls.id, guide: serverGuide.id); await H.wait(6); await shot("rs_04_remote_review" + suffix)
        step("remote page host \(pageModel is RemoteHost ? "remote" : "local"); remote review unseen \(remote.projection.reviews[tls.id]?.first?.unseen == true)")
        // Unread: the cache review has an unread reply, the notes goal an unread post.
        destination = .goal(plan.id); await H.wait(2); await shot("rs_05_unread" + suffix)
        // The window is behind, so the notifier doesn't count it as on screen; it reports a review
        // on screen in the active app's key window, as this does.
        destination = .review(goal: fix.id, guide: cache.id); model.ui.viewedReviewGuideID = cache.id; await H.wait(4)
        step("after opening the cache review: " + unread()); await shot("rs_06_review_read" + suffix)
        model.ui.viewedReviewGuideID = nil
        // A collapsed parent hides its subgoal and the subgoal's review; reviews have no caret (#312).
        destination = .goal(plan.id)
        await Self.setSidebarExpanded(window, goal: ship.id, false)
        await H.wait(1); await shot("rs_07_parent_collapsed" + suffix)
        step("collapsed parent: \(Self.sidebarExpansion(window, goal: ship.id)); goal with reviews: \(Self.sidebarExpansion(window, goal: fix.id))")
        await Self.setSidebarExpanded(window, goal: ship.id, true)

        // ↓ through the sidebar from the first goal, as the outline view gets the keys.
        let sidebar = window.flatMap { $0.contentView }.map(WorkspaceKeyboard.descendants)?.compactMap { $0 as? NSOutlineView }.first
        if let window, let sidebar {
            sidebarSelection = .goal(fix.id); await H.wait(1.5)
            window.makeFirstResponder(sidebar)
            var visited: [String] = []
            func name(_ d: Destination?) -> String {
                switch d {
                case .goal(let id): return (model.view.state.goals?.first { $0.id == id }?.title ?? remote.view.state.goals?.first { $0.id == id }?.title ?? id)
                case .review(let goal, let guide):
                    let guides = (model.view.state.goals?.first { $0.id == goal } ?? remote.view.state.goals?.first { $0.id == goal })?.reviewGuides ?? []
                    return "  review " + (guides.first { $0.id == guide }.map(NextReviewPage.name) ?? guide)
                default: return String(describing: d)
                }
            }
            visited.append(name(sidebarSelection))
            for n in 0..<9 {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [.numericPad, .function], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                    context: nil, characters: String(UnicodeScalar(NSDownArrowFunctionKey)!), charactersIgnoringModifiers: String(UnicodeScalar(NSDownArrowFunctionKey)!), isARepeat: false, keyCode: 125) { window.sendEvent(event) }
                }
                await H.wait(0.6)
                visited.append(name(sidebarSelection))
                if n == 1 { await H.wait(1.5); await shot("rs_08_arrow_on_review" + suffix) }
            }
            step("↓ from the first goal:\n" + visited.joined(separator: "\n"))

            // A click on a row's title selects it, as in the list: the rows are hosting views.
            // The click goes to the view under it, as the window would send it, without
            // bringing the window kept behind to the front.
            func click(_ id: String) {
                Self.revealSidebarRow(window, id)
                guard let marker = WorkspaceKeyboard.descendants(sidebar).compactMap({ $0 as? SidebarCaptureIdentity }).first(where: { $0.id == id }),
                      let row = sequence(first: marker as NSView, next: { $0.superview }).first(where: { $0 is NSTableRowView }) else { step("FAIL no row " + id); return }
                let point = row.convert(NSPoint(x: row.bounds.width * 0.6, y: row.bounds.midY), to: nil)
                guard let hit = window.contentView?.hitTest(point) else { step("FAIL nothing under " + id); return }
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                         context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { continue }
                    if type == .leftMouseDown { hit.mouseDown(with: event) } else { hit.mouseUp(with: event) }
                }
            }
            sidebarSelection = .goal(fix.id); await H.wait(1)
            click("goal:" + plan.id); await H.wait(1)
            step("click on Plan's row: " + (sidebarSelection == .goal(plan.id) ? "PASS" : "FAIL") + " (\(name(sidebarSelection)))")
            click("review:" + fix.id + "/" + cache.id); await H.wait(1)
            step("click on the cache review's row: " + (sidebarSelection == .review(goal: fix.id, guide: cache.id) ? "PASS" : "FAIL") + " (\(name(sidebarSelection)))")
        } else { step("FAIL no sidebar outline") }

        // Mark a review done from its page: the goal is selected and the row goes.
        destination = .review(goal: fix.id, guide: app.id); await H.wait(3); await shot("rs_09_before_done" + suffix)
        reviewDone(); await H.wait(3); await shot("rs_10_after_done" + suffix)
        step("after done: destination \(destination.map { String(describing: $0) } ?? "nil"); listed \(model.projection.reviews[fix.id]?.map(\.title) ?? [])")
        ReviewActions.setDone(model, app.id, false); await H.wait(2)
        step("brought back: listed \(model.projection.reviews[fix.id]?.map(\.title) ?? [])")

        // Drags, through the sidebar's own drag objects (a real mouse drag can't be posted to a window
        // kept behind). Goals move within their section: the notes goal, with its review, after Plan.
        destination = .goal(plan.id); await H.wait(2)
        func views() -> [NSView] { window.flatMap { $0.contentView }.map(WorkspaceKeyboard.descendants) ?? [] }
        func region(_ goal: String, _ only: GoalDropRegion.Region.Edge?) -> GoalDropRegion.Region? { views().compactMap { $0 as? GoalDropRegion.Region }.first { $0.goalID == goal && $0.only == only } }
        func dragger(_ goal: String) -> GoalSidebarDrag? { views().compactMap { $0 as? GoalDragHandle.Handle }.first { $0.goalID == goal }?.drag }
        func point(_ region: NSView, lower: Bool) -> NSPoint {
            let y = (region.isFlipped == lower) ? region.bounds.height * 0.75 : region.bounds.height * 0.25
            return region.convert(NSPoint(x: region.bounds.midX, y: y), to: nil)
        }
        func titles() -> String { model.projection.applyIfStale(); return model.projection.order.compactMap { id in model.view.state.goals?.first { $0.id == id }?.title.prefix(14) }.joined(separator: ", ") }
        step("order before: \(titles())")
        // The rows the drags use on screen, as a user scrolls to them; rows outside the
        // visible part of the sidebar have no views.
        for goal in [plan, notes, tidy] { Self.revealSidebarRow(window, "goal:" + goal.id) }
        await H.wait(1)
        if let window, let drag = dragger(notes.id), let onPlan = region(plan.id, nil) {
            drag.update(sourceID: notes.id, point: point(onPlan, lower: true), window: window); await H.wait(1)
            step("notes over Plan's lower half: \(onPlan.edge.map { "\($0)" } ?? "none")")
            await shot("rs_11_drag_target" + suffix)
            drag.finish(); await H.wait(2); await shot("rs_12_after_drag" + suffix)
            step("after dropping the notes goal after Plan: \(titles())")
        } else { step("FAIL drag: no handle for the notes goal or region for Plan") }
        for id in ["goal:" + notes.id, "goal:" + tidy.id] + (notes.reviewGuides ?? []).map({ "review:" + notes.id + "/" + $0.id }) { Self.revealSidebarRow(window, id) }
        await H.wait(1)
        // Over a goal whose reviews show, its row takes only "before"; its last review takes "after".
        if let window, let drag = dragger(tidy.id), let onNotes = region(notes.id, .before), let onReview = region(notes.id, .after) {
            drag.update(sourceID: tidy.id, point: point(onNotes, lower: true), window: window); await H.wait(0.5)
            step("Tidy over the notes goal's lower half: \(onNotes.edge.map { "\($0)" } ?? "none")")
            drag.update(sourceID: tidy.id, point: point(onReview, lower: false), window: window); await H.wait(1)
            step("Tidy over the notes goal's review: \(onReview.edge.map { "\($0)" } ?? "none")")
            await shot("rs_13_drag_onto_review" + suffix)
            drag.finish(); await H.wait(2)
            step("after dropping Tidy on the notes review: \(titles())")
        } else { step("FAIL drag: no regions on the notes goal and its review") }

        // The project grouping lists the same reviews under their goals. The toolbar is checked
        // around the switch: once on a review, once on a goal.
        destination = .review(goal: fix.id, guide: cache.id); await H.wait(3); await shot("rs_14a_review_status" + suffix)
        defaults.set("project", forKey: SidebarGrouping.key); await H.wait(3); await shot("rs_14b_review_switched" + suffix)
        destination = .goal(plan.id); await H.wait(3); await shot("rs_14c_goal_by_project" + suffix)
        destination = .review(goal: fix.id, guide: cache.id); await H.wait(3); await shot("rs_14_by_project" + suffix)
        defaults.set("status", forKey: SidebarGrouping.key); await H.wait(1)
        // The grouping and the page changing in the same turn, to a review and to a goal.
        destination = .goal(notes.id); await H.wait(2)
        defaults.set("project", forKey: SidebarGrouping.key); destination = .review(goal: fix.id, guide: cache.id); await H.wait(3); await shot("rs_15_switch_with_review" + suffix)
        defaults.set("status", forKey: SidebarGrouping.key); destination = .goal(notes.id); await H.wait(2)
        defaults.set("project", forKey: SidebarGrouping.key); destination = .goal(plan.id); await H.wait(3); await shot("rs_16_switch_with_goal" + suffix)
        defaults.set("status", forKey: SidebarGrouping.key); await H.wait(1)
        done()
    }

    /// Scrolls the sidebar to the row of a goal ("goal:<id>") or review ("review:<goal>/<guide>"),
    /// as their capture markers name them (`sidebarCaptureID`).
    static func revealSidebarRow(_ window: NSWindow?, _ id: String) {
        guard let root = window?.contentView, let outline = WorkspaceKeyboard.descendants(root).compactMap({ $0 as? NSOutlineView }).first else { return }
        let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let target: Destination
        if parts[0] == "goal" { target = .goal(parts[1]) }
        else if parts[0] == "review", let slash = parts[1].firstIndex(of: "/") {
            target = .review(goal: String(parts[1][..<slash]), guide: String(parts[1][parts[1].index(after: slash)...]))
        } else { return }
        for row in 0..<outline.numberOfRows where (outline.item(atRow: row) as? SidebarOutlineItem)?.row.destination == target {
            outline.scrollRowToVisible(row)
            return
        }
    }

    /// Expands or collapses a goal's row in the sidebar with its disclosure button, as a click
    /// does (#312); the outline view's own call if the row has no button.
    static func setSidebarExpanded(_ window: NSWindow?, goal id: String, _ open: Bool) async {
        guard let root = window?.contentView, let outline = WorkspaceKeyboard.descendants(root).compactMap({ $0 as? NSOutlineView }).first else { return }
        for row in 0..<outline.numberOfRows {
            guard let view = outline.rowView(atRow: row, makeIfNecessary: true),
                  WorkspaceKeyboard.descendants(view).contains(where: { ($0 as? SidebarCaptureIdentity)?.id == "goal:" + id }) else { continue }
            let item = outline.item(atRow: row)
            guard outline.isExpandable(item), outline.isItemExpanded(item) != open else { return }
            if let button = WorkspaceKeyboard.descendants(view).compactMap({ $0 as? NSButton }).first(where: { $0.identifier == NSOutlineView.disclosureButtonIdentifier }) {
                button.performClick(nil)
            } else if open { outline.expandItem(item) } else { outline.collapseItem(item) }
            try? await Task.sleep(for: .seconds(1.5))
            return
        }
    }
    /// "expanded", "collapsed", "no caret" or "no row" for a goal's sidebar row (#312).
    static func sidebarExpansion(_ window: NSWindow?, goal id: String) -> String {
        guard let root = window?.contentView, let outline = WorkspaceKeyboard.descendants(root).compactMap({ $0 as? NSOutlineView }).first else { return "no outline" }
        for row in 0..<outline.numberOfRows {
            guard let view = outline.rowView(atRow: row, makeIfNecessary: true),
                  WorkspaceKeyboard.descendants(view).contains(where: { ($0 as? SidebarCaptureIdentity)?.id == "goal:" + id }) else { continue }
            let item = outline.item(atRow: row)
            return outline.isExpandable(item) ? (outline.isItemExpanded(item) ? "expanded" : "collapsed") : "no caret"
        }
        return "no row"
    }

    /// The sidebar's rows as the outline view has them (#309, after #223): each row's capture IDs
    /// (which goal, review or header it shows), and the problems a regroup can leave: row views no
    /// row index owns (stale), rows with the same ID, rows without one, overlapping frames.
    static func sidebarRowCheck(_ window: NSWindow?) -> (summary: String, rows: [String], clean: Bool) {
        guard let root = window?.contentView, let outline = WorkspaceKeyboard.descendants(root).compactMap({ $0 as? NSOutlineView }).first else { return ("no outline", [], false) }
        func keys(_ view: NSView) -> [String] { WorkspaceKeyboard.descendants(view).compactMap { ($0 as? SidebarCaptureIdentity)?.id } }
        var rows: [String] = [], seen: [String: Int] = [:], blank = 0, duplicate = 0, started = false
        var frames: [(Int, NSRect)] = []
        for r in 0..<outline.numberOfRows {
            guard let view = outline.rowView(atRow: r, makeIfNecessary: false) else { rows.append("\(r) -"); continue }
            let k = keys(view)
            frames.append((r, view.frame))
            // The rows above Overview (the list's top inset) have no ID.
            if k.contains(where: { $0.hasPrefix("dest:") }) { started = true }
            if k.isEmpty, started, view.frame.height > 1 { blank += 1 }
            for key in k { seen[key, default: 0] += 1; if seen[key] == 2 { duplicate += 1 } }
            rows.append("\(r) y=\(Int(view.frame.minY)) h=\(Int(view.frame.height)) " + (k.isEmpty ? "(blank)" : k.joined(separator: " ")))
        }
        let stale = outline.subviews.compactMap { $0 as? NSTableRowView }.filter { !$0.isHidden && outline.row(for: $0) < 0 }
        for view in stale { rows.append("stale y=\(Int(view.frame.minY)) " + keys(view).joined(separator: " ")) }
        var overlaps = 0
        for i in frames.indices { for j in frames.indices where j > i && frames[i].1.intersection(frames[j].1).height > 1 { overlaps += 1 } }
        let clean = stale.isEmpty && blank == 0 && duplicate == 0 && overlaps == 0
        return ("rows \(outline.numberOfRows), stale \(stale.count), blank \(blank), duplicate \(duplicate), overlapping \(overlaps), selected \(outline.selectedRow)", rows, clean)
    }

    /// #335: an external AX driver opens the real ⋯ menu and clicks the toggle.
    /// Fixture-only, no agents/providers. Select local, background or remote via the select file;
    /// the state file records the actual host value after every click, independently of its checkmark.
    func captureFreshLeadMenus(_ model: Coordinator, out: URL) async {
        typealias H = CaptureHarness
        for _ in 0..<60 where !(RemoteHosts.shared.hosts.first?.isConnected ?? false) { await H.wait(1) }
        guard let remote = RemoteHosts.shared.hosts.first, remote.isConnected else { return }
        NSApp.windows.first { $0.frame.width > 600 }?.setContentSize(NSSize(width: 1200, height: 800))
        var selected = ""
        for _ in 0..<1200 {
            if FileManager.default.fileExists(atPath: out.appendingPathComponent("STOP").path) { break }
            let choice = (try? String(contentsOf: out.appendingPathComponent("select"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? "local"
            let host: any WorkspaceHost = choice == "remote" ? remote : model
            let prefix = choice == "remote" ? "Upgrade" : choice == "background" ? "Fix the sidebar" : "Plan the Q1"
            if let goal = host.view.state.goals?.first(where: { $0.title.hasPrefix(prefix) }) {
                if choice != selected { destination = .goal(goal.id); tab = .discussion; selected = choice }
                let state: [String: Any] = ["goalID": goal.id, "title": goal.title, "explicit": goal.freshLead.map { $0 as Any } ?? NSNull(), "effective": host.view.startsFreshLead(goal), "background": host.view.goalRunsInBackground(goal)]
                if let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) { try? data.write(to: out.appendingPathComponent("state.json"), options: .atomic) }
            }
            await H.wait(0.25)
        }
        try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
    }

    /// The sidebar's toolbar items with the sidebar shown and collapsed (#334): collapsed by the
    /// View menu's ⌃⌘S, by the split view's own toggle (the toolbar button), by dragging its
    /// divider to the edge, and by a window too narrow for it, on a local and a remote goal; then
    /// View → Group Goals By while collapsed. After each step `sidebar-toolbar.log` lists the
    /// toolbar's buttons and whether the sidebar is collapsed, with PASS or FAIL. On
    /// `ymux-probe --review-sidebar-fixture` data.
    func captureSidebarToolbar(_ model: Coordinator, out: URL) async {
        typealias H = CaptureHarness
        var log: [String] = [], failures = 0
        func write() { try? (log.joined(separator: "\n") + "\n").write(to: out.appendingPathComponent("sidebar-toolbar.log"), atomically: true, encoding: .utf8) }
        let defaults = UserDefaults.standard, savedGrouping = defaults.object(forKey: SidebarGrouping.key)
        defer { if let savedGrouping { defaults.set(savedGrouping, forKey: SidebarGrouping.key) } else { defaults.removeObject(forKey: SidebarGrouping.key) } }
        defaults.set("status", forKey: SidebarGrouping.key)
        let light = ProcessInfo.processInfo.environment["YMUX_CAPTURE_LIGHT"] != nil
        if light { model.state.settings.theme = "catppuccin-latte" }
        let suffix = light ? "_light" : "_dark"
        guard let window = NSApp.windows.first(where: { $0.frame.width > 600 }) else { return }
        window.setContentSize(NSSize(width: 1800, height: 900))
        for _ in 0..<60 where !(RemoteHosts.shared.hosts.first.map { $0.isConnected && !($0.view.state.goals ?? []).isEmpty } ?? false) { await H.wait(1) }
        guard let plan = model.view.state.goals?.first(where: { $0.title.hasPrefix("Plan the Q1") }) else { log.append("FAIL fixture goals missing"); write(); return }
        let tls = RemoteHosts.shared.hosts.first?.view.state.goals?.first(where: { $0.title.hasPrefix("Upgrade") })
        func split() -> NSSplitView? { WorkspaceKeyboard.descendants(window.contentView!.superview!).compactMap { $0 as? NSSplitView }.first { $0.isVertical && $0.arrangedSubviews.count >= 2 } }
        func collapsed() -> Bool {
            guard let split = split() else { return false }
            return split.isSubviewCollapsed(split.arrangedSubviews[0]) || split.arrangedSubviews[0].isHidden || split.arrangedSubviews[0].frame.width < 2
        }
        // The labels of the buttons the toolbar shows, from its accessibility tree.
        func toolbarButtons() -> [String] {
            var labels: [String] = []
            func walk(_ element: Any, _ depth: Int, inToolbar: Bool) {
                guard depth < 14, let e = element as? NSAccessibilityElementProtocol & NSObjectProtocol else { return }
                let object = e as AnyObject
                let role = (object.accessibilityRole?() ?? nil)?.rawValue ?? ""
                let here = inToolbar || role == NSAccessibility.Role.toolbar.rawValue
                if here, role == NSAccessibility.Role.button.rawValue || role == NSAccessibility.Role.menuButton.rawValue || role == NSAccessibility.Role.popUpButton.rawValue {
                    let label = (object.accessibilityLabel?() ?? nil) ?? (object.accessibilityTitle?() ?? nil) ?? "?"
                    let hidden = (object.accessibilityFrame?() ?? .zero).width < 1
                    if !hidden { labels.append(label) }
                }
                for child in (object.accessibilityChildren?() ?? nil) ?? [] { walk(child, depth + 1, inToolbar: here) }
            }
            walk(window, 0, inToolbar: false)
            return labels
        }
        // Let the toolbar finish attaching before reading its accessibility tree.
        if WindowPresentation.automatic.allowsKeyWindow() { window.makeKey() }
        await H.wait(4)
        var n = 0
        func check(_ label: String, sidebarHidden: Bool) async {
            await H.wait(2)
            n += 1
            let buttons = toolbarButtons(), items = window.toolbar?.items.map(\.label) ?? []
            // Items must leave the toolbar entirely, including its overflow menu.
            let grouping = items.contains("Group Goals")
            let hidden = collapsed()
            let remoteButton = items.contains("Remote Hosts")
            let ok = hidden == sidebarHidden && grouping == !sidebarHidden && remoteButton == !sidebarHidden
            if !ok { failures += 1 }
            log.append(String(format: "%02d %@: sidebar %@ (columns %@), toolbar [%@] %@", n, label, hidden ? "collapsed" : "shown", columns == .detailOnly ? "detailOnly" : "all",
                              buttons.joined(separator: ", "), ok ? "PASS" : "FAIL"))
            log.append("split frames " + (split().map { String(describing: $0.arrangedSubviews.map { $0.frame }) } ?? "none"))
            log.append("toolbar items " + (window.toolbar?.items.map { $0.label + ":" + $0.itemIdentifier.rawValue }.joined(separator: ", ") ?? "none"))
            write()
            await H.shot(String(format: "st_%02d_", n) + label.replacingOccurrences(of: " ", with: "_") + suffix, window: window.title)
        }
        func toggleByKey() {
            guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.control, .command], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "s",
                charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1),
                NSApp.mainMenu?.performKeyEquivalent(with: key) == true else {
                failures += 1; log.append("FAIL sidebar shortcut was not handled"); return
            }
        }
        for (name, goal) in [("local", Optional(plan)), ("remote", tls)] {
            guard let goal else { failures += 1; log.append("FAIL no \(name) goal"); continue }
            destination = .goal(goal.id); tab = .discussion; await H.wait(2)
            await check("\(name) shown", sidebarHidden: false)
            toggleByKey(); await check("\(name) shortcut hidden", sidebarHidden: true)
            toggleByKey(); await check("\(name) shortcut shown", sidebarHidden: false)
        }
        destination = .goal(plan.id)
        // The system toolbar toggle and divider go through AppKit, which updates `columns`.
        NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil); await check("toggle button hidden", sidebarHidden: true)
        NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil); await check("toggle button shown", sidebarHidden: false)
        if let split = split() {
            split.setPosition(split.minPossiblePositionOfDivider(at: 0), ofDividerAt: 0)
            split.adjustSubviews()
            await check("dragged hidden", sidebarHidden: true)
            NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil); await check("after drag shown", sidebarHidden: false)
        }
        // At the normal minimum width macOS can keep the sidebar open. Check the
        // toolbar against the actual pane, then exercise AppKit's collapse property:
        // the same state change a system-driven collapse uses, without our command.
        showInspector = true; await H.wait(1)
        window.setContentSize(NSSize(width: window.minSize.width, height: 900))
        await H.wait(1)
        log.append("minimum width: sidebar " + (collapsed() ? "automatically collapsed" : "kept shown by macOS"))
        await check("minimum width", sidebarHidden: collapsed())
        if !collapsed(), let controller = split()?.delegate as? NSSplitViewController,
           let sidebar = controller.splitViewItems.first {
            sidebar.isCollapsed = true
        }
        await check("narrow system collapse", sidebarHidden: true)
        window.setContentSize(NSSize(width: 1800, height: 900))
        if !collapsed() { commands.send(.toggleSidebar) }
        await check("before group menu", sidebarHidden: true)
        // As the menu bar sends it.
        func menuItem(_ menu: NSMenu?) -> NSMenuItem? {
            for item in menu?.items ?? [] { if item.identifier?.rawValue == MenuCommand.groupByProject.rawValue { return item }; if let found = menuItem(item.submenu) { return found } }
            return nil
        }
        if let item = menuItem(NSApp.mainMenu), let action = item.action { NSApp.sendAction(action, to: item.target, from: item) } else { failures += 1; log.append("FAIL no Group Goals By menu item") }
        await check("group by project from menu", sidebarHidden: false)
        log.append("grouping now \(defaults.string(forKey: SidebarGrouping.key) ?? "-")")
        defaults.set("status", forKey: SidebarGrouping.key)
        log.append("FAILURES \(failures)"); write()
        try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
    }

    /// Menu validation and ⌘R through the real main menu (#329, #345), on offline
    /// `--review-sidebar-fixture` data. Includes composers with no session yet,
    /// manager Routing, and a goal with Ask Aside selected; no agents are started.
    func captureMenus(_ model: Coordinator, out: URL) async {
        typealias H = CaptureHarness
        var log: [String] = [], failures = 0
        func step(_ text: String) { log.append(text); try? (log.joined(separator: "\n") + "\n").write(to: out.appendingPathComponent("menus.log"), atomically: true, encoding: .utf8) }
        func done() { step("FAILURES \(failures)"); try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8) }
        let window = NSApp.windows.first { $0.frame.width > 600 }
        window?.setContentSize(NSSize(width: 1440, height: 900))
        for _ in 0..<60 where !(RemoteHosts.shared.hosts.first.map { $0.isConnected && !($0.view.state.goals ?? []).isEmpty } ?? false) { await H.wait(1) }
        guard let remote = RemoteHosts.shared.hosts.first, remote.isConnected else { failures += 1; step("FAIL the remote host didn't connect"); done(); return }
        guard let plan = model.view.state.goals?.first(where: { $0.title.hasPrefix("Plan the Q1") }),
              let tls = remote.view.state.goals?.first(where: { $0.title.hasPrefix("Upgrade") }) else { failures += 1; step("FAIL fixture goals missing"); done(); return }
        let keyboard = commands.keyboard
        func enabled() -> String {
            (NSApp.mainMenu?.items ?? []).compactMap(\.submenu).filter { ["Go", "Goal", "Agent"].contains($0.title) }.map { menu -> String in
                menu.update()
                let on = menu.items.filter { $0.identifier != nil && !$0.isHidden && $0.isEnabled }.map(\.title)
                return menu.title + ": " + (on.isEmpty ? "(none)" : on.joined(separator: ", "))
            }.joined(separator: " | ")
        }
        func check(_ name: String, reply: Bool = true) async {
            await H.wait(2)
            keyboard.focus(.sidebar); await H.wait(0.5)
            let before = keyboard.replyBoxFocused
            step("\(name): destination \(String(describing: destination)), host \(pageModel is RemoteHost ? "remote" : "local")")
            step("  enabled: " + enabled())
            guard let window, let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                            context: nil, characters: "r", charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15) else { failures += 1; step("  FAIL no window"); return }
            let handled = NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
            await H.wait(2)
            let focused = keyboard.replyBoxFocused
            let editor = window.firstResponder as? AttachmentTextView
            // A true result must be the editable composer, not just a region anchor.
            let pass = !before && (reply ? handled && focused && editor?.isEditable == true : !focused)
            if !pass { failures += 1 }
            step("  ⌘R: menu took key \(handled), reply focused \(before) → \(focused), editable composer \(editor?.isEditable == true): \(pass ? "PASS" : "FAIL")")
            await H.shot("menus_\(name)_after_cmd_r")
        }
        for (name, goal) in [("local", plan), ("remote", tls)] {
            destination = .goal(goal.id); tab = .discussion
            await check(name)
        }
        destination = .quickChat
        await check("quick_empty") // The composer exists even before choosing a project.
        // Inert sessions inserted after startup: no restore, provider calls or terminals.
        let project = model.view.projects.first!
        var chat = Session(projectID: project.id, title: "Quick chat", workspace: project.path)
        chat.quickChat = true; chat.standalone = true
        model.state.sessions.append(chat)
        model.state.settings.quickChatProjectID = project.id
        await check("quick_existing")
        destination = .manager
        await check("manager_missing", reply: false)
        var manager = Session(projectID: project.id, title: "Goal manager", workspace: project.path, manager: true)
        manager.threadID = ""
        model.state.sessions.append(manager)
        await check("manager_discussion")
        conversationTab = .routing
        await check("manager_routing")
        var aside = Session(projectID: project.id, title: "Side chat", workspace: project.path)
        aside.sideChatGoalID = plan.id; aside.standalone = true
        model.state.sessions.append(aside)
        destination = .goal(plan.id); tab = .discussion; showInspector = true
        await H.wait(2)
        model.ui.openConversation(aside.id)
        await check("goal_with_ask_aside") // ⌘R is the page's reply; ⌘5 is its terminal.
        destination = .overview
        await check("overview", reply: false)
        done()
    }

    /// Regrouping the sidebar (#309): By Status → By Project → By Status with a goal, a review or
    /// nothing of the sidebar's goals selected, and the grouping changing alone or with the page,
    /// and a goal with reviews moving to another section; the rows are checked after each step
    /// (`sidebarRowCheck`) and shot. `YMUX_CAPTURE_LIGHT` takes them in a light theme.
    /// Sidebar groups (#373) on `--review-sidebar-fixture --marks --groups` data: Starred made
    /// from both hosts' stars, new groups, Move to Group from a row's real context menu (local and
    /// remote goals), drops on a header and on another group's row, a header dragged to move its
    /// group, the header's menu, the name sheet, collapsing, ↓ and ⇧⌘J's order, a done goal leaving
    /// its group and coming back, and deleting a group. `groups.log` has each step and PASS/FAIL.
    func captureGroups(_ model: Coordinator, out: URL) async {
        typealias H = CaptureHarness
        var log: [String] = [], failures = 0
        func step(_ text: String) { log.append(text); try? (log.joined(separator: "\n") + "\n").write(to: out.appendingPathComponent("groups.log"), atomically: true, encoding: .utf8) }
        func check(_ label: String, _ ok: Bool, _ detail: String = "") { if !ok { failures += 1 }; step((ok ? "PASS " : "FAIL ") + label + (detail.isEmpty ? "" : ": " + detail)) }
        let defaults = UserDefaults.standard, keys = [SidebarGrouping.key, "nextCollapsedSections"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) } } }
        defaults.set("status", forKey: SidebarGrouping.key); defaults.removeObject(forKey: "nextCollapsedSections")
        let light = ProcessInfo.processInfo.environment["YMUX_CAPTURE_LIGHT"] != nil
        if light { model.state.settings.theme = "catppuccin-latte" }
        let suffix = light ? "_light" : "_dark"
        let window = NSApp.windows.first { $0.frame.width > 600 }
        window?.setContentSize(NSSize(width: 1440, height: 900))
        func finish() {
            step("FAILURES \(failures)")
            try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
        }
        for _ in 0..<60 where !(RemoteHosts.shared.hosts.first.map { $0.isConnected && !($0.view.state.goals ?? []).isEmpty } ?? false) { await H.wait(1) }
        guard let remote = RemoteHosts.shared.hosts.first, let tls = remote.view.state.goals?.first(where: { $0.title.hasPrefix("Upgrade the server") }),
              let window, let plan = model.view.state.goals?.first(where: { $0.title.hasPrefix("Plan the Q1") }) else { step("FAIL fixture goals or remote host missing"); finish(); return }
        let tlsKey = SidebarOrder.key(host: remote.config.id, goal: tls.id)
        func title(_ key: String) -> String {
            let id = SidebarOrder.goalID(key)
            let goals = SidebarOrder.isRemote(key) ? remote.view.state.goals : model.view.state.goals
            return String((goals?.first { $0.id == id }?.title ?? id).prefix(28)) + (SidebarOrder.isRemote(key) ? " (remote)" : "")
        }
        func hosts() -> [MergedSidebar.Host] { model.projection.applyIfStale(); remote.projection.applyIfStale(); return RemoteHosts.shared.sidebarHosts(local: model.projection) }
        func sections() -> [String] {
            MergedSidebar.statusSections(hosts()).map { section in
                (section.group.map { "[" + $0.name + "]" } ?? section.phase.map { "\($0)" } ?? "?") + ": " + section.nodes.map { title($0.key) }.joined(separator: ", ")
            }
        }
        func shot(_ name: String) async {
            await H.wait(1.5)
            await H.shot(name + suffix)
            let rows = Self.sidebarRowCheck(window)
            step("shot \(name): rows \(rows.summary)" + (rows.clean ? "" : "  <-- BROKEN"))
            if !rows.clean { failures += 1 }
        }
        func views() -> [NSView] { window.contentView.map(WorkspaceKeyboard.descendants) ?? [] }
        func marker(_ id: String) -> NSView? { views().compactMap { $0 as? SidebarCaptureIdentity }.first { $0.id == id && $0.window != nil && !$0.isHiddenOrHasHiddenAncestor } }
        /// A row's context menu as AppKit builds it on a right-click: hit-test, then `menu(for:)` up the
        /// superviews. The row is scrolled into view first, as a click needs it on screen.
        func contextMenu(_ id: String) async -> NSMenu? {
            guard let row = marker(id), let content = window.contentView else { return nil }
            row.scrollToVisible(row.bounds); await H.wait(0.8)
            let point = (marker(id) ?? row).convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
            guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return nil }
            // `hitTest` takes the point in the superview's coordinates, as AppKit passes it.
            var view = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
            while let current = view { if let menu = current.menu(for: event) { return menu }; view = current.superview }
            return nil
        }
        func items(_ menu: NSMenu?) -> String { (menu?.items ?? []).map { $0.isSeparatorItem ? "—" : ($0.state == .on ? "✓ " : "") + $0.title + ($0.isEnabled ? "" : " (disabled)") }.joined(separator: " | ") }
        /// Move to Group ▸ <group> from a row's real context menu.
        func moveToGroup(_ rowID: String, _ name: String) async -> Bool {
            guard let menu = await contextMenu(rowID), let move = menu.items.first(where: { $0.title == "Move to Group" })?.submenu,
                  let index = move.items.firstIndex(where: { $0.title == name }) else { return false }
            move.performActionForItem(at: index)
            return true
        }
        func groupID(_ name: String) -> String? { model.goalGroups.first { $0.name == name }?.id }
        func header(_ id: String) -> GroupHeaderHandle.Handle? { views().compactMap { $0 as? GroupHeaderHandle.Handle }.first { $0.groupID == id && !$0.isHiddenOrHasHiddenAncestor } }
        func region(header id: String) -> GoalDropRegion.Region? { views().compactMap { $0 as? GoalDropRegion.Region }.first { $0.header == id && !$0.isHiddenOrHasHiddenAncestor } }
        func region(goal key: String) -> GoalDropRegion.Region? { views().compactMap { $0 as? GoalDropRegion.Region }.first { $0.goalID == key && $0.header == nil && !$0.isHiddenOrHasHiddenAncestor } }
        func dragger() -> GoalSidebarDrag? { views().compactMap { $0 as? GoalDragHandle.Handle }.first?.drag }
        func point(_ view: NSView, lower: Bool) -> NSPoint {
            let y = (view.isFlipped == lower) ? view.bounds.height * 0.75 : view.bounds.height * 0.25
            return view.convert(NSPoint(x: view.bounds.midX, y: y), to: nil)
        }
        func mouse(_ type: NSEvent.EventType, _ at: NSPoint) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }

        // 1. The upgrade made Starred a group, with both hosts' starred goals in their order.
        destination = .goal(plan.id); await H.wait(3)
        step("groups after the upgrade: " + model.goalGroups.map { $0.name + " = " + $0.goals.map(title).joined(separator: ", ") }.joined(separator: "; "))
        step("migration marks: \(model.state.starredGroupMigration ?? [])")
        check("Starred group from both hosts' stars", model.goalGroups.first?.name == "Starred" && model.goalGroups.first?.goals.contains(tlsKey) == true && (model.goalGroups.first?.goals.count ?? 0) >= 3)
        step("sections:\n  " + sections().joined(separator: "\n  "))
        await shot("gr_01_starred_group")

        // 2. New Group's sheet, then two groups made the way it makes them.
        GoalGroupPrompt.shared.present(.new(moving: nil)); await H.wait(2)
        await H.shot("gr_02_new_group_sheet" + suffix, sheet: true)
        check("New Group sheet shows", NSApp.windows.contains { $0.isSheet && $0.isVisible })
        GoalGroupPrompt.shared.request = nil; await H.wait(1)
        guard let work = try? model.createGoalGroup(named: "Work"), let reading = try? model.createGoalGroup(named: "Reading list") else { step("FAIL create groups"); finish(); return }
        await H.wait(1.5)
        check("empty groups show", marker("groupEmpty:" + reading.id) != nil)

        // 3. Move to Group from the rows' real context menus, a local goal and the remote one.
        // A local goal whose row is on screen: the outline view makes rows only for what it shows.
        guard let mine = model.view.state.goals?.first(where: { $0.title == "Personal growth" }) else { step("FAIL no Personal growth goal"); finish(); return }
        let menu = await contextMenu("goal:" + mine.id)
        step("goal menu: " + items(menu))
        step("Move to Group ▸ " + items(menu?.items.first { $0.title == "Move to Group" }?.submenu))
        check("Move to Group is the goal menu's first item", menu?.items.first?.title == "Move to Group")
        check("move a local goal to Work", await moveToGroup("goal:" + mine.id, "Work")); await H.wait(1.5)
        check("move the remote goal to Work", await moveToGroup("goal:" + tls.id, "Work")); await H.wait(1.5)
        let remoteMenu = await contextMenu("goal:" + tls.id)?.items.first { $0.title == "Move to Group" }?.submenu
        step("remote goal's Move to Group ▸ " + items(remoteMenu))
        check("the remote goal is in Work, by host and ID", model.goalGroupID(ofKey: tlsKey) == work.id && model.goalGroupID(ofKey: mine.id) == work.id, model.goalGroups.map { $0.name + ": " + $0.goals.map(title).joined(separator: ", ") }.joined(separator: "; "))
        step("sections:\n  " + sections().joined(separator: "\n  "))
        await shot("gr_03_moved_by_menu")

        // Moving one of two group members while the other is selected used to leave
        // a blank row in the destination and a duplicate of the selected row (#443).
        destination = .goal(mine.id); await H.wait(1)
        _ = try? model.placeGoal(tlsKey, relativeTo: mine.id, after: false, among: [tlsKey, mine.id])
        await H.wait(1)
        if let starred = groupID("Starred"), let drag = dragger(), let header = region(header: starred) {
            drag.update(sourceID: tlsKey, point: point(header, lower: false), window: window)
            drag.finish(); await H.wait(2)
            let rows = Self.sidebarRowCheck(window)
            check("cross-group drop keeps the moved and selected rows",
                  model.goalGroupID(ofKey: tlsKey) == starred && sidebarSelection == .goal(mine.id)
                  && marker("goal:" + tls.id) != nil && marker("goal:" + mine.id) != nil && rows.clean,
                  rows.summary)
            try? model.setGoalGroup(tlsKey, to: work.id); await H.wait(1)
        } else { check("cross-group drop has a source and header", false) }

        // 4. Drops: a Needs you goal onto Reading list's header; another onto Work's first row.
        let needsYou = MergedSidebar.statusSections(hosts()).first { $0.phase == .needsYou }?.nodes.map(\.key) ?? []
        if needsYou.count >= 2, let drag = dragger(), let onHeader = region(header: reading.id) {
            drag.update(sourceID: needsYou[0], point: point(onHeader, lower: false), window: window); await H.wait(1)
            check("a header takes a goal dropped on it", onHeader.edge == .into, "\(onHeader.edge.map { "\($0)" } ?? "none")")
            await shot("gr_04_drag_over_header")
            drag.finish(); await H.wait(2)
            check("dropped goal is in Reading list", model.goalGroupID(ofKey: needsYou[0]) == reading.id)
            let workTop = MergedSidebar.statusSections(hosts()).first { $0.group?.id == work.id }?.nodes.first?.key
            if let workTop, let onRow = region(goal: workTop) {
                drag.update(sourceID: needsYou[1], point: point(onRow, lower: false), window: window); await H.wait(1)
                check("another group's row takes it before the row", onRow.edge == .before, "\(onRow.edge.map { "\($0)" } ?? "none") on \(title(workTop))")
                drag.finish(); await H.wait(2)
                let order = MergedSidebar.statusSections(hosts()).first { $0.group?.id == work.id }?.nodes.map(\.key) ?? []
                check("joined Work, first", model.goalGroupID(ofKey: needsYou[1]) == work.id && order.first == needsYou[1], order.map(title).joined(separator: ", "))
            } else { check("Work has a row to drop on", false) }
        } else { check("drag objects and two Needs you goals", false) }
        step("sections:\n  " + sections().joined(separator: "\n  "))
        await shot("gr_05_after_drops")

        // 5. A header dragged onto Starred's top half moves Reading list first.
        if let starred = groupID("Starred"), let handle = header(reading.id), let target = region(header: starred) {
            let start = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil), end = point(target, lower: false)
            if let down = mouse(.leftMouseDown, start), let moved = mouse(.leftMouseDragged, end), let up = mouse(.leftMouseUp, end) {
                handle.mouseDown(with: down); handle.mouseDragged(with: moved); await H.wait(1)
                check("Starred's header shows where it goes", target.edge == .before)
                await shot("gr_06_drag_group_header")
                handle.mouseUp(with: up); await H.wait(2)
            }
            check("groups reordered by dragging", model.goalGroups.map(\.name) == ["Reading list", "Starred", "Work"], model.goalGroups.map(\.name).joined(separator: ", "))
        } else { check("group header views", false) }

        // 6. The header's menu; Rename's sheet; collapsing from the header.
        if let handle = header(work.id), let event = mouse(.rightMouseDown, handle.convert(NSPoint(x: 4, y: 4), to: nil)) {
            let menu = handle.menu(for: event)
            step("header menu: " + items(menu))
            check("header menu", menu?.items.map(\.title) == ["Rename Group…", "Move Group Up", "Move Group Down", "", "New Group…", "", "Delete Group"] && menu?.items[2].isEnabled == false)
            if let up = menu?.items.firstIndex(where: { $0.title == "Move Group Up" }) { menu?.performActionForItem(at: up); await H.wait(1) }
            check("Move Group Up", model.goalGroups.map(\.name) == ["Reading list", "Work", "Starred"], model.goalGroups.map(\.name).joined(separator: ", "))
        }
        GoalGroupPrompt.shared.present(.rename(work.id)); await H.wait(2)
        await H.shot("gr_07_rename_sheet" + suffix, sheet: true)
        GoalGroupPrompt.shared.request = nil; await H.wait(1)
        try? model.renameGoalGroup(work.id, to: "Work · Q1")
        if let handle = header(work.id) {
            _ = handle.accessibilityPerformPress(); await H.wait(1.5)
            check("a click on the header collapses the group", marker("goal:" + tls.id) == nil && (defaults.string(forKey: "nextCollapsedSections") ?? "").contains("group:" + work.id))
            await shot("gr_08_collapsed")
            _ = header(work.id)?.accessibilityPerformPress(); await H.wait(1.5)
            check("and expands it", marker("goal:" + tls.id) != nil && !(defaults.string(forKey: "nextCollapsedSections") ?? "").contains("group:" + work.id))
        }

        // 7. ↓ through the sidebar from the first group's first goal; ⇧⌘J's rows.
        let firstKey = MergedSidebar.statusSections(hosts()).first { !$0.nodes.isEmpty }?.nodes.first?.key
        let outline = views().compactMap { $0 as? NSOutlineView }.first
        if let firstKey, let outline {
            sidebarSelection = .goal(SidebarOrder.goalID(firstKey)); await H.wait(1.5)
            window.makeFirstResponder(outline)
            var visited: [String] = [String(describing: sidebarSelection.map { "\($0)" } ?? "nil")]
            for _ in 0..<8 {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [.numericPad, .function], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                    context: nil, characters: String(UnicodeScalar(NSDownArrowFunctionKey)!), charactersIgnoringModifiers: String(UnicodeScalar(NSDownArrowFunctionKey)!), isARepeat: false, keyCode: 125) { window.sendEvent(event) }
                }
                await H.wait(0.6)
                if case .goal(let id)? = sidebarSelection { visited.append(title(id == tls.id ? tlsKey : id)) } else { visited.append(sidebarSelection.map { "\($0)" } ?? "nil") }
            }
            step("↓ from the first group's first goal: " + visited.joined(separator: " → "))
            check("↓ goes through the groups' rows", visited.count == 9 && Set(visited).count > 4)
        } else { check("sidebar outline", false) }
        step("⇧⌘J rows: " + MergedSidebar.needsYouRows(hosts()).map { id in title(model.view.state.goals?.contains { $0.id == id } == true ? id : SidebarOrder.key(host: remote.config.id, goal: id)) }.joined(separator: ", "))

        // 8. A done goal leaves its group for Done and comes back when reopened; deleting a group.
        try? model.setGoalStatus(mine.id, status: "done"); await H.wait(1.5)
        check("a done goal leaves its group for Done", !(MergedSidebar.statusSections(hosts()).contains { $0.nodes.contains { $0.id == mine.id } }) && MergedSidebar.done(hosts()).contains { $0.id == mine.id } && model.goalGroupID(ofKey: mine.id) == work.id)
        try? model.setGoalStatus(mine.id, status: "active"); await H.wait(1.5)
        check("and is back when reopened", MergedSidebar.statusSections(hosts()).first { $0.group?.id == work.id }?.nodes.contains { $0.id == mine.id } == true)
        model.deleteGoalGroup(reading.id); await H.wait(1.5)
        check("a deleted group's goals go back to their status", model.goalGroupID(ofKey: needsYou.first ?? "") == nil && MergedSidebar.statusSections(hosts()).first { $0.phase == .needsYou }?.nodes.contains { $0.key == needsYou.first } == true)
        step("sections:\n  " + sections().joined(separator: "\n  "))
        destination = .goal(mine.id); await H.wait(2)
        await shot("gr_09_final")
        finish()
    }

    func captureRegroup(_ model: Coordinator, out: URL) async {
        typealias H = CaptureHarness
        var log: [String] = [], failures = 0
        func write() { try? (log.joined(separator: "\n") + "\n").write(to: out.appendingPathComponent("regroup.log"), atomically: true, encoding: .utf8) }
        let defaults = UserDefaults.standard, keys = [SidebarGrouping.key, "nextCollapsedSections"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) } } }
        defaults.set("status", forKey: SidebarGrouping.key); defaults.removeObject(forKey: "nextCollapsedSections")
        let light = ProcessInfo.processInfo.environment["YMUX_CAPTURE_LIGHT"] != nil
        if light { model.state.settings.theme = "catppuccin-latte" }
        let suffix = light ? "_light" : "_dark"
        let window = NSApp.windows.first { $0.frame.width > 600 }
        window?.setContentSize(NSSize(width: 1440, height: 900))
        for _ in 0..<60 where !(RemoteHosts.shared.hosts.first.map { $0.isConnected && !($0.view.state.goals ?? []).isEmpty } ?? false) { await H.wait(1) }
        func local(_ prefix: String) -> Goal? { model.view.state.goals?.first { $0.title.hasPrefix(prefix) } }
        guard let fix = local("Fix the sidebar"), let notes = local("Write the 2.5"), let plan = local("Plan the Q1"), let ship = local("Ship remote"),
              let cache = fix.reviewGuides?.last else { log.append("FAIL fixture goals missing"); write(); try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8); return }
        await H.wait(2); await Self.setSidebarExpanded(window, goal: ship.id, true)
        var n = 0
        func check(_ label: String) async {
            await H.wait(2.5)
            n += 1
            let result = Self.sidebarRowCheck(window)
            if !result.clean { failures += 1 }
            log.append(String(format: "%02d %@: %@%@", n, label, result.summary, result.clean ? "" : "  <-- BROKEN"))
            log += result.rows.map { "    " + $0 }
            write()
            await H.shot(String(format: "rg_%02d_", n) + label.replacingOccurrences(of: " ", with: "_") + suffix)
        }
        func group(_ value: String) { defaults.set(value, forKey: SidebarGrouping.key) }
        // A goal with a review moves from Idle to Needs you and back, selected and not.
        if let i = model.state.goals?.firstIndex(where: { $0.id == notes.id }) {
            destination = .goal(plan.id); await check("start")
            model.state.goals![i].humanActions = ["Read the notes"]; model.state.goals![i].workState = "human"; await check("notes to needs you")
            model.state.goals![i].humanActions = []; model.state.goals![i].workState = "agent"; await check("notes back to idle")
            destination = .goal(notes.id); await H.wait(1)
            model.state.goals![i].humanActions = ["Read the notes"]; model.state.goals![i].workState = "human"; await check("selected notes to needs you")
            model.state.goals![i].humanActions = []; model.state.goals![i].workState = "agent"; await check("selected notes back to idle")
        }
        destination = .goal(plan.id); await check("status goal")
        group("project"); await check("project goal")
        group("status"); await check("status again goal")
        destination = .review(goal: fix.id, guide: cache.id); await check("status review")
        group("project"); await check("project review")
        group("status"); await check("status again review")
        destination = .overview; await check("status overview")
        group("project"); await check("project overview")
        group("status"); await check("status again overview")
        destination = .goal(notes.id); await H.wait(1)
        group("project"); destination = .review(goal: fix.id, guide: cache.id); await check("project with review together")
        group("status"); destination = .goal(plan.id); await check("status with goal together")
        log.append("BROKEN STEPS \(failures) of \(n)"); write()
        try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
    }

    /// Drives the preview through its main surfaces for screenshots (YMUX_CAPTURE_OUT only).
    func captureRun() async {
        typealias H = CaptureHarness
        // A capture harness is a host-local tool: it drives the in-process coordinator.
        guard let model = model as? Coordinator else { return }
        guard let out = H.out else { return }
        if PerfProbe.enabled {
            PerfProbe.sidebarSelect = { sidebarSelection = .goal($0) }
            await PerfProbe.run(model: model) { destination = .goal($0); tab = .discussion }; return
        }
        if PastSessionsCapture.enabled {
            await PastSessionsCapture.run(out: out) { command, value in
                let past = pastSessions(on: destination)
                var hosts: [any WorkspaceHost] { [model] + RemoteHosts.shared.hosts }
                @MainActor func agent(_ title: String) -> (any WorkspaceHost, Session)? {
                    for host in hosts { if let session = host.view.state.sessions.first(where: { $0.title == title }) { return (host, session) } }
                    return nil
                }
                switch command {
                case "manager":
                    let managers = model.view.goalManagers
                    let index = Int(value) ?? 0
                    guard managers.indices.contains(index) else { return false }
                    destination = managerDestination(managers[index].id)
                case "manager-new": commands.send(.newManagerConversation)
                case "manager-panel": commands.send(.goalManagerPanel)
                case "inspector": showInspector = value == "show"
                case "manager-menu":
                    guard let root = PastSessionsCapture.window?.contentView,
                          let outline = WorkspaceKeyboard.descendants(root).compactMap({ $0 as? SidebarOutlineView }).first,
                          let window = outline.window, outline.selectedRow >= 0 else { return false }
                    let rect = outline.rect(ofRow: outline.selectedRow)
                    let point = outline.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
                    guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
                          let menu = outline.menu(for: event) else { return false }
                    menu.update()
                    let items = menu.items.filter { !$0.isSeparatorItem }.map { $0.title + " " + $0.keyEquivalent }
                    try? items.joined(separator: "\n").write(to: out.appendingPathComponent("manager-menu.txt"), atomically: true, encoding: .utf8)
                    if value == "close", let close = menu.item(withTitle: "Close Conversation") {
                        menu.performActionForItem(at: menu.index(of: close))
                    }
                case "manager-close":
                    guard let id = pageManager?.id else { return false }
                    do { try await model.closeManagerConversation(id) } catch { return false }
                case "quick":
                    let chats = model.view.quickChats
                    if let index = Int(value), chats.indices.contains(index) { destination = chatDestination(chats[index].id, on: model) }
                    else { destination = .quickChat }
                case "quick-new": commands.send(.newQuickChat(host: nil, project: pageChat?.projectID))
                case "quick-close":
                    guard let id = pageChat?.id else { return false }
                    do { try await model.closeQuickChatConversation(id) } catch { return false }
                case "overview": destination = .overview
                // The sidebar's top buttons and its width, as a click and a drag of the divider do (#489).
                case "dest":
                    switch value {
                    case "newGoal": destination = .newGoal
                    case "scheduled": destination = .scheduledGoals
                    case "goal": destination = model.view.state.goals?.first.map { .goal($0.id) }
                    default: return false
                    }
                case "sidebar":
                    guard let width = Double(value), let split = PastSessionsCapture.splitView else { return false }
                    split.setPosition(width, ofDividerAt: 0)
                case "navstate": PastSessionsCapture.writeSidebarState(to: out.appendingPathComponent("navstate.txt"))
                case "tab": conversationTab = ConversationTab(rawValue: value) ?? .discussion
                case "search": past?.query = value
                case "select": past?.move(Int(value) ?? 1)
                case "open": past?.readSelected()
                case "back": past?.reading = nil
                case "restore":
                    guard let past, let id = past.reading?.session.id else { return false }
                    do { try await past.restore(id, model); showRestored() } catch { try? error.localizedDescription.write(to: out.appendingPathComponent("error.txt"), atomically: true, encoding: .utf8); return false }
                case "send": _ = destination?.isManager == true ? try? await model.messageGoalManager(value, conversationID: pageManager?.id) : try? await model.messageQuickChat(value, conversationID: pageChat?.id)
                case "delete": past.flatMap { past in past.sessions?.first { $0.id == past.selected } }.map { past?.deleting = .init(sessions: [$0]) }
                case "alert": return PastSessionsCapture.clickAlert(value, text: out.appendingPathComponent("alert.txt"))
                case "theme": model.state.settings.theme = value
                // An agent's request (`ask command Regression harness`), answered from the page; answers go to answers.txt.
                case "ask":
                    let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
                    guard parts.count == 2, let request = FixtureAgentRequest(rawValue: parts[0]), let session = model.state.sessions.first(where: { $0.title == parts[1] }) else { return false }
                    model.askFixtureUser(session.id, request) { answer in
                        let file = out.appendingPathComponent("answers.txt"), known = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                        try? (known + "\(parts[1]) \(parts[0]): \(answer)\n").write(to: file, atomically: true, encoding: .utf8)
                    }
                case "clear-requests": model.clearFixtureRequests()
                case "goal":
                    guard let goal = hosts.lazy.compactMap({ $0.view.state.goals?.first { $0.title == value } }).first else { return false }
                    destination = .goal(goal.id); tab = .discussion
                case "agent":
                    guard let (host, session) = agent(value) else { return false }
                    host.ui.openConversation(session.id)
                case "settings":
                    guard let tab = ["models": SettingsTab.models, "remote": .remoteHosts, "advanced": .advanced][value] else { return false }
                    NextSettingsWindow.shared.show(model: model, tab: tab)
                case "shot-settings": return await H.settingsShot(value) == nil
                // Real agents, here or on a remote host: `prompt <title>|<text>`, `allow <title>`, `until idle|done|card|tool <title>`, `mode panel|terminal <title>`.
                case "prompt":
                    let parts = value.split(separator: "|", maxSplits: 1).map(String.init)
                    guard parts.count == 2, let (host, session) = agent(parts[0]) else { return false }
                    do { _ = try await host.promptSession(session.id, text: parts[1], steers: true) } catch { try? error.localizedDescription.write(to: out.appendingPathComponent("error.txt"), atomically: true, encoding: .utf8); return false }
                    return true
                case "allow":
                    guard let (host, session) = agent(value), let request = host.view.attention.first(where: { $0.sessionID == session.id }) else { return false }
                    do { try await host.answer(request, response: ["decision": "allow_once"]) } catch { return false }
                    return true
                case "until", "mode":
                    let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
                    guard parts.count == 2, let (host, found) = agent(parts[1]) else { return false }
                    let id = found.id
                    if command == "mode" {
                        do { try await host.setHeadless(id, parts[0] == "panel") } catch { try? error.localizedDescription.write(to: out.appendingPathComponent("error.txt"), atomically: true, encoding: .utf8); return false }
                    } else {
                        for _ in 0..<1200 {
                            let items = host.liveOutput.feedState(for: id).items
                            switch parts[0] {
                            case "card": if host.view.attention.contains(where: { $0.sessionID == id }) { await H.wait(1); return true }
                            case "tool": if items.contains(where: { $0.toolStatus == .inProgress }) { return true }
                            // Allows what it asks on the way.
                            case "done":
                                if let request = host.view.attention.first(where: { $0.sessionID == id }) { try? await host.answer(request, response: ["decision": "allow_once"]); await H.wait(1) }
                                else if let s = host.view.session(id), s.activeTurn == nil, s.activity == "Idle" { await H.wait(1); return true }
                            default: if let s = host.view.session(id), s.activeTurn == nil, s.activity == "Idle" { await H.wait(1); return true }
                            }
                            await H.wait(0.1)
                        }
                        return false
                    }
                case "inbox": commands.send(.inboxToggle)
                case "inbox-choose":
                    guard let number = Int(value), inbox.rows.indices.contains(number - 1) else { return false }
                    inbox.choose(inbox.rows[number - 1].item)
                case "focus-request":
                    guard let request = model.attention.first else { return false }
                    commands.keyboard.focusAttention(request.id)
                case "key": PastSessionsCapture.press(value)
                // The menu's Find and Reply, and Escape, as the keyboard sends them.
                case "find": NotificationCenter.default.post(name: .discussionFind, object: DiscussionFindOperation.open)
                case "reply": commands.send(.focus(.reply))
                case "escape": _ = commands.keyboard.escape?()
                case "state":
                    let responder = PastSessionsCapture.window?.firstResponder
                    let text = (responder as? NSTextView).map { ($0.delegate as? NSTextField)?.placeholderString ?? $0.accessibilityLabel() ?? "" } ?? ""
                    try? "tab=\(conversationTab.rawValue) reading=\(past?.reading?.session.title ?? "-") query=\(past?.query ?? "-") focus=\(responder.map { String(describing: type(of: $0)) } ?? "-") \(text) title=\(model.restoreBlocker(past?.kind ?? .quickChat) ?? "restorable") entries=\(past?.kind == .goalManager ? model.view.managerDiscussion.count : model.view.quickChatDiscussion.count)\n".write(to: out.appendingPathComponent("state.txt"), atomically: true, encoding: .utf8)
                    return true
                default: return false
                }
                await H.wait(1.5); return true
            }
            return
        }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_INLINE_APPS"] != nil {
            await InlineAppCapture.run(model, out: out, collapse: { showInspector = false }, escape: { _ = commands.keyboard.escape?() }) {
                destination = $0
                if case .goal = $0 { tab = .discussion }
            }
            return
        }
        let goals = model.view.state.goals ?? []
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_MANAGER_INBOX"] == "1" {
            destination = .manager
            await H.wait(2)
            await H.shot("manager-inbox-pending")
            if let manager = model.topManager {
                let messages = model.view.managerInboxMessages
                try? model.acknowledgeInbox(manager.id, ids: messages.map(\.id))
                await H.wait(1)
                await H.shot("manager-inbox-acknowledged")
                try? "pending=\(messages.count), after_ack=\(model.view.managerInboxCount)\n".write(to: out.appendingPathComponent("manager-inbox.log"), atomically: true, encoding: .utf8)
            }
            try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
            return
        }
        if let root = ProcessInfo.processInfo.environment["YMUX_CAPTURE_MODEL_REFRESH"] {
            await H.modelRefresh(model, root: URL(fileURLWithPath: root)); return
        }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_AGENT_UPDATE"] == "1" {
            NextSettingsWindow.shared.show(model: model, tab: .remoteHosts)
            await H.wait(3)
            // This fixture has exactly one host: Edit, Remove, Refresh, Update, Add. SwiftUI's
            // native buttons keep an empty title/AX label until an external AX client
            // attaches, so use the checked fixture order and invoke NSButton's click.
            func buttons(_ view: NSView) -> [NSButton] {
                (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons)
            }
            let hosts = RemoteHosts.shared.hosts
            if hosts.count == 1, hosts[0].config.id == "issue-346-fixture",
               let window = NSApp.windows.first(where: { $0.title == "Settings" }), let content = window.contentView {
                let controls = buttons(content)
                if controls.count == 5 {
                    controls[3].performClick(nil)
                    try? "Native Update NSButton performClick; checked 1 fixture host and 5 buttons.\n".write(to: out.appendingPathComponent("dev-button.log"), atomically: true, encoding: .utf8)
                } else { try? "Expected 5 buttons, got \(controls.count)\n".write(to: out.appendingPathComponent("dev-button.log"), atomically: true, encoding: .utf8) }
            }
            return
        }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_MOVE"] != nil { await captureMove(model, out: out); return }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_LOCAL_TASK_REOPEN"] != nil { await captureLocalTaskReopen(model, out: out); return }
        if let script = ProcessInfo.processInfo.environment["YMUX_CAPTURE_LOCAL_TASK_TRUST"] { await captureLocalTaskTrust(model, out: out, script: script); return }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_LOCAL_TASK"] != nil { await captureLocalTask(model, out: out); return }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_REVIEW_LINES"] != nil { await captureReviewLines(model, out: out); return }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_POST_COMMENTS"] != nil { await capturePostComments(model, out: out); return }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_REVIEWS"] != nil { await captureReviews(model, out: out); return }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_REGROUP"] != nil { await captureRegroup(model, out: out); return }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_GROUPS"] != nil { await captureGroups(model, out: out); return }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_FRESH_LEAD"] != nil { await captureFreshLeadMenus(model, out: out); return }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_MENUS"] != nil { await captureMenus(model, out: out); return }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_SIDEBAR_TOOLBAR"] != nil { await captureSidebarToolbar(model, out: out); return }
        if let root = ProcessInfo.processInfo.environment["YMUX_CAPTURE_LIVE"] {
            // Live check: real Codex/Claude, throwaway data and project, cheapest model.
            func note(_ text: String) { try? (text + "\n").write(to: out.appendingPathComponent("live.log"), atomically: false, encoding: .utf8); NSLog("ymux live: " + text) }
            var log: [String] = []
            func step(_ text: String) { log.append(Date().formatted(date: .omitted, time: .standard) + " " + text); note(log.joined(separator: "\n")) }
            NSApp.windows.first { $0.frame.width > 600 }?.setContentSize(NSSize(width: 1440, height: 900))
            _ = root
            for _ in 0..<30 where model.view.projects.isEmpty { await H.wait(1) }
            guard let project = model.view.projects.first else { step("FAIL no project root=\(model.view.state.settings.projectRoot) error=\(model.view.projectDiscoveryError ?? "-")"); try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8); return }
            for _ in 0..<60 where !model.view.host.codexConnected { await H.wait(1) }
            step("connected=\(model.view.host.codexConnected)")
            await model.refreshModelCatalog()
            let haiku = model.view.availableModelChoices.first { $0.provider == .claude && $0.model.contains("haiku") && $0.effort == "medium" }
                ?? model.view.availableModelChoices.first { $0.provider == .claude && $0.model.contains("haiku") }
            step("model=\(haiku?.label ?? "none")")
            guard let haiku else { return }
            let goal: Goal
            do {
                // YMUX_CAPTURE_LIVE_TASK replaces the default task and includes every discovered project.
                let task = ProcessInfo.processInfo.environment["YMUX_CAPTURE_LIVE_TASK"]
                goal = try model.createGoal(title: "Live UI check", detail: task ?? "This is an automated UI integration test. Do not use tools or edit files. Post one short discussion message that says exactly: Live check OK. In the same update set work_state to human with the single human action: Confirm the live check. Then stop.", projectIDs: task == nil ? [project.id] : model.view.projects.map(\.id), workState: .agent, modelChoice: haiku)
            } catch { step("FAIL create \(error.localizedDescription)"); return }
            destination = .goal(goal.id); tab = .discussion
            var owner: Session?
            for _ in 0..<120 {
                owner = model.view.goalOwner(model.view.state.goals?.first { $0.id == goal.id } ?? goal)
                if owner != nil { break }; await H.wait(1)
            }
            step("owner=\(owner?.title ?? "none") provider=\(owner?.provider.rawValue ?? "-")")
            if let owner { model.ui.openConversation(owner.id) }
            for _ in 0..<90 { if let owner, terminals.views[owner.id] != nil { break }; await H.wait(1) }
            step("terminalAttached=\(owner.map { terminals.views[$0.id] != nil } ?? false) error=\(owner.flatMap { terminals.errors[$0.id] } ?? "-")")
            await H.wait(4); await H.shot("live_01_running")
            var asked = false
            // Logs each change in the lead's turn, background work and the phases
            // derived from them, so a task that waits on shells or subagents shows
            // what the goal said meanwhile (#253). YMUX_CAPTURE_LIVE_WAIT sets the
            // seconds to wait for the human action (default 240).
            // YMUX_CAPTURE_LIVE_STOP_TASK=<n>: n seconds after the idle lead first
            // has background work, stop it in /tasks the way a person would.
            var sampled = ""
            let stopAfter = ProcessInfo.processInfo.environment["YMUX_CAPTURE_LIVE_STOP_TASK"].flatMap(Int.init)
            var backgroundSeconds = 0
            for _ in 0..<(ProcessInfo.processInfo.environment["YMUX_CAPTURE_LIVE_WAIT"].flatMap(Int.init) ?? 240) {
                if let g = model.view.state.goals?.first(where: { $0.id == goal.id }) {
                    let lead = model.view.goalOwner(g)
                    model.projection.applyIfStale()
                    let sample = "sample turn=\(lead?.activeTurn != nil) activity=\(lead?.activity ?? "-") background=\(lead.map { model.view.claudeBackgroundTasks[$0.id] ?? [] } ?? []) lead=\(lead.map { model.view.phase(of: $0).title } ?? "-") goal=\(model.view.phase(of: g).title) sidebar=\(model.projection.cell(g.id)?.summary.phase.title ?? "-") note=\(model.view.goalAttentionKind(g).map { "\($0)" } ?? "-")"
                    if sample != sampled { step(sample); sampled = sample }
                    if !g.humanActions.isEmpty { asked = true; break }
                    if let stopAfter, let lead, lead.activeTurn == nil, model.view.claudeBackgroundTasks[lead.id] != nil {
                        backgroundSeconds += 1
                        if backgroundSeconds == stopAfter, let view = terminals.views[lead.id] {
                            step("stopping the background task in /tasks")
                            await H.keys(view, "/tasks"); await H.wait(1); await H.keys(view, "\r")
                            await H.wait(3); await H.keys(view, "x"); await H.wait(3); await H.keys(view, "\u{1b}")
                        }
                    }
                }
                await H.wait(1)
            }
            let current = model.view.state.goals?.first { $0.id == goal.id }
            step("asked=\(asked) phase=\(current.map { model.view.phase(of: $0).title } ?? "-") ledger=\(model.view.goalLedger(goal.id).count) actions=\(current?.humanActions ?? [])")
            await H.wait(2); await H.shot("live_02_needs_you")
            if let action = current?.humanActions.first {
                do { try model.postGoalLedgerReply(goal.id, text: "Confirmed from the live check.", action: action); step("reply posted") }
                catch { step("FAIL reply \(error.localizedDescription)") }
                try? model.completeHumanAction(goal.id, action: action)
                step("after reply phase=\(model.view.state.goals?.first { $0.id == goal.id }.map { model.view.phase(of: $0).title } ?? "-")")
            }
            await H.wait(3); await H.shot("live_03_replied")
            tab = .canvas; await H.wait(2); await H.shot("live_04_canvas")
            for _ in 0..<120 { if !model.view.state.sessions.contains(where: { $0.activeTurn != nil }) { break }; await H.wait(1) }
            step("idle=\(!model.view.state.sessions.contains { $0.activeTurn != nil }); quitting")
            try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
            // YMUX_CAPTURE_LIVE_QUIT quits normally, stopping the private Codex
            // service, without touching another instance with the same bundle ID.
            if ProcessInfo.processInfo.environment["YMUX_CAPTURE_LIVE_QUIT"] != nil {
                // AppKit's termination loop must be free to run the main-actor quit task.
                NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
            }
            return
        }
        if ProcessInfo.processInfo.environment["YMUX_CAPTURE_REAL"] != nil {
            NSApp.windows.first { $0.frame.width > 600 }?.setContentSize(NSSize(width: 1440, height: 900))
            await H.wait(3)
            let open = goals.filter { $0.status == "active" }
            if let goal = open.first(where: { model.view.phase(of: $0) == .needsYou }) ?? open.first { destination = .goal(goal.id) }
            await H.wait(); await H.shot("real_01_goal")
            tab = .canvas; await H.wait(); await H.shot("real_02_canvas")
            tab = .discussion; destination = .overview; await H.wait(); await H.shot("real_03_overview")
            try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
            return
        }
        func gid(_ prefix: String) -> String { goals.first { $0.title.hasPrefix(prefix) }?.id ?? "" }
        let window = NSApp.windows.first { $0.frame.width > 600 }
        window?.setContentSize(NSSize(width: 1440, height: 900)); window?.center()
        UserDefaults.standard.set("status", forKey: "nextSidebarGrouping")
        await H.wait(3)
        destination = .goal(gid("Let Claude")); tab = .discussion; await H.wait(); await H.shot("01_goal_discussion")
        destination = .goal(gid("Fix terminal")); await H.wait(); await H.shot("02_needs_you")
        tab = .canvas; await H.wait(); await H.shot("03_goal_canvas")
        func zoom(_ z: CGFloat) { NotificationCenter.default.post(name: Notification.Name("ymuxCaptureZoom"), object: z) }
        let copy = gid("Fix terminal")
        let sessions = model.view.goalCanvasSessions(copy)
        CanvasBoards.shared.update("goal:" + copy) { board in
            board.frames = [BoardFrame(title: "Release blockers", rect: CGRect(x: 920, y: -40, width: 340, height: 420))]
            board.notes = [BoardNote(text: "Ship as 0.57.1 if the beta check passes tonight.", rect: CGRect(x: 950, y: 230, width: 270, height: 110))]
            if let verify = sessions.first(where: { $0.title.contains("Verify") }) { board.pins[verify.id] = CGPoint(x: 1090, y: 90) }
        }
        destination = .goal(gid("Let Claude")); await H.wait(0.5); destination = .goal(copy); tab = .canvas; await H.wait(); await H.shot("03b_goal_canvas_arranged")
        zoom(1.6); await H.wait(); await H.shot("03c_canvas_close")
        zoom(0.35); await H.wait(); await H.shot("03d_canvas_far")
        tab = .discussion
        destination = .goal(gid("Refresh Q4")); await H.wait(); await H.shot("04_waiting")
        destination = .overview; await H.wait(); await H.shot("05_overview")
        destination = .manager; await H.wait(); await H.shot("06_manager")
        if let project = model.view.projects.first(where: { $0.name.hasSuffix("ymux") }) { destination = .project(project.id); await H.wait(); await H.shot("07_project") }
        UserDefaults.standard.set("project", forKey: "nextSidebarGrouping"); destination = .goal(gid("Fix terminal")); await H.wait(); await H.shot("08_group_by_project")
        UserDefaults.standard.set("status", forKey: "nextSidebarGrouping")
        model.ui.openNewGoal(); await H.wait(); await H.shot("09_new_goal")
        destination = .goal(gid("Let Claude")); showInspector = false; await H.wait(); await H.shot("10_no_inspector")
        showInspector = true
        window?.setContentSize(NSSize(width: 1080, height: 700)); await H.wait(); await H.shot("11_min_window")
        window?.setContentSize(NSSize(width: 1440, height: 900))
        NSApp.appearance = NSAppearance(named: .aqua); destination = .goal(gid("Fix terminal")); await H.wait(2); await H.shot("12_light")
        NSApp.appearance = nil
        NextSettingsWindow.shared.show(model: model); await H.wait(); await H.shot("13_settings", window: "Settings")
        try? "done".write(to: out.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
    }
}
#endif

/// Mark as Done while the goal's lead or workers are running (#269). The list follows
/// the host as agents start and stop; choosing acts on what is running at that moment.
private struct NextFinishGoalSheet: View {
    @LiveModel var model: any WorkspaceHost
    let goal: Goal
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workspaceTheme) private var theme
    @State private var error: String?
    var body: some View {
        let view = model.view
        let running = model.agentsRunning(finishing: goal.id)
        VStack(alignment: .leading, spacing: 12) {
            Text(running.isEmpty ? "Mark “\(goal.title)” as done?" : "Agents are still running on “\(goal.title)”").font(.headline)
            if running.isEmpty {
                Text("The agents that were running have stopped.").foregroundStyle(theme.secondaryTextColor)
            } else {
                Text("Marking the goal done doesn't stop them unless you choose Stop Them Too.")
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(running) { s in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s.title.isEmpty ? "Untitled agent" : s.title).lineLimit(1).truncationMode(.tail)
                            Text(view.runningAgentRole(s, finishing: goal.id) + " · " + view.runningAgentActivity(s)).font(.caption).foregroundStyle(theme.secondaryTextColor).lineLimit(1)
                        }
                    }
                }.padding(.leading, 8)
                Text("Results from agents that finish later are kept, but nothing acts on them unless you reopen the goal.")
                    .font(.callout).foregroundStyle(theme.secondaryTextColor)
            }
            if let error { Text(error).foregroundStyle(theme.dangerColor) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if !running.isEmpty { Button("Stop Them Too") { finish(stop: true) }.help("Interrupt them, then retire them as usual once they stop") }
                Button(running.isEmpty ? "Mark as Done" : "Let Them Finish") { finish(stop: false) }.keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true).padding(20).frame(width: 460)
    }
    private func finish(stop: Bool) {
        do { try model.markGoalDone(goal.id, stopAgents: stop); dismiss() } catch { self.error = error.localizedDescription }
    }
}
