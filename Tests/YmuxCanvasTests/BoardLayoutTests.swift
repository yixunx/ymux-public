import XCTest
import CoreGraphics
@testable import YmuxCanvas

final class BoardLayoutTests: XCTestCase {
    private func rect(_ p: CGPoint) -> CGRect {
        CGRect(x: p.x - BoardLayout.card.width / 2, y: p.y - BoardLayout.card.height / 2, width: BoardLayout.card.width, height: BoardLayout.card.height)
    }
    private func assertNoOverlap(_ positions: [String: CGPoint], file: StaticString = #filePath, line: UInt = #line) {
        let rects = positions.mapValues(rect)
        for (a, ra) in rects { for (b, rb) in rects where a < b { XCTAssertFalse(ra.intersects(rb), "\(a) overlaps \(b)", file: file, line: line) } }
    }

    func testParentIsCentredAboveItsReports() {
        let parents = ["a": "lead", "b": "lead"]
        let layout = BoardLayout.tree(["lead", "a", "b"], parent: { parents[$0] })
        let lead = layout.positions["lead"]!, a = layout.positions["a"]!, b = layout.positions["b"]!
        XCTAssertEqual(lead.x, (a.x + b.x) / 2, accuracy: 0.5)
        XCTAssertLessThan(lead.y, a.y)
        XCTAssertEqual(a.y, b.y)
        assertNoOverlap(layout.positions)
    }

    func testManyLeafReportsWrapIntoRowsOfThree() {
        let ids = ["lead"] + (1...5).map { "w\($0)" }
        let layout = BoardLayout.tree(ids, parent: { $0 == "lead" ? nil : "lead" })
        let rows = Set(ids.dropFirst().map { layout.positions[$0]!.y })
        let columns = Set(ids.dropFirst().map { layout.positions[$0]!.x })
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(columns.count, 3)
        assertNoOverlap(layout.positions)
    }

    func testEveryCardIsPlacedEvenInAReportingCycle() {
        let parents = ["a": "b", "b": "a", "c": "a"]
        let layout = BoardLayout.tree(["a", "b", "c", "solo"], parent: { parents[$0] })
        XCTAssertEqual(Set(layout.positions.keys), ["a", "b", "c", "solo"])
        assertNoOverlap(layout.positions)
    }

    func testBoundsCoverEveryCard() {
        let layout = BoardLayout.tree(["x", "y"], parent: { _ in nil })
        for p in layout.positions.values { XCTAssertTrue(layout.bounds.contains(rect(p))) }
    }

    func testBoardsRoundTripThroughJSON() throws {
        var board = CanvasBoard()
        board.pins["s"] = CGPoint(x: 10, y: 20)
        board.frames = [BoardFrame(title: "Release", rect: CGRect(x: 0, y: 0, width: 400, height: 300))]
        board.notes = [BoardNote(text: "Ship tonight", rect: CGRect(x: 5, y: 5, width: 200, height: 100))]
        let decoded = try JSONDecoder().decode(CanvasBoard.self, from: JSONEncoder().encode(board))
        XCTAssertEqual(decoded, board)
    }
}
