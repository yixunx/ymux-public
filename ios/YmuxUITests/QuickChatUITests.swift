import XCTest

final class QuickChatUITests: FixtureUITestCase {
    override var startTab: String? { "Quick chat" }

    func testNeedsYouOpensQuickChatAndInlineAppLoads() throws {
        XCTAssertTrue(text(containing: "When should I plant basil?").waitForExistence(timeout: 15))
        app.tabBars.buttons["Needs you"].tap()
        XCTAssertEqual(call("/quick-chat-approval"), "added")
        let open = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'open-' AND identifier ENDSWITH ':fixture-quick-chat'")).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
        let composer = app.textFields["quickChatComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        let command = app.staticTexts["git log -5 --oneline"]
        XCTAssertTrue(command.waitForExistence(timeout: 5))
        app.buttons["Allow once"].tap()
        until { !command.exists }
        composer.tap(); composer.typeText("Show the archive app")
        app.buttons["quickChatSend"].tap()
        let card = element("inlineApp")
        XCTAssertTrue(card.waitForExistence(timeout: 20))
        XCTAssertEqual(card.label, "Archive candidates")
        card.tap()
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["anki-tools"].waitForExistence(timeout: 20))
        shot("quick-chat-app")
    }

    func testPictureOnSecondChat() throws {
        XCTAssertTrue(text(containing: "When should I plant basil?").waitForExistence(timeout: 15))
        app.buttons["quickChatNew"].tap()
        XCTAssertTrue(element("quickChatEmpty").waitForExistence(timeout: 12))
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400), format: format).image { context in
            UIColor.systemTeal.setFill(); context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
            UIColor.white.setFill(); context.fill(CGRect(x: 60, y: 120, width: 480, height: 160))
        }
        let composer = app.textFields["quickChatComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["attachPhoto"].exists, "the photo button, as in a goal")
        // New already focused the field. Tapping it again opens the system edit menu.
        let words = "/clear"
        composer.typeText(words)
        let paste = app.buttons["pasteImage"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "the clipboard's picture can be pasted")
        paste.tap()
        XCTAssertTrue(app.descendants(matching: .any)["attachedImage"].waitForExistence(timeout: 10))
        // The attachment makes /clear ordinary message text.
        shot("quick-chat-photo-attached")
        app.buttons["quickChatSend"].tap()
        XCTAssertFalse(app.descendants(matching: .any)["attachedImage"].exists, "the composer is empty again")
        XCTAssertTrue(app.buttons["discussionImage"].firstMatch.waitForExistence(timeout: 15), "the sent picture shows in the discussion")
        XCTAssertTrue(text(containing: words).waitForExistence(timeout: 10))
        XCTAssertTrue(text(containing: "Got it: “" + words).waitForExistence(timeout: 15), "quick chat answers")

        shot("quick-chat-photo-sent")
        app.buttons["quickChatSwitch"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "When should I plant basil?")).firstMatch.tap()
        XCTAssertTrue(text(containing: "When should I plant basil?").waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["discussionImage"].firstMatch.exists)
    }

    func testNewSendSwitchCloseAndClear() throws {
        let first = "When should I plant basil?"
        XCTAssertTrue(text(containing: first).waitForExistence(timeout: 15))
        app.buttons["quickChatNew"].tap()
        XCTAssertTrue(element("quickChatEmpty").waitForExistence(timeout: 12))
        XCTAssertFalse(text(containing: first).exists)
        let composer = app.textFields["quickChatComposer"]
        let message = "How much sun?"
        composer.tap(); composer.typeText(message)
        app.buttons["quickChatSend"].tap()
        XCTAssertTrue(element("quickChatWorking").waitForExistence(timeout: 5))
        XCTAssertTrue(text(containing: "Got it: “" + message).waitForExistence(timeout: 20))
        XCTAssertTrue(call("/quick-chat", ["text": message]).hasPrefix("1 chats=2"))
        XCTAssertTrue(call("/manager", ["text": message]).hasPrefix("0 "))
        shot("quick-chat-" + (Self.shotSuffix ?? "light"))
        if Self.shotSuffix == nil { inDark { shot("quick-chat-dark") } }
        app.buttons["quickChatSwitch"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", first)).firstMatch.tap()
        XCTAssertTrue(text(containing: first).waitForExistence(timeout: 10))
        XCTAssertFalse(text(containing: message).exists)
        app.buttons["quickChatSwitch"].tap()
        app.buttons["quickChatClose"].tap()
        XCTAssertTrue(text(containing: message).waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["quickChatSwitch"].exists)
        app.buttons["quickChatClear"].tap()
        XCTAssertTrue(element("quickChatEmpty").waitForExistence(timeout: 12))
        XCTAssertEqual(call("/quick-chat"), "0 chats=1 entries=0")
        app.tabBars.buttons["Manager"].tap()
        XCTAssertTrue(text(containing: "Plan a weekend trip to Kyoto").waitForExistence(timeout: 10))
    }
}
