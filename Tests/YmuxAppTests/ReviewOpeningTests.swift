import AppKit
import SwiftUI
import XCTest
@testable import YmuxApp
@testable import YmuxCore

final class ReviewOpeningTests: XCTestCase {
    private func guide() -> ReviewGuide {
        var guide = ReviewGuide(goalID: "goal", worktree: "/fixture")
        let code = ReviewStep(title: "Code", explanation: "Code", refs: [.init(unit: "unit")])
        let text = ReviewStep(title: "Notes", explanation: "Notes", refs: [])
        guide.versions = [.init(number: 1, base: "base", head: "head", summary: "Summary", leastCertain: "", notVerified: "",
                                steps: [code, text], authorID: "lead")]
        return guide
    }

    @MainActor func testFirstFrameHasACircleBeforeTheCodeCanBeMarkedViewed() throws {
        _ = NSApplication.shared
        let pending = try XCTUnwrap(ReviewPresentation(guide: guide(), version: 1))
        let code = pending.steps[0], text = pending.steps[1]
        XCTAssertFalse(code.canMarkViewed)
        XCTAssertTrue(text.canMarkViewed)

        // Render the native control. A frame with just the reserved padding must fail.
        func render<V: View>(_ view: V) throws -> Data {
            let renderer = ImageRenderer(content: view.frame(width: 24, height: 24))
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            return try XCTUnwrap(image.representation(using: .png, properties: [:]))
        }
        let mark = ReviewViewedControl(viewed: code.viewed, number: code.number, toggle: nil)
        let circle = Image(systemName: "circle").foregroundStyle(.secondary).frame(width: 20, height: 20)
        XCTAssertEqual(try render(mark), try render(circle))
        XCTAssertNotEqual(try render(mark), try render(ReviewViewedControl(viewed: nil, number: nil, toggle: nil)))
    }

    @MainActor func testSlowReadStatusDescribesTheCurrentPhase() throws {
        let guide = guide()
        let pending = try XCTUnwrap(ReviewPresentation(guide: guide, version: 1))
        XCTAssertEqual(NextReviewPage.readStatus(pending), "Reading checkout…")
        var source = pending.source
        let cached = NextReviewPage.readStatus(ReviewPresentation(guide: guide, source: source))
        XCTAssertTrue(cached.contains(source.loadedAt.formatted(date: .omitted, time: .shortened)))
        source.workingTreePending = true
        XCTAssertEqual(NextReviewPage.readStatus(ReviewPresentation(guide: guide, source: source)), "Checking for uncommitted changes…")
    }
}
