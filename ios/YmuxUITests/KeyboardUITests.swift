import XCTest

/// The keyboard can always be put away (#283), against `ymux-probe --phone-fixture`: a swipe
/// down over the discussion hides it, as in Messages, on the Manager tab and on a goal page,
/// and sending a message hides it. With the keyboard down the tab bar is back and works.
/// Same environment as PhoneFlowUITests.
final class KeyboardUITests: FixtureUITestCase {
    override var startTab: String? { nil }

    private func within(_ timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) -> Bool {
        XCTWaiter().wait(for: [expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)], timeout: timeout) == .completed
    }
    private var keyboardUp: Bool { app.keyboards.firstMatch.exists }

    /// Taps the composer and types, so the keyboard is up.
    private func type(_ text: String, into composer: XCUIElement) {
        XCTAssertTrue(composer.waitForExistence(timeout: 15))
        composer.tap(); composer.typeText(text)
        XCTAssertTrue(within { self.keyboardUp }, "the keyboard is up")
    }

    /// A finger dragged down the discussion, from its upper part to the bottom of the screen,
    /// through the keyboard: how one puts the keyboard away in Messages.
    private func swipeDownOverDiscussion() {
        let window = app.windows.firstMatch
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
    }

    func testSwipeDownHidesTheKeyboardOnTheManagerTab() throws {
        XCTAssertTrue(app.navigationBars["Goal manager"].waitForExistence(timeout: 20), "opens on the Manager tab")
        let composer = app.textFields["managerComposer"]
        type("Half a thought", into: composer)
        shot("k01_manager_keyboard_up")

        swipeDownOverDiscussion()
        let hidden = within { !self.keyboardUp }
        shot("k02_manager_after_swipe_down")
        XCTAssertTrue(hidden, "a swipe down hides the keyboard")
        XCTAssertEqual(composer.value as? String, "Half a thought", "what's typed stays")

        // The tab bar is back, and it works.
        let goals = app.tabBars.buttons["Goals"]
        XCTAssertTrue(goals.isHittable, "the tab bar can be tapped")
        goals.tap()
        XCTAssertTrue(app.navigationBars["Goals"].waitForExistence(timeout: 5), "switched to Goals")
    }

    func testSendingHidesTheKeyboardOnTheManagerTab() throws {
        XCTAssertTrue(app.navigationBars["Goal manager"].waitForExistence(timeout: 20), "opens on the Manager tab")
        let message = "Keyboard check " + UUID().uuidString.prefix(4)
        type(message, into: app.textFields["managerComposer"])
        app.buttons["managerSend"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", message)).firstMatch.waitForExistence(timeout: 10))
        let hidden = within { !self.keyboardUp }
        shot("k03_manager_after_send")
        XCTAssertTrue(hidden, "sending hides the keyboard")
        let needsYou = app.tabBars.buttons["Needs you"]
        XCTAssertTrue(needsYou.isHittable, "the tab bar can be tapped")
        needsYou.tap()
        XCTAssertTrue(app.navigationBars["Needs you"].waitForExistence(timeout: 5), "switched to Needs you")
    }

    func testSwipeDownHidesTheKeyboardOnAGoalPage() throws {
        let goalsTab = app.tabBars.buttons["Goals"]
        XCTAssertTrue(goalsTab.waitForExistence(timeout: 20))
        goalsTab.tap()
        let row = app.staticTexts["Reach the Mac over Tailscale"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()
        let composer = app.textFields["composer"]
        type("Not sent yet", into: composer)
        shot("k04_goal_keyboard_up")

        swipeDownOverDiscussion()
        let hidden = within { !self.keyboardUp }
        shot("k05_goal_after_swipe_down")
        XCTAssertTrue(hidden, "a swipe down hides the keyboard")
        XCTAssertEqual(composer.value as? String, "Not sent yet", "what's typed stays")
    }
}
