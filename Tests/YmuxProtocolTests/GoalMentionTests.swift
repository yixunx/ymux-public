import XCTest
@testable import YmuxProtocol

/// Finding the goals a text mentions (#478), shared by the Mac and the iPhone.
final class GoalMentionTests: XCTestCase {
    private let id = "5EEDF00D-4D1E-4F0A-9B0E-0A1B2C3D4E5F"

    func testAGoalLinkNamesOneGoalAndNothingElse() {
        func parse(_ text: String) -> String? { URL(string: text).flatMap(GoalReference.goalID) }
        XCTAssertEqual(parse("ymux://goal?id=" + id), id)
        XCTAssertEqual(parse("YMUX://Goal/?id=5EEDF00D"), "5EEDF00D", "a shortened ID")
        XCTAssertEqual(GoalReference.url(id).flatMap(GoalReference.goalID), id)
        for bad in ["ymux://goal", "ymux://goal?id=", "ymux://goal?id=a&id=b", "ymux://goal?id=a&host=b", "ymux://goal?name=a", "ymux://goal/a?id=a", "ymux://u@goal?id=a", "ymux://goal:1?id=a",
                    "ymux://goal?id=a%20b", "ymux://goal?id=%3Cb%3E", "ymux://review?guide=a", "https://goal?id=a", "ymux://goal?id=" + String(repeating: "a", count: 65)] {
            XCTAssertNil(parse(bad), bad)
        }
    }

    func testMarkdownLinkKeepsTheTitleOnOneLineAndEscapesItsSyntax() {
        let link = GoalReference.markdownLink(title: "修复 [beta]\n*a_b* (x) \\ & $5", id: id)
        XCTAssertEqual(link, #"[修复 &#91;beta&#93; \*a\_b\* (x) \\ \& \$5](ymux://goal?id=\#(id))"#)
        XCTAssertEqual(GoalReference.plainLinks(link), #"修复 [beta] *a_b* (x) \ & $5"#)
    }

    func testMessageTargetAndMarkdown() throws {
        let entry = UUID().uuidString
        let url = try XCTUnwrap(GoalReference.url(id, entryID: entry))
        XCTAssertEqual(url.absoluteString, "ymux://goal?id=\(id)&entry=\(entry)")
        XCTAssertEqual(GoalReference.goalID(url), id)
        XCTAssertEqual(GoalReference.target(url)?.entryID, entry)
        XCTAssertEqual(GoalReference.target(URL(string: "YMUX://Goal/?entry=\(entry)&id=\(id)")!), GoalReference.target(url))
        XCTAssertNil(GoalReference.target(GoalReference.url(id)!)?.entryID)
        for query in ["entry=a", "id=a&entry", "id=a&entry=", "id=a&entry=b&entry=c", "id=a&entry=b&host=h",
                      "id=a&entry=%26id%3Db", "id=a&entry=%3Cscript%3E", "id=a&entry=" + String(repeating: "a", count: 65)] {
            XCTAssertNil(GoalReference.target(URL(string: "ymux://goal?" + query)!), query)
        }
        let title = "A [beta] *x* \\ $5"
        let link = GoalReference.markdownLink(title: title, id: id, entryID: entry)
        XCTAssertEqual(link, #"[A &#91;beta&#93; \*x\* \\ \$5 · message](\#(url))"#)
        XCTAssertEqual(GoalReference.plainLinks(link), title + " · message")
        XCTAssertEqual(GoalReference.plainLinks(link) { _ in "Current" }, "Current · message")
    }

    func testBareIDsStandAlone() {
        func found(_ text: String) -> [String] { GoalReference.bareIDs(in: text).map { String(text[$0]) } }
        XCTAssertEqual(found("goal manager 在 devbox 上建好了 goal 5EEDF00D"), ["5EEDF00D"])
        XCTAssertEqual(found("目标5EEDF00D。然后（\(id)）"), ["5EEDF00D", id], "CJK text and punctuation may touch it")
        XCTAssertEqual(found("5eedf00d, (5EEDF00D) and 5EEDF00D."), ["5eedf00d", "5EEDF00D", "5EEDF00D"])
        XCTAssertEqual(found("See 5EEDF00D… now"), ["5EEDF00D"])
        for text in ["commit 5eedf00da1", "5eedf00d4d1e4f0a9b0e0a1b2c3d4e5f5eedf00d", "5EEDF00", "5EEDF0G8", "a/5EEDF00D", "5EEDF00D/log", "~/5EEDF00D", "5EEDF00D.log", "v1.5EEDF00D", "#5EEDF00D",
                     "goal-5EEDF00D", "5EEDF00D-notes", "5EEDF00D_old", "https://x.dev/?id=5EEDF00D", "me@5EEDF00D", "0x5EEDF00D", id + "-2", "x" + id, "/goals/" + id, id + "/a", #"C:\5EEDF00D"#] {
            XCTAssertEqual(found(text), [], text)
        }
    }

    func testWordsAroundTheTitle() {
        var mention = GoalMention(goalID: id, title: "Fix the sync", status: .working)
        XCTAssertEqual(mention.suffix, "", "working, waiting and idle have only a mark, so the text doesn't move as they change")
        mention.status = .needsYou; mention.host = "devbox"; mention.offline = true
        XCTAssertEqual(mention.suffix.replacingOccurrences(of: "\u{00A0}", with: " "), " · devbox · needs you · offline")
        XCTAssertTrue(mention.help(label: "Sync").contains("Needs you on devbox, when its host was last connected"))
        XCTAssertTrue(mention.help(label: "Sync").contains("Written as “Sync”"))
        XCTAssertFalse(mention.help(label: "Fix the sync").contains("Written as"))
        mention.title = String(repeating: "word ", count: 60) + "\nend"
        XCTAssertEqual(mention.shownTitle.last, "…"); XCTAssertLessThanOrEqual(mention.shownTitle.count, GoalMention.titleLimit)
        let missing = GoalMention.notFound(id, note: "devbox is offline.")
        XCTAssertEqual(missing.title, "5EEDF00D"); XCTAssertEqual(missing.plain, "5EEDF00D (not found)")
        XCTAssertTrue(missing.help(label: "Old").contains("devbox is offline."))
    }

    func testPlainTextNamesALinkedGoal() {
        let link = #"[Fix \[beta\] sync](ymux://goal?id=\#(id))"#
        XCTAssertEqual(GoalReference.plainLinks("Blocked by \(link) and [docs](https://x.dev)."), "Blocked by Fix [beta] sync and [docs](https://x.dev).")
        XCTAssertEqual(GoalReference.plainLinks("Blocked by \(link).") { $0 == self.id ? "New title" : nil }, "Blocked by New title.")
        XCTAssertEqual(GoalReference.plainLinks("No links, 5EEDF00D"), "No links, 5EEDF00D")
    }

    #if canImport(Darwin)
    func testMentionsInMarkdownLeaveCodeAndLinksAlone() throws {
        func mentions(_ markdown: String) throws -> [String] {
            try MarkdownEmphasis.parse(markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)).goalMentions.map { ($0.label.map { "[\($0)]" } ?? ($0.isCode ? "code " : "")) + $0.id }
        }
        XCTAssertEqual(try mentions("[The **big** one](ymux://goal?id=\(id)) and 5EEDF00D, **5EEDF00D** or `5EEDF00D`"), ["[The big one]" + id, "5EEDF00D", "5EEDF00D", "code 5EEDF00D"])
        XCTAssertEqual(try mentions("`git show 5EEDF00D`, [5EEDF00D](https://x.dev) and <https://x.dev/5EEDF00D>"), [])
    }
    #endif
}
