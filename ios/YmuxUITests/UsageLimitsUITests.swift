import XCTest

final class UsageLimitsUITests: FixtureUITestCase {
    func testLiveOptInRefreshAndOptOut() throws {
        try XCTUnwrap(status("Connected to ")).tap()
        XCTAssertTrue(app.navigationBars["Connection"].waitForExistence(timeout: 5))
        let link = app.buttons["usage-limits"]
        XCTAssertFalse(link.exists)
        shot("usage-01-off")
        _ = call("/usage-limits", ["on": "1"])
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        until { link.label.contains("18%") || link.value as? String == "18% left" }
        shot("usage-02-summary")
        link.tap()
        XCTAssertTrue(app.staticTexts["18% left"].waitForExistence(timeout: 5))
        shot("usage-03-detail")
        app.buttons["usage-refresh"].tap()
        XCTAssertTrue(app.staticTexts["14% left"].waitForExistence(timeout: 10))
        XCTAssertEqual(call("/usage-limits"), "14")
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["Claude and GPT models"].waitForExistence(timeout: 5))
        shot("usage-04-groups")
        app.navigationBars["Usage limits"].buttons.firstMatch.tap()
        _ = call("/usage-limits", ["on": "0"])
        until { !link.exists }
    }
}
