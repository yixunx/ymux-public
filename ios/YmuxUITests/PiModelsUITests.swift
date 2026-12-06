import XCTest

/// #344: only the disposable phone fixture; the baseline mode records existing labels.
final class PiModelsUITests: FixtureUITestCase {
    override var startTab: String? { nil }
    override func prepareFixture() throws { XCTAssertEqual(call("/pi", ["manager": "1"]), "pi fixture") }
    func testMenusAndProviderLabels() throws {
        XCTAssertTrue(app.navigationBars["Goal manager"].waitForExistence(timeout: 20))
        app.buttons["managerMenu"].tap(); app.buttons["Clear Goal Manager…"].tap()
        XCTAssertTrue(app.staticTexts["Clear the goal manager?"].waitForExistence(timeout: 5))
        let before = Self.environment["YMUX_PI_BEFORE"] == "1"
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", before ? "Codex's transcript" : "Pi's transcript")).firstMatch.exists)
        shot("pi-manager-clear"); app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["Goal manager"].waitForExistence(timeout: 15))
        app.tabBars.buttons["Goals"].tap(); app.buttons["newGoal"].tap()
        XCTAssertTrue(app.textFields["goalTitle"].waitForExistence(timeout: 5))
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Model'")).firstMatch.tap()
        XCTAssertTrue(app.buttons["Pi · moonshotai/kimi-fixture · off"].waitForExistence(timeout: 5))
        if !before { XCTAssertTrue(app.staticTexts["Pi · google"].exists); XCTAssertTrue(app.staticTexts["Pi · moonshotai"].exists) }
        shot("pi-model-menu"); app.buttons["Pi · moonshotai/kimi-fixture · off"].tap(); shot("pi-model-selected")
    }
    func testCreateGoalWithPi() throws {
        try XCTSkipIf(Self.environment["YMUX_PI_BEFORE"] == "1", "Before captures only")
        app.tabBars.buttons["Goals"].tap(); app.buttons["newGoal"].tap()
        let title = app.textFields["goalTitle"]; XCTAssertTrue(title.waitForExistence(timeout: 5))
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Model'")).firstMatch.tap()
        app.buttons["Pi · moonshotai/kimi-fixture · off"].tap()
        let text = "Pi phone fixture " + UUID().uuidString.prefix(6)
        title.tap(); title.typeText(text); app.buttons["createGoal"].tap()
        until(20) { self.call("/goal-model", ["title": text]) == "pi/moonshotai/kimi-fixture/off" }
    }
}
