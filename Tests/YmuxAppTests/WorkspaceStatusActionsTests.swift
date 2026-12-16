import AppKit
import SwiftUI
import XCTest
@testable import YmuxApp

final class WorkspaceStatusActionsTests: XCTestCase {
    @MainActor func testStatusKeepsPriorityAndMenuTitle() async throws {
        guard #available(macOS 26.1, *) else { throw XCTSkip("Toolbar visibility priority requires macOS 26.1") }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.toolbarStyle = .unified
        let host = NSHostingView(rootView: Color.clear.toolbar {
            WorkspaceStatusActions(compact: true, done: false, help: "Mark this goal as done", action: {}) {
                Button("Ask aside", systemImage: "text.bubble") {}.labelStyle(.iconOnly)
            }
        })
        host.sceneBridgingOptions = [.toolbars]
        host.sizingOptions = []
        window.contentView = host
        window.layoutIfNeeded()
        // SwiftUI installs the toolbar on a later run loop turn, even offscreen.
        for _ in 0..<100 {
            if window.toolbar?.items.contains(where: { $0.label == "Ask aside" }) == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let toolbar = try XCTUnwrap(window.toolbar)
        let aside = try XCTUnwrap(toolbar.items.first { $0.label == "Ask aside" })
        let done = try XCTUnwrap(toolbar.items.first { $0.label == "Mark as Done" })
        XCTAssertLessThan(aside.visibilityPriority.rawValue, done.visibilityPriority.rawValue)
        XCTAssertLessThan(done.visibilityPriority.rawValue, NSToolbarItem.VisibilityPriority.high.rawValue)
        XCTAssertEqual(aside.menuFormRepresentation?.title, "Ask aside")
        XCTAssertEqual(done.menuFormRepresentation?.title, "Mark as Done")
    }
}
