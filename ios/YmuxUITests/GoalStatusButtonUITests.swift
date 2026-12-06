import XCTest

/// The goal page's Mark as Done and Reopen in the navigation bar (#288), against
/// `ymux-probe --phone-fixture`: screenshots of the bar for before/after comparison (a goal
/// with the More menu, a long title, a subgoal without it, the Reopen state, light and
/// dark), and what VoiceOver and the other tests rely on. Same environment as
/// PhoneFlowUITests (YMUX_PAIRING, YMUX_CONTROL).
final class GoalStatusButtonUITests: FixtureUITestCase {
    override var startTab: String? { nil }

    /// The whole screen and, zoomed, the navigation bar, with the bar's buttons' frames.
    override func shot(_ name: String) {
        guard Self.shots else { return }
        sleep(1)
        let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); screen.name = name; screen.lifetime = .keepAlways; add(screen)
        let bar = app.navigationBars.firstMatch
        let crop = XCTAttachment(screenshot: bar.screenshot()); crop.name = name + "_bar"; crop.lifetime = .keepAlways; add(crop)
        let frames = bar.buttons.allElementsBoundByIndex.map { "\($0.identifier) '\($0.label)' \($0.frame)" }.joined(separator: "\n")
        let text = XCTAttachment(string: frames); text.name = name + "_frames"; text.lifetime = .keepAlways; add(text)
    }
    private func connected() -> Bool {
        let ok = app.descendants(matching: .any).matching(identifier: "status").matching(NSPredicate(format: "label CONTAINS %@", "Connected")).firstMatch.waitForExistence(timeout: 20)
        if ok { app.tabBars.buttons["Goals"].tap() }
        return ok
    }
    private func open(_ title: String) {
        let row = app.staticTexts[title].firstMatch
        for _ in 0..<6 { guard !row.isHittable else { break }; app.swipeUp() }
        row.tap()
    }

    func testStatusButtonScreens() throws {
        XCTAssertTrue(connected())
        for (appearance, suffix) in appearances {
            XCUIDevice.shared.appearance = appearance
            // A top-level open goal: More and Mark as Done.
            open("Sort the reading list")
            let markDone = app.buttons["markGoalDone"]
            XCTAssertTrue(markDone.waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["goalMore"].exists)
            shot("s01_mark_done_" + suffix)
            back()
            // A long title, as in the issue.
            open("Reach the Mac over Tailscale")
            XCTAssertTrue(app.buttons["markGoalDone"].waitForExistence(timeout: 10))
            shot("s02_long_title_" + suffix)
            back()
            // A subgoal: no More menu, Mark as Done alone.
            open("Order a chain")
            XCTAssertTrue(app.buttons["markGoalDone"].waitForExistence(timeout: 10))
            XCTAssertFalse(app.buttons["goalMore"].exists)
            shot("s03_subgoal_" + suffix)
            back()
            // Done: Reopen (and no More menu, which is for open goals).
            open("Sort the reading list")
            XCTAssertTrue(app.buttons["markGoalDone"].waitForExistence(timeout: 10))
            app.buttons["markGoalDone"].tap()
            until { self.call("/status", ["title": "Sort the reading list"]) == "done" }
            XCTAssertTrue(app.buttons["reopenGoal"].waitForExistence(timeout: 10))
            shot("s04_reopen_" + suffix)
            app.buttons["reopenGoal"].tap()
            until { self.call("/status", ["title": "Sort the reading list"]) == "active" }
            XCTAssertTrue(app.buttons["markGoalDone"].waitForExistence(timeout: 10))
            back()
        }
    }
}
