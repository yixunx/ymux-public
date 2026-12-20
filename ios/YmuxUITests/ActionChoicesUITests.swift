import XCTest

/// A request's fixed answers (#400), against the phone fixture's "Paint the shed".
final class ActionChoicesUITests: FixtureUITestCase {
    override var startTab: String? { "Needs you" }
    override func prepareFixture() throws { XCTAssertEqual(call("/choices", ["on": "1"]), "added") }
    private let goal = "Paint the shed"
    private var look: String { Self.shotSuffix ?? "light" }

    private func open() {
        let request = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Pick the shed's colour")).firstMatch
        XCTAssertTrue(request.waitForExistence(timeout: 20))
        request.tap()
        XCTAssertTrue(app.textFields["composer"].waitForExistence(timeout: 10))
    }

    private func choice(_ label: String, inDiscussion: Bool = false) -> XCUIElement {
        app.buttons.matching(identifier: inDiscussion ? "discussion-choice" : "choice")
            .matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    private func tapAndCheckReply(_ label: String, action: String) {
        let option = choice(label)
        XCTAssertTrue(option.waitForExistence(timeout: 10))
        sendAndCheckReply(option, action: action, text: label)
    }

    private func sendAndCheckReply(_ button: XCUIElement, action: String, text: String) {
        let start = Date()
        button.tap()
        until(4) { self.call("/last-reply", ["goal": self.goal]) == "\(action) => \(text)" }
        XCTAssertLessThan(Date().timeIntervalSince(start), 6, "the host saved the reply before the former undo delay")
        for identifier in ["choice-undo", "choice-note", "choice-note-field", "choice-waiting"] {
            XCTAssertFalse(element(identifier).exists, identifier)
        }
    }

    func testATapSendsAnImmediateReplyAndKeepsTheDraft() throws {
        XCTAssertTrue(status("Connected", timeout: 20) != nil)
        open()
        let composer = app.textFields["composer"]
        composer.tap()
        composer.typeText("Also, the gutter is loose")
        app.swipeDown()
        XCTAssertTrue(choice("Barn red").waitForExistence(timeout: 10))
        shot("goal-choices-" + look)

        tapAndCheckReply("Sage green", action: "Pick the shed's colour")
        XCTAssertEqual(composer.value as? String, "Also, the gutter is loose")
        until(10) { !self.choice("Barn red").exists }
        shot("goal-replied-" + look)
    }

    func testDiscussionChoiceSendsAndMarksTheChosenOption() throws {
        XCTAssertTrue(status("Connected", timeout: 20) != nil)
        open()
        let option = choice("Sage green", inDiscussion: true)
        guard option.waitForExistence(timeout: 10) else {
            XCTFail("The option in the asking post should be a button")
            return
        }
        if !option.isHittable { app.swipeDown() }
        shot("discussion-before-" + look)
        sendAndCheckReply(option, action: "Pick the shed's colour", text: "Sage green")
        let chosen = app.staticTexts.matching(identifier: "discussion-choice-chosen").firstMatch
        XCTAssertTrue(chosen.waitForExistence(timeout: 10))
        XCTAssertTrue(chosen.label.contains("Sage green"))
        XCTAssertFalse(option.exists)
        until(10) { self.app.staticTexts["Sage green"].firstMatch.isHittable }
        shot("discussion-after-" + look)

        let roller = choice("Roller", inDiscussion: true), dropCloth = choice("Drop cloth", inDiscussion: true)
        XCTAssertTrue(roller.waitForExistence(timeout: 10))
        dropCloth.tap()
        roller.tap()
        XCTAssertEqual(call("/last-reply", ["goal": goal]), "Pick the shed's colour => Sage green")
        let send = app.buttons.matching(identifier: "discussion-choice-send").firstMatch
        XCTAssertEqual(send.label, "Send 2")
        sendAndCheckReply(send, action: "Which tools should I buy?", text: "- Roller\n- Drop cloth")
        let tools = app.staticTexts.matching(identifier: "discussion-choice-chosen")
            .matching(NSPredicate(format: "label CONTAINS %@", "✓ Drop cloth")).firstMatch
        XCTAssertTrue(tools.waitForExistence(timeout: 10))
    }

    func testNeedsYouSendsAnImmediateReplyWithoutOpeningTheGoal() throws {
        XCTAssertTrue(status("Connected", timeout: 20) != nil)
        XCTAssertTrue(choice("Slate grey").waitForExistence(timeout: 10))
        shot("needs-you-choices-" + look)
        tapAndCheckReply("Slate grey", action: "Pick the shed's colour")
        XCTAssertTrue(app.navigationBars["Needs you"].exists)
        until(10) { !self.choice("Slate grey").exists }
        shot("needs-you-replied-" + look)
    }

    func testSendImmediatelyRepliesWithOnlyTheSelectedOptions() throws {
        XCTAssertTrue(status("Connected", timeout: 20) != nil)
        open()
        let roller = choice("Roller"), dropCloth = choice("Drop cloth")
        XCTAssertTrue(roller.waitForExistence(timeout: 10))
        // The page opens on the discussion; explicitly scroll up to the pinned panel.
        app.swipeDown()
        for _ in 0..<2 where !roller.isHittable || !dropCloth.isHittable { app.swipeDown() }
        XCTAssertTrue(roller.isHittable && dropCloth.isHittable)
        dropCloth.tap()
        roller.tap()
        XCTAssertEqual(call("/last-reply", ["goal": goal]), "none", "checking boxes doesn't send")
        let send = app.buttons.matching(identifier: "choice-send").firstMatch
        XCTAssertTrue(send.exists)
        XCTAssertEqual(send.label, "Send 2")
        shot("multiple-selected-" + look)
        sendAndCheckReply(send, action: "Which tools should I buy?", text: "- Roller\n- Drop cloth")
        until(10) { !send.exists }
        shot("multiple-replied-" + look)
    }
}
