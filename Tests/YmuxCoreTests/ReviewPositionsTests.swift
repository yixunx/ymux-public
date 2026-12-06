import XCTest
@testable import YmuxCore

/// Where the reviewer was in each review survives a restart (#376).
final class ReviewPositionsTests: XCTestCase {
    private func guide(steps: [String]) -> ReviewGuide {
        var guide = ReviewGuide(goalID: "g", worktree: "/tmp/w")
        guide.versions = [ReviewGuideVersion(number: 1, base: "a", head: "b", summary: "", leastCertain: "", notVerified: "",
                                             steps: steps.map { ReviewStep(id: $0, title: $0, explanation: "", refs: []) }, warnings: [], authorID: "l", authorName: "L")]
        return guide
    }
    private func file() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("ymux-positions-" + UUID().uuidString).appendingPathComponent("review-positions.json") }

    func testAPositionSurvivesARestartAndEveryViewRoundTrips() {
        let url = file(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let g = guide(steps: ["s1", "s2"])
        let first = ReviewPositionStore(file: url)
        XCTAssertEqual(first.view(for: g), .summary, "nothing recorded")
        for view in [ReviewView.summary, .comments, .all, .unassigned, .step("s2")] {
            first.record(g.id, view: view)
            XCTAssertEqual(ReviewPositionStore(file: url).view(for: g), view)
        }
    }

    func testAStepThatIsGoneStartsAtTheSummary() {
        let url = file(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let g = guide(steps: ["s1"])
        let store = ReviewPositionStore(file: url)
        store.record(g.id, view: .step("gone"))
        XCTAssertEqual(store.view(for: g), .summary)
        XCTAssertEqual(ReviewPositionStore(file: nil).view(for: g), .summary)
    }

    func testOldDamagedOrUnknownDataIsReadLeniently() throws {
        let dir = file().deletingLastPathComponent(); defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("review-positions.json")
        for text in ["", "{", "[]", "{}", "{\"entries\":5}", "{\"version\":99,\"entries\":{}}"] {
            try Data(text.utf8).write(to: url)
            XCTAssertTrue(ReviewPositionStore(file: url).positions.entries.isEmpty, text)
        }
        // One bad entry doesn't lose the others, and unknown views are skipped.
        let text = "{\"entries\":{\"good\":{\"view\":\"comments\",\"at\":\"2026-11-24T00:00:00Z\"},\"bad\":{\"view\":7},\"odd\":{\"view\":\"future-view\",\"at\":\"2026-11-24T00:00:00Z\"}}}"
        try Data(text.utf8).write(to: url)
        let store = ReviewPositionStore(file: url)
        XCTAssertEqual(store.positions.entries["good"]?.view, "comments")
        XCTAssertNil(store.positions.entries["bad"])
        XCTAssertEqual(store.view(for: guide(steps: [])), .summary)
    }

    func testOldEntriesAreDroppedBeyondTheLimit() {
        var positions = ReviewPositions()
        for n in 0..<(ReviewPositions.limit + 5) { positions.record("g\(n)", view: .comments, at: Date(timeIntervalSince1970: TimeInterval(n))) }
        XCTAssertEqual(positions.entries.count, ReviewPositions.limit)
        XCTAssertNil(positions.entries["g0"])
        XCTAssertNotNil(positions.entries["g\(ReviewPositions.limit + 4)"])
    }
}
