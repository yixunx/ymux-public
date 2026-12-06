import XCTest
@testable import YmuxCore

final class PaneLayoutTests: XCTestCase {
    func testANewWidthKeepsTheSidebarAndTheMiddleToAgentProportion() throws {
        // Wide monitor: sidebar 300, middle 1089, agent panel 891 (45% of the rest).
        let wide = (window: 2280.0, layout: PaneLayout(sidebar: 300, inspector: 891))
        let laptop = try XCTUnwrap(PaneLayoutRule.layout(for: 1500, remembered: [:], previous: wide, sidebarShown: true))
        XCTAssertEqual(laptop.sidebar, 300)
        XCTAssertEqual(laptop.inspector, 0.45 * 1200, accuracy: 0.5)
        // With the sidebar hidden, the whole width is shared.
        let hidden = try XCTUnwrap(PaneLayoutRule.layout(for: 1500, remembered: [:], previous: (2280, PaneLayout(sidebar: 300, inspector: 912)), sidebarShown: false))
        XCTAssertEqual(hidden.inspector, 600, accuracy: 0.5)
    }

    func testMinimumsWin() throws {
        let previous = (window: 2000.0, layout: PaneLayout(sidebar: 280, inspector: 1500))
        let narrow = try XCTUnwrap(PaneLayoutRule.layout(for: 1080, remembered: [:], previous: previous, sidebarShown: true))
        XCTAssertEqual(narrow.inspector, 1080 - 280 - PaneLayoutRule.minMiddle)
        let tinyAgent = try XCTUnwrap(PaneLayoutRule.layout(for: 1080, remembered: [:], previous: (2000, PaneLayout(sidebar: 280, inspector: 310)), sidebarShown: true))
        XCTAssertEqual(tinyAgent.inspector, PaneLayoutRule.minInspector)
        XCTAssertNil(PaneLayoutRule.layout(for: 1500, remembered: [:], previous: nil, sidebarShown: true))
    }

    func testARememberedWidthGetsItsLayoutBackAndOldOnesAreDropped() throws {
        var remembered: [Int: PaneLayout] = [:], order: [Int] = []
        PaneLayoutRule.remember(PaneLayout(sidebar: 320, inspector: 1000), width: 2283, in: &remembered, order: &order)
        PaneLayoutRule.remember(PaneLayout(sidebar: 260, inspector: 450), width: 1500, in: &remembered, order: &order)
        let back = try XCTUnwrap(PaneLayoutRule.layout(for: 2280, remembered: remembered, previous: (1500, PaneLayout(sidebar: 260, inspector: 450)), sidebarShown: true))
        XCTAssertEqual(back, PaneLayout(sidebar: 320, inspector: 1000))
        for w in stride(from: 1100.0, to: 1100 + 16 * 10, by: 10) { PaneLayoutRule.remember(PaneLayout(sidebar: 250, inspector: 400), width: w, in: &remembered, order: &order, limit: 16) }
        XCTAssertEqual(order.count, 16); XCTAssertNil(remembered[2280]); XCTAssertNil(remembered[1500])
    }

    /// #264: a display that goes away and comes back. The system resizes the window
    /// to 850, 1280, 860 and 2130 before giving it its 2560 back; none of that may
    /// change what you arranged at 2560, or become the base for other widths.
    func testResizesTheSystemMakesNeverReplaceYourArrangement() throws {
        var memory = PaneLayoutMemory()
        // Launch at 1730: the base, but not an arrangement.
        XCTAssertFalse(memory.settled(window: 1730, layout: PaneLayout(sidebar: 280, inspector: 420), arranged: false))
        XCTAssertTrue(memory.saved.isEmpty)
        // You widen the window and drag both dividers.
        let mine = PaneLayout(sidebar: 523, inspector: 759)
        XCTAssertTrue(memory.settled(window: 2560, layout: mine, arranged: true))
        for width in [850.0, 1280, 860, 2130] {
            let shown = try XCTUnwrap(memory.layout(for: width, sidebarShown: true))
            XCTAssertFalse(memory.settled(window: width, layout: shown, arranged: false))
        }
        XCTAssertEqual(memory.saved.map(\.width), [2560])
        XCTAssertEqual(memory.layout(for: 2560, sidebarShown: true), mine)
        // A width you haven't arranged still follows your arrangement, not a transient one.
        let base = try XCTUnwrap(memory.base)
        XCTAssertEqual(base.window, 2560); XCTAssertEqual(base.layout, mine)
        XCTAssertEqual(memory.layout(for: 2130, sidebarShown: true)?.sidebar, 523)
    }

    func testWidthsBelowThePaneMinimumsAreNeverKept() {
        var memory = PaneLayoutMemory()
        // Even an arrangement: the panes can't fit, so this is a transient width.
        XCTAssertFalse(memory.settled(window: 850, layout: PaneLayout(sidebar: 220, inspector: 300), arranged: true))
        XCTAssertNil(memory.base)
        XCTAssertNil(memory.layout(for: 2560, sidebarShown: true))
        // Entries that earlier versions saved during display changes are dropped on load.
        let loaded = PaneLayoutMemory(saved: [(850, PaneLayout(sidebar: 220, inspector: 300)), (1280, PaneLayout(sidebar: 379, inspector: 300)),
                                              (860, PaneLayout(sidebar: 220, inspector: 300)), (2560, PaneLayout(sidebar: 523, inspector: 759))])
        XCTAssertEqual(loaded.saved.map(\.width), [1280, 2560])
        XCTAssertEqual(loaded.remembered[2560], PaneLayout(sidebar: 523, inspector: 759))
    }
}
