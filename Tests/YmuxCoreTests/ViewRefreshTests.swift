import XCTest
@testable import YmuxCore

final class ViewRefreshTests: XCTestCase {
    @MainActor func testTypingLastsUntilAPause() throws {
        let refresh = ViewRefresh()
        XCTAssertFalse(refresh.typing, "no key yet")
        refresh.keyPressed()
        XCTAssertTrue(refresh.typing, "just typed")
        refresh.lastKey = Date().addingTimeInterval(-ViewRefresh.pause)
        XCTAssertFalse(refresh.typing, "a pause ends it")
        let local = ViewRefresh()
        refresh.keySource = local
        local.keyPressed()
        XCTAssertTrue(refresh.typing, "keys pressed for the app's own host count for a remote host's")
    }
}
