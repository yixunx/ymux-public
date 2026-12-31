import SwiftUI
import XCTest
import YmuxProtocol
@testable import ymux

/// Goals that agent text mentions, on the phone (#478).
final class GoalMentionTests: XCTestCase {
    private let sync = "5EEDF00D-1111-4222-8333-444455556666"
    private let cache = "0A1B2C3D-1111-4222-8333-444455556666"
    private func goal(_ id: String, _ title: String, _ phase: String) -> HostAPI.GoalSummary {
        HostAPI.GoalSummary(id: id, title: title, status: phase == "done" ? "done" : "active", viewStatus: phase, phase: phase, phaseTitle: phase, needsYouCount: 0, humanActions: [], unseen: false, unseenUpdates: false, unseenReviewReplies: false, running: false, starred: false, projectIDs: [], order: 0, updatedAt: Date(timeIntervalSince1970: 0))
    }
    private var goals: GoalMentionIndex { GoalMentionIndex([goal(sync, "Fix the *sync*", "done"), goal(cache, "Cache", "working")]) }
    /// The words shown, and the links in them.
    private func shown(_ markdown: String, _ goals: GoalMentionIndex? = nil) -> (text: String, links: [URL]) {
        let text = MentionText.plain(MarkdownText.attributed(markdown), goals: goals ?? self.goals, marks: true)
        return (String(text.characters), text.runs[\.link].compactMap(\.0))
    }

    func testLinksAndBareIDsShowTheGoalAsItIsNow() {
        let url = GoalReference.url(sync)!
        for source in ["See [an old title](ymux://goal?id=\(sync)).", "See 5EEDF00D.", "See `5eedf00d`.", "See \(sync).", "See **5EEDF00D**."] {
            let result = shown(source)
            XCTAssertEqual(result.text, "See ● Fix the *sync* ·\u{00A0}done.", source)
            XCTAssertEqual(result.links, [url], source)
        }
        XCTAssertEqual(shown("# 5EEDF00D\n\n- 0A1B2C3D\n- other").text, "● Fix the *sync* ·\u{00A0}done\n\n• ● Cache\n• other")
        let renamed = GoalMentionIndex([goal(sync, "New name", "needsYou")])
        XCTAssertEqual(shown("5EEDF00D", renamed).text, "● New name ·\u{00A0}needs\u{00A0}you")
    }

    func testMessageLinkKeepsEntryThroughTitleChanges() {
        let markdown = GoalReference.markdownLink(title: "Old [title]", id: sync, entryID: cache)
        let result = shown(markdown)
        XCTAssertEqual(result.text, "● Fix the *sync* · message ·\u{00A0}done")
        XCTAssertEqual(result.links, [GoalReference.url(sync, entryID: cache)!])
        let next = GoalReference.markdownLink(title: "Other", id: sync, entryID: sync)
        XCTAssertEqual(shown(markdown + next).links, [GoalReference.url(sync, entryID: cache)!, GoalReference.url(sync, entryID: sync)!])
    }

    @MainActor func testSelectablePostKeepsMarkdownStylesAndMessageDestination() throws {
        let source = """
        # Notes

        > **Quote** and `inline`

        ```
        let count = 2
        ```

        [Previous title](ymux://goal?id=\(sync)&entry=\(cache))
        """
        let parts = MentionText.parts(MarkdownText.attributed(source), goals: goals)
        let rendered = SelectablePostText.render(parts, traits: UITraitCollection(preferredContentSizeCategory: .large))
        XCTAssertTrue(rendered.string.hasPrefix("Notes\n\n▍ Quote and inline\n\nlet count = 2\n\n"))
        func attribute(_ key: NSAttributedString.Key, at word: String) -> Any? {
            let range = (rendered.string as NSString).range(of: word)
            guard range.location != NSNotFound else { XCTFail("Missing text: " + word); return nil }
            return rendered.attribute(key, at: range.location, effectiveRange: nil)
        }
        let bold = try XCTUnwrap(attribute(.font, at: "Quote") as? UIFont)
        XCTAssertTrue(bold.fontDescriptor.symbolicTraits.contains(.traitBold))
        for word in ["inline", "count"] {
            let font = try XCTUnwrap(attribute(.font, at: word) as? UIFont)
            XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.traitMonoSpace))
        }
        XCTAssertEqual(attribute(.link, at: "Fix the *sync* · message") as? URL, GoalReference.url(sync, entryID: cache))
    }

    func testTheRestStaysAsWritten() {
        let missing = "[Their goal](ymux://goal?id=DEADBEEF-1111-4222-8333-444455556666)"
        XCTAssertEqual(shown(missing).text, "Their goal")
        XCTAssertEqual(shown(missing).links.count, 1, "It can still be tapped, which says where to open it")
        for source in ["DEADBEEF", "5EEDF00Dabcd", "/tmp/5EEDF00D/log", "a-5EEDF00D", "[5EEDF00D](https://example.com/x)", "`git show 5EEDF00D`"] {
            XCTAssertEqual(shown(source).text, String(MarkdownText.attributed(source).characters), source)
            XCTAssertFalse(shown(source).links.contains { $0.scheme == "ymux" }, source)
        }
        XCTAssertEqual(shown("```\n5EEDF00D\n```").text, "5EEDF00D")
        XCTAssertEqual(shown("word\n\n5EEDF00D").text, "word\n\n● Fix the *sync* ·\u{00A0}done", "Blocks don't run together")
    }

    func testAnAmbiguousPrefixStaysAsWritten() {
        let twins = GoalMentionIndex([goal(sync, "One", "idle"), goal("5EEDF00D-9999-4222-8333-444455556666", "Two", "idle")])
        XCTAssertEqual(shown("5EEDF00D", twins).text, "5EEDF00D")
        XCTAssertEqual(shown(sync, twins).text, "● One")
    }

    func testTablesMeasureTheTitle() {
        guard case .table(let table)? = MarkdownText.segments("| Goal | State |\n|---|---|\n| 5EEDF00D | ok |").first else { return XCTFail("Expected a table") }
        XCTAssertEqual(String(MentionText.plain(table.rows[0][0], goals: goals, marks: true).characters), "● Fix the *sync* ·\u{00A0}done")
        XCTAssertFalse(MentionText.mentionsGoals(table.rows[0][1]))
    }

    @MainActor func testALinkTheGoalsDontHaveSaysSo() {
        let model = AppModel(store: CacheStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        XCTAssertTrue(model.openGoalLink(GoalReference.url(sync)!))
        XCTAssertNil(model.goalRequest)
        XCTAssertTrue(model.goalLinkNotice?.contains("5EEDF00D") == true)
        XCTAssertFalse(model.openGoalLink(URL(string: "ymux://review?id=x")!))
    }
}
