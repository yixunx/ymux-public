import SwiftUI
import XCTest
@testable import YmuxApp

final class InboxScopeLabelTests: XCTestCase {
    @MainActor func testChevronStaysCenteredAndVisibleWhenTitleTruncates() throws {
        _ = NSApplication.shared
        // At 2x the trailing symbol is separated from the text by several empty columns.
        // Compare visible ink, since a low glyph can have a perfectly centered text frame.
        for title in ["All goals", "Project planning and development for the next quarter"] {
            let renderer = ImageRenderer(content: InboxScopeLabel(title: title).frame(width: 140))
            renderer.scale = 2
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            let ink = (0..<image.pixelsWide).map { x in
                (0..<image.pixelsHigh).filter { y in (image.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.25 }
            }
            let end = try XCTUnwrap(ink.lastIndex { !$0.isEmpty })
            let gap = try XCTUnwrap(ink[...end].lastIndex { $0.isEmpty })
            // A truncated title alone ends in a dot of the ellipsis.
            XCTAssertGreaterThan(CGFloat(end - gap) / renderer.scale, 5, title)
            func center(_ columns: ArraySlice<[Int]>) throws -> CGFloat {
                let rows = columns.joined()
                let bounds = try XCTUnwrap(rows.min()) + XCTUnwrap(rows.max())
                return CGFloat(bounds) / 2 / renderer.scale
            }
            XCTAssertEqual(try center(ink[..<gap]), try center(ink[gap...]), accuracy: 1.5, title)
        }
    }
}
