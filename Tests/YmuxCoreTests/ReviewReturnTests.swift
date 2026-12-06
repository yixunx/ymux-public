import XCTest
@testable import YmuxCore

/// #233: coming back to a goal's Review tab shows the guide's latest version.
final class ReviewReturnTests: XCTestCase {
    private func guide(steps: [[String]]) -> ReviewGuide {
        var guide = ReviewGuide(goalID: "goal", worktree: "/tmp/checkout")
        guide.versions = steps.enumerated().map { index, ids in
            ReviewGuideVersion(number: index + 1, base: "base", head: "head\(index + 1)", summary: "s", leastCertain: "l", notVerified: "n",
                               steps: ids.map { ReviewStep(id: $0, title: $0, explanation: "e", refs: []) }, authorID: "lead")
        }
        return guide
    }

    func testMovesToTheLatestVersionOnTheSameStep() {
        let g = guide(steps: [["a", "b"], ["a", "b"], ["a", "b", "c"]])
        let place = ReviewReturn.place(g, shown: 1, view: .step("b"), drafts: [])
        XCTAssertEqual(place?.version, 3)
        XCTAssertEqual(place?.view, .step("b"))
        XCTAssertEqual(ReviewReturn.place(g, shown: 2, view: .comments, drafts: [])?.version, 3)
        XCTAssertEqual(ReviewReturn.place(g, shown: 2, view: .comments, drafts: [])?.view, .comments)
    }

    func testAStepTheLatestVersionDropsOpensTheSummary() {
        let g = guide(steps: [["a", "old"], ["a", "new"]])
        let place = ReviewReturn.place(g, shown: 1, view: .step("old"), drafts: [])
        XCTAssertEqual(place?.version, 2)
        XCTAssertEqual(place?.view, .summary)
    }

    func testStaysOnTheLatestAndBeforeTheFirstShow() {
        let g = guide(steps: [["a"], ["a"]])
        XCTAssertNil(ReviewReturn.place(g, shown: 2, view: .summary, drafts: []))
        XCTAssertNil(ReviewReturn.place(g, shown: nil, view: .summary, drafts: []), "the page picks the latest itself the first time")
    }

    func testAnOpenCommentBoxOnTheShownVersionKeepsIt() {
        let g = guide(steps: [["a"], ["a"]])
        let line = ReviewDraft(guideID: g.id, target: .lines(path: "f", side: "new", start: 1, end: 1), stepID: "a", version: 1, title: "t", excerpt: "")
        XCTAssertNil(ReviewReturn.place(g, shown: 1, view: .step("a"), drafts: [line]), "a line comment shows only on its own version")
        let summary = ReviewDraft(guideID: g.id, target: .summary, version: 1, title: "t", excerpt: "")
        XCTAssertNil(ReviewReturn.place(g, shown: 1, view: .summary, drafts: [summary]))

        // Replies show on any version, and boxes of other guides or versions don't hold this page.
        let reply = ReviewDraft(guideID: g.id, target: .reply("c"), version: 1, title: "t", excerpt: "")
        let otherGuide = ReviewDraft(guideID: "other", target: .summary, version: 1, title: "t", excerpt: "")
        let latest = ReviewDraft(guideID: g.id, target: .step("a"), version: 2, title: "t", excerpt: "")
        XCTAssertEqual(ReviewReturn.place(g, shown: 1, view: .summary, drafts: [reply, otherGuide, latest])?.version, 2)
    }
}
