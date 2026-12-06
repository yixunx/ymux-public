import XCTest

/// When the Mac can't be reached, the connection icon's sheet says why for each address it tried.
/// Run with YMUX_UNREACHABLE_PAIRING (TEST_RUNNER_…) set to a pairing link the app
/// can't reach, for example `ymux-probe --phone-fixture --host <Tailscale IP> --dns <name>`
/// on a Mac whose MagicDNS name doesn't resolve.
final class OfflineDetailsUITests: XCTestCase {
    func testOfflineShowsWhyEachAddressFailed() throws {
        // Its own run, with a pairing link the app can't reach; skipped in the usual one (#299).
        try XCTSkipIf(ProcessInfo.processInfo.environment["YMUX_UNREACHABLE_PAIRING"] == nil, "Run with TEST_RUNNER_YMUX_UNREACHABLE_PAIRING set to a link the app can't reach")
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment["YMUX_UNREACHABLE_PAIRING"] as String?)
        let app = XCUIApplication(); app.launchEnvironment["YMUX_RESET"] = "1"; app.launch()
        let field = app.textFields["pairingLink"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap(); field.typeText(link); app.buttons["pairButton"].tap()
        let status = app.descendants(matching: .any).matching(identifier: "status").matching(NSPredicate(format: "label BEGINSWITH 'Offline'")).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 30))
        XCTAssertTrue((status.value as? String ?? "").hasPrefix("Details:"), "VoiceOver hears why too")
        status.tap()
        let details = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Details:'")).firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: 30))
        print("YMUXTEST " + details.label)
        if ProcessInfo.processInfo.environment["YMUX_SHOTS"] == "1" {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); shot.name = "08_offline_details"; shot.lifetime = .keepAlways; add(shot)
        }
    }
}
