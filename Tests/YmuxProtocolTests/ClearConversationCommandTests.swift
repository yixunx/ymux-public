import XCTest
import YmuxProtocol

final class ClearConversationCommandTests: XCTestCase {
    func testClearCommandMatchesOnlyExactLowercaseTextAfterTrimming() {
        XCTAssertTrue(ClearConversationCommand.matches("/clear"))
        XCTAssertTrue(ClearConversationCommand.matches("  /clear\n"))
        XCTAssertFalse(ClearConversationCommand.matches("/Clear"))
        XCTAssertFalse(ClearConversationCommand.matches("/clear now"))
        XCTAssertFalse(ClearConversationCommand.matches("/clear\n\n![Image](assets/test.png)"))
    }

    func testClearCommandWithAnAttachmentIsAMessage() {
        XCTAssertFalse(ClearConversationCommand.matches("/clear", hasAttachments: true))
    }
}
