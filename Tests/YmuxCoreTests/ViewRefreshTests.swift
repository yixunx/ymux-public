import XCTest
@testable import YmuxCore

final class ViewRefreshTests: XCTestCase {
    @MainActor func testRedrawsWaitForAPauseInTypingButNeverLongerThanTheLimit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-refresh-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let refresh = try Coordinator(directory: root).viewRefresh
        let now = Date()
        XCTAssertEqual(refresh.delay(since: now, now: now), 0, "not typing: draw at once")
        refresh.lastKey = now.addingTimeInterval(-0.05)
        XCTAssertEqual(refresh.delay(since: now, now: now), ViewRefresh.pause - 0.05, accuracy: 0.001, "typing: wait for a pause")
        XCTAssertEqual(refresh.delay(since: now.addingTimeInterval(-1.9), now: now), 0.1, accuracy: 0.001, "the wait is capped")
        XCTAssertEqual(refresh.delay(since: now.addingTimeInterval(-ViewRefresh.longestDelay), now: now), 0, "never later than the limit")
        refresh.lastKey = now.addingTimeInterval(-ViewRefresh.pause)
        XCTAssertEqual(refresh.delay(since: now, now: now), 0, "a pause ends the wait")
    }
}
