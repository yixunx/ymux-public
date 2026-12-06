#if os(macOS)  // runs the page in WKWebView
import AppKit
import WebKit
import XCTest

/// Platform contract behind LedgerWebView's ReadOnlyWebView (#65). WebKit hides
/// the input context of non-editable content, but still discards marked text on
/// its base context when the view resigns first responder. Overriding
/// `_web_superInputContext` keeps that read-only view away from input methods.
@MainActor final class ReadOnlyWebInputContextTests: XCTestCase {
    private final class ReadOnlyProbe: WKWebView {
        @objc func _web_superInputContext() -> NSTextInputContext? { nil }
    }
    private let hook = NSSelectorFromString("_web_superInputContext")

    func testWebKitStillProvidesTheBaseInputContextHook() {
        XCTAssertTrue(WKWebView.instancesRespond(to: hook), "WebKit no longer has _web_superInputContext; the #65 read-only web view override is inert")
    }

    func testNonEditableContentHidesOnlyThePublicInputContext() {
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 100), configuration: WKWebViewConfiguration())
        XCTAssertNil(view.inputContext)
        XCTAssertNotNil(view.perform(hook)?.takeUnretainedValue() as? NSTextInputContext)
    }

    func testOverrideRemovesTheBaseInputContext() {
        let view = ReadOnlyProbe(frame: NSRect(x: 0, y: 0, width: 200, height: 100), configuration: WKWebViewConfiguration())
        XCTAssertNil(view.perform(hook)?.takeUnretainedValue())
        XCTAssertNil(view.inputContext)
    }
}
#endif
