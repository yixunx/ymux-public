import AppKit
import SwiftUI
import XCTest
@testable import YmuxApp

final class WorkspaceTitleTests: XCTestCase {
    private struct Page: View {
        let heading: String
        let caption: String
        var budget: CGFloat = 360
        var body: some View {
            Color.clear.toolbar {
                WorkspaceTitle(heading: { heading }, caption: { caption }, captionInHelp: false, maxWidth: budget)
            }
        }
    }

    @MainActor func testNavigationRemeasuresTitleAtSameWidth() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 400),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        let host = NSHostingView(rootView: Page(heading: "New Goal", caption: ""))
        host.sceneBridgingOptions = [.toolbars]
        host.sizingOptions = []
        window.contentView = host

        // An AppKit version that measures a reused item again can mask stale widths.
        // Check that the toolbar gets a fresh item as well as the right fitting size.
        var previous: NSToolbarItem?
        func check(_ heading: String, _ caption: String = "", budget: CGFloat = 360) async throws {
            host.rootView = Page(heading: heading, caption: caption, budget: budget)
            for _ in 0..<100 {
                window.layoutIfNeeded()
                if let item = window.toolbar?.items.first(where: { $0.view != nil }),
                   item !== previous, let view = item.view, view.frame.width > 0 {
                    previous = item
                    XCTAssertLessThanOrEqual(view.frame.width, budget + 1, heading)
                    XCTAssertEqual(view.frame.width, view.fittingSize.width, accuracy: 1, heading)
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("The toolbar did not install a new title item for \(heading)")
        }

        try await check("New Goal")
        try await check("Goal manager", "Idle · claude-opus-5-5")
        try await check("A substantially longer goal name with a review", "Codex")
        try await check("Goal manager", "Idle · claude-opus-5-5")
        try await check("Goal manager", "Idle · Codex")
        try await check("Goal manager", "Idle · Codex", budget: 32)
    }
}
