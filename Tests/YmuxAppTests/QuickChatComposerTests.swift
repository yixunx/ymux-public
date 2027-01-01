import AppKit
import SwiftUI
import XCTest
@testable import YmuxCore
@testable import YmuxApp

@MainActor final class QuickChatComposerTests: XCTestCase {
    func testUnavailableConversationExplainsWhy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Coordinator(directory: root)
        XCTAssertTrue(model.quickChatSendBlocker(conversationID: nil)?.contains("project") == true)
        XCTAssertTrue(model.quickChatSendBlocker(conversationID: "missing")?.contains("closed") == true)
        model.state.settings.piExecutable = "/nonexistent/pi"
        model.state.settings.claudeExecutable = "/nonexistent/claude"
        for provider in [AgentProvider.pi, .claude, .codex] {
            XCTAssertTrue(model.discussionSendBlocker(provider)?.contains(provider.title) == true)
        }
        model.state.settings.piExecutable = "/bin/echo"
        XCTAssertNil(model.discussionSendBlocker(.pi))
        model.busy = true
        XCTAssertTrue(model.discussionSendBlocker(.pi)?.contains("busy") == true)
    }

    /// Exercise the real disabled button and a rejected send in an offscreen window.
    func testDisabledAndRejectedSendExplainFailureAndKeepDraft() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let key = quickChatDraftKey(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.removeObject(forKey: key) }
        let model = try Coordinator(directory: root)
        UserDefaults.standard.set("First message", forKey: key)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420), styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        func composer(_ blocker: String?) -> some View {
            DiscussionComposer(model: model, label: "Ask quick chat", draftKey: key, attachments: .quickChat,
                               working: false, sendBlocker: blocker, clear: {}, send: { _ in throw YmuxError.message("Host rejected message") }) {
                EmptyView()
            }.environment(\.accessibilityEnabled, true)
        }
        let reason = try XCTUnwrap(model.discussionSendBlocker(.codex))
        let host = NSHostingView(rootView: composer(reason))
        window.contentView = host
        func element(_ target: String) -> AnyObject? {
            func find(_ node: AnyObject) -> AnyObject? {
                if node.accessibilityIdentifier?() == target { return node }
                for child in node.accessibilityChildren?() ?? [] {
                    if let result = find(child as AnyObject) { return result }
                }
                return nil
            }
            return find(host)
        }
        func awaitMessage(_ text: String) async throws {
            for _ in 0..<60 {
                host.layoutSubtreeIfNeeded()
                if let message = element("discussion-send-error") as? NSObject,
                   message.responds(to: NSSelectorFromString("accessibilityValue")),
                   message.value(forKey: "accessibilityValue") as? String == text { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Expected \(text), found \(String(describing: element("discussion-send-error")))")
        }
        try await awaitMessage(reason)
        XCTAssertEqual(element("discussion-send")?.isAccessibilityEnabled?(), false)
        host.rootView = composer(nil)
        for _ in 0..<80 where element("discussion-send")?.isAccessibilityEnabled?() != true {
            try await Task.sleep(for: .milliseconds(20))
        }
        let send = try XCTUnwrap(element("discussion-send"))
        XCTAssertTrue(send.isAccessibilityEnabled?() == true)
        _ = send.accessibilityPerformPress?()
        try await awaitMessage("Host rejected message")
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "First message")
    }
}
