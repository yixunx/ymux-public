import AppKit
import SwiftUI
import WebKit
import XCTest
import YmuxCanvas
import YmuxCore
import YmuxMac
@testable import YmuxApp

@MainActor final class SidebarShortcutTests: XCTestCase {
    private func key(_ code: CGKeyCode, _ extra: CGEventFlags = []) throws -> NSEvent {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
        event.flags = [.maskCommand, extra]
        return try XCTUnwrap(NSEvent(cgEvent: event))
    }

    private func press(_ code: CGKeyCode, _ extra: CGEventFlags = [], handled: Bool = true,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let event = try key(code, extra)
        XCTAssertEqual(NSApp.mainMenu?.performKeyEquivalent(with: event), handled, "\(event)", file: file, line: line)
    }

    private let j: CGKeyCode = 38, k: CGKeyCode = 40

    func testVisibleOrderScrollingAndFirstResponders() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try Coordinator(directory: dir)
        let manager = Session(projectID: "meta", title: "Goal manager", workspace: dir.path, manager: true)
        var a = Goal(managerID: manager.id, title: "A")
        let review = ReviewGuide(goalID: a.id, worktree: dir.path)
        a.reviewGuides = [review]
        var child = Goal(managerID: manager.id, title: "Child")
        child.parentGoalID = a.id
        let b = Goal(managerID: manager.id, title: "B")
        let hidden = Goal(managerID: manager.id, title: "Hidden")
        model.state.sessions = [manager]
        model.state.goals = [a, child, hidden, b]
        model.state.goalGroups = [GoalGroup(name: "One", goals: [a.id]), GoalGroup(name: "Empty"),
                                  GoalGroup(id: "closed", name: "Closed", goals: [hidden.id]), GoalGroup(name: "Two", goals: [b.id])]
        model.projection.applyIfStale()
        let app = AppDelegate()
        app.model = model
        let oldMenu = NSApp.mainMenu, oldWindows = NSApp.windowsMenu, oldHelp = NSApp.helpMenu
        defer { NSApp.mainMenu = oldMenu; NSApp.windowsMenu = oldWindows; NSApp.helpMenu = oldHelp }
        app.installMenu()

        let controller = SidebarOutlineController()
        let window = MouseGestureWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 480), styleMask: .titled, backing: .buffered, defer: false)
        app.commands.keyboard.install(window: window, model: model, terminals: TerminalPool(model: model))
        defer { app.commands.keyboard.uninstall() }
        let terminal = try EmbeddedTerminalView(command: "/bin/cat", cwd: dir.path)
        defer { window.contentView = nil; terminal.close() }
        let editor = AttachmentTextView(frame: .zero)
        let discussion = ReadOnlyWebView(frame: .zero)
        let reviewView = ReviewWKWebView(frame: .zero)
        let stack = NSStackView(views: [controller.scroll, editor, discussion, reviewView, terminal.findBar, terminal])
        stack.orientation = .vertical
        controller.scroll.heightAnchor.constraint(equalToConstant: 140).isActive = true
        controller.scroll.widthAnchor.constraint(equalToConstant: 320).isActive = true
        window.contentView = stack
        var selection: Destination?
        func update() {
            controller.configure(SidebarOutline(model: model, remotes: [], destination: Binding(get: { selection }, set: { selection = $0 }),
                selected: selection, grouping: "status", sections: .init(collapsed: ["group:closed"], snoozed: false, done: false,
                    background: false, closedRuns: false, doneLimit: 25, closedLimit: 25),
                memory: app.commands.sidebarMemory, theme: .classic, inbox: app.commands.inbox, enterInbox: {},
                drag: GoalSidebarDrag(), reviewDrag: ReviewDrag(), setOpen: { _, _ in }, showMore: { _ in }))
            window.layoutIfNeeded()
        }
        update()
        let path: [Destination] = [.overview, .newGoal, .scheduledGoals, .manager, .quickChat, .goal(a.id),
                                   .review(goal: a.id, guide: review.id), .goal(b.id)]
        let outline = controller.outline
        XCTAssertTrue(window.makeFirstResponder(outline))
        for page in path + [.goal(b.id)] {
            try press(j); update()
            XCTAssertEqual(selection, page)
        }
        XCTAssertTrue(outline.visibleRect.intersects(outline.rect(ofRow: outline.selectedRow)))
        XCTAssertGreaterThan(outline.visibleRect.minY, 0)
        for page in path.dropLast().reversed() + [.overview] {
            try press(k); update()
            XCTAssertEqual(selection, page)
        }
        XCTAssertTrue(outline.visibleRect.intersects(outline.rect(ofRow: 0)))
        selection = .goal(child.id); update()
        try press(k); update()
        XCTAssertEqual(selection, .goal(b.id))
        selection = .goal(hidden.id); update()
        try press(j); update()
        XCTAssertEqual(selection, .overview)
        // Two repeats before the outline gets its next SwiftUI update.
        try press(j); try press(j); update()
        XCTAssertEqual(selection, .scheduledGoals)
        app.commands.sidebarMemory.expanded = [a.id]
        selection = .goal(a.id); update()
        try press(j); update()
        XCTAssertEqual(selection, .goal(child.id))

        // Offer the keys to each control first, then dispatch through the installed menu.
        terminal.showSearch(needle: "match")
        let field = try XCTUnwrap(WorkspaceKeyboard.descendants(terminal.findBar).compactMap { $0 as? NSSearchField }.first)
        for view: NSView in [editor, discussion, reviewView, terminal, field] {
            XCTAssertTrue(window.makeFirstResponder(view))
            let responder = window.firstResponder
            if view === field { XCTAssertTrue(terminal.findBar.hasSearchFocus) }
            else { XCTAssertTrue(responder === view) }
            for (code, flags) in [(j, CGEventFlags()), (k, CGEventFlags()), (j, .maskShift), (k, .maskShift), (k, .maskAlternate)] {
                let event = try key(code, flags)
                XCTAssertFalse(window.performKeyEquivalent(with: event), "\(view) claimed \(event)")
            }
            try press(k); update()
            XCTAssertEqual(selection, .goal(a.id))
            try press(j); update()
            XCTAssertEqual(selection, .goal(child.id))
            XCTAssertTrue(window.firstResponder === responder)
        }
    }

    func testWorkspaceMenuNeedsYouAskAsideAndInbox() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try Coordinator(directory: dir)
        let manager = Session(projectID: "meta", title: "Goal manager", workspace: dir.path, manager: true)
        var a = Goal(managerID: manager.id, title: "A"), b = Goal(managerID: manager.id, title: "B")
        a.humanActions = ["Read A"]; b.humanActions = ["Read B"]
        var side = Session(projectID: "meta", title: "Aside", workspace: dir.path)
        side.standalone = true; side.sideChatGoalID = a.id
        model.state.sessions = [manager, side]
        model.state.goals = [a, b]
        model.state.goalGroups = [GoalGroup(name: "One", goals: [a.id]), GoalGroup(name: "Two", goals: [b.id])]
        model.projection.applyIfStale()
        let app = AppDelegate()
        app.model = model
        let commands = app.commands, workspace = WorkspaceWindow(primary: false)
        let host = NSHostingView(rootView: NextWorkspaceView(commands: commands, workspace: workspace, model: model,
            terminals: TerminalPool(model: model), inbox: commands.inbox).environment(\.workspaceWindow, workspace))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 850), styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func settle(_ page: Destination, file: StaticString = #filePath, line: UInt = #line) async throws {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if commands.destination == page { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(commands.destination, page, file: file, line: line)
        }
        let oldMenu = NSApp.mainMenu, oldWindows = NSApp.windowsMenu, oldHelp = NSApp.helpMenu
        defer { NSApp.mainMenu = oldMenu; NSApp.windowsMenu = oldWindows; NSApp.helpMenu = oldHelp }
        app.installMenu()
        let items = try XCTUnwrap(NSApp.mainMenu).items.compactMap(\.submenu).flatMap(\.items)
        for (title, letter, mask) in [("Next Sidebar Item", "j", NSEvent.ModifierFlags.command), ("Previous Sidebar Item", "k", .command),
                                     ("Next Thing That Needs You", "j", [.command, .shift]), ("Previous Thing That Needs You", "k", [.command, .shift]),
                                     ("Ask Aside", "k", [.command, .option])] {
            XCTAssertEqual(items.filter { $0.keyEquivalent == letter && $0.keyEquivalentModifierMask == mask }.map(\.title), [title])
        }
        try await settle(.overview)
        // NavigationSplitView keeps the outline mounted in detail-only mode.
        if commands.sidebarShown { commands.send(.toggleSidebar) }
        for _ in 0..<100 where commands.sidebarShown { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(commands.sidebarShown)
        try press(j); try await settle(.newGoal)
        XCTAssertFalse(commands.sidebarShown)
        commands.send(.toggleSidebar)
        try press(33); try await settle(.overview) // ⌘[
        try press(30); try await settle(.newGoal) // ⌘]
        try press(j, .maskShift); try await settle(.goal(a.id))
        try press(j, .maskShift); try await settle(.goal(b.id))
        try press(k, .maskShift); try await settle(.goal(a.id))
        XCTAssertNotEqual(model.ui.selectedID, side.id)
        try press(k, .maskAlternate)
        for _ in 0..<100 where model.ui.selectedID != side.id { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.ui.selectedID, side.id)

        commands.send(.inboxToggle)
        // No key window in this test, so mirror the mode change normally sent by activeWorkspace.
        app.updateInboxMenu?(true)
        try await settle(.goal(a.id))
        XCTAssertTrue(commands.inbox.active)
        for item in items where ["Next Sidebar Item", "Previous Sidebar Item"].contains(item.title) {
            XCTAssertFalse(app.validateMenuItem(item))
        }
        try press(j, handled: false); try press(k, handled: false)
        XCTAssertFalse(commands.inbox.isPaused)
        XCTAssertEqual(commands.inbox.current?.goalID, a.id)
        try press(j, .maskShift); try await settle(.goal(b.id))
        try press(k, .maskShift); try await settle(.goal(a.id))
        try press(45); try await settle(.goal(b.id)) // ⌘N
        try press(11); try await settle(.goal(a.id)) // ⌘B
        XCTAssertTrue(commands.inbox.active)
        XCTAssertFalse(commands.inbox.isPaused)
    }
}
