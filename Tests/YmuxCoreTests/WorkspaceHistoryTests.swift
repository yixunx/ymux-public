import XCTest
@testable import YmuxCore

final class WorkspaceHistoryTests: XCTestCase {
    private struct Place: Equatable {
        var page: String
        var item: String?
        var sidebarShown = true
        var selected: String?
    }

    func testInboxBackRestoresCollapsedOriginWithoutEarlierHistory() {
        let origin = Place(page: "goal/artifacts", sidebarShown: false, selected: "goal")
        var history = WorkspaceHistory<Place>()
        history.visit(origin)
        XCTAssertFalse(history.canGoBack)
        history.enterInbox(from: origin)
        history.visit(Place(page: "goal/discussion", item: "first"))

        XCTAssertTrue(history.canGoBack)
        XCTAssertEqual(history.go(forward: false), .leaveInbox(origin))
        XCTAssertFalse(history.canGoBack)
        XCTAssertFalse(history.canGoForward)
    }

    func testBackLeavesAnEmptyInboxEvenWithNoPageVisits() {
        var history = WorkspaceHistory<String>()
        history.enterInbox(from: "Overview")
        XCTAssertTrue(history.canGoBack)
        XCTAssertEqual(history.go(forward: false), .leaveInbox("Overview"))
    }

    func testInboxBackAndForwardReplayItemsAndPageVisitsTogether() {
        var history = WorkspaceHistory<Place>()
        let origin = Place(page: "Overview")
        let first = Place(page: "A/discussion", item: "first")
        let second = Place(page: "A/discussion", item: "second")
        let review = Place(page: "B/review/step 2", item: "third")
        let discussion = Place(page: "B/discussion", item: "third")
        let switched = Place(page: "C/canvas", item: "third")  // ⌘P
        let linked = Place(page: "D/discussion", item: "third") // Goal link
        history.enterInbox(from: origin)
        for place in [first, second, review, discussion, switched, linked] { history.visit(place) }

        for place in [switched, discussion, review, second, first] {
            XCTAssertEqual(history.go(forward: false), .page(place))
        }
        XCTAssertEqual(history.go(forward: true), .page(second))
        XCTAssertEqual(history.go(forward: true), .page(review))
        XCTAssertEqual(history.go(forward: false), .page(second))
        XCTAssertEqual(history.go(forward: false), .page(first))
        XCTAssertEqual(history.go(forward: false), .leaveInbox(origin))
        XCTAssertNil(history.go(forward: true))
    }

    func testBackSkipsDeletedPagesAndFallsBackWhenInboxOriginWasDeleted() {
        var history = WorkspaceHistory<String>()
        history.visit("Overview")
        history.enterInbox(from: "Deleted origin")
        for page in ["A", "Deleted remote goal", "C"] { history.visit(page) }
        let valid: (String) -> Bool = { !$0.starts(with: "Deleted") }

        XCTAssertEqual(history.go(forward: false, where: valid), .page("A"))
        XCTAssertEqual(history.go(forward: false, where: valid), .leaveInbox("Overview"))
        XCTAssertFalse(history.canGo(forward: true, where: valid))
        XCTAssertNil(history.go(forward: true, where: valid))
    }

    func testNormalForwardIsStillAvailableAfterBackingOutOfInbox() {
        var history = WorkspaceHistory<String>()
        history.visit("Overview"); history.visit("Canvas")
        XCTAssertEqual(history.go(forward: false), .page("Overview"))
        history.enterInbox(from: "Overview")
        history.visit("Inbox item")
        XCTAssertFalse(history.canGoForward)
        XCTAssertEqual(history.go(forward: false), .leaveInbox("Overview"))
        XCTAssertEqual(history.go(forward: true), .page("Canvas"))
    }

    func testExplicitExitKeepsThePageAndHistoriesStayInTheirWindows() {
        var a = WorkspaceHistory<String>(), b = WorkspaceHistory<String>()
        a.enterInbox(from: "A"); a.visit("A1"); a.visit("A2")
        b.enterInbox(from: "B"); b.visit("B1")
        a.exitInbox(at: "A2")

        XCTAssertEqual(a.go(forward: false), .page("A1"))
        XCTAssertEqual(a.go(forward: false), .page("A"))
        XCTAssertEqual(a.go(forward: true), .page("A1"))
        XCTAssertEqual(a.go(forward: true), .page("A2"))
        XCTAssertEqual(b.go(forward: false), .leaveInbox("B"))
    }
}
