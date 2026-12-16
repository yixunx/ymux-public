import AppKit
import SwiftUI
import XCTest
@testable import YmuxApp

final class WorkspaceDetailTests: XCTestCase {
    @MainActor func testScrollingDoesNotPaintBehindTitlebar() throws {
        try checkScrolling(inset: 0)
    }

    @MainActor func testScrollingAlsoClearsCollapsedInboxBar() throws {
        try checkScrolling(inset: 40)
    }

    @MainActor private func checkScrolling(inset: CGFloat) throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 350),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.toolbar = NSToolbar()
        let host = NSHostingView(rootView: WorkspaceDetail {
            ScrollView {
                Color.red.frame(height: 1200)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { Color.clear.frame(height: inset) }
        .background(Color.black))
        host.sizingOptions = []
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        func findScrollView(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { findScrollView($0) }.first
        }
        let scroll = try XCTUnwrap(findScrollView(host))
        let top = host.bounds.height - window.contentLayoutRect.maxY
        XCTAssertGreaterThan(top, 0)
        let clip = scroll.contentView
        let boundary = top + inset
        XCTAssertEqual(clip.convert(NSPoint.zero, to: nil).y, window.contentLayoutRect.maxY - inset, accuracy: 1)
        let start = clip.bounds.minY
        clip.scroll(to: NSPoint(x: 0, y: start + 100))
        scroll.reflectScrolledClipView(clip)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, start + 100, accuracy: 1)

        // Sample the page itself, before the transparent titlebar draws over it.
        let pixels = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: pixels)
        func red(_ y: CGFloat) throws -> CGFloat {
            let row = Int(y * CGFloat(pixels.pixelsHigh) / host.bounds.height)
            return try XCTUnwrap(pixels.colorAt(x: pixels.pixelsWide / 2, y: row)?.usingColorSpace(.sRGB)).redComponent
        }
        XCTAssertGreaterThan(try red(boundary + 5), 0.8)
        XCTAssertLessThan(try red(boundary - 5), 0.1)
        XCTAssertLessThan(try red(top / 2), 0.1)
    }
}
