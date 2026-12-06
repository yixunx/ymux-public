import XCTest

/// The phone flow against `ymux-probe --phone-fixture` (docs/ios.md): pair, list,
/// open a goal, reply, then reply while the host is down and see it delivered once
/// when it's back. The fixture's pairing link and control URL come from the
/// environment: YMUX_PAIRING and YMUX_CONTROL (xcodebuild passes TEST_RUNNER_… ones).
final class PhoneFlowUITests: FixtureUITestCase {
    /// The one test that pairs by pasting the link, as a person does.
    override var pairsOnThePairingScreen: Bool { true }

    private func status(contains text: String, timeout: TimeInterval = 20) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@", text)
        return app.descendants(matching: .any).matching(identifier: "status").matching(predicate).firstMatch.waitForExistence(timeout: timeout)
    }

    func testPairReadReplyAndAnOfflineReplyDeliveredOnce() throws {
        XCTAssertTrue(status(contains: "Connected"), "paired and connected")
        XCTAssertTrue(app.staticTexts["Plan the spring beds"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Needs you"].firstMatch.exists)
        app.tabBars.buttons["Goals"].tap()
        XCTAssertTrue(app.staticTexts["Recent"].firstMatch.waitForExistence(timeout: 5))
        shot("01_home_light")

        app.staticTexts["Plan the spring beds"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Progress note 30")).firstMatch.waitForExistence(timeout: 10))
        shot("02_goal_light")

        let online = "From the simulator " + UUID().uuidString.prefix(6)
        let composer = app.textFields["composer"]
        composer.tap(); composer.typeText(online)
        app.buttons["send"].tap()
        let delivered = NSPredicate { _, _ in self.call("/count", ["text": online]) == "1" }
        wait(for: [expectation(for: delivered, evaluatedWith: nil)], timeout: 15)
        XCTAssertTrue(app.staticTexts[online].waitForExistence(timeout: 10), "the reply shows in the discussion")

        // The Mac goes away.
        XCTAssertEqual(call("/stop"), "stopped")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(status(contains: "Offline"), "the app notices")
        shot("03_home_offline")
        app.staticTexts["Plan the spring beds"].firstMatch.tap()
        let offline = "Written offline " + UUID().uuidString.prefix(6)
        composer.tap(); composer.typeText(offline)
        app.buttons["send"].tap()
        XCTAssertTrue(app.staticTexts["Waiting to send"].waitForExistence(timeout: 5))
        shot("04_goal_waiting_to_send")
        XCTAssertEqual(call("/count", ["text": offline]), "0")

        // It comes back: the queued reply goes out once.
        XCTAssertEqual(call("/start"), "started")
        let sent = NSPredicate { _, _ in self.call("/count", ["text": offline]) == "1" }
        wait(for: [expectation(for: sent, evaluatedWith: nil)], timeout: 45)
        XCTAssertTrue(app.staticTexts[offline].waitForExistence(timeout: 15))
        sleep(3)
        XCTAssertEqual(call("/count", ["text": offline]), "1", "delivered exactly once")
        // The queued item gives way to the delivered entry.
        let gone = NSPredicate(format: "exists == false")
        wait(for: [expectation(for: gone, evaluatedWith: app.staticTexts["Waiting to send"])], timeout: 10)

        if Self.shots { XCUIDevice.shared.appearance = .dark }
        _ = call("/post", ["text": "The lead posted while you were looking: **soil test** results are in."])
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "soil test")).firstMatch.waitForExistence(timeout: 10), "live events")
        shot("05_goal_dark")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(status(contains: "Connected"))
        shot("06_home_dark")
        app.buttons["newGoal"].tap()
        XCTAssertTrue(app.textFields["goalTitle"].waitForExistence(timeout: 5))
        shot("07_new_goal_dark")
    }
}
