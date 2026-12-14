#if os(macOS)
import XCTest
import AppKit
@testable import YmuxMac

/// A text view asks to hide the pointer at every key; only the requests that could change
/// something reach the window server.
@MainActor final class TypingPointerTests: XCTestCase {
    func testARepeatedHideIsSkippedUntilThePointerMoves() {
        var requests = TypingPointer.Requests()
        let here = NSPoint(x: 100, y: 200)
        XCTAssertTrue(requests.send(hide: true, at: here, now: 10))
        XCTAssertFalse(requests.send(hide: true, at: here, now: 10.03))
        XCTAssertFalse(requests.send(hide: true, at: here, now: 11.9))
        // The pointer moved, so it shows again: hide it.
        XCTAssertTrue(requests.send(hide: true, at: NSPoint(x: 101, y: 200), now: 12))
        XCTAssertFalse(requests.send(hide: true, at: NSPoint(x: 101, y: 200), now: 12.1))
    }

    func testTheRequestIsRenewedAfterTwoSeconds() {
        var requests = TypingPointer.Requests()
        let here = NSPoint(x: 5, y: 5)
        XCTAssertTrue(requests.send(hide: true, at: here, now: 0))
        XCTAssertFalse(requests.send(hide: true, at: here, now: 1.99))
        XCTAssertTrue(requests.send(hide: true, at: here, now: 2))
        XCTAssertFalse(requests.send(hide: true, at: here, now: 2.5))
    }

    /// A click, scroll or app switch may show the pointer without moving it; showing it on
    /// purpose is always passed on.
    func testResetsAndShowingAreSentOn() {
        var requests = TypingPointer.Requests()
        let here = NSPoint(x: 5, y: 5)
        XCTAssertTrue(requests.send(hide: true, at: here, now: 0))
        requests.reset()
        XCTAssertTrue(requests.send(hide: true, at: here, now: 0.1))
        XCTAssertTrue(requests.send(hide: false, at: here, now: 0.2))
        XCTAssertTrue(requests.send(hide: true, at: here, now: 0.3))
        XCTAssertFalse(requests.send(hide: true, at: here, now: 0.4))
    }
}
#endif
