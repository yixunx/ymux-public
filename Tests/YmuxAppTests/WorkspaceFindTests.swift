import AppKit
import Combine
import SwiftUI
import XCTest
import YmuxCanvas
@testable import YmuxApp
@testable import YmuxCore

@MainActor final class WorkspaceFindTests: XCTestCase {
    // Exercise real AppKit responders without ever ordering a window on screen.
    private final class Window: NSWindow {
        var key = false
        override var isKeyWindow: Bool { key }
    }

    func testPanelClickMenuRoutingAndKeyWindow() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try Coordinator(directory: dir)
        let keyboard = WorkspaceKeyboard()
        let window = Window(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 600), styleMask: .titled, backing: .buffered, defer: false)
        let other = NSWindow(contentRect: window.frame, styleMask: .titled, backing: .buffered, defer: false)
        keyboard.install(window: window, model: model, terminals: TerminalPool(model: model))
        defer { keyboard.uninstall(); window.contentView = nil }
        func anchor(_ region: FocusRegion, _ x: CGFloat, _ y: CGFloat = 0, _ height: CGFloat = 600) -> RegionAnchorView {
            let view = RegionAnchorView(frame: NSRect(x: x, y: y, width: 400, height: height))
            view.region = region
            window.contentView?.addSubview(view)
            keyboard.register(view)
            return view
        }
        let sidebar = anchor(.sidebar, 0)
        let page = anchor(.discussion, 400)
        let agent = anchor(.agent, 800)
        let reply = anchor(.reply, 400, 0, 100)
        let managerReply = anchor(.reply, 800, 0, 100)
        let web = ReadOnlyWebView(frame: NSRect(x: 400, y: 100, width: 400, height: 500))
        window.contentView?.addSubview(web)

        var pageRequests: [DiscussionFindOperation] = []
        var feedRequests = 0
        let pageObserver = NotificationCenter.default.publisher(for: .discussionFind)
            .compactMap { $0.object as? DiscussionFindOperation }.sink { pageRequests.append($0) }
        let agentObserver = NotificationCenter.default.publisher(for: .agentFind)
            .sink { if $0.object as? WorkspaceKeyboard === keyboard { feedRequests += 1 } }
        defer { pageObserver.cancel(); agentObserver.cancel() }
        func find() {
            for op: DiscussionFindOperation in [.open, .next, .previous] { keyboard.routeFind(op, in: window) }
        }
        window.key = true
        for target in [sidebar, page, reply, web] {
            XCTAssertTrue(window.makeFirstResponder(target))
            pageRequests = []
            find()
            XCTAssertEqual(pageRequests, [.open, .next, .previous])
            XCTAssertEqual(feedRequests, 0)
        }
        pageRequests = []
        // A click on the non-text header or empty timeline doesn't take focus on its own.
        for y: CGFloat in [580, 250] {
            XCTAssertTrue(window.makeFirstResponder(web))
            keyboard.focusClickedPane(at: NSPoint(x: 950, y: y))
            XCTAssertTrue(window.firstResponder === agent)
            XCTAssertEqual(keyboard.state.region, .agent)
            find()
        }
        XCTAssertTrue(window.makeFirstResponder(managerReply))
        keyboard.focusClickedPane(at: NSPoint(x: 950, y: 30))
        XCTAssertTrue(window.firstResponder === managerReply)
        find()
        keyboard.refreshRegion()
        XCTAssertEqual(keyboard.state.focus?.pane, .agent)
        XCTAssertEqual(keyboard.state.region, .reply)
        XCTAssertEqual(feedRequests, 3)
        XCTAssertTrue(pageRequests.isEmpty)
        window.key = false
        keyboard.refreshRegion()
        XCTAssertNil(keyboard.state.focus)
        keyboard.routeFind(.open, in: other)
        keyboard.routeFind(.open, in: nil)
        XCTAssertEqual(feedRequests, 3)
        keyboard.focusClickedPane(at: NSPoint(x: 500, y: 400))
        XCTAssertFalse(keyboard.agentPanelFocused)
        keyboard.routeFind(.open, in: other)
        XCTAssertTrue(pageRequests.isEmpty)

        window.key = true
        let terminal = try EmbeddedTerminalView(command: "/bin/cat", cwd: dir.path)
        defer { terminal.close() }
        terminal.frame = NSRect(x: 800, y: 100, width: 400, height: 450)
        window.contentView?.addSubview(terminal)
        keyboard.focus(.agent)
        XCTAssertTrue(window.firstResponder === terminal)
        find()
        XCTAssertEqual(feedRequests, 3)
        XCTAssertTrue(pageRequests.isEmpty)
    }

    func testChatAndManagerFindAreScopedAndIdempotent() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try Coordinator(directory: dir)
        var manager = Session(projectID: dir.path, title: "Goal manager", workspace: dir.path, manager: true)
        manager.modelChoice = ModelChoice(provider: .agy, model: "gemini-4-neon", effort: "high")
        manager.threadID = "offline"
        model.state.sessions = [manager]
        model.projection.applyIfStale()
        let terminals = TerminalPool(model: model)
        let feed = WorkspaceWindow(primary: true), panel = WorkspaceWindow(primary: false)
        let app = AppDelegate()
        func mount<V: View>(_ workspace: WorkspaceWindow, _ content: V) -> Window {
            let keyboard = workspace.commands.keyboard
            let window = Window(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            let panes = HStack(spacing: 0) {
                DiscussionFindPane(identity: "page", entries: [], focus: .constant(nil)) { _, _ in Color.clear }
                    .frame(width: 450).keyboardRegion(.discussion, prefersContent: false)
                content.keyboardRegion(.agent)
            }
            workspace.window = window
            window.contentView = NSHostingView(rootView: panes
                .environment(\.workspaceWindow, workspace).environment(\.workspaceKeyboard, keyboard))
            keyboard.install(window: window, model: model, terminals: terminals)
            return window
        }
        let chat = mount(feed, AgentSessionFeedView(model: model, session: manager))
        let goalManager = mount(panel, GoalManagerPanel(model: model, terminals: terminals, conversationID: manager.id,
                                                       select: { _ in }, about: nil, clear: {}))
        defer {
            feed.commands.keyboard.uninstall(); panel.commands.keyboard.uninstall()
            chat.contentView = nil; goalManager.contentView = nil
        }
        let key = "\(ObjectIdentifier(model)):\(manager.id)"
        for (workspace, window) in [(feed, chat), (panel, goalManager)] {
            let keyboard = workspace.commands.keyboard
            window.key = true
            workspace.activate(model, adopting: true)
            app.menuWindowContext = { (window, [feed, panel]) }
            for _ in 0..<40 {
                window.layoutIfNeeded()
                if keyboard.anchorRect(.agent) != nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            keyboard.focus(.discussion)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
            // Give the whole window first refusal, as AppKit does before the Edit menu.
            // The old hidden SwiftUI shortcut consumed this even with the page focused.
            if !window.performKeyEquivalent(with: event) { app.findInTerminal(nil) }
            for _ in 0..<40 {
                window.layoutIfNeeded()
                if (window.firstResponder as? NSTextView)?.isFieldEditor == true { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue((window.firstResponder as? NSTextView)?.isFieldEditor == true)
            XCTAssertFalse(keyboard.agentPanelFocused)
            XCTAssertFalse(workspace.feedStore.state(for: key).showFind)
            keyboard.focus(.agent)
            XCTAssertTrue(keyboard.agentPanelFocused)
            if workspace === feed {
                XCTAssertTrue(window.firstResponder is FeedComposerTextView)
            } else {
                XCTAssertTrue(window.firstResponder is AttachmentTextView)
                XCTAssertTrue(keyboard.replyBoxFocused)
            }
            app.findInTerminal(nil)
            XCTAssertTrue(workspace.feedStore.state(for: key).showFind)
            if workspace === feed { XCTAssertFalse(panel.feedStore.state(for: key).showFind) }
            workspace.feedStore.update(key) { $0.findQuery = "existing" }
            for _ in 0..<40 {
                window.layoutIfNeeded()
                if (window.firstResponder as? NSTextView)?.isFieldEditor == true { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue((window.firstResponder as? NSTextView)?.isFieldEditor == true)
            XCTAssertTrue(keyboard.agentPanelFocused)
            keyboard.routeFind(.open, in: window)
            XCTAssertTrue(workspace.feedStore.state(for: key).showFind)
            XCTAssertEqual(workspace.feedStore.state(for: key).findQuery, "existing")
            workspace.deactivate(model)
            window.key = false
        }
    }
}
