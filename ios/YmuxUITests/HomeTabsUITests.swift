import XCTest

/// The home screen's tabs (#266) against `ymux-probe --phone-fixture`: Needs you, Goals
/// and Scheduled switched at the bottom, the connection as an icon (connected, offline and
/// back), and a scheduled goal's Run Now creating its goal once. Same environment as
/// PhoneFlowUITests (YMUX_PAIRING, YMUX_CONTROL).
final class HomeTabsUITests: FixtureUITestCase {
    private func tab(_ name: String) { app.tabBars.buttons[name].tap() }

    func testTabsConnectionIconAndRunNow() throws {
        // Connected: an icon, no line of text in the list.
        let connected = try XCTUnwrap(status("Connected to "), "the icon says it's connected")
        XCTAssertTrue(app.navigationBars.firstMatch.frame.contains(CGPoint(x: connected.frame.midX, y: connected.frame.midY)), "in the top bar")
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Connected to'")).firstMatch.exists, "no status line")

        // Needs you is its own tab, first. The test adds its own request, since other tests answer the
        // fixture's, on a goal whose activity PhoneActionsUITests' ordering check doesn't compare.
        let request = "Pick a day for the movers " + UUID().uuidString.prefix(4)
        XCTAssertEqual(call("/request", ["goal": "Move house", "text": request]), "added")
        XCTAssertTrue(app.navigationBars["Needs you"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[request].waitForExistence(timeout: 10), "a new request shows live")
        XCTAssertFalse(app.staticTexts["Recent"].exists, "no goal sections here")
        // The tab's badge shows in the screenshot; iOS 26 doesn't expose it to XCUITest.
        shot("c01_needs_you")

        tab("Goals")
        XCTAssertTrue(app.staticTexts["Recent"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Starred"].exists)
        XCTAssertFalse(app.staticTexts[request].exists, "requests stay in their tab")
        shot("c02_goals")

        // A goal page hides the tab bar, so the composer keeps its place.
        app.staticTexts["Plan the spring beds"].firstMatch.tap()
        XCTAssertTrue(app.textFields["composer"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.tabBars.firstMatch.isHittable, "no tab bar on a goal page")
        app.navigationBars.buttons.firstMatch.tap()

        // Scheduled: the Mac's list, and Run Now.
        tab("Scheduled")
        let weekly = "Weekly garden check {{timestamp}}"
        XCTAssertTrue(app.staticTexts[weekly].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Water the seedlings"].exists && app.staticTexts["Plan the autumn bulbs"].exists)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Every Monday and Thursday at 09:00 · next '")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Every day at 07:30 · paused'")).firstMatch.exists, "paused")
        shot("c03_scheduled")
        XCTAssertEqual(call("/runs", ["title": "Weekly garden check"]), "0/0")
        app.buttons["runNow-" + weekly].tap()
        XCTAssertTrue(app.staticTexts["Create “\(weekly)” now?"].waitForExistence(timeout: 5), "asks first")
        shot("c04_run_now_confirm")
        XCTAssertEqual(call("/runs", ["title": "Weekly garden check"]), "0/0", "nothing until confirmed")
        // The dialog's Run Now, not a row's.
        app.buttons.matching(NSPredicate(format: "label == 'Run Now' AND NOT (identifier BEGINSWITH 'runNow-')")).firstMatch.tap()
        until { self.call("/runs", ["title": "Weekly garden check"]) == "1/1" }
        let created = app.buttons["lastRunGoal-" + weekly]
        XCTAssertTrue(created.waitForExistence(timeout: 15), "the row links the goal it created")
        XCTAssertTrue(created.label.hasPrefix("Weekly garden check 20"), created.label)
        shot("c05_scheduled_after_run")
        XCTAssertEqual(call("/runs", ["title": "Weekly garden check"]), "1/1", "created once")
        created.tap()
        XCTAssertTrue(app.textFields["composer"].waitForExistence(timeout: 10), "opens the new goal")
        shot("c06_created_goal")
        app.navigationBars.buttons.firstMatch.tap()

        // Offline: the icon changes; its sheet says why.
        XCTAssertEqual(call("/stop"), "stopped")
        XCTAssertNotNil(status("Offline", timeout: 30), "the icon says it's offline")
        XCTAssertFalse(app.buttons["runNow-" + weekly].isEnabled, "Run Now needs the Mac")
        tab("Goals")
        shot("c07_goals_offline")
        try XCTUnwrap(status("Offline")).tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Offline'")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Unpair"].exists)
        shot("c08_connection_sheet_offline")
        XCTAssertEqual(call("/start"), "started")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Connected to'")).firstMatch.waitForExistence(timeout: 45), "the sheet follows the connection")
        shot("c09_connection_sheet_connected")
        app.buttons["Done"].tap()
        XCTAssertNotNil(status("Connected to "))
        inDark {
            shot("c10_goals_dark")
            tab("Scheduled"); shot("c11_scheduled_dark")
        }
    }
}
