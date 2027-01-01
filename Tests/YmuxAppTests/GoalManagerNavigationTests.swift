import AppKit
import Combine
import SwiftUI
import XCTest
@testable import YmuxCore
import YmuxCanvas
@testable import YmuxApp

final class GoalManagerNavigationTests: XCTestCase {
    @MainActor func testWorkspaceCommandSelectsManagerPageAndLeavesInboxPanelActionSeparate() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppDelegate()
        let model = try Coordinator(directory: directory)
        app.model = model
        let manager = Session(projectID: directory.path, title: "Manager", workspace: directory.path, manager: true)
        var chat = Session(projectID: directory.path, title: "Chat", workspace: directory.path, manager: false)
        chat.quickChat = true; chat.standalone = true
        model.state.sessions = [manager, chat]
        var goal = Goal(managerID: manager.id, title: "Review")
        goal.humanActions = ["Check the schedule"]
        model.state.goals = [goal]
        model.projection.applyIfStale()

        // Host the real workspace offscreen, without installing a key window.
        let commands = app.commands
        let workspace = WorkspaceWindow(primary: false)
        let terminals = TerminalPool(model: model)
        let host = NSHostingView(rootView: NextWorkspaceView(commands: commands, workspace: workspace, model: model,
            terminals: terminals, inbox: commands.inbox).environment(\.workspaceWindow, workspace)
            .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1900, height: 850), styleMask: .titled, backing: .buffered, defer: false)
        host.sceneBridgingOptions = [.toolbars]
        window.contentView = host
        defer { window.contentView = nil }

        func checkConversationButton(_ label: String) async throws {
            for _ in 0..<100 {
                window.layoutIfNeeded()
                let actions = window.toolbar?.items.filter { ["Clear conversation", "Close conversation"].contains($0.label) } ?? []
                if actions.count == 1, actions[0].label == label {
                    if label == "Close conversation" { XCTAssertTrue(actions[0].isEnabled) }
                    let item = try XCTUnwrap(window.toolbar?.items.first { $0.label == "New conversation" })
                    let view = try XCTUnwrap(item.view)
                    let detail = try XCTUnwrap(WorkspaceKeyboard.descendants(host).compactMap { $0 as? RegionAnchorView }.first { $0.region == .discussion })
                    XCTAssertGreaterThan(detail.bounds.width, 720)
                    XCTAssertLessThan(view.frame.width, 60)
                    XCTAssertEqual(item.toolTip, "New conversation (⌘T)")
                    let button = try XCTUnwrap(view.accessibilityChildren()?.first as AnyObject?)
                    XCTAssertEqual(button.accessibilityRole?(), .button)
                    XCTAssertEqual(button.accessibilityLabel?(), "New conversation")
                    XCTAssertEqual(button.accessibilityHelp?(), item.toolTip)
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Missing toolbar action: \(label)")
        }
        func selection() -> Destination? {
            guard let outline = WorkspaceKeyboard.descendants(host).compactMap({ $0 as? SidebarOutlineView }).first else { return nil }
            if outline.selectedRow >= 0 {
                return (outline.item(atRow: outline.selectedRow) as? SidebarOutlineItem)?.row.destination
            }
            guard let item = outline.item(atRow: 0) as? SidebarOutlineItem, case .navigation(let spec) = item.row else { return nil }
            return spec.selected?.destination
        }
        func settle(_ page: Destination, _ sidebar: Destination?) async {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if commands.destination == page && selection() == sidebar { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(commands.destination, page)
            XCTAssertEqual(selection(), sidebar)
        }

        let oldMenu = NSApp.mainMenu, oldWindows = NSApp.windowsMenu, oldHelp = NSApp.helpMenu
        defer { NSApp.mainMenu = oldMenu; NSApp.windowsMenu = oldWindows; NSApp.helpMenu = oldHelp }
        workspace.window = window
        workspace.commands.keyboard.install(window: window, model: model, terminals: terminals)
        defer { workspace.commands.keyboard.uninstall() }
        app.installMenu { (window, [workspace]) }
        let menus = try XCTUnwrap(NSApp.mainMenu).items.compactMap(\.submenu)
        // Discussions and reviews receive the same Edit menu requests via the app delegate.
        let edit = try XCTUnwrap(menus.first { $0.title == "Edit" })
        var requests: [DiscussionFindOperation] = []
        let observer = NotificationCenter.default.publisher(for: .discussionFind)
            .compactMap { $0.object as? DiscussionFindOperation }.sink { requests.append($0) }
        defer { observer.cancel() }
        for flags: NSEvent.ModifierFlags in [.command, [.command, .shift]] {
            let item = try XCTUnwrap(edit.items.first { $0.keyEquivalent == "g" && $0.keyEquivalentModifierMask == flags })
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: app, from: item))
        }
        XCTAssertEqual(requests, [.next, .previous])
        let menu = try XCTUnwrap(menus.first { $0.title == "Workspace" })
        func openManager() throws {
            let item = try XCTUnwrap(menu.items.first { $0.keyEquivalent == "g" && $0.keyEquivalentModifierMask == [.option, .command] })
            XCTAssertEqual(item.title, "Open Goal manager")
            XCTAssertTrue(app.validateMenuItem(item))
            menu.performActionForItem(at: menu.index(of: item))
        }

        await settle(.overview, .overview)
        commands.send(.openTarget(.init(kind: .page, targetID: NavigationTarget.quickChatPage, title: "Quick chat", subtitle: "")))
        await settle(.quickChat, .quickChat)
        let editor = try XCTUnwrap(WorkspaceKeyboard.descendants(host).compactMap { $0 as? AttachmentTextView }.first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertFalse(editor.performKeyEquivalent(with: try gKey(window, [.option, .command])))
        try openManager()
        await settle(.manager, .manager)
        let panel = try XCTUnwrap(menu.item(withTitle: "Show Goal manager in panel"))
        XCTAssertEqual(panel.action, #selector(AppDelegate.showManager))
        XCTAssertEqual(panel.keyEquivalent, "m")
        XCTAssertEqual(panel.keyEquivalentModifierMask, [.shift, .command])

        commands.send(.inboxToggle)
        await settle(.goal(goal.id), nil)
        let new = try XCTUnwrap(menu.item(withTitle: "New Goal Manager Conversation"))
        XCTAssertTrue(app.validateMenuItem(new))
        XCTAssertEqual(new.title, "New Goal Manager Conversation")
        commands.send(.goalManagerPanel)
        host.layoutSubtreeIfNeeded()
        // Esc closes the panel first. With no panel it would leave Inbox.
        XCTAssertEqual(commands.keyboard.escape?(), true)
        XCTAssertTrue(commands.inbox.active)
        XCTAssertEqual(commands.destination, .goal(goal.id))
        try openManager()
        await settle(.manager, .manager)
        XCTAssertFalse(commands.inbox.active)

        // Create and switch through the menu. Repeated ⌘T reselects the existing blank row.
        var first = ManagerDiscussion(sessionID: manager.id)
        first.entries = [GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "First")]
        model.state.managerDiscussion = first
        XCTAssertEqual(new.keyEquivalent, "t")
        XCTAssertEqual(new.keyEquivalentModifierMask, [.command])
        XCTAssertTrue(app.validateMenuItem(new))
        menu.performActionForItem(at: menu.index(of: new))
        XCTAssertEqual(model.view.goalManagers.count, 2)
        let id = try XCTUnwrap(model.view.goalManagers.last?.id)
        model.projection.applyIfStale()
        let second = Destination.managerConversation(id)
        await settle(second, second)
        XCTAssertNotNil(model.goalManagerClearBlocker(conversationID: id))
        try await checkConversationButton("Close conversation")
        menu.performActionForItem(at: menu.index(of: new))
        XCTAssertEqual(model.view.goalManagers.count, 2)
        commands.send(.openTarget(.init(kind: .page, targetID: NavigationTarget.quickChatPage, title: "Quick chat", subtitle: "")))
        await settle(.quickChat, .quickChat)
        try await checkConversationButton("Clear conversation")
        // The same extra conversation should still show Close once it has messages.
        let index = try XCTUnwrap(model.state.sessions.firstIndex { $0.id == id })
        model.state.sessions[index].threadID = "second"
        model.state.additionalManagerDiscussions?[id]?.entries = [GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "Second")]
        model.projection.applyIfStale()
        try openManager()
        await settle(second, second)
        try await checkConversationButton("Close conversation")
        try await model.closeManagerConversation(id)
        model.projection.applyIfStale()
        await settle(.manager, .manager)
        try await checkConversationButton("Clear conversation")
        let past = try await model.pastSessions(.goalManager)
        XCTAssertEqual(past.map(\.title), ["Second"])
        XCTAssertEqual(model.state.managerDiscussion?.entries.map(\.body), ["First"])
        XCTAssertEqual(model.view.managerLabel(manager.id), "Goal manager")

        // Both composers are reply boxes. Only the one nested in the open manager panel wins over the page.
        commands.send(.openTarget(.init(kind: .page, targetID: NavigationTarget.quickChatPage, title: "Quick chat", subtitle: "")))
        await settle(.quickChat, .quickChat)
        commands.send(.goalManagerPanel)
        commands.keyboard.install(window: window, model: model, terminals: terminals)
        defer { commands.keyboard.uninstall() }
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            let editors = WorkspaceKeyboard.descendants(host).compactMap { $0 as? AttachmentTextView }
                .sorted { $0.convert($0.bounds, to: nil).midX < $1.convert($1.bounds, to: nil).midX }
            if commands.managerPanelShown, editors.count == 2 {
                for (editor, title) in zip(editors, ["New Quick Chat Conversation", "New Goal Manager Conversation"]) {
                    XCTAssertTrue(window.makeFirstResponder(editor))
                    XCTAssertTrue(commands.keyboard.replyBoxFocused)
                    XCTAssertTrue(app.validateMenuItem(new))
                    XCTAssertEqual(new.title, title)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Expected both Quick chat and Goal manager composers")
    }

    @MainActor func testNewConversationShortcutFollowsPageAndHost() throws {
        _ = NSApplication.shared
        let oldMenu = NSApp.mainMenu, oldWindows = NSApp.windowsMenu, oldHelp = NSApp.helpMenu
        defer { NSApp.mainMenu = oldMenu; NSApp.windowsMenu = oldWindows; NSApp.helpMenu = oldHelp }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppDelegate()
        let model = try Coordinator(directory: directory)
        app.model = model
        app.installMenu()
        let menu = try XCTUnwrap(NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "Workspace" })
        let item = try XCTUnwrap(menu.item(withTitle: "New Goal Manager Conversation"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 600), styleMask: .titled, backing: .buffered, defer: false)
        let commands = app.commands
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "t", charactersIgnoringModifiers: "t", isARepeat: false, keyCode: 17))
        var received: [WorkspaceAction] = []
        let observer = commands.actions.sink { received.append($0) }
        defer { observer.cancel() }

        func check(quick: Bool, enabled: Bool = true, host: String? = nil, project: String? = nil, line: UInt = #line) {
            received.removeAll()
            XCTAssertEqual(app.validateMenuItem(item), enabled, line: line)
            XCTAssertEqual(item.title, quick ? "New Quick Chat Conversation" : "New Goal Manager Conversation", line: line)
            _ = NSApp.mainMenu?.performKeyEquivalent(with: key)
            XCTAssertEqual(received.count, enabled ? 1 : 0, line: line)
            guard enabled else { return }
            switch received.first {
            case .newManagerConversation: XCTAssertFalse(quick, line: line)
            case .newQuickChat(let target, let selected):
                XCTAssertTrue(quick, line: line)
                XCTAssertEqual(target, host, line: line)
                XCTAssertEqual(selected, project, line: line)
            default: XCTFail("Unexpected command", line: line)
            }
        }

        commands.destination = .manager
        check(quick: false, enabled: false)
        commands.destination = .quickChat
        check(quick: true, enabled: false)
        let manager = Session(projectID: "meta", title: "Manager", workspace: directory.path, manager: true)
        model.state.sessions = [manager]
        check(quick: true, enabled: false)
        model.projects = [Project(name: "Default", path: directory.path, workspaces: [])]
        model.state.settings.quickChatProjectID = directory.path
        check(quick: true)
        func chat(_ project: String) -> Session {
            var chat = Session(projectID: project, title: "Chat", workspace: directory.path)
            chat.quickChat = true; chat.standalone = true
            return chat
        }
        let local = chat("local"), second = chat("other")
        model.state.sessions = [manager, local, second]
        check(quick: true, project: local.projectID)
        commands.destination = .chat(nil, second.id)
        check(quick: true, project: second.projectID)

        let remote = RemoteHost(config: RemoteHostConfig(name: "Remote", command: "unused"), cacheDirectory: nil,
                                baseSettings: { YmuxCore.Settings() }, connector: { _ in throw YmuxError.message("Offline") })
        let away = chat("remote")
        var snapshot = model.state
        snapshot.sessions = [away]
        remote.view.storage.state = WorkspaceView.State(snapshot)
        model.remoteHosts = { [remote] }
        commands.destination = .chat(remote.config.id, away.id)
        check(quick: true, host: remote.config.id, project: away.projectID)
        commands.destination = .chat("missing", nil)
        check(quick: true, enabled: false)

        for page in [Destination.manager, .managerConversation(manager.id), .overview, .goal("goal"), .newGoal] {
            commands.destination = page
            check(quick: false)
        }
    }

    @MainActor private func gKey(_ window: NSWindow, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        let key = flags.contains(.shift) ? "G" : "g"
        return try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 5))
    }

    @MainActor func testTerminalSearchLeavesOptionCommandGForTheWorkspaceMenu() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: .titled, backing: .buffered, defer: false)
        let terminal = try EmbeddedTerminalView(command: "/bin/cat", cwd: NSTemporaryDirectory())
        defer { window.contentView = nil; terminal.close() }
        let stack = NSStackView(views: [terminal.findBar, terminal])
        stack.orientation = .vertical
        window.contentView = stack
        let close = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13))
        XCTAssertTrue(window.makeFirstResponder(terminal))
        XCTAssertFalse(window.performKeyEquivalent(with: close))
        terminal.showSearch(needle: "match")
        let bar = terminal.findBar
        let field = try XCTUnwrap(WorkspaceKeyboard.descendants(bar).compactMap { $0 as? NSSearchField }.first)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(bar.hasSearchFocus)
        XCTAssertFalse(window.performKeyEquivalent(with: close))
        var previous: [Bool] = []
        bar.onNavigate = { previous.append($0) }
        for view in [terminal as NSView, bar] {
            XCTAssertFalse(view.performKeyEquivalent(with: try gKey(window, [.command, .option])))
            XCTAssertTrue(view.performKeyEquivalent(with: try gKey(window, .command)))
            XCTAssertTrue(view.performKeyEquivalent(with: try gKey(window, [.command, .shift])))
        }
        XCTAssertEqual(previous, [false, true])
    }

    @MainActor func testGoalManagerPanelHidesDuplicateChatUIComposerAndKeepsUtilityBar() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try Coordinator(directory: directory)
        var manager = Session(projectID: directory.path, title: "Goal manager", workspace: directory.path, manager: true)
        manager.modelChoice = ModelChoice(provider: .agy, model: "gemini-4-neon", effort: "high")
        manager.threadID = "agy-manager-thread"
        model.state.sessions = [manager]
        model.projection.applyIfStale()

        let workspace = WorkspaceWindow(primary: false)
        let terminals = TerminalPool(model: model)
        let about = GoalManagerAbout(goalID: "G1", goalTitle: "Review task", hostName: nil, request: "Check it")

        // Side-panel GoalManagerPanel keeps only DiscussionComposer's editor (no stacked Chat UI composer)
        // while keeping the feed's Filter / Context utility bar accessible.
        let panelView = GoalManagerPanel(model: model, terminals: terminals, conversationID: manager.id,
                                         select: { _ in }, about: about, clear: {})
            .modifier(AgentPanelAppearance(model: model, mode: .goalManager, managerID: manager.id, theme: .solarizedDark))
            .environment(\.workspaceWindow, workspace)
            .environment(\.accessibilityEnabled, true)
        let panelHost = NSHostingView(rootView: panelView)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 700),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = panelHost
        defer { window.contentView = nil }
        for _ in 0..<40 {
            panelHost.layoutSubtreeIfNeeded()
            if !WorkspaceKeyboard.descendants(panelHost).compactMap({ $0 as? AttachmentTextView }).isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        var panelIDs = Set<String>()
        var aboutElement: AnyObject?
        var utilityBarElement: AnyObject?
        func visit(_ node: Any) {
            let object = node as AnyObject
            if let id = (object.accessibilityIdentifier?() ?? nil), !id.isEmpty {
                panelIDs.insert(id)
                if id == "goal-manager-about" { aboutElement = object }
                if id == "feed-utility-bar" { utilityBarElement = object }
            }
            for child in (object.accessibilityChildren?() ?? nil) ?? [] { visit(child) }
        }
        visit(panelHost)
        let panelViews = WorkspaceKeyboard.descendants(panelHost)
        let attachmentViews = panelViews.compactMap { $0 as? AttachmentTextView }
        XCTAssertEqual(attachmentViews.count, 1)
        XCTAssertEqual(panelViews.compactMap { $0 as? FeedComposerTextView }.count, 0)
        XCTAssertTrue(panelIDs.contains("feed-utility-bar"), "Expected utility bar, saw: \(panelIDs)")
        XCTAssertTrue(panelIDs.contains("feed-filter-button"), "Expected Filter button in utility bar, saw: \(panelIDs)")
        XCTAssertTrue(panelIDs.contains("goal-manager-about"), "Expected Inbox About chip, saw: \(panelIDs)")

        // GoalManagerPanel must not stack extra padding around DiscussionComposer: the composer box
        // and leading chip must align horizontally with the 14 pt utility/context bar above.
        let editorScroll = try XCTUnwrap(attachmentViews[0].enclosingScrollView)
        let editorRect = editorScroll.convert(editorScroll.bounds, to: panelHost)
        // DiscussionComposer uses 14 pt horizontal padding + 4 pt inner box padding around ComposerEditor.
        XCTAssertEqual(editorRect.minX, 18, accuracy: 1.5, "Composer leading inset should match utility bar (14 + 4)")
        XCTAssertEqual(panelHost.bounds.maxX - editorRect.maxX, 18, accuracy: 1.5, "Composer trailing inset should match utility bar (14 + 4)")
        if let aboutFrame = aboutElement?.accessibilityFrame?(),
           let barChildren = (utilityBarElement?.accessibilityChildren?() ?? nil),
           let firstControlFrame = (barChildren.first as AnyObject?)?.accessibilityFrame?(),
           aboutFrame.width > 0, firstControlFrame.width > 0 {
            XCTAssertEqual(aboutFrame.minX, firstControlFrame.minX, accuracy: 1.5,
                           "About chip leading edge should align with the utility/context bar above")
        }

        // Standalone NextAgentInspector (e.g. beside the Goal manager page) keeps the Chat UI composer.
        let standalone = NextAgentInspector(model: model, terminals: terminals, sessionID: manager.id)
            .environment(\.workspaceWindow, workspace)
        let standaloneHost = NSHostingView(rootView: standalone)
        window.contentView = standaloneHost
        for _ in 0..<40 {
            standaloneHost.layoutSubtreeIfNeeded()
            if !WorkspaceKeyboard.descendants(standaloneHost).compactMap({ $0 as? FeedComposerTextView }).isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let standaloneViews = WorkspaceKeyboard.descendants(standaloneHost)
        XCTAssertEqual(standaloneViews.compactMap { $0 as? FeedComposerTextView }.count, 1)
    }
}
