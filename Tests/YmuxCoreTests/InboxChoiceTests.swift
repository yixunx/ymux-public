import XCTest
@testable import YmuxCore

final class InboxChoiceTests: XCTestCase {
    @MainActor private final class Host {
        var items: [InboxItem]
        var replies: [(item: InboxItem, text: String, id: String)] = []
        var scheduled = 0
        var shouldFail = false
        var now = Date()
        init(_ items: [InboxItem]) { self.items = items }

        func session() -> InboxSession {
            InboxSession(host: .init(
                items: { self.items },
                isOpen: { item, action in self.items.contains { $0.id == item.id && $0.doneAction == action } },
                outcome: { _, _ in .closed }, humanEntry: { _ in nil }, userEnded: { _, _ in false }, held: { _, _ in nil },
                reviewMark: { _, _ in "1" }, edited: { _ in nil }, complete: { _ in },
                answer: { item, text, requestID in
                    if self.shouldFail { throw YmuxError.message("Host busy") }
                    self.replies.append((item, text, requestID))
                    if item.hostID == nil { self.items.removeAll { $0.id == item.id } }
                },
                isSending: { _, requestID in self.replies.contains { $0.id == requestID } },
                schedule: { _, _ in self.scheduled += 1; return {} }),
                now: { self.now })
        }
    }

    private func action(_ goal: String, _ text: String, _ t: TimeInterval, hostID: String? = nil) -> InboxItem {
        InboxItem(kind: .action(goalID: goal, action: text), date: Date(timeIntervalSince1970: t), hostID: hostID)
    }

    @MainActor func testAChoiceSendsImmediatelyAndAdvances() {
        let layout = action("g", "Pick the layout", 1), tests = action("g", "Run the e2e?", 2), other = action("h", "Other goal", 3)
        let h = Host([layout, tests, other]), s = h.session()
        XCTAssertEqual(s.current?.id, layout.id)
        XCTAssertTrue(s.answer("B a block of its own"))
        XCTAssertEqual(h.replies.map(\.text), ["B a block of its own"])
        XCTAssertEqual(h.replies.first?.item.id, layout.id)
        XCTAssertEqual(s.current?.id, tests.id, "the goal's next request")
        XCTAssertEqual(s.rows.first { $0.item.id == layout.id }?.state, .over(.replied))
        XCTAssertNil(s.pending)
        XCTAssertFalse(s.undo())
        XCTAssertEqual(h.scheduled, 0)
        XCTAssertTrue(s.answer("Run it"))
        XCTAssertEqual(h.replies.map(\.text), ["B a block of its own", "Run it"])
        XCTAssertEqual(s.current?.id, other.id, "with nothing of the goal open, on to the next goal")
    }

    @MainActor func testAFailedReplyLeavesTheRequestOpen() {
        let request = action("g", "Pick the layout", 1)
        let h = Host([request]), s = h.session()
        h.shouldFail = true
        XCTAssertFalse(s.answer("A"))
        XCTAssertEqual(s.current?.id, request.id)
        XCTAssertNil(s.currentOutcome)
        XCTAssertNil(s.pending)
        XCTAssertEqual(s.notice, "Couldn't send your answer: Host busy")
        h.shouldFail = false
        XCTAssertTrue(s.answer("A"))
        XCTAssertEqual(h.replies.map(\.text), ["A"])
    }

    @MainActor func testAQueuedRemoteAnswerIsShownAsReplied() {
        let first = action("g", "Pick the layout", 1, hostID: "remote"), second = action("g", "Run the e2e?", 2, hostID: "remote")
        let h = Host([first, second]), s = h.session()
        XCTAssertTrue(s.answer("A"))
        XCTAssertEqual(s.current?.id, second.id)
        XCTAssertEqual(s.rows.first { $0.item.id == first.id }?.state, .over(.replied))
        XCTAssertTrue(s.choose(first))
        XCTAssertEqual(s.currentOutcome, .replied)
        XCTAssertFalse(s.answer("A"))
        XCTAssertEqual(h.replies.count, 1)
    }

    @MainActor func testOnlyAnActionCanBeAnswered() {
        let question = InboxItem(kind: .attention(sessionID: "s", attentionID: "r"), date: Date(timeIntervalSince1970: 0))
        let h = Host([question]), s = h.session()
        XCTAssertFalse(s.answer("yes"))
        XCTAssertTrue(h.replies.isEmpty)
        XCTAssertNil(s.pending)
    }
}
