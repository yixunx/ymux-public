import AppKit
import Combine
import SwiftUI
import XCTest
import YmuxCore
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
        let host = NSHostingView(rootView: NextWorkspaceView(commands: commands, workspace: workspace, model: model,
            terminals: TerminalPool(model: model), inbox: commands.inbox).environment(\.workspaceWindow, workspace))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 850), styleMask: .titled, backing: .buffered, defer: false)
        host.sceneBridgingOptions = [.toolbars]
        window.contentView = host
        defer { window.contentView = nil }

        func checkConversationButton(_ label: String) async throws {
            for _ in 0..<100 {
                window.layoutIfNeeded()
                let actions = window.toolbar?.items.filter { ["Clear conversation", "Close conversation"].contains($0.label) } ?? []
                if actions.count == 1, actions[0].label == label {
                    if label == "Close conversation" { XCTAssertTrue(actions[0].isEnabled) }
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
        app.installMenu()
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
        let new = try XCTUnwrap(menu.item(withTitle: "New Goal Manager Conversation"))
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
}
