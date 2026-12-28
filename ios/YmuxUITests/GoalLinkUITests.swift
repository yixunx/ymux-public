import XCTest

/// Goals that a post mentions open on the phone, with their current titles (#478).
final class GoalLinkUITests: FixtureUITestCase {
    private let reading = "Reach the Mac over Tailscale", other = "Renew the passport"
    override var startTab: String? { "Goals" }

    override func prepareFixture() throws {
        let id = call("/goal-id", ["title": other]), here = call("/goal-id", ["title": "Order a chain"])
        let old = call("/old-goal", ["title": "Plant the bulbs"])
        XCTAssertEqual(id.count, 36); XCTAssertEqual(old.count, 36)
        XCTAssertEqual(call("/post", ["goal": reading, "text": """
        Work continues in [an old title](ymux://goal?id=\(id)). The chain is `\(here.prefix(8))`.

        | Goal | State |
        |---|---|
        | \(here.prefix(8)) | ordered |

        On the other host: [Their goal](ymux://goal?id=DEADBEEF-1111-4222-8333-444455556666). Long ago: [the bulbs](ymux://goal?id=\(old)).
        """]), "posted")
    }

    func testMoreMenuOffersCopyLink() {
        let goal = app.staticTexts[reading].firstMatch
        XCTAssertTrue(goal.waitForExistence(timeout: 20))
        goal.tap()
        let more = app.buttons["goalMore"]
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        more.tap()
        let copy = app.buttons["copyGoalLink"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertEqual(copy.label, "Copy Link")
        XCTAssertTrue(copy.isEnabled)
        shot("copy_goal_link")
    }

    func testAPostsGoalLinksOpenHereAndFollowARename() {
        let goal = app.staticTexts[reading].firstMatch
        XCTAssertTrue(goal.waitForExistence(timeout: 20))
        goal.tap()

        XCTAssertTrue(link(other).waitForExistence(timeout: 15), "The link shows the goal's title now")
        XCTAssertTrue(link("Order a chain").exists, "A bare ID shows its goal")
        XCTAssertFalse(text(containing: "an old title").exists)
        shot("goal_links")

        XCTAssertEqual(call("/rename-goal", ["title": other, "to": "Renew both passports"]), "Renew both passports")
        XCTAssertTrue(link("Renew both passports").waitForExistence(timeout: 15), "A rename shows without reopening the goal")
        shot("goal_links_renamed")

        link("Their goal").tap()
        let alert = app.alerts["Goal link"]
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        shot("goal_link_elsewhere")
        alert.buttons["OK"].tap()

        // Finished too long ago for the phone's list: it's asked for, and then shows as any goal.
        link("the bulbs").tap()
        XCTAssertTrue(app.navigationBars["Plant the bulbs"].waitForExistence(timeout: 15))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(link("Plant the bulbs").waitForExistence(timeout: 10))

        link("Renew both passports").tap()
        XCTAssertTrue(app.navigationBars["Renew both passports"].waitForExistence(timeout: 10) || app.staticTexts["Renew both passports"].waitForExistence(timeout: 5))
        shot("goal_link_opened")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(link("Their goal").waitForExistence(timeout: 10), "Back returns to the post")
    }
    private func link(_ title: String) -> XCUIElement { app.links[title].firstMatch }
}
