import XCTest

/// Background goals on the Goals tab (#295), against `ymux-probe --phone-fixture`: the test adds
/// the fixture's background goals over the control port (`/background`); the next test's reset
/// removes them.
/// Goals that work stay in Background, whose header counts them ("Background · 2 running"); a goal
/// with a problem leaves it and its page says why; a run its lead closed with nothing for the user
/// is under Background's closed runs, not in Done. With YMUX_SHOTS=1 light and dark screenshots
/// come first, so the same test also records how an older build showed these goals.
/// Same environment as PhoneFlowUITests.
final class BackgroundGoalsUITests: FixtureUITestCase {
    override var startTab: String? { nil }
    override func prepareFixture() throws { XCTAssertEqual(call("/background", ["on": "1"]), "added") }

    private func connected() -> Bool { status("Connected", timeout: 20) != nil }
    /// Scrolls until the element is on screen; false if it never is.
    @discardableResult private func reveal(_ element: XCUIElement) -> Bool {
        for _ in 0..<10 { guard !(element.exists && element.isHittable) else { break }; app.swipeUp() }
        return element.exists && element.isHittable
    }
    /// Opens a collapsed section from its header.
    private func open(_ section: String) {
        let header = element("section-" + section)
        guard reveal(header) else { return }
        if (header.value as? String) == "Hidden" { header.tap() }
    }

    func testBackgroundGoalsStayQuietWhileWorkingAndSurfaceOnProblems() throws {
        XCTAssertTrue(connected())
        app.tabBars.buttons["Goals"].tap()
        // The list loads rows as they scroll into view.
        sleep(2)
        XCTAssertTrue(reveal(element("goal-Order compost")), "a background goal that needs the user is with the others")
        // The screenshot tour (YMUX_SHOTS=1), before the checks below.
        for (appearance, suffix) in Self.shots ? appearances : [] {
            XCUIDevice.shared.appearance = appearance
            top()
            shot("b01_goals_top_" + suffix)
            open("Background")
            reveal(element("section-Background"))
            shot("b02_background_" + suffix)
            open("Closed runs")
            open("Done")
            reveal(element("section-Done"))
            shot("b03_done_" + suffix)
            top()
            reveal(element("goal-Back up garden photos"))
            element("goal-Back up garden photos").tap()
            shot("b04_problem_page_" + suffix)
            app.navigationBars.buttons.firstMatch.tap()
        }
        XCUIDevice.shared.appearance = .light

        // The header counts the background goals at work: the seedlings run's lead and the sensors' reader.
        top()
        let header = element("section-Background")
        XCTAssertTrue(reveal(header))
        XCTAssertTrue(header.label.contains("2 running"), header.label)
        // Working and busy goals are in Background; the problem goal and the skipped schedule's run aren't.
        XCTAssertTrue(header.label.contains("3 goals"), header.label)
        // The problem goal's page says why it left Background.
        top()
        XCTAssertTrue(reveal(element("goal-Back up garden photos")))
        element("goal-Back up garden photos").tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "lead agent's last turn failed")).firstMatch.waitForExistence(timeout: 10))
        // Once: the failed-turn note says the same, so it isn't repeated above the reason.
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "To retry, reply")).firstMatch.exists)
        // ymux's entry is a quiet line, not a message.
        XCTAssertTrue(element("systemEntry").waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        // The skipped schedule's open run says so.
        top()
        XCTAssertTrue(reveal(element("goal-Garden digest 11-10")))
        element("goal-Garden digest 11-10").tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "skipped")).firstMatch.waitForExistence(timeout: 10))
        app.navigationBars.buttons.firstMatch.tap()
        // Done has the run the user closed, and not the one its lead closed quietly.
        open("Done")
        let done = element("section-Done")
        XCTAssertTrue(reveal(done))
        XCTAssertFalse(done.label.contains("Water the seedlings"))
        open("Closed runs")
        XCTAssertTrue(reveal(element("section-Closed runs")))
        XCTAssertTrue(element("section-Closed runs").label.contains("1 goal"), element("section-Closed runs").label)
    }
}
