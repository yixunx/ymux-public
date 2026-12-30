import XCTest

/// What agents ask, answered on the phone, against the phone fixture's "Build the fence"
/// (`/agent-requests?on=1`; `/agent-answer?session=…` is what the agent got).
final class AgentRequestsUITests: FixtureUITestCase {
    override var startTab: String? { "Goals" }
    override func prepareFixture() throws { XCTAssertEqual(call("/agent-requests", ["on": "1"]), "added") }
    private var look: String { Self.shotSuffix ?? "light" }

    private func openGoal() {
        XCTAssertNotNil(status("Connected", timeout: 20))
        let row = app.descendants(matching: .any)["goal-Build the fence"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        for _ in 0..<8 { guard !row.isHittable else { break }; app.swipeUp() }
        row.tap()
        XCTAssertTrue(text(containing: "Post digger").waitForExistence(timeout: 10))
        // The page opens at the newest post; the requests are above the discussion.
        sleep(1); top(); sleep(1)
    }
    /// The card of the agent with this name. Its ID ends with what the fixture asks.
    private func card(_ request: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'phone-approval-' AND identifier ENDSWITH %@", ":fixture-" + request)).firstMatch
    }
    /// Scrolls down until the element is between the bar and the reply box: XCUITest also calls one
    /// under the reply box hittable, and a tap there does nothing.
    private func reach(_ element: XCUIElement) {
        let page = app.frame
        func shown() -> Bool { element.exists && element.frame.minY > 120 && element.frame.maxY < app.textFields["composer"].frame.minY - 20 }
        for _ in 0..<14 {
            guard !shown() else { return }
            // Above the reply box, which stands on the keyboard while that's open.
            let y = min(page.height * 0.7, app.textFields["composer"].frame.minY - 30)
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: y / page.height))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -page.height * 0.25)), withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTAssertTrue(shown(), "\(element)")
    }
    private func answer(_ session: String) -> String { call("/agent-answer", ["session": session]) }

    func testInboxApprovesWorkerAndSavesOnlyMissingSegments() throws {
        XCTAssertNotNil(status("Connected"))
        XCTAssertEqual(call("/approval-inbox"), "added")
        app.tabBars.buttons["Needs you"].tap()
        let chain = card("chain"), worker = card("worker")
        XCTAssertTrue(chain.buttons["Allow similar"].waitForExistence(timeout: 10))
        XCTAssertTrue(card("manager").exists)
        XCTAssertTrue(worker.waitForExistence(timeout: 5))
        shot("inbox_" + look)
        card("manager").buttons["Deny"].tap()
        until { !self.card("manager").exists }
        worker.buttons["Allow once"].tap()
        until { !worker.exists }
        chain.buttons["Allow similar"].tap()
        let missing = chain.buttons["Allow 2 missing segments"]
        XCTAssertTrue(missing.waitForExistence(timeout: 5))
        XCTAssertTrue(chain.staticTexts["command(swift test)"].exists)
        XCTAssertTrue(chain.staticTexts["command(tail)"].exists)
        XCTAssertFalse(chain.staticTexts["command(git status)"].exists)
        XCTAssertTrue(chain.buttons["Approve for Session"].isEnabled)
        chain.buttons["Exact command"].tap()
        XCTAssertTrue(element("phone-approval-rule-field").waitForExistence(timeout: 5))
        missing.tap()
        chain.buttons["Forever"].tap()
        let save = chain.buttons["Approve & Save Forever"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        shot("rules_" + look)
        save.tap()
        until { !chain.exists }
        XCTAssertEqual(call("/approval-rules"), "command(swift test),command(tail)")
        XCTAssertTrue(app.navigationBars["Needs you"].exists)
    }

    func testApprovalsAndQuestionsAreAnsweredInNeedsYou() throws {
        openGoal()
        // A command, with what "Always allow" saves in words.
        reach(card("command").buttons["Allow once"])
        XCTAssertTrue(card("command").staticTexts["git push origin fence-plans"].exists)
        XCTAssertTrue(card("command").staticTexts.containing(NSPredicate(format: "label CONTAINS 'Allows Bash(git push:*) in this project.'")).firstMatch.exists)
        shot("r01_command_" + look)
        card("command").buttons["Allow once"].tap()
        until { !self.card("command").exists }
        XCTAssertEqual(answer("Post digger"), #"{"decision":"allow_once"}"#)

        // An edit, with its diff.
        reach(card("edit").buttons["Deny"])
        XCTAssertTrue(card("edit").staticTexts.containing(NSPredicate(format: "label CONTAINS '+Panels: larch'")).firstMatch.exists)
        shot("r02_edit_" + look)
        card("edit").buttons["Deny"].tap()
        until { !self.card("edit").exists }
        XCTAssertEqual(answer("Panel buyer"), #"{"decision":"deny"}"#)

        // Two questions, one with several answers; nothing is sent until both have one.
        let questions = card("questions"), send = questions.buttons["phone-approval-send"]
        func choice(_ label: String) -> XCUIElement { questions.buttons.matching(NSPredicate(format: "identifier == 'phone-approval-choice' AND label CONTAINS %@", label)).firstMatch }
        reach(choice("1.2 m")); choice("1.2 m").tap()
        XCTAssertTrue(text(containing: "Posts: 1.8 m").waitForExistence(timeout: 3))
        reach(choice("Road")); choice("Road").tap()
        reach(choice("Orchard")); choice("Orchard").tap()
        reach(send)
        XCTAssertTrue(send.isEnabled)
        shot("r03_questions_" + look)
        send.tap()
        until { !self.card("questions").exists }
        XCTAssertTrue(answer("Fence lead").contains(#""How high should the fence be?":"1.2 m""#), answer("Fence lead"))
        XCTAssertTrue(answer("Fence lead").contains(#""Which sides should I start with?":"Road, Orchard""#), answer("Fence lead"))
    }

    func testWhatOnlyTheTerminalAnswersIsShownWithoutButtons() throws {
        openGoal()
        reach(card("codexEdit").buttons["Show all 26 lines in 2 files"])
        shot("r04_codex_edit_" + look)
        reach(text(containing: "Answer this one in the agent's terminal on your Mac."))
        XCTAssertTrue(card("terminal").staticTexts["rm -rf old-fence/photos"].exists)
        XCTAssertFalse(card("terminal").buttons["Allow once"].exists)
        shot("r05_terminal_" + look)
    }

    /// Codex asks without stopping: the answer goes to the agent as a message.
    func testAQuestionTheAgentDidntStopForIsAnswered() throws {
        openGoal()
        let asked = card("codexAsked"), send = asked.buttons["phone-approval-send"]
        let choice = asked.buttons.matching(NSPredicate(format: "identifier == 'phone-approval-choice' AND label CONTAINS 'Plan with 1.2 m'")).firstMatch
        reach(choice); choice.tap()
        // The second question has no choices.
        let own = asked.descendants(matching: .any).matching(identifier: "phone-approval-own-answer").element(boundBy: 1)
        reach(own); own.tap(); own.typeText("The neighbour")
        reach(send)
        XCTAssertTrue(send.isEnabled)
        XCTAssertTrue(asked.staticTexts.containing(NSPredicate(format: "label CONTAINS 'The agent didn’t stop for this.'")).firstMatch.exists)
        shot("r06_asked_" + look)
        send.tap()
        until { !self.card("codexAsked").exists }
        XCTAssertTrue(answer("Permit clerk").hasSuffix("\n\nPlan with 1.2 m\n\n> Who should get the invoice?\n\nThe neighbour"), answer("Permit clerk"))
    }
    func testAQuestionTheAgentDidntStopForIsDismissed() throws {
        openGoal()
        let dismiss = card("codexAsked").buttons["phone-approval-option-dismiss"]
        reach(dismiss)
        dismiss.tap()
        until { !self.card("codexAsked").exists }
        XCTAssertFalse(answer("Permit clerk").contains("invoice"), answer("Permit clerk"))
    }
}
