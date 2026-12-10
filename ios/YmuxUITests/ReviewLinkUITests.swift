import XCTest

final class ReviewLinkUITests: FixtureUITestCase {
    private let title = "Reach the Mac over Tailscale"
    override var startTab: String? { "Goals" }

    override func prepareFixture() throws {
        XCTAssertEqual(call("/review-link", ["goal": title]), "posted")
    }

    func testDiscussionLinkReportsDeletionOnTheNextOpen() {
        let goal = app.staticTexts[title].firstMatch
        XCTAssertTrue(goal.waitForExistence(timeout: 20))
        goal.tap()

        let link = app.staticTexts["Open the guided review"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 15))
        link.tap()
        let alert = app.alerts["Guided review"]
        XCTAssertTrue(alert.staticTexts["Open this review in ymux on your Mac."].waitForExistence(timeout: 10))
        alert.buttons["OK"].tap()

        XCTAssertEqual(call("/review-link", ["goal": title, "delete": "1"]), "deleted")
        link.tap()
        XCTAssertTrue(alert.staticTexts["This review was deleted or is no longer available."].waitForExistence(timeout: 10))
        shot("removed_review_link")
        alert.buttons["OK"].tap()
        XCTAssertTrue(link.exists, "The discussion keeps its original link")
    }
}
