import UIKit
import XCTest
@testable import ymux

/// #261: tables, the reply target, the discussion window and the app icon.
final class MarkdownTableTests: XCTestCase {
    private func plain(_ cells: [AttributedString]) -> [String] { cells.map { String($0.characters) } }

    func testATableIsItsOwnSegmentBetweenText() throws {
        let source = "Before the table.\n\n| Option | Needs |\n|---|:-:|\n| **ATS off** | nothing |\n| HTTPS | `MagicDNS` |\n\nAfter the table."
        let segments = MarkdownText.segments(source)
        XCTAssertEqual(segments.count, 3)
        guard case .text(let before) = segments[0], case .table(let table) = segments[1], case .text(let after) = segments[2] else { return XCTFail("\(segments)") }
        XCTAssertEqual(String(before.characters), "Before the table.")
        XCTAssertEqual(String(after.characters), "After the table.")
        XCTAssertEqual(plain(table.header), ["Option", "Needs"])
        XCTAssertEqual(table.rows.map(plain), [["ATS off", "nothing"], ["HTTPS", "MagicDNS"]])
        XCTAssertEqual(table.alignments, [.leading, .center])
        XCTAssertTrue(table.rows[0][0].runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }, "cells keep inline styles")
        XCTAssertTrue(table.rows[1][1].runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
    }
    func testShortRowsArePaddedAndTwoTablesStaySeparate() throws {
        let source = "| A | B | C |\n|---|---|--:|\n| 1 |\n\n| X |\n|---|\n| y |"
        let tables = MarkdownText.segments(source).compactMap { if case .table(let t) = $0 { t } else { nil } }
        XCTAssertEqual(tables.count, 2)
        XCTAssertEqual(tables[0].rows.map(plain), [["1", "", ""]])
        XCTAssertEqual(tables[0].alignments, [.leading, .leading, .trailing])
        XCTAssertEqual(plain(tables[1].header), ["X"])
    }
    func testTextWithoutATableIsOneSegment() {
        XCTAssertEqual(MarkdownText.segments("# Plan\n\n- one\n- two"), [.text(MarkdownText.attributed("# Plan\n\n- one\n- two"))])
    }
    func testOneLineTextPutsARowOnALine() {
        // Requests and quotes are a single Text; a table there reads row by row.
        XCTAssertEqual(String(MarkdownText.attributed("Pick one:\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\nThanks").characters), "Pick one:\n\nA · B\n1 · 2\n\nThanks")
    }
}

final class MarkdownTableLayoutTests: XCTestCase {
    func testColumnsFitTheirTextUpToAMaximum() throws {
        let segments = MarkdownText.segments("| Step | What I ran |\n|---|---|\n| 1 | `dig studio.tail1234.ts.net @100.100.100.100 and a much longer tail` |")
        guard case .table(let table) = segments.first else { return XCTFail("\(segments)") }
        let widths = MarkdownTableLayout.columnWidths(table)
        XCTAssertEqual(widths[1], MarkdownTableLayout.maxColumn, "a long cell wraps at the maximum")
        XCTAssertLessThan(widths[0], 80, "a short column stays narrow")
        XCTAssertGreaterThanOrEqual(widths[0], MarkdownTableLayout.width(of: table.header[0], bold: true) + 2 * MarkdownTableLayout.padding, "and fits its header")
    }
}

final class ReplyTargetTests: XCTestCase {
    func testAnEmptyReplyBoxAnswersTheFirstOpenRequest() {
        XCTAssertEqual(ReplyTarget.opening(current: nil, requests: ["One", "Two"]), "One")
        XCTAssertEqual(ReplyTarget.opening(current: "Two", requests: ["One", "Two"]), "Two", "a chosen request that's still open stays")
        XCTAssertEqual(ReplyTarget.opening(current: "Gone", requests: ["One"]), "One")
        XCTAssertNil(ReplyTarget.opening(current: nil, requests: []))
    }
    func testARequestThatClosedIsNotSent() {
        XCTAssertEqual(ReplyTarget.valid("One", requests: ["One"]), "One")
        XCTAssertNil(ReplyTarget.valid("One", requests: ["Two"]))
        XCTAssertNil(ReplyTarget.valid(nil, requests: ["One"]))
    }
}

final class DiscussionWindowTests: XCTestCase {
    func testTheTopShowsCachedPostsBeforeAskingTheMac() {
        XCTAssertEqual(DiscussionWindow.step(shown: 30, cached: 75, hasOlder: true), .grow(60))
        XCTAssertEqual(DiscussionWindow.step(shown: 60, cached: 75, hasOlder: false), .grow(75))
        XCTAssertEqual(DiscussionWindow.step(shown: 30, cached: 20, hasOlder: true), .load)
        XCTAssertEqual(DiscussionWindow.step(shown: 75, cached: 75, hasOlder: false), .none)
    }
}

final class AppIconTests: XCTestCase {
    func testTheAppHasThePaperIcon() throws {
        let icons = try XCTUnwrap(Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any], "the app declares an icon")
        let primary = try XCTUnwrap(icons["CFBundlePrimaryIcon"] as? [String: Any])
        XCTAssertEqual(primary["CFBundleIconName"] as? String, "AppIcon")
        let file = try XCTUnwrap((primary["CFBundleIconFiles"] as? [String])?.first)
        let image = try XCTUnwrap(UIImage(named: file, in: .main, with: nil), "the home screen icon is in the app")
        XCTAssertEqual(image.size, CGSize(width: 60, height: 60))
        // The Paper icon: a blue y on a pale page (not the system's blank placeholder).
        let pixels = try XCTUnwrap(image.cgImage?.dataProvider?.data as Data?)
        let bytes = [UInt8](pixels), stride = image.cgImage!.bytesPerRow, bpp = image.cgImage!.bitsPerPixel / 8
        func rgb(_ x: Int, _ y: Int) -> [UInt8] { let i = y * stride + x * bpp; return Array(bytes[i..<i + 3]) }
        let size = image.cgImage!.width
        let mark = rgb(size * 3 / 10, size * 3 / 10), page = rgb(size * 3 / 4, size / 6)
        XCTAssertTrue(mark.contains { $0 > 230 } && mark.contains { $0 < 80 }, "the blue y's arm: \(mark)")
        XCTAssertTrue(page.allSatisfy { $0 > 220 }, "the pale page: \(page)")
    }
}
