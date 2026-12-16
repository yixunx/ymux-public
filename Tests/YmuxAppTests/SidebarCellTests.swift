import AppKit
import SwiftUI
import XCTest
import YmuxCore
@testable import YmuxApp

@MainActor private final class NavigationRows: NSObject, NSOutlineViewDataSource {
    let items = [SidebarNav.newGoal, .quickChat, .scheduled].map { SidebarOutlineItem(id: "\($0)", row: .nav($0)) }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { item == nil ? items.count : 0 }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { items[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { false }
}

final class SidebarCellTests: XCTestCase {
    @MainActor func testNavigationRowsCenterTheirHostsAfterReuse() throws {
        _ = NSApplication.shared
        let controller = SidebarOutlineController()
        let rows = NavigationRows()
        let outline = controller.outline
        controller.scroll.frame.size = NSSize(width: 480, height: 320)
        outline.dataSource = rows
        defer { outline.dataSource = nil }
        outline.reloadData()
        outline.selectRowIndexes([0], byExtendingSelection: false)
        controller.scroll.layoutSubtreeIfNeeded()

        for (index, item) in rows.items.enumerated() {
            let cell = try XCTUnwrap(outline.view(atColumn: 0, row: index, makeIfNecessary: true) as? SidebarCellView)
            let host = try XCTUnwrap(cell.subviews.first { $0 is SidebarHostingView })
            if item.row == .nav(.quickChat) {
                let frame = cell.frame
                // Reproduce a recycled cell whose goal changed from two lines to one
                // before its host caught up, without depending on animation timing.
                cell.frame.size = NSSize(width: 280, height: 40)
                cell.layoutSubtreeIfNeeded()
                cell.autoresizesSubviews = false
                cell.frame.size.height = 28
                cell.autoresizesSubviews = true
                cell.prepareForReuse()
                cell.show(AnyView(Text("Quick chat")))
                cell.frame = frame
                cell.layoutSubtreeIfNeeded()
            }
            let rect = outline.rect(ofRow: index)
            XCTAssertEqual(rect.height, SidebarOutlineController.navHeight)
            if index > 0 { XCTAssertEqual(rect.minY, outline.rect(ofRow: index - 1).maxY) }
            XCTAssertEqual(host.frame, cell.bounds)
            XCTAssertEqual(host.convert(host.bounds, to: outline).midY, rect.midY)
        }
    }

    @MainActor func testGoalMenuCoversWholeRowWithoutSelectingIt() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try Coordinator(directory: directory)
        var goal = Goal(managerID: "manager", title: "Trip")
        goal.reviewGuides = [ReviewGuide(goalID: goal.id, worktree: directory.path)]
        let other = Goal(managerID: "manager", title: "Other")
        model.state.goals = [other, goal]
        model.projection.applyIfStale()
        let controller = SidebarOutlineController()
        let outline = controller.outline
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 440),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = controller.scroll
        controller.configure(SidebarOutline(model: model, remotes: [], destination: .constant(.newGoal), selected: .newGoal,
            grouping: "status", sections: .init(collapsed: [], snoozed: false, done: false, background: false,
                                              closedRuns: false, doneLimit: 25, closedLimit: 25),
            memory: SidebarMemory(), theme: .classic, inbox: InboxController(), enterInbox: {},
            drag: GoalSidebarDrag(), reviewDrag: ReviewDrag(), setOpen: { _, _ in }, showMore: { _ in }))
        controller.scroll.layoutSubtreeIfNeeded()
        let row = try XCTUnwrap((0..<outline.numberOfRows).first {
            (outline.item(atRow: $0) as? SidebarOutlineItem)?.row.destination == .goal(goal.id)
        })
        let selected = outline.selectedRow
        XCTAssertGreaterThanOrEqual(selected, 0)
        XCTAssertNotEqual(selected, row)

        let frame = try XCTUnwrap(controller.scroll.superview)
        func menu(_ x: CGFloat, _ y: CGFloat, control: Bool = false) throws -> NSMenu? {
            let point = outline.convert(NSPoint(x: x, y: y), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: control ? .leftMouseDown : .rightMouseDown,
                location: point, modifierFlags: control ? .control : [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            // Query the menu without opening it or sending any mouse events.
            if control { return outline.menu(for: event) }
            var view = controller.scroll.hitTest(frame.convert(point, from: nil))
            while let current = view {
                if let menu = current.menu(for: event) { return menu }
                view = current.superview
            }
            return nil
        }
        let rect = outline.rect(ofRow: row)
        let cell = outline.frameOfCell(atColumn: 0, row: row)
        for x in [cell.minX + 30, cell.midX, cell.minX + 9, rect.minX + 11, rect.maxX - 11] {
            XCTAssertNotNil(try menu(x, rect.midY)?.item(withTitle: "Rename…"), "x = \(x)")
        }
        XCTAssertNotNil(try menu(cell.midX, rect.minY + 1, control: true)?.item(withTitle: "Rename…"))
        XCTAssertNotNil(try menu(cell.midX, outline.rect(ofRow: row + 1).midY)?.item(withTitle: "Show Goal"))
        XCTAssertNil(try menu(cell.midX, outline.rect(ofRow: selected).midY))
        // The menu from the margin must still act on this goal, even when
        // another goal has the same menu and neither goal is selected.
        let edge = try XCTUnwrap(menu(rect.maxX - 11, rect.midY))
        let move = try XCTUnwrap(edge.items.firstIndex { $0.title == "Move to Background" })
        edge.performActionForItem(at: move)
        XCTAssertEqual(model.state.goals?.filter { $0.background == true }.map(\.id), [goal.id])
        XCTAssertEqual(outline.selectedRow, selected)
    }
}
