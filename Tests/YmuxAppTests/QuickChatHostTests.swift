import AppKit
import SwiftUI
import XCTest
@testable import YmuxCore
import YmuxProtocol
@testable import YmuxApp

@MainActor final class QuickChatHostTests: XCTestCase {
    func testHostPickerRoutesRemoteConversationsWithoutAddingSidebarRows() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func fixture(_ name: String) throws -> Coordinator {
            let directory = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let model = try Coordinator(directory: directory)
            model.state.sessions = (0..<2).map { _ in
                var chat = Session(projectID: directory.path, title: "Quick chat", workspace: directory.path)
                chat.quickChat = true; chat.standalone = true; chat.headless = true
                chat.activity = "Idle"; chat.threadID = UUID().uuidString
                return chat
            }
            model.projection.applyIfStale()
            return model
        }
        let local = try fixture("Mac"), server = try fixture("Devbox")
        let chats = server.state.sessions
        let first = chats[0].id, second = chats[1].id
        server.state.sessions = []
        let remotes = RemoteHosts.shared
        remotes.start(local: local)
        defer { remotes.apply([]) }

        let app = AppDelegate()
        app.model = local
        let workspace = WorkspaceWindow(primary: false)
        let commands = workspace.commands
        let host = NSHostingView(rootView: NextWorkspaceView(commands: commands, workspace: workspace, model: local,
            terminals: TerminalPool(model: local), inbox: commands.inbox).environment(\.workspaceWindow, workspace)
            .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1650, height: 800), styleMask: .titled, backing: .buffered, defer: false)
        workspace.window = window
        window.contentView = host
        defer { window.contentView = nil }
        let oldMenu = NSApp.mainMenu, oldWindows = NSApp.windowsMenu, oldHelp = NSApp.helpMenu
        app.installMenu { (window, [workspace]) }
        defer { NSApp.mainMenu = oldMenu; NSApp.windowsMenu = oldWindows; NSApp.helpMenu = oldHelp }

        func waitFor(_ condition: () -> Bool, line: UInt = #line) async throws {
            for _ in 0..<100 {
                window.layoutIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Workspace did not settle", line: line)
        }
        func hasPicker(_ node: AnyObject, _ label: String = "On This Mac") -> Bool {
            if node.accessibilityRole?() == .menuButton, node.accessibilityLabel?() == label { return true }
            return (node.accessibilityChildren?() ?? []).contains { hasPicker($0 as AnyObject, label) }
        }
        func checkSidebar(_ page: Destination, line: UInt = #line) throws {
            let outline = try XCTUnwrap(WorkspaceKeyboard.descendants(host).compactMap { $0 as? SidebarOutlineView }.first)
            let items = (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? SidebarOutlineItem }
            XCTAssertEqual(items.filter { $0.row.destination?.isQuickChat == true }.map(\.id),
                           ["nav:quickChat", "nav:quickChat:" + local.state.sessions[1].id], line: line)
            XCTAssertEqual(items.first { outline.row(forItem: $0) == outline.selectedRow }?.id, "nav:quickChat", line: line)
            XCTAssertEqual(commands.destination, page, line: line)
        }
        try await waitFor { commands.destination == .overview }
        commands.send(.switchQuickChat(host: nil, id: nil))
        try await waitFor { commands.destination == .quickChat }
        XCTAssertFalse(hasPicker(host))
        try checkSidebar(.quickChat)

        let service = HostService(model: server, hostName: "Devbox", ymuxVersion: "test")
        defer { withExtendedLifetime(service) {} }
        let pipe = MemoryPipe()
        service.serve(pipe.host, caller: .human(via: "test"))
        let config = RemoteHostConfig(name: "Remote Devbox", command: "fixture")
        let remote = remotes.attach(config) { _ in RemoteLink(connection: pipe.client, stop: { pipe.client.close() }) }
        func choices() -> [QuickChatHostChoice] { QuickChatHostChoice.choices(remotes.hosts) }
        // No advertised capability or cache yet. A supported host is reachable
        // even before it creates its first conversation.
        XCTAssertEqual(choices().map(\.id), [.quickChat])
        try await waitFor { remote.isConnected && hasPicker(host) }
        XCTAssertEqual(choices().map(\.id), [.quickChat, .chat(config.id, nil)])
        try checkSidebar(.quickChat)
        server.state.sessions = chats
        try await waitFor { choices().count == 3 }
        XCTAssertEqual(choices().map(\.id), [.quickChat, .chat(config.id, first), .chat(config.id, second)])
        for choice in choices().dropFirst() {
            commands.send(.switchQuickChat(host: choice.id.chatHost, id: choice.id.chatID))
            try await waitFor { commands.destination == choice.id && remote.ui.selectedID == choice.id.chatID && hasPicker(host, "On Remote Devbox") }
            try checkSidebar(choice.id)
        }
        server.state.sessions[0].activeTurn = "running"
        try await waitFor { choices().contains { $0.title.hasSuffix("Working") } }
        try checkSidebar(.chat(config.id, second))
        server.state.sessions[0].activeTurn = nil
        server.attention = [Attention(id: "q", wireID: 1, method: "item/tool/requestUserInput", params: [:], sessionID: first, generation: 1)]
        try await waitFor { choices().contains { $0.title.hasSuffix("Needs you") } }
        try checkSidebar(.chat(config.id, second))
        server.attention = []
        var discussion = ManagerDiscussion(sessionID: first)
        discussion.unseenAt = Date()
        server.state.quickChatDiscussion = discussion
        try await waitFor { choices().contains { $0.title.hasSuffix("Unread") } }
        try checkSidebar(.chat(config.id, second))

        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13))
        XCTAssertEqual(NSApp.mainMenu?.performKeyEquivalent(with: key), true)
        try await waitFor { remote.view.quickChats.count == 1 && commands.destination == .chat(config.id, first) }
        try checkSidebar(.chat(config.id, first))
        remote.stop()
        XCTAssertEqual(choices().last?.symbol, "icloud.slash")
        XCTAssertTrue(choices().last?.title.contains("(offline)") == true)
        commands.send(.switchQuickChat(host: nil, id: nil))
        try await waitFor { commands.destination == .quickChat }
        try checkSidebar(.quickChat)
        commands.send(.switchQuickChat(host: config.id, id: first))
        try await waitFor { commands.destination == .chat(config.id, first) }
        remotes.apply([])
        try await waitFor { commands.destination == .quickChat && !hasPicker(host) }
    }
}
