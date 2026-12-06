import XCTest

/// Mark as Done while a goal's agents are running (#269), against `ymux-probe --phone-fixture`:
/// "Repot the herbs" has a running lead, a running worker, a worker still starting, and a
/// running worker of its finished subgoal. The phone asks as the Mac does; Cancel leaves
/// the goal open, Let Them Finish marks it done without stopping anything, Stop Them Too
/// stops them, and an older Mac (features withheld) isn't asked. Same environment as
/// PhoneFlowUITests (YMUX_PAIRING, YMUX_CONTROL).
final class FinishGoalUITests: FixtureUITestCase {
    private let goal = "Repot the herbs"

    private func connected(_ timeout: TimeInterval = 20) -> Bool {
        app.descendants(matching: .any).matching(identifier: "status").matching(NSPredicate(format: "label BEGINSWITH 'Connected'")).firstMatch.waitForExistence(timeout: timeout)
    }
    private var goalStatus: String { call("/status", ["title": goal]) }
    private var sheetShown: Bool { app.buttons["letThemFinish"].exists }
    private func reopen() {
        let button = app.buttons["reopenGoal"]
        XCTAssertTrue(button.waitForExistence(timeout: 10)); button.tap()
        until { self.goalStatus == "active" }
        XCTAssertTrue(app.buttons["markGoalDone"].waitForExistence(timeout: 10))
    }
    private func openGoal() {
        let row = app.staticTexts[goal].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        for _ in 0..<6 { guard !row.isHittable else { break }; app.swipeUp() }
        row.tap()
        XCTAssertTrue(app.buttons["markGoalDone"].waitForExistence(timeout: 10) || app.buttons["reopenGoal"].exists)
    }
    /// The Mac goes away and comes back, so the phone reads its `hello` again. The connection
    /// icon is on the list, so this goes back to it and opens the goal again.
    private func reconnect() {
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertEqual(call("/stop"), "stopped")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "status").matching(NSPredicate(format: "label BEGINSWITH 'Offline'")).firstMatch.waitForExistence(timeout: 30))
        XCTAssertEqual(call("/start"), "started")
        XCTAssertTrue(connected(45))
        openGoal()
    }

    func testMarkDoneAsksAboutRunningAgents() throws {
        XCTAssertTrue(connected())
        app.tabBars.buttons["Goals"].tap()
        openGoal()
        let markDone = app.buttons["markGoalDone"]
        XCTAssertTrue(markDone.waitForExistence(timeout: 10))
        shot("d01_goal_running")

        // The question, with the Mac's words; Cancel leaves the goal open.
        markDone.tap()
        XCTAssertTrue(app.buttons["letThemFinish"].waitForExistence(timeout: 10), "asks first")
        XCTAssertTrue(app.staticTexts["Agents are still running on “\(goal)”"].exists)
        XCTAssertTrue(app.buttons["stopThemToo"].exists)
        shot("d02_question")
        let expected = ["Herb lead": "Lead · Working", "Soil buyer": "Worker · Working", "Label maker": "Worker · Starting", "Pot finder": "Worker of Pick the pots · Working"]
        for (title, line) in expected {
            let agent = app.descendants(matching: .any)["runningAgent-" + title]
            XCTAssertTrue(agent.exists, title)
            XCTAssertTrue(agent.label.contains(title) && agent.label.contains(line), agent.label)
        }
        XCTAssertTrue(app.staticTexts["Results from agents that finish later are kept, but nothing acts on them unless you reopen the goal."].exists)
        app.buttons["cancelFinish"].tap()
        XCTAssertFalse(app.buttons["letThemFinish"].waitForExistence(timeout: 2))
        sleep(1)
        XCTAssertEqual(goalStatus, "active", "Cancel changes nothing")

        // Let Them Finish: done, nothing stopped.
        markDone.tap()
        XCTAssertTrue(app.buttons["letThemFinish"].waitForExistence(timeout: 10))
        app.buttons["letThemFinish"].tap()
        until { self.goalStatus == "done" }
        XCTAssertEqual(call("/stopping", ["title": goal]), "0", "Let Them Finish stops nothing")
        shot("d03_let_them_finish_done")
        reopen()

        // An older Mac: no question, and Mark as Done is what it always was.
        XCTAssertTrue(call("/withhold", ["features": "goal.runningAgents,goal.stopAgents"]).hasPrefix("withheld goal.runningAgents"))
        reconnect()
        app.buttons["markGoalDone"].tap()
        until { self.goalStatus == "done" }
        XCTAssertFalse(sheetShown, "an older Mac isn't asked")
        XCTAssertEqual(call("/stopping", ["title": goal]), "0")
        shot("d04_older_mac_done")
        reopen()
        XCTAssertEqual(call("/withhold", ["features": ""]), "withheld ")
        reconnect()

        // Stop Them Too: done, and every agent the question listed is being stopped.
        app.buttons["markGoalDone"].tap()
        XCTAssertTrue(app.buttons["stopThemToo"].waitForExistence(timeout: 10))
        let listed = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'runningAgent-'")).count
        XCTAssertGreaterThan(listed, 0)
        shot("d05_question_again")
        app.buttons["stopThemToo"].tap()
        until { self.goalStatus == "done" }
        until { self.call("/stopping", ["title": self.goal]) == String(listed) }
        XCTAssertTrue(app.buttons["reopenGoal"].waitForExistence(timeout: 10))
        shot("d06_stopped_done")
    }
}
