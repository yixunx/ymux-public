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

    func testMessageLinkInAnotherGoalOpensAtThePost() {
        let id = call("/goal-id", ["title": other])
        let message = "The passport appointment is confirmed"
        XCTAssertEqual(call("/post", ["goal": other, "text": message]), "posted")
        let entry = call("/entry-id", ["title": other, "text": message])
        XCTAssertEqual(entry.count, 36)
        for index in 1...12 {
            XCTAssertEqual(call("/post", ["goal": other, "text": "Newer passport post \(index)"]), "posted")
        }
        XCTAssertEqual(call("/post", ["goal": reading, "text": "[Passport](ymux://goal?id=\(id)&entry=\(entry))"]), "posted")
        let goal = app.staticTexts[reading].firstMatch
        XCTAssertTrue(goal.waitForExistence(timeout: 20))
        goal.tap()
        let reference = link(other + " · message")
        XCTAssertTrue(reference.waitForExistence(timeout: 15))
        reference.tap()
        let post = app.staticTexts[message].firstMatch
        XCTAssertTrue(post.waitForExistence(timeout: 15))
        shot("message_cross_goal")
        XCTAssertTrue(post.isHittable)
        XCTAssertTrue(app.navigationBars[other].waitForExistence(timeout: 15))
    }

    func testMessageLinkShowsAnEarlierPostAndCopiesItsLink() {
        let id = call("/goal-id", ["title": reading])
        let message = "Confirm the release checklist"
        XCTAssertEqual(call("/post", ["goal": reading, "text": message]), "posted")
        let entry = call("/entry-id", ["title": reading, "text": message])
        XCTAssertEqual(entry.count, 36)
        for index in 1...34 {
            XCTAssertEqual(call("/post", ["goal": reading, "text": "Later post \(index)"]), "posted")
        }
        XCTAssertEqual(call("/post", ["goal": reading, "text": "[Checklist](ymux://goal?id=\(id)&entry=\(entry))"]), "posted")
        let goal = app.staticTexts[reading].firstMatch
        XCTAssertTrue(goal.waitForExistence(timeout: 20))
        goal.tap()
        let reference = link(reading + " · message")
        XCTAssertTrue(reference.waitForExistence(timeout: 15))
        reference.tap()
        let post = app.staticTexts[message].firstMatch
        XCTAssertTrue(post.waitForExistence(timeout: 15))
        XCTAssertTrue(post.isHittable)
        shot("message_target")
        let copy = app.buttons["copyMessageLink-\(entry)"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertEqual(copy.label, "Copy Link")
        copy.tap()
        assertPaste("[\(reading) · message](ymux://goal?id=\(id)&entry=\(entry))")
    }

    func testCopyPartOfMessageBody() {
        let message = "Passport appointment confirmed"
        XCTAssertEqual(call("/post", ["goal": reading, "text": message]), "posted")
        let goal = app.staticTexts[reading].firstMatch
        XCTAssertTrue(goal.waitForExistence(timeout: 20))
        goal.tap()
        let post = app.staticTexts[message].firstMatch
        XCTAssertTrue(post.waitForExistence(timeout: 15))
        shot("message_body")
        post.press(forDuration: 0.8)
        shot("message_selection")
        let copy = app.menuItems["Copy"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        copy.tap()
        assertPaste("appointment")
    }

    /// Read the pasteboard as the user does, without a cross-app paste permission prompt.
    private func assertPaste(_ expected: String) {
        let composer = app.textFields["composer"]
        composer.tap()
        composer.press(forDuration: 0.8)
        let paste = app.menuItems["Paste"].firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        paste.tap()
        XCTAssertEqual(composer.value as? String, expected)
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
