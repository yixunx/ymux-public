import XCTest
@testable import YmuxCore

/// #182: Claude Code passes only the first 4,096 characters of a tool description to the model.
final class ToolDescriptionLimitTests: XCTestCase {
    @MainActor func testEveryToolDescriptionFitsClaudeLimit() {
        let sets = [Coordinator.tools, Coordinator.leadTools, Coordinator.communicationTools, Coordinator.communicationTools(worker: true), Coordinator.quickChatTools, Coordinator.sideChatTools, Coordinator.handoffTools]
        for tool in sets.flatMap({ $0 }) {
            // JavaScript counts UTF-16 code units; leave room so a small wording change can't cross the limit unnoticed.
            let length = string(tool["description"]).utf16.count
            XCTAssertLessThanOrEqual(length, 3800, "\(string(tool["name"])) description is \(length) characters")
        }
    }
}
