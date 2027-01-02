import XCTest

/// The phone opens a goal's archive-review app in its own pane (#357). The fixture on the Mac
/// keeps its choices and records the result only after the user confirms Send.
final class InlineAppsUITests: FixtureUITestCase {
    override var startTab: String? { nil }
    static let goal = "Sort the reading list"
    static let resultPhrase = "projects; keep the other"

    static let request = "Choose what to archive in the app below"

    override func prepareFixture() throws {
        if name.contains("Artifact") {
            XCTAssertEqual(call("/app", ["goal": Self.goal, "artifacts": "1"]), "posted")
            return
        }
        if name.contains("Request") {
            // #484: the lead asks the user to answer in the app, which names that request.
            XCTAssertEqual(call("/app", ["goal": Self.goal, "request": Self.request]), "posted")
            return
        }
        XCTAssertEqual(call("/app", ["goal": Self.goal]), "posted")
        if name.contains("OlderMac") {
            XCTAssertEqual(call("/withhold", ["features": "apps"]), "withheld apps")
        } else {
            XCTAssertEqual(call("/post", ["goal": Self.goal, "text": "I'll use your choices to plan the next pass."]), "posted")
        }
    }

    private func openGoal() {
        XCTAssertNotNil(status("Connected"))
        app.tabBars.buttons["Goals"].tap()
        let row = app.staticTexts[Self.goal].firstMatch
        for _ in 0..<6 { guard !row.isHittable else { break }; app.swipeUp() }
        row.tap()
    }

    private func card(_ hint: String) -> XCUIElement {
        let card = element("inlineApp")
        XCTAssertTrue(card.waitForExistence(timeout: 20))
        until(10) { (card.value as? String) == hint }
        XCTAssertEqual(card.label, "Archive candidates")
        XCTAssertFalse(app.webViews.firstMatch.exists, "the discussion has no app web view")
        return card
    }

    private func openPane(from card: XCUIElement) -> XCUIElement {
        card.tap()
        XCTAssertTrue(app.navigationBars["Archive candidates"].waitForExistence(timeout: 10))
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.staticTexts["anki-tools"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.textFields["composer"].isHittable, "only the app is on screen")
        return web
    }

    func testScrollsPastTheCardAndReturnsToTheSamePositionWithSavedChoices() {
        openGoal()
        let open = card("Open")
        XCTAssertTrue(open.isHittable)
        shot("after-01-card")

        let beforeDrag = open.frame.minY
        let touch = open.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        touch.press(forDuration: 0.05, thenDragTo: touch.withOffset(CGVector(dx: 0, dy: 80)),
                    withVelocity: .slow, thenHoldForDuration: 0.15)
        XCTAssertGreaterThan(open.frame.minY, beforeDrag + 20, "dragging on the card scrolls the discussion")
        XCTAssertTrue(open.isHittable)
        let beforeOpening = open.frame.minY

        let web = openPane(from: open)
        shot("after-02-pane")
        // The archive-review app's aria-pressed buttons are switches to VoiceOver.
        let keep = web.switches["Keep"].firstMatch
        XCTAssertTrue(keep.waitForExistence(timeout: 10))
        keep.tap()

        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
        let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        edge.press(forDuration: 0.02, thenDragTo: right, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(app.navigationBars["Archive candidates"].waitForNonExistence(timeout: 10))
        let resumed = card("Continue")
        XCTAssertTrue(resumed.isHittable)
        XCTAssertEqual(resumed.frame.minY, beforeOpening, accuracy: 2, "returning preserves the discussion's scroll position")
        shot("after-03-continue")

        back()
        openGoal()
        let reopened = openPane(from: card("Continue"))
        XCTAssertEqual(reopened.switches["Keep"].firstMatch.value as? String, "1")
        until(20) { self.call("/app-state", ["goal": Self.goal]).contains(#""anki-tools":"keep""#) }

        reopened.buttons["Send choices"].tap()
        let send = app.buttons["Send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        XCTAssertTrue(call("/app-state", ["goal": Self.goal]).hasSuffix("results=0"))
        send.tap()
        XCTAssertTrue(app.navigationBars["Archive candidates"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(text(containing: Self.resultPhrase).waitForExistence(timeout: 20), "the result appears in the discussion")
        until(20) { self.call("/app-state", ["goal": Self.goal]).hasSuffix("results=1") }
    }

    func testArtifactSharesChoicesAndSendsToDiscussion() {
        openGoal()
        let artifacts = app.buttons["goalArtifacts"]
        XCTAssertTrue(artifacts.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["goalAgents"].exists)
        shot("artifacts-01-goal")
        artifacts.tap()
        let row = element("artifactApp")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertFalse(text(containing: "Previous list").exists)
        shot("artifacts-02-list")
        let finished = element("finishedArtifacts")
        XCTAssertTrue(finished.exists)
        finished.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Previous list")).firstMatch.waitForExistence(timeout: 5))
        let web = openPane(from: row)
        shot("artifacts-03-fullscreen")
        web.switches["Keep"].firstMatch.tap()
        until(20) { self.call("/app-state", ["goal": Self.goal]).contains(#""anki-tools":"keep""#) }
        back()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        back()
        let reopened = openPane(from: card("Continue"))
        XCTAssertEqual(reopened.switches["Keep"].firstMatch.value as? String, "1")
        back()
        artifacts.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let again = openPane(from: row)
        again.buttons["Send choices"].tap()
        let send = app.buttons["Send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        send.tap()
        XCTAssertTrue(text(containing: Self.resultPhrase).waitForExistence(timeout: 20))
        until(20) { self.call("/app-state", ["goal": Self.goal]).hasSuffix("results=1") }
    }

    func testCancelKeepsThePaneOpenAndPuttingInTheReplyBoxReturns() {
        openGoal()
        let web = openPane(from: card("Open"))
        let send = web.buttons["Send choices"]
        send.tap()
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["Archive candidates"].exists, "Cancel leaves the app open")

        // The same bridge call can be made again after its confirmation was cancelled.
        send.tap()
        let insert = app.buttons["Put in Reply Box"]
        XCTAssertTrue(insert.waitForExistence(timeout: 10))
        insert.tap()
        XCTAssertTrue(app.navigationBars["Archive candidates"].waitForNonExistence(timeout: 10))
        let composer = app.textFields["composer"]
        until(10) { (composer.value as? String)?.contains(Self.resultPhrase) == true }
        XCTAssertTrue(call("/app-state", ["goal": Self.goal]).hasSuffix("results=0"), "the draft isn't sent")
    }

    /// #484: the app's Send is the reply to the request it was posted for, which leaves the list.
    func testSendAnswersTheRequestTheAppIsFor() {
        openGoal()
        let web = openPane(from: card("Open"))
        web.buttons["Send choices"].tap()
        let note = element("inlineAppSendNote")
        XCTAssertTrue(note.waitForExistence(timeout: 10))
        XCTAssertTrue(note.label.contains(Self.request), note.label)
        shot("after-04-send-answers-request")
        app.buttons["Send"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Archive candidates"].waitForNonExistence(timeout: 10))
        until(20) { self.call("/last-reply", ["goal": Self.goal]).hasPrefix(Self.request + " => ") }
        XCTAssertTrue(call("/last-reply", ["goal": Self.goal]).contains(Self.resultPhrase))
        XCTAssertFalse(call("/requests", ["goal": Self.goal]).contains(Self.request), "the request is answered")
        shot("after-05-request-answered")
    }

    func testAnOlderMacShowsANote() {
        openGoal()
        let note = element("inlineAppNote")
        XCTAssertTrue(note.waitForExistence(timeout: 20))
        XCTAssertTrue(note.label.contains("Update ymux on your Mac"), note.label)
        XCTAssertFalse(element("inlineApp").exists)
        XCTAssertFalse(app.webViews.firstMatch.exists)
    }
}
