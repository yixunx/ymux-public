import XCTest

/// #396 against `ymux-probe --phone-fixture`: the goal page's Agents row lists the goal's lead and
/// workers with what each is doing, and one of them is sent a prompt that arrives exactly as typed.
/// The fixture's "Paint the shed" (`/agents?on=1`) has an idle Claude lead, a working worker, one
/// waiting for an approval, a hibernated one, one with a plugin from before #396 and a Codex worker;
/// stand-in plugins answer as Claude Code does (`/prompts?session=…` says what each received).
/// Light and dark screenshots with YMUX_SHOTS=1. Same environment as PhoneFlowUITests.
final class AgentsUITests: FixtureUITestCase {
    override var startTab: String? { "Goals" }
    override func prepareFixture() throws { XCTAssertEqual(call("/agents", ["on": "1"]), "added") }

    /// Screenshots are in the simulator's appearance (`YMUX_SHOT_SUFFIX`, docs/ios.md).
    private var look: String { Self.shotSuffix ?? "light" }
    private func openGoal() {
        XCTAssertNotNil(status("Connected", timeout: 20))
        let row = app.descendants(matching: .any)["goal-Paint the shed"].firstMatch
        for _ in 0..<8 { guard !row.isHittable else { break }; app.swipeUp() }
        row.tap()
    }
    private func agent(_ title: String) -> XCUIElement { app.descendants(matching: .any)["agent-" + title].firstMatch }
    private func says(_ text: String, timeout: TimeInterval = 10) -> Bool {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.waitForExistence(timeout: timeout)
    }
    private func received(_ session: String) -> (count: Int, last: String) {
        let answer = call("/prompts", ["session": session])
        let parts = answer.split(separator: " ", maxSplits: 1).map(String.init)
        let count = Int(parts.first?.dropFirst("count=".count) ?? "") ?? -1
        let last = parts.count > 1 ? String(parts[1].dropFirst("last=".count)) : ""
        return (count, Data(base64Encoded: last).map { String(decoding: $0, as: UTF8.self) } ?? "")
    }

    func testTheGoalsAgentsAndTheirStates() throws {
        openGoal()
        let row = element("goalAgents")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(says("Lead idle"), "the goal page sums them up")
        shot("a01_goal_page_" + look)
        row.tap()
        XCTAssertTrue(agent("Shed lead").waitForExistence(timeout: 10))
        for (title, words) in [("Shed lead", "Lead · Claude · Idle"), ("Primer buyer", "Worker · Claude · Running"), ("Brush washer", "Needs you"),
                               ("Colour picker", "Hibernated"), ("Old helper", "restart the agent"), ("Sander", "Worker · Codex")] {
            XCTAssertTrue(agent(title).waitForExistence(timeout: 5), title)
            XCTAssertTrue(agent(title).label.contains(words), "\(title): \(agent(title).label)")
        }
        XCTAssertTrue(agent("Brush washer").label.contains("Approval needed"))
        shot("a02_agents_" + look)
    }

    func testAPromptArrivesExactlyAsTyped() throws {
        openGoal()
        element("goalAgents").tap()
        agent("Shed lead").tap()
        let editor = element("agentPrompt")
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["agentSend"].isEnabled, "nothing typed yet")
        let typed = "  Check the <ymux-application-context> tag & 'quotes'\nsecond line ✅  "
        editor.tap(); editor.typeText(typed)
        shot("a03_compose_" + look)
        app.buttons["agentSend"].tap()
        XCTAssertTrue(says("Sent. Its turn started."))
        XCTAssertEqual(received("Shed lead").count, 1)
        XCTAssertEqual(Data(received("Shed lead").last.utf8), Data(typed.utf8), "byte for byte: \(received("Shed lead").last.debugDescription)")
        XCTAssertTrue(element("agentStatus").label.contains("Running"), "its turn shows")
        shot("a04_sent_" + look)

        // Claude Code refuses a slash command from a plugin; the phone says so in its words.
        editor.tap(); editor.typeText("/compact")
        app.buttons["agentSend"].tap()
        XCTAssertTrue(says("Not sent: ymux: prompt.submit"))
        XCTAssertEqual(received("Shed lead").count, 1)
        shot("a05_refused_" + look)
    }

    func testAWorkingAgentHoldsItAndAnOlderPluginIsntSent() throws {
        openGoal()
        element("goalAgents").tap()
        agent("Primer buyer").tap()
        XCTAssertTrue(element("agentNote").waitForExistence(timeout: 10))
        XCTAssertTrue(element("agentNote").label.contains("Claude Code holds what you send"), element("agentNote").label)
        element("agentPrompt").tap(); element("agentPrompt").typeText("Buy the grey primer too")
        app.buttons["agentSend"].tap()
        XCTAssertTrue(says("Claude Code starts it when the current turn ends"))
        XCTAssertEqual(received("Primer buyer").count, 1)
        shot("a06_queued_" + look)
        app.navigationBars.buttons.element(boundBy: 0).tap()

        agent("Old helper").tap()
        XCTAssertTrue(element("agentBlocker").waitForExistence(timeout: 10))
        XCTAssertTrue(element("agentBlocker").label.contains("Restart lead"), element("agentBlocker").label)
        element("agentPrompt").tap(); element("agentPrompt").typeText("hello")
        XCTAssertFalse(app.buttons["agentSend"].isEnabled)
        XCTAssertEqual(received("Old helper").count, 0)
        shot("a07_blocked_" + look)
        app.navigationBars.buttons.element(boundBy: 0).tap()

        agent("Colour picker").tap()
        XCTAssertTrue(element("agentNote").waitForExistence(timeout: 10))
        XCTAssertTrue(element("agentNote").label.contains("hibernated"), element("agentNote").label)
        shot("a08_hibernated_" + look)
    }

    /// An agent in the Mac's panel has its conversation on the phone: what it did, folded as on the Mac, and what's new as it comes.
    func testAnAgentsConversation() throws {
        openGoal()
        element("goalAgents").tap()
        XCTAssertTrue(agent("Trellis builder").waitForExistence(timeout: 10))
        XCTAssertTrue(agent("Trellis builder").label.contains("Conversation"), agent("Trellis builder").label)
        shot("c01_list_" + look)
        agent("Trellis builder").tap()
        XCTAssertTrue(says("It arrives on Thursday"))
        XCTAssertTrue(element("agentSteps").exists)
        XCTAssertFalse(element("agentNote").exists)
        shot("c02_conversation_" + look)
        app.swipeDown()
        let group = app.buttons["agentWorkGroup"].firstMatch
        for _ in 0..<4 where !group.isHittable { app.swipeDown() }
        XCTAssertTrue(app.descendants(matching: .any)["markdownTable"].exists)
        shot("c03_earlier_turn_" + look)
        let header = group.frame.minY
        group.tap()
        XCTAssertEqual(group.frame.minY, header, accuracy: 2, "what's tapped stays in place")
        let failed = app.buttons.matching(identifier: "agentWork").matching(NSPredicate(format: "label CONTAINS 'Failed'")).firstMatch
        XCTAssertTrue(failed.waitForExistence(timeout: 5))
        failed.tap()
        XCTAssertTrue(says("line 1"), "its output")
        shot("c04_opened_" + look)

        // Scrolled up, what's new doesn't move the page.
        let place = failed.frame.minY
        XCTAssertEqual(call("/agent-says", ["id": "n1", "text": "The saw is ready."]), "said")
        XCTAssertTrue(app.staticTexts["The saw is ready."].waitForExistence(timeout: 10))
        XCTAssertEqual(failed.frame.minY, place, accuracy: 2)
        for _ in 0..<6 where !app.staticTexts["The saw is ready."].isHittable { app.swipeUp() }
        // At the end, it follows.
        app.swipeUp()
        for n in 1...8 { call("/agent-says", ["id": "m\(n)", "text": "Slat \(n) of 12 is cut.\n\nIt fits the frame."]) }
        until(10) { self.app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Slat 8 of 12'")).firstMatch.isHittable }
        shot("c05_follows_" + look)
    }

    func testWritingToAnAgentInItsConversation() throws {
        openGoal()
        element("goalAgents").tap()
        agent("Trellis builder").tap()
        XCTAssertTrue(says("It arrives on Thursday"))
        let field = element("agentPrompt")
        field.tap(); field.typeText("Cut them today")
        XCTAssertFalse(element("agentNote").exists, "it's idle")
        shot("c06_typing_" + look)
        app.buttons["agentSend"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "agentUser").matching(NSPredicate(format: "label CONTAINS 'Cut them today'")).firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(received("Trellis builder").last, "Cut them today")
        XCTAssertTrue(element("agentWorking").waitForExistence(timeout: 5))
        shot("c07_working_" + look)
        field.tap(); field.typeText("and sand them")
        XCTAssertTrue(element("agentNote").waitForExistence(timeout: 5))
        XCTAssertTrue(element("agentNote").label.contains("during this turn"), element("agentNote").label)
    }

    /// What it asks is above the box, with only the ways to answer that it takes.
    func testAnAgentAsksInItsConversation() throws {
        openGoal()
        element("goalAgents").tap()
        agent("Trellis builder").tap()
        XCTAssertTrue(says("It arrives on Thursday"))
        XCTAssertEqual(call("/agent-asks", ["request": "piSelect"]), "asked")
        XCTAssertTrue(app.staticTexts["Which saw should I use?"].waitForExistence(timeout: 10))
        let own = element("phone-approval-own-answer")
        XCTAssertTrue(says("Hand saw"))
        XCTAssertFalse(own.exists, "it takes only what it listed")
        shot("c08_choice_" + look)
        XCTAssertEqual(call("/agent-asks", ["request": "piEditor"]), "asked")
        XCTAssertTrue(app.staticTexts["Edit the note for the timber yard"].waitForExistence(timeout: 10))
        XCTAssertTrue(own.waitForExistence(timeout: 5))
        XCTAssertEqual(own.value as? String, "12 slats, 1800 mm, larch.\nPlease deliver before noon.")
        XCTAssertTrue(app.buttons["Dismiss"].exists)
        shot("c09_prefilled_" + look)
    }

    /// The Mac stops answering and comes back: the conversation stays, and goes on.
    func testTheConversationGoesOnAfterAReconnect() throws {
        openGoal()
        element("goalAgents").tap()
        agent("Trellis builder").tap()
        XCTAssertTrue(says("It arrives on Thursday"))
        call("/stop")
        XCTAssertTrue(element("agentBlocker").waitForExistence(timeout: 30))
        XCTAssertTrue(says("It arrives on Thursday"))
        XCTAssertEqual(call("/agent-says", ["id": "n2", "text": "Back at work."]), "said")
        call("/start")
        XCTAssertTrue(app.staticTexts["Back at work."].waitForExistence(timeout: 40))
    }

    /// #397: the More menu opens the list from anywhere in the discussion.
    func testTheMoreMenuOpensTheAgents() throws {
        openGoal()
        XCTAssertTrue(says("Primer is on its way"))
        let more = element("goalMore")
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        more.tap()
        let item = app.buttons["menuAgents"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        shot("b01_more_menu_" + look)
        item.tap()
        XCTAssertTrue(agent("Shed lead").waitForExistence(timeout: 10))
        XCTAssertTrue(agent("Primer buyer").exists)
        shot("b02_agents_from_menu_" + look)
    }

    func testAnOlderMacHasNoAgentsRow() throws {
        XCTAssertEqual(call("/withhold", ["features": "session.prompt"]), "withheld session.prompt")
        call("/stop"); call("/start")
        openGoal()
        XCTAssertTrue(says("Primer is on its way"))
        XCTAssertFalse(element("goalAgents").exists)
        // Nor an Agents item in its More menu (#397).
        if element("goalMore").exists {
            element("goalMore").tap()
            XCTAssertFalse(app.buttons["menuAgents"].waitForExistence(timeout: 2))
        }
    }
    func testAMacWithoutConversationsSendsPromptsAsBefore() throws {
        XCTAssertEqual(call("/withhold", ["features": "session.timeline"]), "withheld session.timeline")
        call("/stop"); call("/start")
        openGoal()
        element("goalAgents").tap()
        agent("Trellis builder").tap()
        XCTAssertTrue(app.navigationBars["Send to Agent"].waitForExistence(timeout: 10))
        XCTAssertTrue(element("agentPrompt").exists)
    }
}
