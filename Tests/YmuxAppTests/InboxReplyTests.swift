import SwiftUI
import XCTest
import YmuxCanvas
import YmuxCore
@testable import YmuxApp

@MainActor final class InboxReplyTests: XCTestCase {
    func testReadBeforeReplyingAndReturnToDraft() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Coordinator(directory: root)
        let manager = Session(projectID: root.path, title: "Manager", workspace: root.path, manager: true)
        model.state.sessions = [manager]
        model.state.goals = ["Schedule", "Launch"].map { title in
            var goal = Goal(managerID: manager.id, title: title)
            goal.humanActions = ["Check \(title)", "Confirm \(title)"]
            return goal
        }
        model.projection.applyIfStale()

        // Exercise the real Inbox and focus regions without bringing a window forward.
        let workspace = WorkspaceWindow(primary: false)
        workspace.activate(model)
        let commands = workspace.commands, keyboard = commands.keyboard, inbox = commands.inbox
        let terminals = TerminalPool(model: model)
        let host = NSHostingView(rootView: NextWorkspaceView(commands: commands, workspace: workspace, model: model,
            terminals: terminals, inbox: inbox).environment(\.workspaceWindow, workspace))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 850),
                              styleMask: .titled, backing: .buffered, defer: false)
        keyboard.install(window: window, model: model, terminals: terminals)
        window.contentView = host
        defer { keyboard.uninstall(); window.contentView = nil }

        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            repeat {
                host.layoutSubtreeIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            } while Date() < deadline
            XCTFail("Inbox did not settle")
        }
        func editor() -> AttachmentTextView? {
            WorkspaceKeyboard.descendants(host).compactMap { $0 as? AttachmentTextView }.first
        }
        func reading() async throws -> AttachmentTextView {
            try await waitFor { commands.goalID == inbox.current?.goalID && editor() != nil && window.firstResponder is ReadOnlyWebView }
            let box = try XCTUnwrap(editor())
            XCTAssertFalse(keyboard.replyBoxFocused)
            XCTAssertLessThan(box.visibleRect.height, 50)
            return box
        }

        try await waitFor { inbox.openCurrent != nil }
        inbox.enter(local: model)
        let first = try XCTUnwrap(inbox.current?.goalID)
        let original = try await reading()
        XCTAssertEqual(model.goalLedgerDraft(first).action, inbox.current?.doneAction)
        keyboard.focus(.reply)
        try await waitFor { window.firstResponder === original && original.visibleRect.height > 50 }
        // Selecting another request in place reuses the existing editor.
        let other = try XCTUnwrap(inbox.rows.first { $0.id != inbox.current?.id }?.item)
        inbox.choose(other)
        try await waitFor { original.visibleRect.height < 50 }
        let selected = try await reading()
        XCTAssertTrue(selected === original)
        keyboard.focus(.reply)
        try await waitFor { window.firstResponder === selected && selected.visibleRect.height > 50 }
        let draft = "Keep this\nuntil Friday."
        original.insertText(draft, replacementRange: original.selectedRange())
        XCTAssertEqual(model.goalLedgerDraft(first), GoalLedgerDraft(text: draft, action: other.doneAction))
        inbox.next()
        XCTAssertNotEqual(inbox.current?.goalID, first)
        let next = try await reading()
        XCTAssertEqual(next.string, "")
        inbox.previous()
        XCTAssertEqual(inbox.current?.goalID, first)
        let restored = try await reading()
        XCTAssertEqual(restored.string, draft)
        XCTAssertTrue(window.makeFirstResponder(restored))
        try await waitFor { restored.visibleRect.height > 50 }
        XCTAssertEqual(restored.string, draft)

        // The regular goal page still keeps a draft expanded without focus.
        keyboard.focus(.discussion)
        try await waitFor { restored.visibleRect.height < 50 }
        inbox.exit()
        try await waitFor { restored.visibleRect.height > 50 }
        XCTAssertFalse(keyboard.replyBoxFocused)
    }
}
