import XCTest
@testable import YmuxApp

final class NeedsYouLayoutTests: XCTestCase {
    /// A laptop window: one line a request, two for a single request, and a smaller scroll limit.
    func testLaptopHeightPageIsCompact() {
        let one = NeedsYouLayout(pageHeight: 800, rows: 1), three = NeedsYouLayout(pageHeight: 800, rows: 3)
        XCTAssertTrue(one.compact)
        XCTAssertEqual(one.lineLimit, 2)
        XCTAssertEqual(three.lineLimit, 1)
        XCTAssertEqual(three.maxRowsHeight, 176, accuracy: 0.01)
        XCTAssertEqual(three.rowSpacing, 4)
        XCTAssertEqual(three.verticalPadding, 8)
        // A narrow panel gives each request two lines.
        XCTAssertEqual(NeedsYouLayout(pageHeight: 800, rows: 3, width: 700).lineLimit, 1)
        XCTAssertEqual(NeedsYouLayout(pageHeight: 800, rows: 3, width: 380).lineLimit, 2)
        XCTAssertEqual(NeedsYouLayout(pageHeight: 1250, rows: 3, width: 380).lineLimit, 3)
        // A full-height window on a 16-inch MacBook is still a laptop.
        XCTAssertTrue(NeedsYouLayout(pageHeight: 1030, rows: 2).compact)
        // A very short window keeps room for a few rows.
        XCTAssertEqual(NeedsYouLayout(pageHeight: 300, rows: 4).maxRowsHeight, 96)
    }

    /// A tall window keeps the earlier panel: three lines a request, rows up to 35 % of the page.
    func testTallPageKeepsThreeLines() {
        let tall = NeedsYouLayout(pageHeight: 1250, rows: 3)
        XCTAssertFalse(tall.compact)
        XCTAssertEqual(tall.lineLimit, 3)
        XCTAssertEqual(NeedsYouLayout(pageHeight: 1250, rows: 1).lineLimit, 3)
        XCTAssertEqual(tall.maxRowsHeight, 437.5, accuracy: 0.01)
        XCTAssertEqual(tall.rowSpacing, 8)
        XCTAssertEqual(tall.verticalPadding, 12)
        XCTAssertFalse(NeedsYouLayout(pageHeight: NeedsYouLayout.compactBelow, rows: 3).compact)
        // Before the page has a height the panel isn't limited.
        XCTAssertFalse(NeedsYouLayout(pageHeight: .infinity, rows: 3).compact)
        XCTAssertEqual(NeedsYouLayout(pageHeight: .infinity, rows: 3).maxRowsHeight, .infinity)
    }

    func testThreeRequestsAreListedBeforeShowMore() {
        XCTAssertEqual(NeedsYouLayout.listed(2, showAll: false), 2)
        XCTAssertEqual(NeedsYouLayout.listed(7, showAll: false), 3)
        XCTAssertEqual(NeedsYouLayout.listed(7, showAll: true), 7)
        XCTAssertNil(NeedsYouLayout.moreButton(3, showAll: false))
        XCTAssertEqual(NeedsYouLayout.moreButton(7, showAll: false), "Show 4 more")
        XCTAssertEqual(NeedsYouLayout.moreButton(7, showAll: true), "Show fewer")
    }

    func testCompactTextTogglesTheSameRequestAsTheChevron() {
        for rows in [1, 3] {
            let layout = NeedsYouLayout(pageHeight: 800, rows: rows)
            let collapsed = layout.request(cut: true, expanded: false)
            XCTAssertEqual(collapsed.lineLimit, rows == 1 ? 2 : 1)
            XCTAssertTrue(collapsed.showsChevron)
            XCTAssertTrue(collapsed.textToggles)

            // Once the whole request is visible, the truncation measurement goes false.
            let open = layout.request(cut: false, expanded: true)
            XCTAssertNil(open.lineLimit)
            XCTAssertTrue(open.showsChevron)
            XCTAssertTrue(open.textToggles)

            let short = layout.request(cut: false, expanded: false)
            XCTAssertFalse(short.showsChevron)
            XCTAssertFalse(short.textToggles)
        }
    }

    func testTallPageOnlyTogglesWithTheChevron() {
        let layout = NeedsYouLayout(pageHeight: 1250, rows: 3)
        for expanded in [false, true] {
            let request = layout.request(cut: !expanded, expanded: expanded)
            XCTAssertTrue(request.showsChevron)
            XCTAssertFalse(request.textToggles)
            XCTAssertEqual(request.lineLimit, expanded ? nil : 3)
        }
    }

    func testCutOffNeedsMoreThanRounding() {
        XCTAssertFalse(NeedsYouLayout.isCut(full: 17, shown: 17))
        XCTAssertFalse(NeedsYouLayout.isCut(full: 17.6, shown: 17))
        XCTAssertTrue(NeedsYouLayout.isCut(full: 34, shown: 17))
    }
}
