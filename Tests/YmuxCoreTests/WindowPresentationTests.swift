#if os(macOS)
import AppKit
import XCTest
@testable import YmuxMac

final class WindowPresentationTests: XCTestCase {
    func testOnlyOneEnablesBackgroundPresentationOutsideProduction() {
        XCTAssertFalse(WindowPresentation.staysBehind(in: [:], channel: "development"))
        for value in ["", "0", "true"] {
            XCTAssertFalse(WindowPresentation.staysBehind(in: ["YMUX_STAY_BEHIND": value], channel: "development"))
        }
        let enabled = ["YMUX_STAY_BEHIND": "1"]
        XCTAssertTrue(WindowPresentation.staysBehind(in: enabled, channel: "development"))
        XCTAssertTrue(WindowPresentation.staysBehind(in: enabled, channel: nil))
        XCTAssertFalse(WindowPresentation.staysBehind(in: enabled, channel: "release"))
    }

    func testOnlyInactiveBackgroundDevSuppressesAuxiliaryFocus() {
        XCTAssertFalse(WindowPresentation.allowsAuxiliaryFocus(staysBehind: true, active: false))
        XCTAssertTrue(WindowPresentation.allowsAuxiliaryFocus(staysBehind: true, active: true))
        XCTAssertTrue(WindowPresentation.allowsAuxiliaryFocus(staysBehind: false, active: false))
        XCTAssertTrue(WindowPresentation.allowsAuxiliaryFocus(staysBehind: false, active: true))
    }

    @MainActor func testAuxiliaryWindowsCheckFocusBeforeFirstPresentation() {
        let app = NSApplication.shared
        let rect = NSRect(x: -5000, y: -5000, width: 200, height: 100)
        let settings = AuxiliaryWindow(contentRect: rect, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let panel = AuxiliaryPanel(contentRect: rect, styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        let eligible = !WindowPresentation.staysBehind || app.isActive
        for window in [settings as NSWindow, panel] {
            XCTAssertEqual(window.canBecomeKey, eligible)
            window.contentView = NSTextField()
            XCTAssertEqual(window.canBecomeKey, eligible)
            if !eligible { XCTAssertFalse(window.canBecomeMain) }
            XCTAssertFalse(window.isVisible)
            XCTAssertFalse(window.isKeyWindow)
        }
    }

    func testBackgroundQuitAndPhoneRestartNeverAskOnThisMac() {
        XCTAssertTrue(WindowPresentation.shouldConfirmQuit(remote: false, staysBehind: false))
        XCTAssertFalse(WindowPresentation.shouldConfirmQuit(remote: false, staysBehind: true))
        XCTAssertFalse(WindowPresentation.shouldConfirmQuit(remote: true, staysBehind: false))
        XCTAssertFalse(WindowPresentation.shouldConfirmQuit(remote: true, staysBehind: true))
    }

    func testOnlyUserInitiatedPresentationCanTakeFocusInBackgroundMode() {
        XCTAssertTrue(WindowPresentation.automatic.allowsKeyWindow(staysBehind: false))
        XCTAssertTrue(WindowPresentation.userInitiated.allowsKeyWindow(staysBehind: false))
        XCTAssertFalse(WindowPresentation.automatic.allowsKeyWindow(staysBehind: true))
        XCTAssertTrue(WindowPresentation.userInitiated.allowsKeyWindow(staysBehind: true))
    }
}
#endif
