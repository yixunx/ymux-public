import XCTest

/// #298 against `ymux-probe --phone-fixture`: New goal leaves the Mac's archived project
/// ("Tax return 2024") out until Show archived projects, and a goal created there unarchives it
/// on the Mac. YMUX_PAIRING and YMUX_CONTROL as in PhoneFlowUITests.
final class ArchivedProjectsUITests: FixtureUITestCase {
    private let archived = "Tax return 2024"
    // A new install opens on the Manager tab (#280); New goal is on the goal tabs.
    override var startTab: String? { "Goals" }

    /// The project picker's menu; returns whether `name` is one of its choices, then closes it
    /// unless `choose` picks it.
    private func menuOffers(_ name: String, choose: Bool = false) -> Bool {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Project")).firstMatch.tap()
        XCTAssertTrue(app.buttons["Garden planner"].waitForExistence(timeout: 5), "the menu lists the active projects")
        let item = app.buttons[name]
        let offered = item.exists
        if choose && offered { item.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap() }
        return offered
    }

    func testNewGoalHidesArchivedProjectsUntilShownAndAGoalThereUnarchivesIt() throws {
        XCTAssertEqual(call("/archived", ["name": archived, "on": "1"]), "archived")
        XCTAssertTrue(app.buttons["newGoal"].waitForExistence(timeout: 10))
        // Light, then dark with YMUX_SHOTS=1; the goal is created in the last one.
        for (index, (appearance, suffix)) in appearances.enumerated() {
            if Self.shots { XCUIDevice.shared.appearance = appearance; Thread.sleep(forTimeInterval: 1.5) }
            app.buttons["newGoal"].tap()
            XCTAssertTrue(app.textFields["goalTitle"].waitForExistence(timeout: 5))
            let toggle = app.switches["showArchivedProjects"]
            XCTAssertTrue(toggle.waitForExistence(timeout: 5), "offered while one is archived")
            XCTAssertTrue(toggle.label.contains("1 archived project"), toggle.label)
            XCTAssertFalse(menuOffers(archived + " (archived)"), "left out at first")
            shot("archived_hidden_" + suffix)
            toggle.switches.firstMatch.tap()
            XCTAssertTrue(menuOffers(archived + " (archived)", choose: true), "listed after Show archived")
            XCTAssertTrue(app.staticTexts["Creating a goal here unarchives the project on your Mac."].waitForExistence(timeout: 5))
            shot("archived_chosen_" + suffix)
            if index == appearances.count - 1 { break }
            app.buttons["Cancel"].tap()
        }
        let title = app.textFields["goalTitle"]
        title.tap(); title.typeText("File the 2024 amendment")
        app.buttons["createGoal"].tap()
        let deadline = Date().addingTimeInterval(20)
        var state = ""
        while Date() < deadline { state = call("/archived", ["name": archived]); if state == "active" { break }; Thread.sleep(forTimeInterval: 0.3) }
        XCTAssertEqual(state, "active", "creating the goal unarchived it on the Mac")

        // Opening New goal again reads the projects again: it's listed without Show archived.
        app.buttons["newGoal"].tap()
        XCTAssertTrue(app.textFields["goalTitle"].waitForExistence(timeout: 5))
        let deadline2 = Date().addingTimeInterval(10)
        while Date() < deadline2 && app.switches["showArchivedProjects"].exists { Thread.sleep(forTimeInterval: 0.3) }
        XCTAssertFalse(app.switches["showArchivedProjects"].exists)
        XCTAssertTrue(menuOffers(archived))
    }

    /// An older Mac (no `projects.archived` in hello) is what the phone always showed: every
    /// project, no Show archived. These are also the phone's Before screenshots.
    func testAnOlderMacListsEveryProject() throws {
        XCTAssertEqual(call("/archived", ["name": archived, "on": "1"]), "archived")
        XCTAssertEqual(call("/withhold", ["features": "projects.archived"]), "withheld projects.archived")
        XCTAssertEqual(call("/stop"), "stopped")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "status").matching(NSPredicate(format: "label BEGINSWITH 'Offline'")).firstMatch.waitForExistence(timeout: 30))
        XCTAssertEqual(call("/start"), "started")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "status").matching(NSPredicate(format: "label CONTAINS 'Connected'")).firstMatch.waitForExistence(timeout: 45))
        for (appearance, suffix) in appearances {
            if Self.shots { XCUIDevice.shared.appearance = appearance; Thread.sleep(forTimeInterval: 1.5) }
            app.buttons["newGoal"].tap()
            XCTAssertTrue(app.textFields["goalTitle"].waitForExistence(timeout: 5))
            Thread.sleep(forTimeInterval: 1)
            XCTAssertFalse(app.switches["showArchivedProjects"].exists, "an older Mac has no archived projects")
            shot("older_mac_" + suffix)
            XCTAssertTrue(menuOffers(archived), "listed as it always was")
            app.buttons["Cancel"].tap()
        }
    }
}
