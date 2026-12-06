import AppKit
import XCTest
@testable import YmuxCanvas

/// #193: when the reply box grows after taking focus, the input system is told
/// once the move settles, so the input-source icon follows the caret.
@MainActor final class AttachmentEditorGeometryTests: XCTestCase {
    func testMovesWhileFocusedAreReportedOnceTheySettle() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let scroll = AttachmentScrollView(frame: NSRect(x: 10, y: 10, width: 300, height: 30))
        let text = AttachmentTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 30))
        scroll.documentView = text
        window.contentView?.addSubview(scroll)
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(AttachmentTextView.settleDelay + 0.2)) }

        // Without focus nothing is reported.
        scroll.setFrameSize(NSSize(width: 300, height: 60)); settle()
        XCTAssertEqual(text.geometryNotices, 0)
        XCTAssertTrue(window.makeFirstResponder(text))
        try XCTSkipIf(text.inputContext == nil, "no input context in this test environment")
        // The box grows in several animation steps: one report, after the last.
        for height in stride(from: 60.0, through: 120.0, by: 15.0) { scroll.setFrame(NSRect(x: 10, y: 130 - height, width: 300, height: height), display: false) }
        XCTAssertEqual(text.geometryNotices, 0, "not while it's still moving")
        settle()
        XCTAssertEqual(text.geometryNotices, 1)
        // Losing focus mid-move ends it without a late report.
        scroll.setFrameSize(NSSize(width: 300, height: 30))
        window.makeFirstResponder(nil); settle()
        XCTAssertEqual(text.geometryNotices, 1)
    }
}

private extension NSScrollView {
    func setFrame(_ rect: NSRect, display: Bool) { setFrameOrigin(rect.origin); setFrameSize(rect.size) }
}
