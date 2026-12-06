#if os(macOS)
import AppKit
import XCTest
import YmuxMac

@MainActor final class MouseGestureWindowTests: XCTestCase {
    private func window() -> MouseGestureWindow {
        _ = NSApplication.shared
        let window = MouseGestureWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                                        styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    @discardableResult
    private func send(_ type: NSEvent.EventType, to window: NSWindow, timestamp: TimeInterval? = nil) throws -> NSEvent {
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 80, y: 80),
                                                   modifierFlags: [], timestamp: timestamp ?? ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
        window.sendEvent(event)
        return event
    }

    func testLayoutWaitsForReleaseAndDoesNotFollowAnotherWindow() async throws {
        let window = window()
        let other = self.window()
        defer { window.close(); other.close() }
        var released = false
        XCTAssertFalse(window.afterMouseGesture { XCTFail("There is no press") })
        let old = ProcessInfo.processInfo.systemUptime - NSEvent.doubleClickInterval - 1
        try send(.leftMouseDown, to: window, timestamp: old)
        XCTAssertTrue(window.afterMouseGesture { released = true })
        try send(.leftMouseUp, to: other)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(released)
        try send(.leftMouseUp, to: window)
        XCTAssertFalse(released, "AppKit must finish dispatching mouseUp before changing layout")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(released)
        XCTAssertFalse(window.afterMouseGesture { XCTFail("The press has ended") })
    }

    func testFollowingPressKeepsLayoutStableForDoubleClick() async throws {
        let window = window()
        defer { window.close() }
        var released = false
        try send(.leftMouseDown, to: window)
        XCTAssertTrue(window.afterMouseGesture { released = true })
        try send(.leftMouseUp, to: window)
        try send(.leftMouseDown, to: window)
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.15))
        XCTAssertFalse(released, "The second down is still waiting for its mouseUp")
        try send(.leftMouseUp, to: window)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(released)
    }

    func testBlankClickCanReleaseImmediatelyButAStaleHitCannot() throws {
        let window = window()
        defer { window.close() }
        try send(.leftMouseDown, to: window)
        var released = false
        XCTAssertTrue(window.afterMouseGesture { released = true })
        let firstRelease = try send(.leftMouseUp, to: window)
        try send(.leftMouseDown, to: window)
        window.finishBlankClick(firstRelease)
        XCTAssertFalse(released)
        let secondRelease = try send(.leftMouseUp, to: window)
        XCTAssertFalse(released)
        window.finishBlankClick(secondRelease)
        XCTAssertTrue(released)
    }

    func testLosingKeyWindowCancelsTheHold() throws {
        let window = window()
        defer { window.close() }
        try send(.leftMouseDown, to: window)
        var released = false
        XCTAssertTrue(window.afterMouseGesture { released = true })
        window.resignKey()
        XCTAssertTrue(released)
        XCTAssertFalse(window.holdsMouseGestureLayout)
    }
}
#endif
