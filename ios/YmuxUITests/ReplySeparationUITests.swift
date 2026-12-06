import XCTest

/// Where one post ends and the next begins (#296, #297), against `ymux-probe --phone-fixture`
/// (docs/ios.md). The fixture's "Reach the Mac over Tailscale" ends with long posts from its
/// lead (a session titled "Goal · <title>", as real leads are), the last asking for something;
/// the owner's reply to that request, quoting it; more lead posts; one of ymux's own lines;
/// the summary. Screenshots are taken in the simulator's current appearance; set it with
/// `xcrun simctl ui <device> appearance dark` before running.
final class ReplySeparationUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        guard let pairing = env["YMUX_PAIRING"], env["YMUX_CONTROL"] != nil, env["YMUX_UNREACHABLE_PAIRING"] == nil else { return }
        app = XCUIApplication()
        app.launchEnvironment["YMUX_RESET"] = "1"
        app.launch()
        let field = app.textFields["pairingLink"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap(); field.typeText(pairing)
        // At the largest text sizes the button is below the keyboard.
        let pair = app.buttons["pairButton"]
        for _ in 0..<4 where !(pair.exists && pair.isHittable) { app.swipeUp() }
        pair.tap()
        let needsYou = app.tabBars.buttons["Needs you"]
        if needsYou.waitForExistence(timeout: 10) { needsYou.tap() }
    }

    /// Screenshots are opt-in (#299): the alignment check runs either way.
    private let shots = ProcessInfo.processInfo.environment["YMUX_SHOTS"] == "1"
    private func shot(_ name: String) {
        guard shots else { return }
        sleep(1)
        let appearance = ProcessInfo.processInfo.environment["YMUX_SHOT_SUFFIX"].map { "_" + $0 } ?? ""
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); attachment.name = name + appearance; attachment.lifetime = .keepAlways; add(attachment)
    }
    private func text(containing value: String) -> XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", value)).firstMatch
    }

    func testPostsAreSeparated() throws {
        try XCTSkipIf(app == nil, "Needs YMUX_PAIRING and YMUX_CONTROL from ymux-probe --phone-fixture")
        let row = app.staticTexts["Reach the Mac over Tailscale"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()
        XCTAssertTrue(text(containing: "I recommend turning ATS off").waitForExistence(timeout: 15))
        shot("separation_newest")
        let reply = text(containing: "Can we skip MagicDNS")
        for _ in 0..<6 {
            guard !(reply.exists && reply.frame.minY > 200) else { break }
            app.swipeDown(velocity: .slow)
        }
        shot("separation_reply_and_event")
        // #297: your reply is as wide as the lead's posts around it: its text starts where theirs does.
        let after = text(containing: "Short update 59")
        XCTAssertTrue(reply.exists && after.exists)
        XCTAssertEqual(reply.frame.minX, after.frame.minX, accuracy: 1, "your reply lines up with the lead's posts")
        guard shots else { return }
        for _ in 0..<2 { app.swipeDown(velocity: .slow) }
        shot("separation_long_lead_posts")
    }
}
