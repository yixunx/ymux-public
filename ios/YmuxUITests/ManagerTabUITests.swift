import XCTest

/// The Manager tab (#280) against `ymux-probe --phone-fixture`, whose goal manager is
/// answered by a stand-in Codex host: the tab comes first and opens on a new install, shows
/// the discussion (with an update) as the Mac does, sends a message that the manager
/// answers, and Clear empties it and starts over. Same environment as PhoneFlowUITests.
final class ManagerTabUITests: FixtureUITestCase {
    override var startTab: String? { nil }

    private func send(_ message: String) {
        let composer = app.textFields["managerComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        composer.tap(); composer.typeText(message)
        app.buttons["managerSend"].tap()
    }

    func testInboxOpensRequestedConversationAndManagerApproves() throws {
        XCTAssertNotNil(status("Connected"))
        let new = app.buttons["managerNew"]
        XCTAssertTrue(new.waitForExistence(timeout: 10))
        new.tap()
        XCTAssertTrue(element("managerEmpty").waitForExistence(timeout: 12))
        send("Check recent changes")
        XCTAssertTrue(text(containing: "Got it: “Check recent changes").waitForExistence(timeout: 20))
        app.buttons["managerSwitch"].tap()
        let original = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Plan a weekend trip to Kyoto'")).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        original.tap()
        XCTAssertTrue(text(containing: "Plan a weekend trip to Kyoto").waitForExistence(timeout: 10))
        app.tabBars.buttons["Needs you"].tap()
        XCTAssertEqual(call("/approval-inbox"), "added")
        let open = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'open-' AND identifier ENDSWITH ':fixture-manager'")).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
        XCTAssertTrue(app.textFields["managerComposer"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["managerCloseToolbar"].waitForExistence(timeout: 5))
        let command = app.staticTexts["git log -5 --oneline"]
        XCTAssertTrue(command.waitForExistence(timeout: 5))
        let allow = app.buttons["Allow once"]
        XCTAssertTrue(allow.isHittable)
        XCTAssertLessThan(allow.frame.maxY, app.textFields["managerComposer"].frame.minY)
        shot("manager_" + (Self.shotSuffix ?? "light"))
        allow.tap()
        until { !command.exists }
        app.tabBars.buttons["Needs you"].tap()
        XCTAssertFalse(open.exists)
    }

    func testNewSwitchAndCloseConversation() throws {
        let first = "Plan a weekend trip to Kyoto"
        XCTAssertTrue(text(containing: first).waitForExistence(timeout: 20))
        let new = app.buttons["managerNew"], picker = app.buttons["managerSwitch"]
        let clear = app.buttons["managerClear"], close = app.buttons["managerCloseToolbar"]
        XCTAssertTrue(new.waitForExistence(timeout: 5))
        XCTAssertFalse(picker.exists)
        XCTAssertTrue(clear.exists)
        XCTAssertFalse(close.exists)
        shot("09_one")
        new.tap()
        XCTAssertTrue(element("managerEmpty").waitForExistence(timeout: 12))
        XCTAssertTrue(picker.waitForExistence(timeout: 8))
        XCTAssertFalse(text(containing: first).exists)
        XCTAssertFalse(clear.exists)
        XCTAssertEqual(close.label, "Close conversation")
        until { close.isEnabled }
        let second = "Compare two train routes"
        send(second)
        XCTAssertTrue(text(containing: "Got it: “" + second).waitForExistence(timeout: 20))
        XCTAssertTrue(call("/manager", ["text": second]).hasPrefix("0 "))
        shot("09_second")
        picker.tap()
        let original = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", first)).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        shot("09_menu")
        original.tap()
        XCTAssertTrue(text(containing: first).waitForExistence(timeout: 8))
        XCTAssertFalse(text(containing: second).exists)
        XCTAssertTrue(clear.exists)
        XCTAssertFalse(close.exists)
        picker.tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", second)).firstMatch.tap()
        XCTAssertTrue(text(containing: "Got it: “" + second).waitForExistence(timeout: 8))
        XCTAssertFalse(clear.exists)
        close.tap()
        XCTAssertTrue(text(containing: first).waitForExistence(timeout: 8))
        XCTAssertFalse(picker.exists)
        XCTAssertTrue(app.navigationBars["Goal manager"].exists)
        XCTAssertTrue(clear.exists)
        XCTAssertFalse(close.exists)
        shot("09_back")

        // The title menu still closes a conversation, including an empty one.
        new.tap()
        XCTAssertTrue(element("managerEmpty").waitForExistence(timeout: 12))
        picker.tap()
        app.buttons["managerClose"].tap()
        XCTAssertTrue(text(containing: first).waitForExistence(timeout: 8))
        XCTAssertFalse(picker.exists)
    }

    func testManagerTabSendsAndClears() throws {
        // First in the tab bar, and where a new install opens.
        XCTAssertTrue(app.navigationBars["Goal manager"].waitForExistence(timeout: 20), "opens on the Manager tab")
        XCTAssertEqual(app.tabBars.buttons.firstMatch.label, "Manager")
        // The discussion as the Mac has it: the user's message, the answer, and an update.
        XCTAssertTrue(text(containing: "Plan a weekend trip to Kyoto").waitForExistence(timeout: 15))
        XCTAssertTrue(text(containing: "Created Plan the Kyoto trip").exists || text(containing: "Plan the Kyoto trip").exists)
        XCTAssertTrue(text(containing: "Update · in response to: A goal changed").exists, "the update says what started it")
        shot("m01_manager_light")

        // A message: the manager works, then answers; the Mac has it once.
        let message = "Find a dentist near the office " + UUID().uuidString.prefix(4)
        send(message)
        XCTAssertTrue(text(containing: message).waitForExistence(timeout: 10))
        // Working, unless the message steered a turn (a goal review other tests' replies started)
        // that ends at once; the fixture's goal manager also leads its goals.
        let working = app.descendants(matching: .any)["managerWorking"], answer = text(containing: "Got it: “" + message)
        until(10) { working.exists || answer.exists }
        if working.exists { shot("m02_manager_working") }
        XCTAssertTrue(answer.waitForExistence(timeout: 15), "the answer arrives")
        XCTAssertTrue(call("/manager", ["text": message]).hasPrefix("1 "), "delivered once")
        shot("m03_manager_answered")

        // Both entry points stay disabled while the manager is working.
        let clear = app.buttons["managerClear"]
        XCTAssertEqual(call("/turn", ["session": "Garden lead", "on": "1"]), "running")
        until { clear.exists && !clear.isEnabled }
        app.buttons["managerMenu"].tap()
        let menuClear = app.buttons["Clear Goal Manager"]
        XCTAssertTrue(menuClear.waitForExistence(timeout: 5))
        XCTAssertFalse(menuClear.isEnabled)
        shot("m04_manager_menu_blocked")
        // Close the native menu, then wait for the host to let the manager clear.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.6)).tap()
        until { !menuClear.exists }
        XCTAssertEqual(call("/turn", ["session": "Garden lead", "on": "0"]), "idle")
        until { clear.isEnabled }
        XCTAssertEqual(clear.label, "Clear conversation")
        XCTAssertTrue(call("/manager").hasSuffix("clears=0"))
        clear.tap()
        XCTAssertTrue(app.descendants(matching: .any)["managerEmpty"].waitForExistence(timeout: 15), "the discussion empties")
        XCTAssertTrue(call("/manager").hasSuffix("entries=0 clears=1"))
        XCTAssertFalse(text(containing: message).exists)
        shot("m06_manager_cleared")

        // It starts over: a new message, a new answer.
        let after = "Start over " + UUID().uuidString.prefix(4)
        send(after)
        XCTAssertTrue(text(containing: "Got it: “" + after).waitForExistence(timeout: 15))
        until { self.call("/manager", ["text": after]) == "1 entries=2 clears=1" }
        inDark { shot("m07_manager_dark") }

        // The menu also clears immediately when the manager is idle.
        until { clear.isEnabled }
        app.buttons["managerMenu"].tap()
        XCTAssertTrue(menuClear.waitForExistence(timeout: 5))
        XCTAssertTrue(menuClear.isEnabled)
        shot("m05_manager_menu_ready")
        menuClear.tap()
        XCTAssertTrue(app.descendants(matching: .any)["managerEmpty"].waitForExistence(timeout: 15))
        XCTAssertTrue(call("/manager").hasSuffix("entries=0 clears=2"))
    }

    func testManagerComposerSlashClearKeepsTheDraftWhileBlockedAndClearsWhenIdle() throws {
        XCTAssertTrue(app.navigationBars["Goal manager"].waitForExistence(timeout: 20))
        XCTAssertTrue(text(containing: "Plan a weekend trip to Kyoto").waitForExistence(timeout: 15))
        let clear = app.buttons["managerClear"]
        let composer = app.textFields["managerComposer"]
        let submit = app.buttons["managerSend"]
        let error = app.staticTexts["managerClearError"]
        let before = call("/manager", ["text": "/clear"])
        XCTAssertEqual(before, "0 entries=3 clears=0")

        XCTAssertEqual(call("/turn", ["session": "Garden lead", "on": "1"]), "running")
        until { clear.exists && !clear.isEnabled }
        send("  /clear ")
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertTrue(error.label.contains("working"), error.label)
        XCTAssertEqual(composer.value as? String, "  /clear ")
        XCTAssertEqual(call("/manager", ["text": "/clear"]), before)
        shot("m11_slash_clear_blocked")

        XCTAssertEqual(call("/turn", ["session": "Garden lead", "on": "0"]), "idle")
        until { clear.isEnabled }
        submit.tap()
        XCTAssertTrue(app.descendants(matching: .any)["managerEmpty"].waitForExistence(timeout: 15))
        XCTAssertEqual(call("/manager", ["text": "/clear"]), "0 entries=0 clears=1")
        until { composer.value as? String != "  /clear " && !error.exists }
        shot("m12_slash_clear_after")
    }

    /// #325: a picture goes to the goal manager as to a goal's lead. It's pasted (or picked from
    /// the library), sent with the text, stored on the Mac in the goal manager's folder, the
    /// manager gets its path, and it shows in the discussion. A Mac without
    /// `manager.attachments` offers no photos.
    func testManagerTabSendsAPicture() throws {
        XCTAssertTrue(app.navigationBars["Goal manager"].waitForExistence(timeout: 20))
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400), format: format).image { context in
            UIColor.systemTeal.setFill(); context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
            UIColor.white.setFill(); context.fill(CGRect(x: 60, y: 120, width: 480, height: 160))
        }
        let composer = app.textFields["managerComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["attachPhoto"].exists, "the photo button, as in a goal")
        composer.tap()
        let paste = app.buttons["pasteImage"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "the clipboard's picture can be pasted")
        paste.tap()
        XCTAssertTrue(app.descendants(matching: .any)["attachedImage"].waitForExistence(timeout: 10))
        // The attachment makes /clear ordinary message text.
        let words = "/clear"
        composer.typeText(words)
        shot("m08_manager_image_attached")
        app.buttons["managerSend"].tap()
        until(20) { self.call("/manager-images") == "1/1 paths" }
        XCTAssertFalse(app.descendants(matching: .any)["attachedImage"].exists, "the composer is empty again")
        XCTAssertTrue(app.buttons["discussionImage"].firstMatch.waitForExistence(timeout: 15), "the sent picture shows in the discussion")
        XCTAssertTrue(text(containing: words).waitForExistence(timeout: 10))
        XCTAssertTrue(text(containing: "Got it: “" + words).waitForExistence(timeout: 15), "the manager answers")
        XCTAssertTrue(call("/manager").hasSuffix("clears=0"))
        shot("m09_manager_image_sent")

        // An older Mac: no photo button, and text still goes.
        XCTAssertEqual(call("/withhold", ["features": "manager.attachments"]), "withheld manager.attachments")
        XCTAssertEqual(call("/stop"), "stopped")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "status").matching(NSPredicate(format: "label BEGINSWITH 'Offline'")).firstMatch.waitForExistence(timeout: 30))
        XCTAssertEqual(call("/start"), "started")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "status").matching(NSPredicate(format: "label CONTAINS 'Connected'")).firstMatch.waitForExistence(timeout: 45))
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["attachPhoto"].exists, "an older Mac would drop the pictures")
        shot("m10_manager_older_mac")
    }
}
