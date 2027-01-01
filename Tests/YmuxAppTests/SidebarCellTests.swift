import AppKit
import SwiftUI
import XCTest
import YmuxCore
@testable import YmuxApp

@MainActor private final class FixedRows: NSObject, NSOutlineViewDataSource {
    let items = [SidebarRow.showMore(.done), .showMore(.closedRuns), .emptyGroup("g")].enumerated().map { SidebarOutlineItem(id: "\($0.offset)", row: $0.element) }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { item == nil ? items.count : 0 }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { items[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { false }
}

final class SidebarCellTests: XCTestCase {
    @MainActor func testRegroupingKeepsTheHeightOfVisibleBackgroundGoals() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try Coordinator(directory: directory)
        // At this width the first title fits with a clock. Subtracting the
        // extra indentation of a group header makes it wrap in the sizer.
        var goal = Goal(managerID: "manager", title: "Address markdown-linter issues (standing)")
        goal.background = true
        goal.checks = [GoalCheck(condition: "Watch", method: "Check", nextCheck: .distantFuture)]
        var long = Goal(managerID: "manager", title: "A much longer goal title that wraps onto the next line in the sidebar")
        long.background = true
        model.state.goals = [goal, long]
        model.projection.applyIfStale()
        let controller = SidebarOutlineController()
        let outline = controller.outline
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 440),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = controller.scroll
        func configure(_ grouping: String) {
            controller.configure(SidebarOutline(model: model, remotes: [], destination: .constant(.goal(goal.id)), selected: .goal(goal.id),
                grouping: grouping, sections: .init(collapsed: [], snoozed: false, done: false, background: true,
                                                   closedRuns: false, doneLimit: 25, closedLimit: 25),
                memory: SidebarMemory(), theme: .classic, inbox: InboxController(), enterInbox: {},
                drag: GoalSidebarDrag(), reviewDrag: ReviewDrag(), setOpen: { _, _ in }, showMore: { _ in }))
            for _ in 0..<3 {
                controller.scroll.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            }
        }
        // The background items keep their cells as grouping changes (#493).
        for grouping in ["status", "project", "status"] {
            configure(grouping)
            for target in [goal, long] {
                let row = try XCTUnwrap((0..<outline.numberOfRows).first {
                    (outline.item(atRow: $0) as? SidebarOutlineItem)?.row.destination == .goal(target.id)
                })
                let item = try XCTUnwrap(outline.item(atRow: row) as? SidebarOutlineItem)
                let cell = try XCTUnwrap(outline.view(atColumn: 0, row: row, makeIfNecessary: false))
                XCTAssertEqual(item.measuredWidth, cell.bounds.width, accuracy: 0.5, grouping)
                let height = outline.rect(ofRow: row).height
                if target.id == goal.id {
                    XCTAssertEqual(outline.selectedRow, row)
                    XCTAssertEqual(height, SidebarOutlineController.minimumRowHeight, grouping)
                } else {
                    XCTAssertGreaterThan(height, SidebarOutlineController.minimumRowHeight, grouping)
                }
            }
        }

        // A disclosure triangle changes the space reserved by the outline
        // after it has learned its initial inset. Check a fresh measurement.
        var child = Goal(managerID: "manager", title: "Child")
        child.parentGoalID = goal.id
        model.state.goals = [goal, long, child]
        model.projection.applyIfStale()
        configure("status")
        outline.onEndLiveResize?()
        let row = outline.selectedRow
        let item = try XCTUnwrap(outline.item(atRow: row) as? SidebarOutlineItem)
        XCTAssertFalse(item.children.isEmpty)
        let cell = try XCTUnwrap(outline.view(atColumn: 0, row: row, makeIfNecessary: false))
        XCTAssertEqual(item.measuredWidth, cell.bounds.width, accuracy: 0.5)
    }

    @MainActor func testFixedRowsCenterTheirHostsAfterReuse() throws {
        _ = NSApplication.shared
        let controller = SidebarOutlineController()
        let rows = FixedRows()
        let outline = controller.outline
        controller.scroll.frame.size = NSSize(width: 480, height: 320)
        outline.dataSource = rows
        defer { outline.dataSource = nil }
        outline.reloadData()
        outline.selectRowIndexes([0], byExtendingSelection: false)
        controller.scroll.layoutSubtreeIfNeeded()

        for index in rows.items.indices {
            let cell = try XCTUnwrap(outline.view(atColumn: 0, row: index, makeIfNecessary: true) as? SidebarCellView)
            let host = try XCTUnwrap(cell.subviews.first { $0 is SidebarHostingView })
            if index == 1 {
                let frame = cell.frame
                // Reproduce a recycled cell whose goal changed from two lines to one
                // before its host caught up, without depending on animation timing.
                cell.frame.size = NSSize(width: 280, height: 40)
                cell.layoutSubtreeIfNeeded()
                cell.autoresizesSubviews = false
                cell.frame.size.height = 28
                cell.autoresizesSubviews = true
                cell.prepareForReuse()
                cell.show(AnyView(Text("Show more")))
                cell.frame = frame
                cell.layoutSubtreeIfNeeded()
            }
            let rect = outline.rect(ofRow: index)
            XCTAssertEqual(rect.height, SidebarOutlineController.minimumRowHeight)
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
        model.state.sessions = [Session(projectID: "meta", title: "Goal manager", workspace: "meta", manager: true)]
        let other = Goal(managerID: "manager", title: "Other")
        model.state.goals = [other, goal]
        model.projection.applyIfStale()
        let controller = SidebarOutlineController()
        let outline = controller.outline
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 440),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = controller.scroll
        controller.configure(SidebarOutline(model: model, remotes: [], destination: .constant(.goal(other.id)), selected: .goal(other.id),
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
        // Goal manager and Quick chat discussion rows each get their own conversation menu.
        let managerMenu = try XCTUnwrap(menu(cell.midX, outline.rect(ofRow: 1).midY))
        XCTAssertEqual(try XCTUnwrap(managerMenu.item(withTitle: "New Conversation")).keyEquivalent, "")
        XCTAssertNotNil(managerMenu.item(withTitle: "Clear Conversation"))
        XCTAssertNil(managerMenu.item(withTitle: "Close Conversation"))
        XCTAssertNil(managerMenu.item(withTitle: "Move to Background"))
        let quickChatMenu = try XCTUnwrap(menu(cell.midX, outline.rect(ofRow: 2).midY))
        XCTAssertEqual(try XCTUnwrap(quickChatMenu.item(withTitle: "New Conversation")).keyEquivalent, "")
        XCTAssertNil(quickChatMenu.item(withTitle: "Close Conversation"))
        XCTAssertNil(quickChatMenu.item(withTitle: "Move to Background"))
        XCTAssertNil(try menu(cell.midX, outline.rect(ofRow: 0).midY))
        // The menu from the margin must still act on this goal, even when
        // another goal, which has the same menu, is the selected one.
        let edge = try XCTUnwrap(menu(rect.maxX - 11, rect.midY))
        XCTAssertTrue(try XCTUnwrap(edge.item(withTitle: "Copy Link")).isEnabled)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.state.goals?[1].title = "Trip [new]"
        GoalActions.copyLink(model, goal.id, to: board)
        XCTAssertEqual(board.string(forType: .string), "[Trip &#91;new&#93;](ymux://goal?id=\(goal.id))")
        XCTAssertEqual(board.string(forType: .URL), "ymux://goal?id=\(goal.id)")
        let move = try XCTUnwrap(edge.items.firstIndex { $0.title == "Move to Background" })
        edge.performActionForItem(at: move)
        XCTAssertEqual(model.state.goals?.filter { $0.background == true }.map(\.id), [goal.id])
        XCTAssertEqual(outline.selectedRow, selected)
    }
}
