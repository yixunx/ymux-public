import XCTest

/// A goal that needs the user while an agent works on it (#293) shows both, as the Mac's sidebar
/// does, on the Goals and Needs you tabs and on the goal page, against `ymux-probe --phone-fixture`:
/// "Prune the roses" (its lead has a turn), "Install the rain gauge" (a worker of its subgoal
/// "Mount the bracket" has one; the subgoal is working only) and "Plan the spring beds" (needs
/// you, nothing running: as before). The test adds the first three over the control port; the
/// next test's reset removes them. Light and dark screenshots with YMUX_SHOTS=1.
/// Same environment as PhoneFlowUITests.
final class NeedsYouWorkingUITests: FixtureUITestCase {
    override var startTab: String? { nil }
    override func prepareFixture() throws { XCTAssertEqual(call("/needs-you-working", ["on": "1"]), "added") }

    private func connected() -> Bool { status("Connected", timeout: 20) != nil }
    /// The Goals tab's row for a goal, scrolled into view.
    private func row(_ title: String) -> XCUIElement {
        let row = app.descendants(matching: .any)["goal-" + title].firstMatch
        for _ in 0..<8 { guard !row.isHittable else { break }; app.swipeUp() }
        XCTAssertTrue(row.isHittable, title)
        return row
    }
    /// The status words a row or the goal page shows, e.g. "Needs you · Agent working".
    private func says(_ element: XCUIElement, _ text: String) -> Bool {
        element.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists
    }

    func testNeedsYouGoalsShowWhenAnAgentIsWorking() throws {
        XCTAssertTrue(connected())
        for (appearance, suffix) in appearances {
            XCUIDevice.shared.appearance = appearance
            app.tabBars.buttons["Goals"].tap()
            // The fixture's #293 goals sort last in Recent, so this shows them together.
            let roses = row("Prune the roses")
            shot("w01_goals_" + suffix)
            XCTAssertTrue(says(roses, "Needs you · Agent working"), "its lead is in a turn")
            XCTAssertTrue(says(row("Install the rain gauge"), "Needs you · Agent working"), "a worker of its subgoal is in a turn")
            let beds = row("Plan the spring beds")
            XCTAssertTrue(says(beds, "Needs you") && !says(beds, "Agent working"), "nothing running: as before")
            let bracket = row("Mount the bracket")
            XCTAssertTrue(says(bracket, "Working") && !says(bracket, "Needs you"), "working only: as before")
            shot("w02_goals_others_" + suffix)

            // The goal page's header.
            row("Prune the roses").tap()
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Needs you · Agent working · Rose lead")).firstMatch.waitForExistence(timeout: 10))
            shot("w03_goal_page_" + suffix)
            back()
            row("Plan the spring beds").tap()
            XCTAssertTrue(app.staticTexts["Choose between **tomatoes** and peppers for bed 2"].firstMatch.waitForExistence(timeout: 10)
                          || app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Choose between")).firstMatch.waitForExistence(timeout: 10))
            XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Agent working")).firstMatch.exists, "nothing running on it")
            shot("w04_goal_page_needs_you_only_" + suffix)
            back()

            // Needs you tab: each request says when an agent of its goal is working.
            app.tabBars.buttons["Needs you"].tap()
            let request = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Say which bushes to keep")).firstMatch
            for _ in 0..<8 { guard !request.isHittable else { break }; app.swipeUp() }
            XCTAssertTrue(request.isHittable)
            shot("w05_needs_you_" + suffix)
            XCTAssertTrue(says(request, "Agent working"))
            let quiet = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Confirm the watering schedule")).firstMatch
            XCTAssertTrue(quiet.exists && !says(quiet, "Agent working"), "nothing running on its goal")
            top()
        }
    }

    /// A goal page ends with "Agent working…" while its dot has the green ring (#302), as the
    /// Manager tab ends with "Working…", and not otherwise. `/turn` ends or starts a lead's turn.
    func testGoalPageSaysWhileAnAgentIsWorking() throws {
        XCTAssertTrue(connected())
        let line = element("goalWorking")
        app.tabBars.buttons["Goals"].tap()
        row("Prune the roses").tap()
        XCTAssertTrue(line.waitForExistence(timeout: 10), "its lead is in a turn")
        XCTAssertTrue(line.label.contains("Agent working"), line.label)
        let post = text(containing: "checking each bush for disease")
        XCTAssertTrue(line.isHittable && line.frame.minY > post.frame.maxY, "under the newest post, in view")
        shot("r01_working_" + suffix)
        XCTAssertEqual(call("/turn", ["session": "Rose lead", "on": "0"]), "idle")
        XCTAssertTrue(line.waitForNonExistence(timeout: 10), "gone once the turn ends")
        XCTAssertFalse(text(containing: "Agent working").exists, "and the header says so too")
        shot("r02_not_working_" + suffix)
        XCTAssertEqual(call("/turn", ["session": "Rose lead", "on": "1"]), "running")
        XCTAssertTrue(line.waitForExistence(timeout: 10) && line.isHittable, "back, in view, with the next turn")
        back()
        // A worker of its subgoal is in a turn: the ring shows, so the line does too.
        row("Install the rain gauge").tap()
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        back()
        row("Plan the spring beds").tap()
        XCTAssertTrue(text(containing: "Choose between").waitForExistence(timeout: 10))
        XCTAssertFalse(line.exists, "nothing running on it")
    }

    /// The line comes and goes without moving what you're reading (#302): at the newest post of
    /// a long discussion it shows in view, and scrolled up it doesn't shift the posts on screen.
    func testTheWorkingLineDoesNotMoveTheDiscussion() throws {
        XCTAssertTrue(connected())
        let line = element("goalWorking"), lead = "Goal · Reach the Mac over Tailscale"
        app.tabBars.buttons["Goals"].tap()
        row("Reach the Mac over Tailscale").tap()
        let newest = text(containing: "I recommend turning ATS off")
        XCTAssertTrue(newest.waitForExistence(timeout: 10))
        XCTAssertFalse(line.exists, "its lead is idle")
        XCTAssertEqual(call("/turn", ["session": lead, "on": "1"]), "running")
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        until { line.isHittable && newest.isHittable }
        shot("r03_long_working_" + suffix)
        XCTAssertEqual(call("/turn", ["session": lead, "on": "0"]), "idle")
        XCTAssertTrue(line.waitForNonExistence(timeout: 10))
        until { newest.isHittable }

        // Scrolled up: a post in the middle of the screen stays where it is.
        for _ in 0..<2 { app.swipeDown(velocity: .slow) }
        sleep(1)
        let middle = app.windows.firstMatch.frame.midY
        let label = try XCTUnwrap(try app.snapshot().children.flatMap(Self.texts).first { $0.frame.minY < middle && $0.frame.maxY > middle - 100 && !$0.label.isEmpty }?.label)
        let reading = app.staticTexts.matching(NSPredicate(format: "label == %@", label)).firstMatch, before = reading.frame
        for on in ["1", "0", "1"] {
            XCTAssertEqual(call("/turn", ["session": lead, "on": on]), on == "1" ? "running" : "idle")
            XCTAssertTrue(on == "1" ? line.waitForExistence(timeout: 10) : line.waitForNonExistence(timeout: 10))
            sleep(1)
            XCTAssertEqual(reading.frame.minY, before.minY, accuracy: 1, "turn \(on): the post stayed put")
        }
        // Back at the newest post, a turn that starts shows its line in view.
        XCTAssertEqual(call("/turn", ["session": lead, "on": "0"]), "idle")
        XCTAssertTrue(line.waitForNonExistence(timeout: 10))
        for _ in 0..<4 { app.swipeUp() }
        sleep(1)
        XCTAssertEqual(call("/turn", ["session": lead, "on": "1"]), "running")
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        until(5) { line.isHittable }
        shot("r04_long_back_at_newest_" + suffix)
    }

    private var suffix: String { Self.shotSuffix ?? "light" }
    private static func texts(_ node: XCUIElementSnapshot) -> [XCUIElementSnapshot] {
        (node.elementType == .staticText ? [node] : []) + node.children.flatMap(texts)
    }
}
