import AppKit
import SwiftUI
import XCTest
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
}
