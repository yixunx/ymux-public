import XCTest

/// Reading and replying on a goal page (#261), against `ymux-probe --phone-fixture`
/// (docs/ios.md): a long discussion opens showing its newest post without a scroll,
/// tables render as tables, and a reply can choose and keep the request it answers
/// while typing. Same environment as PhoneFlowUITests.
final class GoalReadingUITests: FixtureUITestCase {
    /// On screen, not just in the accessibility tree: inside the window and below the navigation bar.
    private func onScreen(_ element: XCUIElement) -> Bool {
        guard element.exists else { return false }
        let window = app.windows.firstMatch.frame
        let top = app.navigationBars.firstMatch.frame.maxY
        let frame = element.frame
        return frame.maxY > top + 10 && frame.minY < window.maxY - 60 && frame.height > 0
    }
    private func openGoal(_ title: String) {
        let row = app.staticTexts[title].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()
    }

    /// Scrolls up until the discussion's first post shows; earlier posts appear on the way
    /// (on iOS 17 only through the "Show earlier posts" button). The page's top has the goal's
    /// requests and its description above the discussion (#296), which can push the first post
    /// below the screen: once the description shows, a short scroll down brings it up.
    @discardableResult private func scrollToFirstPost() -> XCUIElement {
        let first = text(containing: "Where things stand")
        // A loop with `where` would test its condition all 150 times; stop once it's there (#299).
        for _ in 0..<150 {
            guard !onScreen(first), !first.exists else { break }
            app.swipeDown(velocity: 6000)
            let more = app.buttons["showOlder"]
            if more.exists, more.isHittable, ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 18 { more.tap() }
        }
        // Once it has loaded, fast swipes can pass it and stop at the top of the page, where the
        // goal's requests, its description and the first requests' entry push it just below
        // the screen. Bring it into view slowly.
        for _ in 0..<12 {
            guard first.exists, !onScreen(first) else { break }
            if first.frame.minY > app.windows.firstMatch.frame.maxY / 2 { app.swipeUp(velocity: .slow) } else { app.swipeDown(velocity: 6000) }
        }
        return first
    }

    /// Opens the reply target's list; a tap while the keyboard is still settling can go unanswered, so it tries again.
    private func openMenu(_ menu: XCUIElement, showing item: XCUIElement) -> Bool {
        for _ in 0..<3 {
            menu.tap()
            if item.waitForExistence(timeout: 3), item.isHittable { return true }
        }
        return false
    }

    /// The newest post is on screen in full, above the reply box.
    private func showsInFull(_ element: XCUIElement) -> Bool {
        onScreen(element) && element.frame.maxY <= app.textFields["composer"].frame.minY
    }

    /// The owner's report: opening a long goal showed a blank screen until a scroll.
    /// It happened once older pages were in the cache, and after the app restarted.
    func testALongDiscussionOpensOnItsNewestPost() throws {
        let marker = "Newest post " + UUID().uuidString.prefix(6)
        XCTAssertEqual(call("/post", ["goal": "Reach the Mac over Tailscale", "text": marker]), "posted")
        openGoal("Reach the Mac over Tailscale")
        let newest = text(containing: marker)
        XCTAssertTrue(newest.waitForExistence(timeout: 15))
        sleep(2) // let any late layout settle, as the owner would see it
        shot("tailscale_opened")
        XCTAssertTrue(showsInFull(newest), "the newest post is on screen without scrolling")

        // Scroll to the top: earlier posts show, from the Mac and then the cache, until the first.
        let first = scrollToFirstPost()
        shot("tailscale_oldest")
        XCTAssertTrue(onScreen(first), "scrolling up reaches the first post")

        // With every page in the cache, opening it again shows the newest post.
        app.navigationBars.buttons.firstMatch.tap()
        openGoal("Reach the Mac over Tailscale")
        sleep(2)
        shot("tailscale_reopened")
        XCTAssertTrue(showsInFull(text(containing: marker)), "the newest post is on screen when the goal is opened again")

        // And after the app restarts, from the cache.
        app.navigationBars.buttons.firstMatch.tap()
        sleep(1) // the cache is saved shortly after a change
        app.terminate()
        app = XCUIApplication()
        app.launch()
        openGoal("Reach the Mac over Tailscale")
        XCTAssertTrue(text(containing: marker).waitForExistence(timeout: 15))
        sleep(2)
        shot("tailscale_after_restart")
        XCTAssertTrue(showsInFull(text(containing: marker)), "the newest post is on screen after a restart")
    }

    func testTablesShowAsTables() throws {
        openGoal("Reach the Mac over Tailscale")
        let table = app.descendants(matching: .any).matching(identifier: "markdownTable").firstMatch
        _ = text(containing: "I recommend turning ATS off").waitForExistence(timeout: 15)
        sleep(1)
        shot("table_summary")
        XCTAssertTrue(table.waitForExistence(timeout: 5), "the summary's table is a table")
        // A cell is its own text, not a run of pipes.
        XCTAssertTrue(app.staticTexts["Tailscale HTTPS certificates"].exists)
        XCTAssertFalse(text(containing: "|---|").exists, "no Markdown table syntax shows")
        // A wider table, with code in its cells.
        // (Every "Check" post has this table; any of them will do.)
        let cells = app.staticTexts.matching(NSPredicate(format: "label == %@", "NXDOMAIN on the phone, resolves on the Mac"))
        let cellOnScreen = { cells.allElementsBoundByIndex.contains { self.onScreen($0) } }
        for _ in 0..<12 { guard !cellOnScreen() else { break }; app.swipeDown(velocity: .slow) }
        shot("table_wide")
        XCTAssertTrue(cellOnScreen(), "the wide table's cells are their own texts")
    }

    /// The owner's report (#301): a two-column table whose cells wrap to different numbers of
    /// lines cut off its last row, and its short rows were as tall as several lines. Each row
    /// should be as tall as its tallest cell, and the table tall enough for all of them, at the
    /// default text size and a large one.
    func testWrappedTableRowsShowInFull() throws {
        for (size, name) in [(nil, "default"), ("UICTContentSizeCategoryAccessibilityM", "large")] as [(String?, String)] {
            if let size {
                app.terminate()
                app.launchArguments = ["-UIPreferredContentSizeCategoryName", size]
                app.launch()
                let tab = app.tabBars.buttons["Needs you"]
                if tab.waitForExistence(timeout: 10) { tab.tap() }
            }
            openGoal("Reach the Mac over Tailscale")
            // The summary's second table: one-line cells beside cells of two to four lines.
            let rows = [["看到的情况", "下一步怎么做"], ["名字解析失败", "先查 MagicDNS"], ["IP 被 ATS 拦截", "关掉 ATS"],
                        ["连上后又断开", "看 Mac 上"], ["两边都在线但 ping 不通", "重启 Tailscale"], ["一切正常", "不用做什么"]]
            let cell = { (start: String) in self.app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", start)).firstMatch }
            let last = cell("一切正常")
            XCTAssertTrue(last.waitForExistence(timeout: 15), "the table is there (\(name))")
            let table = app.descendants(matching: .any).matching(identifier: "markdownTable")
                .containing(NSPredicate(format: "label == %@", "一切正常")).firstMatch
            sleep(1)
            // (A switch of appearance takes a moment to reach a page that doesn't move.)
            for (appearance, look) in appearances { XCUIDevice.shared.appearance = appearance; sleep(2); shot("table_wrapped_\(name)_\(look)") }
            XCUIDevice.shared.appearance = .light
            let frame = table.frame
            for column in rows.last! {
                XCTAssertLessThanOrEqual(cell(column).frame.maxY, frame.maxY, "the last row's \"\(column)\" is inside the table (\(name)): \(cell(column).frame) in \(frame)")
            }
            // Between one row's tallest cell and the next row's text: the two cells' padding
            // (6 pt each), not empty lines.
            for (row, next) in zip(rows, rows.dropFirst()) {
                let bottom = row.map { cell($0).frame.maxY }.max()!
                let gap = cell(next[0]).frame.minY - bottom
                XCTAssertLessThan(gap, 20, "no empty space under \"\(row[0])\" (\(name)): \(gap) pt")
            }
        }
    }

    /// The owner's report: after scrolling down and typing, there's no way to see or
    /// choose which request the reply answers.
    func testAReplyKeepsAndChangesItsRequestWhileTyping() throws {
        openGoal("Reach the Mac over Tailscale")
        _ = text(containing: "I recommend turning ATS off").waitForExistence(timeout: 15)
        let composer = app.textFields["composer"]
        composer.tap()
        let words = "Turn ATS off " + UUID().uuidString.prefix(6)
        composer.typeText(words)
        let target = app.buttons["replyTarget"]
        shot("reply_typing")
        XCTAssertTrue(target.waitForExistence(timeout: 3) && target.isHittable, "the reply target shows above the keyboard while typing")
        XCTAssertTrue(target.label.contains("Choose how the phone should connect"), "an empty reply box answers the first request, as on the Mac: \(target.label)")
        // Choose the other request from the composer itself.
        let second = app.buttons["replyTarget-1"]
        XCTAssertTrue(openMenu(target, showing: second))
        shot("reply_choosing")
        second.tap()
        XCTAssertTrue(target.label.contains("Check that MagicDNS is on"), target.label)
        XCTAssertEqual(composer.value as? String, words, "choosing keeps what's typed")
        app.buttons["send"].tap()
        let delivered = NSPredicate { _, _ in self.call("/quoted", ["text": words]) == "Check that MagicDNS is on in the admin console" }
        wait(for: [expectation(for: delivered, evaluatedWith: nil)], timeout: 15)

        // A request's Reply button targets the composer instead of opening a sheet.
        let other = "About the connection " + UUID().uuidString.prefix(6)
        _ = scrollToFirstPost()
        app.buttons["Reply"].firstMatch.tap()
        XCTAssertTrue(target.waitForExistence(timeout: 3) && target.label.contains("Choose how the phone should connect"), target.label)
        composer.typeText(other)
        shot("reply_from_button")
        // And "Discussion" turns it into an ordinary reply.
        XCTAssertTrue(openMenu(target, showing: app.buttons["replyTarget-none"]))
        app.buttons["replyTarget-none"].tap()
        XCTAssertFalse(target.label.contains("Choose how"), target.label)
        app.buttons["send"].tap()
        let plain = NSPredicate { _, _ in self.call("/quoted", ["text": other]) == "none" }
        wait(for: [expectation(for: plain, evaluatedWith: nil)], timeout: 15)
    }
}
