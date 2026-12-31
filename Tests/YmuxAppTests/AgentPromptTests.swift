import AppKit
import XCTest
@testable import YmuxApp
@testable import YmuxCore
import YmuxProtocol

@MainActor final class AgentPromptTests: XCTestCase {
    private let palette = WorkspaceTheme.resolve("flexoki-dark").agentPanelPalette()

    private func render(_ text: String, preview: Bool = false) -> [FeedMarkdownCache.RenderedSegment] {
        let prompt = FeedMarkdown.Prompt(text)
        return FeedMarkdownCache.shared.render(for: text, parsed: preview ? prompt.preview ?? prompt.full : prompt.full,
                                               mode: preview ? .preview : .prompt, strongInk: palette.strong,
                                               fontSize: 16, theme: palette.theme, highlightQuery: "").segments
    }

    private func visible(_ text: String, preview: Bool = false) -> String {
        render(text, preview: preview).map {
            switch $0 {
            case .prose(let value): return value.string
            case .codeBlock(_, let code): return code
            }
        }.joined(separator: "\n")
    }

    func testTemplateFidelity() throws {
        let request = Coordinator.tagAttribute("审阅 [#536](https://example.org/a_(b)) and \u{60}code\u{60} > **bold**")
        let lead = "The user replied in the discussion of goal \"Test\" (goal_id 123-456, revision 42) while you're working:"
        let link = "[文字](https://example.org/a_(b))"
        let body = #"C:\*.txt \_x\_ ~~keep~~ "# + link
        let json = #"[{"body":"**raw** \u0060 escape [test](url)","id":"a_b"}]"#
        let templates = [
            "\(lead)\n\n<user_reply entry_id=\"id\" request=\(request)>\n\(body)\n</user_reply>",
            "\(lead)\n\n<user_reply entry_id=\"id\" marks_done=\(request) />",
            "These earlier entries restore discussion context for a new conversation or after a compaction.\n<unseen_entries>\n\(json)\n</unseen_entries>",
            "ymux goal reconciliation for IDs: 123-456. Read these goals and their pending inbox/discussion feedback, then reconcile under your goal-review instructions.",
            "Message from your manager, Manager (inbox message ID 123):\n\n\(body)\n\nApply it to your current work now, and acknowledge the ID on your next inbox call.",
            "Message from another goal, Test (inbox message ID 123):\n\n\(body)",
            "Message from your report, Worker (session 42, inbox message ID 123):\n\n\(body)",
            "The user submitted through ymux:\n\(body)\n\nFiles the user attached, which you can read at these paths:\n- assets/123/a.png is /example/a.png",
            CodexQuestionReply.message([.init(id: "id", question: "**why**?", answer: body)]),
        ] + PromptText.tags.map { "<\($0) request=\(request)>\n\(body)\n</\($0)>" }
        for text in templates {
            let expected = text.replacingOccurrences(of: "\n- ", with: "\n• ")
            XCTAssertEqual(visible(text).filter { !$0.isWhitespace }, expected.filter { !$0.isWhitespace }, text)
        }
        XCTAssertEqual(visible("### Header\n007) **bold**\n  continuation\n- code \u{60}x\u{60}\n---"),
                       "Header\n007)\tbold\n  continuation\n•\tcode x\n────────")
        XCTAssertEqual(visible("~~~swift example\nlet a = 2\n~~~"), "swift example\nlet a = 2")
        XCTAssertEqual(visible("|a|b|\n|---|---|\n|c\\|d|e|\n| extra | cells | matter |"),
                       "a\nb\nc\\|d\ne\n| extra | cells | matter |")
    }

    func testActualDiscussionPayloadSurvivesProviderAndRendering() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("projects/demo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path
        c.discoverProjects()
        var owner = Session(projectID: project.path, title: "Lead", workspace: project.path, manager: true)
        owner.threadID = "t"
        owner.coordinatorGeneration = 1
        var goal = Goal(managerID: owner.id, title: "Review [#536](https://example.org)")
        goal.automaticOwner = true
        goal.coordinatorGeneration = 1
        goal.projectIDs = [project.path]
        goal.workState = "agent"
        owner.coordinatorGoalID = goal.id
        c.state.sessions = [owner]
        c.state.goals = [goal]
        try c.ensureGoalLedger(goal.id)
        try c.sendGoalMessage(goal.id, text: #"Review C:\*.txt and [plan](https://example.org)."#)
        let latest = try XCTUnwrap(c.state.goals?.first)
        let messages = try XCTUnwrap(c.directReplyMessages(latest, owner: owner))
        let feed = SessionFeed(sessionID: owner.id, threadID: owner.threadID)
        for running in [true, false] {
            let payload = try XCTUnwrap(c.directReplyPrompt(latest, owner: owner, messages: messages, running: running)).text
            XCTAssertTrue(payload.contains("<unseen_entries>"))
            XCTAssertTrue(payload.contains("<user_reply "))
            let items = c.codexFeedItems(["type": "userMessage", "id": "u", "content": [["type": "text", "text": payload]]], feed: feed)
            let sent = try XCTUnwrap(items.first?.text)
            XCTAssertEqual(sent, payload)
            XCTAssertEqual(visible(sent).filter { !$0.isWhitespace }, payload.filter { !$0.isWhitespace })
        }
    }

    func testOnlyStandaloneKnownTagsDimAndLinksRemainClickable() throws {
        let source = "<user_reply request=\"[x](url)\">\nHello\n</user_reply>\n<div>\nList<String>\n<thread></thread>\n\n\n[plan](https://example.org)"
        guard case .prose(let text) = render(source).first else { return XCTFail() }
        let ns = text.string as NSString
        func attr(_ key: NSAttributedString.Key, _ word: String) -> Any? {
            text.attribute(key, at: ns.range(of: word).location, effectiveRange: nil)
        }
        for tag in ["[x]", "</user_reply>"] {
            XCTAssertEqual(attr(.foregroundColor, tag) as? NSColor, NSColor(themeHex: palette.theme.color(.secondaryText)))
            XCTAssertEqual(attr(.font, tag) as? NSFont, attr(.font, "Hello") as? NSFont)
            XCTAssertNil(attr(.link, tag))
        }
        for word in ["<div>", "List<String>", "<thread>"] {
            XCTAssertEqual(attr(.foregroundColor, word) as? NSColor, NSColor(themeHex: palette.theme.color(.text)))
        }
        XCTAssertEqual((attr(.link, "https:") as? URL)?.absoluteString, "https://example.org")
        XCTAssertNotNil(attr(.underlineStyle, "[plan]"))
        XCTAssertEqual((attr(.paragraphStyle, "[plan]") as? NSParagraphStyle)?.paragraphSpacingBefore, 8)
        XCTAssertEqual((attr(.paragraphStyle, "Hello") as? NSParagraphStyle)?.minimumLineHeight, 25)
    }

    func testSemanticColorsAndSameIDCacheInvalidation() throws {
        let source = "# Title\n- **Topic**\n**body** \u{60}code\u{60}"
        guard case .prose(let text) = render(source).first else { return XCTFail() }
        for (word, ink) in [("Title", "9387cc"), ("Topic", "9387cc"), ("body", palette.strong), ("code", "3aa99f"), ("•", "d0a215")] {
            let index = (text.string as NSString).range(of: word).location
            XCTAssertEqual(text.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor, NSColor(themeHex: ink), word)
            XCTAssertNil(text.attribute(.backgroundColor, at: index, effectiveRange: nil))
        }
        let cache = FeedMarkdownCache()
        let original = cache.renderFixture(for: source, fontSize: 16, theme: palette.theme, highlightQuery: "")
        for token in ["title", "string", "bullet"] {
            var changed = palette.theme
            changed.syntax?[token] = "abcdef"
            XCTAssertNotEqual(original.identity, cache.renderFixture(for: source, fontSize: 16, theme: changed, highlightQuery: "").identity)
        }
        XCTAssertEqual(visible("[x](url)"), "[x](url)")
        guard case .prose(let assistant) = FeedMarkdownCache.shared.renderFixture(for: "[x](url)", fontSize: 16, theme: palette.theme, highlightQuery: "").segments.first else { return XCTFail() }
        XCTAssertEqual(assistant.string, "x")
    }

    func testFoldingBoundariesAndSearch() throws {
        for small in [String(repeating: "a", count: 1600), String(repeating: "中", count: 800), String(repeating: "Ａ", count: 800)] {
            XCTAssertNil(FeedMarkdown.Prompt(small).preview)
            let long = small + "!"
            XCTAssertTrue(FeedMarkdown.Prompt(long).limitLines)
            guard case .prose(let attr) = render(long, preview: true).first else { return XCTFail() }
            XCTAssertFalse(attr.string.contains("…"))
            XCTAssertLessThanOrEqual(attr.string.count, small.first == "a" ? 800 : 400)
            let view = FeedProseTextView.SizedProseTextView(usingTextLayoutManager: false)
            view.lineLimit = 8
            view.textStorage?.setAttributedString(attr)
            XCTAssertEqual(view.measuredSize(forWidth: 240).height, 8 * 25, accuracy: 1)
            view.lineLimit = 0
            XCTAssertGreaterThan(view.measuredSize(forWidth: 240).height, 8 * 25)
        }
        guard case .prose(let text) = render("start\n\nline1\nline2").first else { return XCTFail() }
        XCTAssertEqual((text.attribute(.paragraphStyle, at: text.length - 1, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacingBefore, 0)
        let list = (1...16).map { "\($0). item" }.joined(separator: "\n")
        XCTAssertNil(FeedMarkdown.Prompt(list).preview)
        let long = list + "\n17. LAST"
        let prompt = FeedMarkdown.Prompt(long)
        XCTAssertEqual(prompt.remaining, 9)
        XCTAssertFalse(prompt.foldedPortionMatches("8. item"))
        XCTAssertTrue(prompt.foldedPortionMatches("last"))
        XCTAssertEqual(visible(long, preview: true).split(separator: "\n").count, 8)
        let para = String(repeating: "中", count: 201)
        XCTAssertEqual(visible(Array(repeating: para, count: 5).joined(separator: "\n\n"), preview: true), para)
    }

    func testBuilderContextCopySourceAndExpansionEquality() async throws {
        let context = "<ymux-application-context>\n**raw**\n</ymux-application-context>"
        let body = "The user submitted through ymux:\n\n\n" + String(repeating: "abc", count: 600)
        let raw = body + "\n\n" + context
        let feed = SessionFeed(sessionID: "s", threadID: "t")
        feed.addClaudeRow(["type": "user", "uuid": "c", "message": ["content": raw]])
        feed.addPiMessage(["role": "user", "content": raw], id: "p")
        XCTAssertEqual(feed.items.map(\.text), [raw, raw])
        let key = AgentFeedBuilder.Key(revision: 1, itemCount: 1, isActiveTurn: false, isRemote: false,
                                       canOpenRemoteInVSCode: false, filterQuery: "", visibleTurns: 3, maxBlocks: 9)
        let result = try await AgentFeedBuilder().build(key: key, items: Array(feed.items.prefix(1)), directories: [], fullOutputs: [:])
        let block = try XCTUnwrap(result.result.turns.first?.blocks.first)
        guard case .user(let id, let item, let presentation) = block else { return XCTFail() }
        XCTAssertEqual(item.text, raw)
        XCTAssertEqual(presentation.cleanedText, body)
        XCTAssertEqual(presentation.applicationContext, context)
        XCTAssertNil(UserMessagePresentation.parse(raw + "\nmore").applicationContext)
        XCTAssertNotNil(result.prompts[body]?.preview)
        let router = AgentFeedActionRouter()
        func row(_ expanded: Set<String>) -> FeedBlockView {
            FeedBlockView(block: block, events: [:], onInspect: { _ in }, markdown: [:], prompts: result.prompts,
                          fontSize: 16, theme: palette.theme, highlightQuery: "", expandedIDs: expanded,
                          autoExpandedGroupIDs: [], autoExpandedRowIDs: [], isWaitingForApproval: false, reduceMotion: false,
                          router: router, onToggle: { _ in })
        }
        XCTAssertEqual(row([]), row(["prompt:other"]))
        XCTAssertNotEqual(row([]), row(["prompt:" + id]))
        XCTAssertNotEqual(row([]), row(["context:" + id]))
    }

    func testEveryVisibleBlockKeepsItsTimestampWithoutAGapThreshold() throws {
        let start = Date()
        let blocks = [0, 300, 601, 602].map { FeedBlock.assistant(id: String($0), text: "x", timestamp: start.addingTimeInterval(Double($0))) }
        let turn = FeedTurn(id: "turn", blocks: blocks, isActiveTurn: false)
        let formatter = FeedStampFormatter()
        XCTAssertEqual(Set(formatter.stamps(for: [turn]).compactMap { $0.value.full == nil ? nil : $0.key }), ["0", "300", "601", "602"])
        let sliced = try XCTUnwrap(FeedWindowState(maxBlocks: 3).slice([turn], isFiltering: false).turns.first)
        XCTAssertEqual(Set(formatter.stamps(for: [sliced]).keys), ["300", "601", "602"])
    }
}
