import SwiftUI
import AppKit
import YmuxCore
import YmuxMac

/// Every menu bar action that targets the workspace. Items carry their command
/// as the identifier, run through `runCommand(_:)` and enable themselves from
/// the current goal and agent in `validateCommand(_:)`.
enum MenuCommand: String {
    case focusSidebar, focusDiscussion, focusCanvas, focusArtifacts, focusAgent, focusReply
    case nextNeedsYou, previousNeedsYou, inboxToggle, inboxSnooze, back, forward, goTo, openGoalManager, newManagerConversation, newGoalOptions
    case toggleGoalDone, chooseReplyTarget, completeReplyTarget, askAside, requestUpdate, showLead
    case rename, toggleReviewHidden, snoozePreset, snoozeCustom, resume, projects, moveUnder, changeIcon, moveUp, moveDown, newGoalInProject, openGoalInObsidian
    case interrupt, previousTab, nextTab, details, inbox, changeModel, togglePin
    case openNotes, reveal, refresh, hibernate, resumeAgent, detach, toggleArchive, postToDiscussion, handToLead
    case toggleSidebar, toggleInspector, showDiscussion, showCanvas, showArtifacts, showReview, zoomIn, zoomOut, zoomFit
    case groupByStatus, groupByProject
    case shortcuts
}

extension AppDelegate {
    private func item(_ title: String, _ command: MenuCommand, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(runCommand(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        item.identifier = NSUserInterfaceItemIdentifier(command.rawValue)
        return item
    }
    private func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        parent.submenu = menu
        return parent
    }
    private func key(_ scalar: Int) -> String { String(UnicodeScalar(UInt16(scalar)).map(Character.init) ?? " ") }

    func installMenu() {
        let main = MainMenu(); NSApp.mainMenu = main
        func top(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let parent = NSMenuItem(); main.addItem(parent)
            let menu = NSMenu(title: title); parent.submenu = menu
            items.forEach(menu.addItem)
            return menu
        }
        let about = NSMenuItem(title: "About \(AppVersion.name)", action: #selector(showAbout), keyEquivalent: ""); about.target = self
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ","); settings.target = self
        _ = top(AppVersion.name, [about, settings, .separator(), NSMenuItem(title: "Quit ymux", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")])

        let edit = top("Edit", [])
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z").keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        for (title, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] { edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key) }
        edit.addItem(withTitle: "Paste as Text", action: #selector(NSTextView.pasteAsPlainText(_:)), keyEquivalent: "v").keyEquivalentModifierMask = [.command, .option, .shift]
        edit.addItem(.separator())
        // A focused terminal searches its scrollback; otherwise AppDelegate's
        // fallbacks route to the workspace page or the review file editor.
        edit.addItem(withTitle: "Find…", action: #selector(EmbeddedTerminalView.findInTerminal(_:)), keyEquivalent: "f")
        edit.addItem(withTitle: "Find Next", action: #selector(EmbeddedTerminalView.findNextInTerminal(_:)), keyEquivalent: "g")
        edit.addItem(withTitle: "Find Previous", action: #selector(EmbeddedTerminalView.findPreviousInTerminal(_:)), keyEquivalent: "g").keyEquivalentModifierMask = [.command, .shift]

        // View. ⌥⌘1–⌥⌘3 are the original tab shortcuts, kept as aliases of ⌘2–⌘4.
        let zoomInEquals = item("Zoom In", .zoomIn, "=")
        zoomInEquals.isHidden = true; zoomInEquals.allowsKeyEquivalentWhenHidden = true
        _ = top("View", [
            item("Hide Sidebar", .toggleSidebar, "s", [.command, .control]),
            item("Hide Agent Panel", .toggleInspector, "i", [.command, .option]),
            // Also the sidebar toolbar's grouping menu (#290).
            submenu("Group Goals By", [item("Status", .groupByStatus), item("Project", .groupByProject)]),
            .separator(),
            item("Discussion", .showDiscussion, "1", [.command, .option]),
            item("Canvas", .showCanvas, "2", [.command, .option]),
            item("Artifacts", .showArtifacts, "3", [.command, .option]),
            item("Review", .showReview, "4", [.command, .option]),
            .separator(),
            item("Zoom In", .zoomIn, "+"), zoomInEquals,
            item("Zoom Out", .zoomOut, "-"),
            item("Fit Canvas to Window", .zoomFit, "0"),
        ])

        let nextNeedsYou = item("Next Thing That Needs You", .nextNeedsYou, "j")
        let previousNeedsYou = item("Previous Thing That Needs You", .previousNeedsYou, "j", [.command, .shift])
        let nextGoal = item("Next Goal", .nextNeedsYou)
        let previousGoal = item("Previous Goal", .previousNeedsYou, "b")
        // Keep the original menu equivalents as aliases while Inbox shows the new ones.
        nextNeedsYou.allowsKeyEquivalentWhenHidden = true
        previousNeedsYou.allowsKeyEquivalentWhenHidden = true
        _ = top("Go", [
            item("Sidebar", .focusSidebar, "1"),
            item("Discussion", .focusDiscussion, "2"),
            item("Canvas", .focusCanvas, "3"),
            item("Artifacts", .focusArtifacts, "4"),
            item("Agent", .focusAgent, "5"),
            item("Reply", .focusReply, "r"),
            .separator(),
            nextGoal, previousGoal, nextNeedsYou, previousNeedsYou,
            item("Inbox", .inboxToggle, "i", [.command, .shift]),
            item("Snooze Inbox Item…", .inboxSnooze, "s", [.command, .shift]),
            .separator(),
            item("Back", .back, "["),
            item("Forward", .forward, "]"),
            .separator(),
            item("Go to Goal, Project, Agent or Page…", .goTo, "p"),
            .separator(),
            item("New Goal Options", .newGoalOptions, "\t", [.control]),
        ])

        // Snooze ▸ lists the common times when it opens (#331); Resume Now replaces it on a snoozed goal.
        let snooze = NSMenuItem(title: "Snooze", action: nil, keyEquivalent: "")
        let snoozeMenu = NSMenu(title: "Snooze"); snoozeMenu.delegate = self; snooze.submenu = snoozeMenu
        self.snoozeMenu = snoozeMenu
        let artifacts = NSMenuItem(title: "Artifacts", action: nil, keyEquivalent: "")
        let artifactsMenu = NSMenu(title: "Artifacts"); artifactsMenu.delegate = self; artifacts.submenu = artifactsMenu
        self.artifactsMenu = artifactsMenu
        _ = top("Goal", [
            item("Mark Goal as Done", .toggleGoalDone, "d", [.command, .shift]),
            item("Reply to a Request…", .chooseReplyTarget),
            item("Mark Request Done", .completeReplyTarget, "d"),
            .separator(),
            item("Ask Aside", .askAside, "k", [.command, .shift]),
            item("Ask for an Update", .requestUpdate),
            item("Show Lead Agent", .showLead),
            item("Open in Obsidian", .openGoalInObsidian),
            artifacts,
            .separator(),
            item("Rename…", .rename),
            // Only on a review (#323); a goal's own items are unchanged.
            item("Hide Review from Sidebar", .toggleReviewHidden),
            snooze,
            item("Resume Now", .resume),
            item("Projects…", .projects),
            item("Move Under Another Goal…", .moveUnder),
            item("Change Icon…", .changeIcon),
            .separator(),
            item("Move Up", .moveUp, key(NSUpArrowFunctionKey), [.command, .option]),
            item("Move Down", .moveDown, key(NSDownArrowFunctionKey), [.command, .option]),
            .separator(),
            item("New Goal in This Project", .newGoalInProject),
        ])

        let reportsTo = NSMenuItem(title: "Reports To", action: nil, keyEquivalent: "")
        let reportsToMenu = NSMenu(title: "Reports To"); reportsToMenu.delegate = self; reportsTo.submenu = reportsToMenu
        self.reportsToMenu = reportsToMenu
        _ = top("Agent", [
            item("Interrupt", .interrupt, "."),
            item("Previous Agent Tab", .previousTab, "[", [.command, .shift]),
            item("Next Agent Tab", .nextTab, "]", [.command, .shift]),
            .separator(),
            item("Details…", .details),
            item("Inbox…", .inbox),
            item("Change Model…", .changeModel),
            item("Pin to Goal", .togglePin),
            reportsTo,
            .separator(),
            item("Open Project Notes", .openNotes),
            item("Reveal Workspace in Finder", .reveal),
            item("Refresh Status", .refresh),
            item("Hibernate Now", .hibernate),
            item("Resume", .resumeAgent),
            item("Detach Terminal", .detach),
            item("Archive", .toggleArchive),
            .separator(),
            item("Post to Discussion", .postToDiscussion),
            item("Hand to Lead", .handToLead),
        ])

        let workspace = top("Workspace", [])
        let createGoal = workspace.addItem(withTitle: "New goal…", action: #selector(newGoal), keyEquivalent: "n"); createGoal.target = self
        // Update when the active window or its mode changes, even if the menu never opens.
        updateInboxMenu = { active in
            nextGoal.isHidden = !active
            previousGoal.isHidden = !active
            nextNeedsYou.isHidden = active
            previousNeedsYou.isHidden = active
            // AppKit treats the same key equivalent on a hidden item as a conflict too.
            nextGoal.keyEquivalent = ""
            createGoal.keyEquivalentModifierMask = active ? [.command, .option] : [.command]
            createGoal.keyEquivalent = "n"
            if active { nextGoal.keyEquivalent = "n" }
        }
        workspace.addItem(item("New Goal Manager Conversation", .newManagerConversation, "t"))
        workspace.addItem(item("Open Goal manager", .openGoalManager, "g", [.command, .option]))
        for (title, action) in [("Show Goal manager in panel", #selector(showManager)), ("Reconnect Codex", #selector(reconnectCodex)), ("New manager…", #selector(newManager)), ("New worker…", #selector(newWorker))] {
            let item = workspace.addItem(withTitle: title, action: action, keyEquivalent: ""); item.target = self
            // In the agent panel, beside the page (#398).
            if action == #selector(showManager) { item.keyEquivalent = "m"; item.keyEquivalentModifierMask = [.command, .shift] }
        }

        let windows = top("Window", [])
        NSApp.windowsMenu = windows
        // ⌘1 (Go → Sidebar) also brings the workspace forward.
        let show = windows.addItem(withTitle: "Show workspace", action: #selector(showWorkspace), keyEquivalent: ""); show.target = self
        let another = windows.addItem(withTitle: "New Window", action: #selector(newWindow), keyEquivalent: "N"); another.target = self
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        // A Help menu turns on macOS menu search (⇧⌘/).
        NSApp.helpMenu = top("Help", [item("Keyboard Shortcuts", .shortcuts, "/")])
    }

    // MARK: Running and validating commands

    // The Goal and Go menus act on the goal the window shows, on that goal's host, as
    // its page and ⋯ menu do: a remote goal is found and changed on its own host (#329).
    private var currentGoal: Goal? { goalHost.flatMap { GoalActions.goal($0, commands.goalID) } }
    private var currentSummary: GoalSummary? { commands.goalID.flatMap { goalHost?.projection.goals[$0] } }
    /// The agent the Agent menu acts on: this Mac's selected agent. A remote goal's agents
    /// can't be acted on from this Mac (only their tabs switch), and this Mac's selection
    /// then belongs to a goal that isn't shown, so there is none (#329).
    private var currentAgent: Session? { goalHost is RemoteHost ? nil : model?.ui.selected }
    /// The host of the goal the window shows: a remote goal's own host, else this Mac's (#292).
    private var goalHost: (any WorkspaceHost)? {
        guard let model else { return nil }
        return NextWorkspaceView.host(of: commands.destination, local: model.view) ?? model
    }

    @objc func runCommand(_ sender: NSMenuItem) {
        guard let raw = sender.identifier?.rawValue, let command = MenuCommand(rawValue: raw), let model else { return }
        let goal = currentGoal, agent = currentAgent, host = goalHost ?? model
        switch command {
        case .focusSidebar: showWorkspace(); commands.send(.focus(.sidebar))
        case .focusDiscussion, .showDiscussion: commands.send(.focus(.discussion))
        case .focusCanvas, .showCanvas: commands.send(.focus(.canvas))
        case .focusArtifacts, .showArtifacts: commands.send(.focus(.artifacts))
        case .showReview: commands.send(.focus(.review))
        case .focusAgent: commands.send(.focus(.agent))
        case .focusReply: commands.send(.focus(.reply))
        case .nextNeedsYou: commands.send(.needsYou(forward: true))
        case .previousNeedsYou: commands.send(.needsYou(forward: false))
        case .inboxToggle: commands.send(.inboxToggle)
        case .inboxSnooze: commands.send(.inboxSnooze)
        case .back: commands.send(.history(forward: false))
        case .forward: commands.send(.history(forward: true))
        case .goTo: showQuickSwitcher()
        case .newManagerConversation: commands.send(.newManagerConversation)
        case .openGoalManager: commands.send(.goalManagerPage)
        case .newGoalOptions: NotificationCenter.default.post(name: .newGoalOptions, object: nil)
        case .toggleGoalDone:
            // On a review (#309), the review is what's marked done.
            if commands.review != nil { commands.send(.reviewDone) }
            else if let goal { GoalActions.setStatus(host, goal.id, goal.status == "done" ? "active" : "done") }
        case .chooseReplyTarget: if let goal, let window { GoalActions.chooseReplyTarget(host, goal.id, in: window) }
        case .completeReplyTarget:
            // In Inbox mode it's the current item's Done (with an undo), unless the reply box answers
            // something else or the page shows something else (#388).
            let target = GoalActions.replyTarget(host, goal?.id)
            let replyingElsewhere = commands.keyboard.replyBoxFocused && target != nil && target != commands.inbox.current?.doneAction
            if commands.inbox.active, !commands.inbox.isAway, !replyingElsewhere {
                if commands.inbox.canDone { commands.inbox.done() }
                // A request with several reviews is done by approving them, not as a reply's target.
                else if let goal, target != nil, !(commands.inbox.current?.hasSeveralReviews == true && target == commands.inbox.current?.doneAction) { GoalActions.completeReplyTarget(host, goal.id) }
                else { NSSound.beep() }
            } else if let goal { GoalActions.completeReplyTarget(host, goal.id) }
        case .askAside: commands.send(.askAside)
        case .requestUpdate: if let goal { GoalActions.requestUpdate(host, goal.id) }
        case .showLead: if let goal { GoalActions.showLead(host, goal.id) }
        // A remote goal's project opens as its synced copy, as from its sidebar menu (#276).
        case .openGoalInObsidian: if let goal { GoalActions.openInObsidian(host, goal.id) }
        case .rename:
            // On a review (#320), the review is what's renamed, on its goal's host.
            if let review = commands.review { ReviewActions.rename(host, goalID: review.goal, guideID: review.guide) }
            else if let goal { GoalActions.present(.rename, host, goal.id) }
        case .toggleReviewHidden: if commands.review != nil { commands.send(.reviewHide) }
        case .snoozePreset:
            // The submenu's items are made when it opens; the time is worked out again now.
            if let goal, goal.status == "active", let kind = (sender.representedObject as? String).flatMap(SnoozeOption.Kind.init(rawValue:)),
               let option = SnoozeOptions.options().first(where: { $0.kind == kind }) { GoalActions.snooze(host, goal.id, option, inbox: commands.inbox) }
        case .snoozeCustom: if let goal { GoalActions.present(.snooze, host, goal.id, inbox: commands.inbox) }
        case .resume: if let goal { GoalActions.setStatus(host, goal.id, "active") }
        case .projects: if let goal { GoalActions.present(.projects, host, goal.id) }
        case .moveUnder: if let goal { GoalActions.present(.parent, host, goal.id) }
        case .changeIcon: if let goal { GoalActions.present(.icon, host, goal.id) }
        case .moveUp: if let summary = currentSummary { GoalActions.move(host, summary, -1) }
        case .moveDown: if let summary = currentSummary { GoalActions.move(host, summary, 1) }
        case .newGoalInProject: if let project = currentSummary?.projectIDs.first { GoalActions.newGoal(host, inProject: project) }
        case .interrupt: if let agent { AgentActions.interrupt(model, agent) }
        case .previousTab, .nextTab:
            if let tab = AgentActions.adjacentTab(host, step: command == .nextTab ? 1 : -1) { host.ui.openConversation(tab.id) }
        case .details: if let agent { withInspector { NextAgentSheets.shared.details = agent.id } }
        case .inbox: if let agent { withInspector { NextAgentSheets.shared.inbox = agent.id } }
        case .changeModel: if let agent { withInspector { NextAgentSheets.shared.changingModel = agent.id } }
        case .togglePin: if let agent { AgentActions.togglePin(model, agent) }
        case .openNotes: if let agent { AgentActions.openNotes(model, agent) }
        case .reveal: if let agent { AgentActions.reveal(agent) }
        case .refresh: if let agent { AgentActions.refresh(model, agent) }
        case .hibernate: if let agent { AgentActions.hibernate(model, agent) }
        case .resumeAgent: if let agent { AgentActions.resume(model, agent) }
        case .detach: if let agent { terminals?.detach(agent.id) }
        case .toggleArchive: if let agent { AgentActions.archive(model, agent) }
        case .postToDiscussion: if let agent { AgentActions.ask(model, agent, AgentActions.postToDiscussionPrompt) }
        case .handToLead: if let agent { AgentActions.ask(model, agent, AgentActions.handToLeadPrompt) }
        case .toggleSidebar: commands.send(.toggleSidebar)
        case .toggleInspector: commands.send(.toggleInspector)
        case .zoomIn: NotificationCenter.default.post(name: .canvasZoom, object: CanvasZoom.zoomIn)
        case .zoomOut: NotificationCenter.default.post(name: .canvasZoom, object: CanvasZoom.zoomOut)
        case .zoomFit: NotificationCenter.default.post(name: .canvasZoom, object: CanvasZoom.fit)
        case .groupByStatus, .groupByProject:
            if !commands.sidebarShown { commands.send(.toggleSidebar) }
            UserDefaults.standard.set((command == .groupByProject ? SidebarGrouping.project : .status).rawValue, forKey: SidebarGrouping.key)
        case .shortcuts: KeyboardShortcutsPanel.shared.show(appearance: model.view.state.settings.workspaceTheme.appearance)
        }
    }

    /// Agent sheets and the details popover live in the agent panel, so show it first.
    private func withInspector(_ action: @escaping () -> Void) {
        showWorkspace()
        if commands.inspectorShown { action(); return }
        commands.send(.toggleInspector)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { action() }
    }

    func validateCommand(_ item: NSMenuItem) -> Bool {
        guard let raw = item.identifier?.rawValue, let command = MenuCommand(rawValue: raw), let model else { return false }
        if command == .shortcuts { return true }
        // Snooze ▸ has no action of its own, so it's shown and enabled with Resume Now (#331):
        // one or the other, and Snooze only on an open goal.
        if command == .resume, let parent = snoozeMenu?.supermenu?.items.first(where: { $0.submenu === snoozeMenu }) {
            let status = currentGoal?.status
            item.isHidden = status != "snoozed"; parent.isHidden = status == "snoozed"
            parent.isEnabled = status == "active" && window?.attachedSheet == nil
        }
        // A sheet owns the keyboard while it's open (Esc, ↩, ⌘.).
        if window?.attachedSheet != nil { return false }
        let goal = currentGoal, summary = currentSummary, agent = currentAgent, host = goalHost ?? model
        let keyboard = commands.keyboard
        switch command {
        case .focusSidebar, .focusAgent, .focusCanvas, .goTo: return true
        case .newManagerConversation, .openGoalManager: return model.view.topManager != nil
        case .newGoalOptions: return commands.destination == .newGoal
        case .focusDiscussion: return commands.destination != nil && commands.destination != .overview
        case .focusReply:
            if let goal { return goal.status != "done" }
            // Quick chat always has a composer, even before its first session (#345).
            return commands.destination == .quickChat || (commands.destination?.isManager == true && model.view.topManager != nil)
        case .nextNeedsYou:
            item.title = commands.inbox.isPaused ? "Back to Inbox Item" : commands.inbox.active ? "Next Goal" : "Next Thing That Needs You"
            return commands.inbox.active || RemoteHosts.shared.hasNeedsYouItems(local: model.view)
        case .previousNeedsYou:
            item.title = commands.inbox.isPaused ? "Back to Inbox Item" : commands.inbox.active ? "Previous Goal" : "Previous Thing That Needs You"
            return commands.inbox.active ? commands.inbox.canGoBack : RemoteHosts.shared.hasNeedsYouItems(local: model.view)
        case .inboxToggle:
            item.title = commands.inbox.active ? "Leave Inbox" : "Inbox"
            return true
        case .inboxSnooze:
            guard let current = commands.inbox.current, !commands.inbox.isAway, let id = current.goalID, let host = commands.inbox.host(current) else { return false }
            return host.view.goal(id)?.status == "active"
        case .back, .forward:
            return keyboard.history.canGo(forward: command == .forward) {
                NextWorkspaceView.canShowHistoryPlace($0, local: model, inbox: commands.inbox)
            }
        case .toggleGoalDone:
            if commands.review != nil { item.title = "Mark Review as Done"; return true }
            item.title = goal?.status == "done" ? "Reopen Goal" : "Mark Goal as Done"
            return goal != nil
        case .chooseReplyTarget: return goal.map { $0.status != "done" && !host.view.goalActionSources($0).isEmpty } ?? false
        case .completeReplyTarget: return commands.inbox.canDone || GoalActions.replyTarget(host, goal?.id) != nil
        // A side chat is this Mac's (the page doesn't open one on a remote goal).
        case .askAside: return goal.map { $0.status != "done" && !host.view.isRemote } ?? false
        case .requestUpdate: return goal?.status == "active" && summary?.reviewSending == false
        case .showLead: return summary?.hasLead == true
        case .openGoalInObsidian: return summary.map { !$0.projectIDs.isEmpty } ?? false
        case .rename:
            if commands.review != nil {
                let unavailable = host.reviewRenameUnavailable
                item.title = "Rename Review…"; item.toolTip = unavailable
                return unavailable == nil
            }
            item.title = "Rename…"; item.toolTip = nil
            return goal != nil
        case .toggleReviewHidden:
            // On a review page only (#323): Hide, or Show for a hidden one.
            item.isHidden = commands.review == nil
            guard let review = commands.review else { return false }
            let hidden = host.view.reviewGuide(review.guide)?.hiddenAt != nil
            item.title = hidden ? "Show Review in Sidebar" : "Hide Review from Sidebar"
            item.toolTip = host.reviewHideUnavailable
            return host.reviewHideUnavailable == nil
        case .projects, .moveUnder: return goal != nil
        case .resume: return goal?.status == "snoozed"
        case .snoozePreset, .snoozeCustom: return goal?.status == "active"
        case .changeIcon: return summary?.hasCatalogProject == true
        case .moveUp, .moveDown:
            guard keyboard.state.region == .sidebar, let summary else { return false }
            return GoalActions.canMove(host, summary, command == .moveUp ? -1 : 1)
        case .newGoalInProject: return summary?.hasCatalogProject == true && summary?.projectIDs.first != nil
        case .interrupt: return agent?.activeTurn != nil
        case .previousTab, .nextTab: return AgentActions.adjacentTab(host, step: 1) != nil
        case .details, .inbox, .openNotes, .reveal: return agent != nil
        case .changeModel: return agent.map(AgentActions.canChangeModel) ?? false
        case .togglePin:
            let pin = agent.flatMap { AgentActions.pin(model, $0) }
            item.title = pin?.pinned == true ? "Unpin from Goal" : "Pin to Goal"
            return pin != nil
        case .refresh: return agent.map { AgentActions.canRefresh(model, $0) } ?? false
        case .hibernate:
            // Why it can't be chosen, when it can't (#390).
            let blocker = agent.flatMap { a in a.provider.supportsHibernation && !a.isHibernated ? model.hibernateNowBlocker(a.id) : nil }
            item.toolTip = blocker
            if #available(macOS 14.4, *) { item.subtitle = blocker }
            return agent.map { $0.provider.supportsHibernation && !$0.isHibernated && blocker == nil } ?? false
        case .resumeAgent: return agent.map { AgentActions.canResume(model, $0) } ?? false
        case .detach: return agent.flatMap { a in terminals.map { AgentActions.canDetach($0, a) } } ?? false
        case .toggleArchive:
            item.title = agent?.archived == true ? "Unarchive" : "Archive"
            return agent.map { !$0.isHistoryOnly } ?? false
        case .postToDiscussion, .handToLead: return agent.map { AgentActions.sideChatReady(model, $0) } ?? false
        case .toggleSidebar:
            item.title = commands.sidebarShown ? "Hide Sidebar" : "Show Sidebar"; return true
        case .toggleInspector:
            item.title = commands.inspectorShown ? "Hide Agent Panel" : "Show Agent Panel"; return true
        // On a review (#309) they go to its goal's tab; ⌥⌘4 goes to a goal's first review.
        case .showDiscussion, .showCanvas, .showArtifacts, .focusArtifacts: return goal != nil || commands.review != nil
        case .showReview:
            if commands.review != nil { return true }
            return goal.map { !$0.listedReviewGuides.isEmpty } ?? false
        case .zoomIn, .zoomOut, .zoomFit: return commands.canvasShown
        case .groupByStatus, .groupByProject:
            let current = SidebarGrouping(rawValue: UserDefaults.standard.string(forKey: SidebarGrouping.key) ?? "") ?? .status
            item.state = (current == .project) == (command == .groupByProject) ? .on : .off
            return true
        case .shortcuts: return true
        }
    }

    // MARK: Submenus that list the current goal's artifacts, snooze times and the agent's managers

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let model else { return }
        if menu === snoozeMenu {
            // Worked out as the menu opens, in this Mac's time zone (#331).
            for option in SnoozeOptions.options() {
                let entry = item(option.title, .snoozePreset)
                entry.representedObject = option.kind.rawValue
                menu.addItem(entry)
            }
            menu.addItem(.separator())
            menu.addItem(item("Custom…", .snoozeCustom))
        } else if menu === artifactsMenu {
            // Current entries; finished ones (#316) are counted and stay in the Artifacts tab.
            let artifacts = GoalArtifact.current(currentGoal?.artifacts)
            let finished = (currentGoal?.artifacts ?? []).count - artifacts.count
            for artifact in artifacts {
                // A worktree opens the Artifacts tab, where its editor buttons are.
                let entry = NSMenuItem(title: artifact.title, action: artifact.destination == nil && artifact.worktree == nil ? nil : #selector(openArtifact(_:)), keyEquivalent: "")
                entry.target = self; entry.representedObject = artifact.destination
                if #available(macOS 14.4, *), let link = artifact.displayLink ?? artifact.destination?.absoluteString { entry.subtitle = link }
                if artifact.destination == nil && artifact.worktree == nil { entry.title += " (invalid link)" }
                menu.addItem(entry)
            }
            if artifacts.isEmpty { menu.addItem(withTitle: finished > 0 ? "No current artifacts" : "No artifacts", action: nil, keyEquivalent: "") }
            if finished > 0 { menu.addItem(withTitle: "\(finished) finished, in the Artifacts tab", action: nil, keyEquivalent: "") }
            menu.addItem(.separator())
            menu.addItem(item("Show Artifacts", .focusArtifacts))
        } else if menu === reportsToMenu {
            let managers = currentAgent.map { AgentActions.managers(model, $0) } ?? []
            for manager in managers {
                let entry = NSMenuItem(title: manager.title, action: #selector(assignManager(_:)), keyEquivalent: "")
                entry.target = self; entry.representedObject = manager.id
                entry.state = currentAgent?.parentID == manager.id ? .on : .off
                menu.addItem(entry)
            }
            if managers.isEmpty { menu.addItem(withTitle: "No managers available", action: nil, keyEquivalent: "") }
        }
    }
    @objc private func openArtifact(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { LocalLinks.open(url) } else { commands.send(.focus(.artifacts)) }
    }
    @objc private func assignManager(_ sender: NSMenuItem) {
        guard let model, let agent = currentAgent, let id = sender.representedObject as? String,
              let manager = model.view.session(id) else { return }
        AgentActions.assign(model, agent, to: manager)
    }
}

/// Help → Keyboard Shortcuts (⌘/): a plain list of the workspace's keys.
@MainActor final class KeyboardShortcutsPanel {
    static let shared = KeyboardShortcutsPanel()
    private var panel: NSPanel?
    static let sections: [(String, [(String, String)])] = [
        ("Go", [("⌘1", "Sidebar (also brings the window forward)"), ("⌘2 · ⌥⌘1", "Discussion"), ("⌘3 · ⌥⌘2", "Canvas (Overview outside a goal)"), ("⌘4 · ⌥⌘3", "Artifacts"), ("⌥⌘4", "The goal's first review"), ("⌘5", "Agent terminal"), ("⌘R", "Reply box, answering the goal's first request"),
                ("⌘J · ⇧⌘J", "Next / previous thing that needs you"), ("⌘[ · ⌘] · ⌘← · ⌘→", "Back / forward through goals, tabs, reviews and their steps (⌘← ⌘→ not while typing)"), ("⌘P", "Go to a goal, project, agent or page"), ("⌘T", "New Goal Manager Conversation"), ("⌥⌘G", "Open the most recently used Goal manager conversation")]),
        ("New goal", [("⌃Tab", "Between the title or context and the Project / Model / Next-action chips"), ("Tab · ⇧Tab · ← →", "Next / previous chip"),
                      ("↩ · Space · ↓", "Open the chip's picker or menu"), ("Esc", "Back to the text"), ("Tab · ⇧Tab", "From Next action into \"What do you need to do first?\" and back"), ("⌘↩", "Create")]),
        ("Goal", [("⇧⌘D", "Mark goal done / reopen"), ("⌘D", "Mark the reply's request done"), ("⇧⌘K", "Ask aside"), ("⌥⌘↑ · ⌥⌘↓", "Move goal up / down (sidebar focused)"), ("⌘N", "New goal outside Inbox")]),
        ("Reply box", [("⌘↩", "Send"), ("⌥⇧⌘V", "Paste as text, even for a long paste"), ("⌘R", "Answer the next request, then none, then the first again"), ("Esc", "Back to where you were; the draft stays"), ("⌘J", "Next request, keeping this draft")]),
        ("Inbox", [("⇧⌘I", "One goal at a time: everything it needs from you, next to its page; again to leave it"), ("⌘N · ⌘J", "Next goal; one with something open goes to the end of the queue"), ("⌘B · ⇧⌘J", "Previous goal, including handled ones"), ("⌘N · ⌘B · ⌘J · ⇧⌘J", "On another goal or page: back to the Inbox item that was paused"), ("⌘[ · ⌘←", "Back through visited pages and cards, then leave Inbox"), ("⌘] · ⌘→", "Forward through Inbox history while Inbox is open"), ("⌘D", "Done, with Undo for a few seconds, then the goal's next request; of several reviews, approves the one on the page"), ("⌘1, then ↑ ↓ · ↩", "Choose one of the goal's requests, or of a request's reviews"),
                   ("⇧⌘S", "Snooze its goal"), ("⌥⌘N", "New goal in the agent panel, a side goal of the item's goal"), ("⌥⌘O", "Open the goal you just made from the item"), ("⌃⌘S", "Collapse the card to a bar, or bring it back"), ("Esc", "Leave Inbox mode (not while typing)")]),
        ("Review", ReviewShortcuts.list.filter { $0.0 != "⌥⌘4" }),
        ("Agent", [("⌘.", "Interrupt"), ("⇧⌘M", "Show Goal manager in the panel beside this page (Esc to return)"), ("⇧⌘[ · ⇧⌘]", "Previous / next agent tab"), ("↑ ↓ · ↩", "Choose and submit an agent's question or approval")]),
        ("Window", [("⇧⌘N", "New window (also in the Dock icon's menu)")]),
        ("View", [("⌃⌘S", "Show or hide the sidebar"), ("⌥⌘I", "Show or hide the agent panel"), ("⌘+ · ⌘− · ⌘0", "Zoom the canvas in, out, to fit")]),
        ("Help", [("⇧⌘/", "Search the menus"), ("⌘/", "This list")]),
    ]
    /// `appearance` is the workspace theme's, so the list matches the window (#213).
    func show(appearance: NSAppearance?) {
        let presentation: WindowPresentation = NSApp.isActive ? .userInitiated : .automatic
        if let panel { panel.appearance = appearance; presentation.show(panel); return }
        let panel = AuxiliaryPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 640), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = "Keyboard Shortcuts"; panel.isReleasedWhenClosed = false
        panel.appearance = appearance
        panel.contentView = NSHostingView(rootView: KeyboardShortcutsList { [weak panel] in panel?.close() })
        panel.center(); self.panel = panel
        presentation.show(panel)
    }
}
private struct KeyboardShortcutsList: View {
    let close: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(KeyboardShortcutsPanel.sections, id: \.0) { section in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(section.0).font(.headline)
                            ForEach(section.1, id: \.0) { row in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(row.0).font(.body.monospaced()).frame(width: 170, alignment: .leading)
                                    Text(row.1).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack { Text("Every action is also in the menu bar; ⇧⌘/ searches it.").font(.caption).foregroundStyle(.secondary); Spacer(); Button("Done", action: close).keyboardShortcut(.defaultAction) }.padding(12)
        }
        .background { Button("", action: close).keyboardShortcut(.cancelAction).hidden() }
    }
}
