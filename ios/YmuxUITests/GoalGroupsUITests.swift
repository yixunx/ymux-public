import XCTest

/// The Mac's sidebar groups on the Goals tab (#373), against `ymux-probe --phone-fixture`, whose
/// Starred group was made from stars as an upgrade makes it, beside a Home group: each group is a
/// section of its own in the Mac's order, opens and closes from its header, follows a rename on
/// the Mac, and a goal page's More menu moves the goal into a group or out of it.
/// Same environment as PhoneFlowUITests.
final class GoalGroupsUITests: FixtureUITestCase {
    override var startTab: String? { "Goals" }
    private func connected() -> Bool { status("Connected", timeout: 20) != nil }

    func testGroupsAreSectionsAndGoalsMoveBetweenThem() throws {
        XCTAssertTrue(connected())
        let starred = element("group-Starred"), home = element("group-Home")
        XCTAssertTrue(starred.waitForExistence(timeout: 10))
        XCTAssertTrue(home.exists)
        XCTAssertLessThan(starred.frame.minY, home.frame.minY, "the Mac's order")
        XCTAssertTrue(app.staticTexts["Recent"].exists)
        XCTAssertTrue(starred.label.contains("2 goals"), starred.label)
        XCTAssertEqual(starred.value as? String, "Shown", "a group starts open")
        XCTAssertTrue(element("goal-Move house").exists)
        shot("g01_groups")

        // Closing a group hides its goals, and it stays closed.
        home.tap()
        XCTAssertEqual(home.value as? String, "Hidden")
        XCTAssertFalse(element("goal-Move house").exists)
        shot("g02_home_closed")
        home.tap()
        XCTAssertTrue(element("goal-Move house").waitForExistence(timeout: 5))

        // Move to Group from the goal page's More menu.
        element("goal-Fix the bike").tap()
        app.buttons["goalMore"].tap()
        app.buttons["moveToGroup"].tap()
        shot("g03_move_to_group_menu")
        app.buttons["moveTo-Home"].tap()
        until(10) { self.call("/group", ["title": "Fix the bike"]) == "Home" }
        XCTAssertEqual(call("/group", ["title": "Fix the bike"]), "Home")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(home.waitForExistence(timeout: 5))
        // Move house, its subgoal Pack the books, and now Fix the bike.
        until(10) { home.label.contains("3 goals") }
        XCTAssertTrue(home.label.contains("3 goals"), home.label)
        shot("g04_moved")

        // Out of the group again.
        element("goal-Fix the bike").tap()
        app.buttons["goalMore"].tap()
        app.buttons["moveToGroup"].tap()
        app.buttons["removeFromGroup"].tap()
        until(10) { self.call("/group", ["title": "Fix the bike"]) == "none" }
        XCTAssertEqual(call("/group", ["title": "Fix the bike"]), "none")
        app.navigationBars.buttons.firstMatch.tap()

        // A rename on the Mac reaches the list.
        XCTAssertEqual(call("/rename-group", ["from": "Home", "to": "House"]), "renamed")
        XCTAssertTrue(element("group-House").waitForExistence(timeout: 10))
        XCTAssertFalse(element("group-Home").exists)
    }
}
