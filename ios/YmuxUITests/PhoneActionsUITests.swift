import XCTest

/// Goal actions on the phone (#261) against `ymux-probe --phone-fixture`: the home
/// list's sections, Mark as Done and Reopen, and attaching a pasted image. Same
/// environment as PhoneFlowUITests (YMUX_PAIRING, YMUX_CONTROL).
final class PhoneActionsUITests: FixtureUITestCase {
    override var startTab: String? { nil }
    override func setUpWithError() throws {
        if name.contains("testScreens") { try XCTSkipUnless(Self.shots, "A screenshot tour: run with YMUX_SHOTS=1") }
        try super.setUpWithError()
    }

    /// Connected, and on the Goals tab, where these tests find their goals.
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

    /// The screens #261 is about, for before/after comparison; asserts only what both versions
    /// show. A screenshot tour: it runs with YMUX_SHOTS=1 only.
    func testScreens() throws {
        XCTAssertTrue(connected())
        XCTAssertTrue(app.staticTexts["Plan the spring beds"].firstMatch.waitForExistence(timeout: 10))
        shot("a01_home_top")
        app.swipeUp(); shot("a02_home_middle")
        app.swipeUp(); app.swipeUp(); shot("a03_home_bottom")
        top()
        open("Sort the reading list")
        XCTAssertTrue(app.textFields["composer"].waitForExistence(timeout: 10))
        shot("a04_goal")
        app.textFields["composer"].tap()
        shot("a05_goal_composing")
    }

    func testMarkDoneAndReopenLikeTheMac() throws {
        XCTAssertTrue(connected())
        XCTAssertEqual(call("/status", ["title": "Sort the reading list"]), "active")
        open("Sort the reading list")
        let markDone = app.buttons["markGoalDone"]
        XCTAssertTrue(markDone.waitForExistence(timeout: 10))
        shot("b01_goal_mark_done")
        markDone.tap()
        until { self.call("/status", ["title": "Sort the reading list"]) == "done" }
        XCTAssertTrue(app.buttons["reopenGoal"].waitForExistence(timeout: 10), "the button becomes Reopen, as on the Mac")
        XCTAssertTrue(app.staticTexts["Marked the goal complete."].waitForExistence(timeout: 10), "the discussion says so")
        shot("b02_goal_done")

        // Home: the goal left the open sections; Done is closed until opened, as on the Mac.
        app.navigationBars.buttons.firstMatch.tap()
        let doneHeader = app.buttons["section-Done"]
        for _ in 0..<6 { guard !doneHeader.isHittable else { break }; app.swipeUp() }
        XCTAssertFalse(app.staticTexts["Sort the reading list"].exists, "Done starts closed")
        shot("b03_home_done_closed")
        doneHeader.tap()
        XCTAssertTrue(app.staticTexts["Sort the reading list"].waitForExistence(timeout: 5))
        if Self.shots { app.swipeUp(); shot("b04_home_done_open") }

        open("Sort the reading list")
        XCTAssertTrue(app.buttons["reopenGoal"].waitForExistence(timeout: 10))
        app.buttons["reopenGoal"].tap()
        until { self.call("/status", ["title": "Sort the reading list"]) == "active" }
        XCTAssertTrue(app.buttons["markGoalDone"].waitForExistence(timeout: 10))
    }

    func testMarkDoneIsRefusedWithTheMacsReason() throws {
        XCTAssertTrue(connected())
        open("Move house")
        XCTAssertTrue(app.buttons["markGoalDone"].waitForExistence(timeout: 10))
        app.buttons["markGoalDone"].tap()
        let refused = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "unfinished subgoals")).firstMatch
        XCTAssertTrue(refused.waitForExistence(timeout: 15), "the Mac's reason shows")
        XCTAssertEqual(call("/status", ["title": "Move house"]), "active")
        shot("b05_mark_done_refused")
    }

    func testPasteAnImageAndSendIt() throws {
        XCTAssertTrue(connected())
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 390, height: 844), format: format).image { context in
            UIColor.systemIndigo.setFill(); context.fill(CGRect(x: 0, y: 0, width: 390, height: 844))
            UIColor.white.setFill(); context.fill(CGRect(x: 40, y: 300, width: 310, height: 200))
        }
        open("Fix the bike")
        let composer = app.textFields["composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pasteImage"].exists, "offered only while writing")
        composer.tap()
        let paste = app.buttons["pasteImage"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "the clipboard's image can be pasted")
        shot("c01_paste_offered")
        paste.tap()
        XCTAssertTrue(app.descendants(matching: .any)["attachedImage"].waitForExistence(timeout: 10))
        composer.typeText("The broken link")
        shot("c02_image_attached")
        app.buttons["send"].tap()
        until(20) { self.call("/images", ["title": "Fix the bike"]) == "1/1" }
        XCTAssertFalse(app.descendants(matching: .any)["attachedImage"].exists, "the composer is empty again")
        XCTAssertFalse(app.buttons["pasteImage"].exists, "the picture already pasted isn't offered again")
        XCTAssertTrue(app.buttons["discussionImage"].firstMatch.waitForExistence(timeout: 15), "the sent picture shows in the discussion")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "The broken link")).firstMatch.waitForExistence(timeout: 10))
        shot("c03_image_sent")
    }

    func testAttachAPhotoFromTheLibrary() throws {
        XCTAssertTrue(connected())
        open("Renew the passport")
        XCTAssertTrue(app.buttons["attachPhoto"].waitForExistence(timeout: 10))
        shot("d01_goal_attach_button")
        app.buttons["attachPhoto"].tap()
        // The picker runs in another process; its photos still show in the app's hierarchy.
        let photo = app.images.matching(NSPredicate(format: "label CONTAINS[c] %@", "Photo")).firstMatch
        try XCTSkipUnless(photo.waitForExistence(timeout: 15), "No photo in the simulator's library: add one with xcrun simctl addmedia")
        shot("d02_photo_picker")
        // The picker's photos report as not hittable from the app's side; tap where it is.
        photo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let add = app.buttons["Add"]
        if add.waitForExistence(timeout: 3) { add.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        XCTAssertTrue(app.descendants(matching: .any)["attachedImage"].waitForExistence(timeout: 15))
        shot("d03_photo_attached")
        app.buttons["send"].tap()
        until(30) { self.call("/images", ["title": "Renew the passport"]) == "1/1" }
        shot("d04_photo_sent")
    }

    /// The phone's own order: unread first, then the newest activity; a subgoal is its own
    /// row with its parent's title. In the fixture "Fix the bike" has an unread lead post and
    /// "Sort the reading list" the newest message (an image pasted on the Mac).
    func testHomeListsUnreadThenNewest() throws {
        XCTAssertTrue(connected())
        let recent = app.staticTexts["Recent"].firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Working"].exists || app.staticTexts["Idle"].exists, "no status sections")
        // Compared in one scroll position, where all of Recent is on screen.
        app.swipeUp()
        func y(_ title: String) -> CGFloat {
            let row = app.descendants(matching: .any)["goal-" + title].firstMatch
            XCTAssertTrue(row.isHittable, title)
            return row.frame.minY
        }
        let bike = y("Fix the bike"), reading = y("Sort the reading list"), beds = y("Plan the spring beds")
        XCTAssertLessThan(bike, reading, "unread first"); XCTAssertLessThan(reading, beds, "then the newest activity")
        XCTAssertTrue(app.staticTexts["Order a chain"].firstMatch.exists, "a starred subgoal is listed on its own")
        XCTAssertTrue(app.buttons["section-Done"].exists && !app.staticTexts["Book the dentist"].exists, "Done starts closed")
    }

    /// #261's two halves together: in the long goal with tables, a reply to a chosen request
    /// carries a pasted image, and the goal then opens on that reply with its picture and the
    /// tables, not on blank space. The test adds its own request (`/request`), so it doesn't
    /// use up the ones GoalReadingUITests answers.
    func testAReplyToARequestTakesAnImageInALongGoal() throws {
        let goal = "Reach the Mac over Tailscale", request = "Send a photo of the router " + UUID().uuidString.prefix(4)
        XCTAssertEqual(call("/request", ["goal": goal, "text": request]), "added")
        XCTAssertTrue(connected())
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400), format: format).image { context in
            UIColor.systemTeal.setFill(); context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
            UIColor.white.setFill(); context.fill(CGRect(x: 60, y: 150, width: 480, height: 100))
        }
        open(goal)
        let composer = app.textFields["composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "I recommend turning ATS off")).firstMatch.waitForExistence(timeout: 15))
        composer.tap()
        // Choose the test's request in the composer's "Replying to" line.
        let target = app.buttons["replyTarget"]
        XCTAssertTrue(target.waitForExistence(timeout: 5))
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "replyTarget-", request)).firstMatch
        var opened = false
        for _ in 0..<3 where !opened { target.tap(); opened = row.waitForExistence(timeout: 3) && row.isHittable }
        XCTAssertTrue(opened, "the request is in the list")
        row.tap()
        XCTAssertTrue(target.label.contains(request), target.label)
        let paste = app.buttons["pasteImage"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        paste.tap()
        XCTAssertTrue(app.descendants(matching: .any)["attachedImage"].waitForExistence(timeout: 10))
        let words = "Here is the router " + UUID().uuidString.prefix(6)
        composer.typeText(words)
        XCTAssertTrue(target.label.contains(request), "attaching and typing keep the target: \(target.label)")
        shot("f01_reply_to_request_with_image")
        app.buttons["send"].tap()
        until(20) { self.call("/quoted", ["text": words]) == request }
        until(20) { self.call("/images", ["title": goal]) == "1/1" }
        XCTAssertFalse(app.descendants(matching: .any)["attachedImage"].exists, "the composer is empty again")
        let reply = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["discussionImage"].firstMatch.waitForExistence(timeout: 15), "the sent picture shows")
        shot("f02_reply_sent")

        // Opened again (every page it loaded is cached): the newest reply and its picture show, not blank space.
        app.navigationBars.buttons.firstMatch.tap()
        open(goal)
        XCTAssertTrue(reply.waitForExistence(timeout: 15))
        sleep(2); shot("f03_long_goal_reopened")
        let window = app.windows.firstMatch.frame
        XCTAssertTrue(reply.frame.minY > app.navigationBars.firstMatch.frame.maxY && reply.frame.maxY <= composer.frame.minY + 1 && reply.frame.minY < window.maxY,
                      "the newest reply is on screen: \(reply.frame)")
        let image = app.buttons["discussionImage"].firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: 15) && image.frame.maxY > app.navigationBars.firstMatch.frame.maxY && image.frame.minY < composer.frame.minY,
                      "its picture is on screen: \(image.frame)")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "markdownTable").firstMatch.exists, "the tables are tables")
    }

    /// A picture pasted on the Mac shows in the discussion; a tap opens it full screen, where it zooms.
    func testDiscussionImagesShowAndOpen() throws {
        XCTAssertTrue(connected())
        open("Sort the reading list")
        let thumbnail = app.buttons["discussionImage"].firstMatch
        XCTAssertTrue(thumbnail.waitForExistence(timeout: 15), "the Mac's image loads")
        shot("e01_discussion_image")
        thumbnail.tap()
        let picture = app.images["zoomableImage"]
        XCTAssertTrue(picture.waitForExistence(timeout: 10))
        shot("e02_image_viewer")
        picture.doubleTap()
        shot("e03_image_zoomed")
        app.buttons["closeImage"].tap()
        XCTAssertTrue(thumbnail.waitForExistence(timeout: 5))
    }
}
