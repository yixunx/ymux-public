import AppKit
import Combine
import WebKit
import XCTest
import YmuxCanvas
import YmuxCore
import YmuxMac
@testable import YmuxApp

@MainActor final class CloseManagerShortcutTests: XCTestCase {
    private final class Window: NSWindow {
        var closes = 0
        override func close() { closes += 1; super.close() }
        var testSheet: NSWindow?
        override var attachedSheet: NSWindow? { testSheet }
    }

    @MainActor private struct Menu {
        let model: Coordinator
        let spaces: [WorkspaceWindow]
        let select: (NSWindow?) -> Void
        let conversation, close: NSMenuItem

        func checkOwner(manager: Bool, line: UInt = #line) {
            let keys = NSApp.mainMenu!.items.compactMap(\.submenu).flatMap(\.items).filter {
                $0.keyEquivalent == "w" && $0.keyEquivalentModifierMask == .command
            }
            XCTAssertEqual(keys, [manager ? conversation : close], line: line)
            XCTAssertEqual(conversation.isEnabled, manager, line: line)
            XCTAssertFalse(conversation.isHidden, line: line)
        }
    }

    private func withMenu(_ test: (Menu) async throws -> Void) async throws {
        _ = NSApplication.shared
        let oldMenu = NSApp.mainMenu, oldWindows = NSApp.windowsMenu, oldHelp = NSApp.helpMenu
        defer { NSApp.mainMenu = oldMenu; NSApp.windowsMenu = oldWindows; NSApp.helpMenu = oldHelp }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppDelegate()
        let model = try Coordinator(directory: directory)
        app.model = model
        model.state.sessions = ["First", "Second", "Third"].map {
            Session(projectID: directory.path, title: $0, workspace: directory.path, manager: true)
        }
        model.projection.applyIfStale()
        let workspaces = [WorkspaceWindow(primary: true), WorkspaceWindow(primary: false)]
        let windows = workspaces.map { workspace in
            let window = Window(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            workspace.window = window
            workspace.commands.destination = .manager
            return window
        }
        defer { windows.forEach { $0.contentView = nil } }
        // An offscreen test has no system key window. Supply it both to the menu
        // and as the target AppKit would resolve for the native performClose:.
        var key: NSWindow?
        app.installMenu { (key, workspaces) }
        let workspace = try XCTUnwrap(NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "Workspace" })
        let conversation = try XCTUnwrap(workspace.item(withTitle: "Close Goal Manager Conversation"))
        XCTAssertEqual(workspace.index(of: conversation), workspace.indexOfItem(withTitle: "New Goal Manager Conversation") + 1)
        let close = try XCTUnwrap(NSApp.windowsMenu?.item(withTitle: "Close"))
        XCTAssertNil(close.target)
        XCTAssertEqual(close.action, #selector(NSWindow.performClose(_:)))
        defer { withExtendedLifetime(app) {} }
        try await test(Menu(model: model, spaces: workspaces, select: { key = $0; close.target = $0 },
                            conversation: conversation, close: close))
    }

    private func pressW(_ window: NSWindow, closesWindow: Bool, line: UInt = #line) throws {
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13))
        let before = (window as? Window)?.closes ?? 0
        var closed = false
        let observer = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: window).sink { _ in closed = true }
        defer { observer.cancel() }
        XCTAssertFalse(window.performKeyEquivalent(with: key), "\(String(describing: window.firstResponder)) claimed ⌘W", line: line)
        XCTAssertEqual(NSApp.mainMenu?.performKeyEquivalent(with: key), true, line: line)
        if let window = window as? Window { XCTAssertEqual(window.closes, before + (closesWindow ? 1 : 0), line: line) }
        else { XCTAssertEqual(closed, closesWindow, line: line) }
    }

    func testCommandWClosesSelectedQuickChatOnlyWhenAnotherRemains() async throws {
        try await withMenu { menu in
            let window = try XCTUnwrap(menu.spaces[0].window)
            let c = menu.model
            for index in 0...1 {
                var chat = Session(projectID: "test", title: "Quick chat", workspace: "/tmp")
                chat.standalone = true; chat.quickChat = true; chat.activity = "Idle"; chat.threadID = "chat-\(index)"
                c.state.sessions.append(chat)
            }
            let chats = c.view.quickChats
            menu.spaces[0].commands.destination = .chat(nil, chats[1].id)
            menu.select(window)
            try self.pressW(window, closesWindow: false)
            for _ in 0..<100 where c.view.quickChats.count > 1 { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertEqual(c.view.quickChats.map(\.id), [chats[0].id])
            XCTAssertEqual(c.view.goalManagers.count, 3)
            menu.spaces[0].commands.destination = .quickChat
            try self.pressW(window, closesWindow: true)
        }
    }

    func testCommandWClosesConversationInKeyWindowThenWindow() async throws {
        try await withMenu { menu in
            let model = menu.model, spaces = menu.spaces
            let (first, second) = (spaces[0], spaces[1])
            let ids = model.view.goalManagers.map(\.id)
            second.commands.destination = .managerConversation(ids[1])
            for (space, view, id) in [(second, AttachmentTextView(frame: .zero) as NSView, ids[1]), (first, ReadOnlyWebView(frame: .zero, configuration: WKWebViewConfiguration()), ids[0])] {
                let window = try XCTUnwrap(space.window)
                window.contentView = view
                XCTAssertTrue(window.makeFirstResponder(view))
                menu.select(window)
                try self.pressW(window, closesWindow: false)
                menu.checkOwner(manager: true)
                for _ in 0..<100 where model.view.goalManager(id) != nil { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertNil(model.view.goalManager(id))
                XCTAssertNil(model.ui.errorMessage)
            }
            XCTAssertEqual(model.view.goalManagers.map(\.id), [ids[2]])
            try self.pressW(try XCTUnwrap(first.window), closesWindow: true)
            menu.checkOwner(manager: false)
            XCTAssertEqual(model.view.goalManagers.map(\.id), [ids[2]])
        }
    }

    func testWindowMenuAndDirectCommandWOutsideManagerPage() async throws {
        try await withMenu { menu in
            let spaces = menu.spaces, close = menu.close
            let window = try XCTUnwrap(spaces[0].window as? Window)
            menu.select(window)
            close.menu?.delegate?.menuNeedsUpdate?(try XCTUnwrap(close.menu))
            menu.checkOwner(manager: true)
            for page in [Destination.overview, .quickChat, .goal("id"), .newGoal, .review(goal: "id", guide: "guide")] {
                spaces[0].commands.destination = page
                try self.pressW(window, closesWindow: true)
                menu.checkOwner(manager: false)
                spaces[0].commands.destination = .manager
                menu.conversation.menu?.update()
                menu.checkOwner(manager: true)
            }
            window.testSheet = NSPanel()
            // Native performClose: respects the attached sheet and keeps the parent.
            try self.pressW(window, closesWindow: false)
            menu.checkOwner(manager: false)
            window.testSheet = nil
            let settings = AuxiliaryWindow(), shortcuts = AuxiliaryPanel()
            settings.styleMask = [.titled, .closable]
            shortcuts.styleMask = [.titled, .closable]
            let switcher = QuickSwitcherPanel(contentRect: window.frame, styleMask: .borderless, backing: .buffered, defer: false)
            for auxiliary in [settings, shortcuts, switcher] as [NSWindow] {
                auxiliary.isReleasedWhenClosed = false
                menu.select(window)
                menu.conversation.menu?.update()
                menu.checkOwner(manager: true)
                menu.select(auxiliary)
                try self.pressW(auxiliary, closesWindow: true)
                menu.checkOwner(manager: false)
            }
            menu.select(window)
            menu.conversation.menu?.update()
            menu.checkOwner(manager: true)
            menu.select(nil)
            close.menu?.delegate?.menuNeedsUpdate?(try XCTUnwrap(close.menu))
            menu.checkOwner(manager: false)
            await Task.yield()
            XCTAssertEqual(menu.model.view.goalManagers.count, 3)
        }
    }
}
