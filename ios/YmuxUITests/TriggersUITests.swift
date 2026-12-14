import XCTest

/// Script triggers on the phone against `ymux-probe --phone-fixture` with `/triggers` (docs/ios.md):
/// the proposal's link in the goal's request opens its card in the Scheduled tab's Triggers
/// segment; the card shows what changed against the approved version and the full script;
/// Run once runs it on the Mac; Approve and Reject (with a reason) decide exactly that version,
/// and the lead's goal gets the rejection as an event.
final class TriggersUITests: FixtureUITestCase {
    override var startTab: String? { "Needs you" }
    override func prepareFixture() throws { XCTAssertEqual(call("/triggers"), "added") }
    private let goal = "Track seed prices"

    func testApproveRejectAndRunOnceFromThePhone() throws {
        XCTAssertEqual(call("/trigger", ["id": "seed.prices"]), "approved,pending")
        XCTAssertEqual(call("/trigger", ["id": "garden.rain"]), "pending")

        // The proposal is a request on the lead's goal; its link (the middle of the request's text,
        // "seed.prices v…") opens the card in the Scheduled tab. XCUITest doesn't list a Text's links.
        let request = text(containing: "Approve or reject the change to trigger seed.prices v")
        XCTAssertTrue(request.waitForExistence(timeout: 15), "the proposal asks the user")
        shot("t01_request")
        request.tap()

        // The card: a change to the approved version, its diff, then the whole script.
        XCTAssertTrue(app.navigationBars["seed.prices"].waitForExistence(timeout: 10), "the link opens the card in Scheduled")
        XCTAssertTrue(text(containing: "Replaces v").exists)
        XCTAssertTrue(app.staticTexts["Seed prices and stock"].exists)
        XCTAssertTrue(element("triggerDiff").waitForExistence(timeout: 5), "a change shows its diff first")
        XCTAssertTrue(text(containing: "echo \"stock $crop 12\"").exists, "the added line")
        XCTAssertTrue(text(containing: "crops (string_list, required)").exists, "the params")
        XCTAssertTrue(text(containing: "Track seed prices: Tomato seeds cost less than 2.00").exists, "the check waiting on it")
        shot("t02_change_card")
        app.buttons["Script"].tap()
        XCTAssertTrue(element("triggerScript").waitForExistence(timeout: 5))
        shot("t03_script")

        // Run once: it runs on the Mac and shows what it printed; nothing is decided.
        app.swipeUp()
        app.buttons["runTriggerOnce"].tap()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue BEGINSWITH 'crops'")).firstMatch
        if field.waitForExistence(timeout: 5) { field.tap(); field.typeText("tomato") }
        app.buttons["runTriggerNow"].tap()
        XCTAssertTrue(text(containing: "Printed 4 lines").waitForExistence(timeout: 30), "the lines it printed")
        XCTAssertTrue(text(containing: "stock pepper 12").exists)
        shot("t04_run_once")
        app.buttons["Done"].tap()
        XCTAssertEqual(call("/trigger", ["id": "seed.prices"]), "approved,pending", "Run once doesn't decide")

        // Approve: that version runs from now on; the older one is superseded.
        app.buttons["approveTrigger"].tap()
        until { self.call("/trigger", ["id": "seed.prices"]) == "superseded,approved" }
        XCTAssertTrue(app.navigationBars["Scheduled"].waitForExistence(timeout: 10), "back to the list")

        // The other proposal, from the list: reject it with a reason.
        let rain = app.buttons["pendingTrigger-garden.rain"]
        XCTAssertTrue(rain.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pendingTrigger-seed.prices"].exists, "decided")
        shot("t05_list_one_pending")
        rain.tap()
        XCTAssertTrue(text(containing: "New trigger").waitForExistence(timeout: 10))
        XCTAssertFalse(element("triggerDiff").exists, "a new trigger has nothing to diff")
        XCTAssertTrue(text(containing: "Host environment passed to the script").exists)
        XCTAssertTrue(text(containing: "WEATHER_API_KEY, WEATHER_REGION").exists)
        shot("t06_new_card")
        app.swipeUp()
        app.buttons["rejectTrigger"].tap()
        // The alert's field (an alert's text field doesn't keep its identifier).
        let reason = app.alerts.textFields.firstMatch
        XCTAssertTrue(reason.waitForExistence(timeout: 5), "asks for a reason")
        reason.tap(); reason.typeText("Use the weather service we already have")
        shot("t07_reject_reason")
        app.alerts.buttons["Reject"].tap()
        until { self.call("/trigger", ["id": "garden.rain"]) == "rejected reason=Use the weather service we already have" }
        until { self.call("/trigger-events", ["title": self.goal]) == "1" }
        XCTAssertTrue(app.staticTexts["Rejected and revoked"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Waiting for your approval"].exists)
        shot("t08_list_after")
    }
}
