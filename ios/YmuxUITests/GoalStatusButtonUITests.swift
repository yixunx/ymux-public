import XCTest

/// The goal page's Mark as Done and Reopen in More, against
/// `ymux-probe --phone-fixture`: screenshots of the bar for before/after comparison (a goal
/// with the More menu, a long title, a subgoal with it, the Reopen state, light and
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
            open("Sort the reading list")
            XCTAssertTrue(app.buttons["goalArtifacts"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["goalMore"].exists)
            XCTAssertFalse(app.buttons["markGoalDone"].exists)
            shot("s01_topbar_" + suffix)
            back()
            open("Reach the Mac over Tailscale")
            XCTAssertTrue(app.buttons["goalMore"].waitForExistence(timeout: 10))
            shot("s02_long_title_" + suffix)
            back()
            open("Order a chain")
            XCTAssertTrue(app.buttons["goalMore"].waitForExistence(timeout: 10))
            shot("s03_subgoal_" + suffix)
            back()
            open("Sort the reading list")
            let mark = goalMenu("markGoalDone")
            XCTAssertTrue(app.buttons["copyGoalLink"].exists)
            shot("s04_mark_done_" + suffix)
            mark.tap()
            until { self.call("/status", ["title": "Sort the reading list"]) == "done" }
            let reopen = goalMenu("reopenGoal")
            shot("s05_reopen_" + suffix)
            reopen.tap()
            until { self.call("/status", ["title": "Sort the reading list"]) == "active" }
            back()
        }
    }
}
