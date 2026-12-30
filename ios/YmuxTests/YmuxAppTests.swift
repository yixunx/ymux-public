import XCTest
import YmuxPairing
import YmuxProtocol
@testable import ymux

final class MarkdownTextTests: XCTestCase {
    func testPlainTextStaysAsWritten() {
        XCTAssertEqual(String(MarkdownText.attributed("Just a sentence.").characters), "Just a sentence.")
    }
    func testBlocksKeepTheirOwnLinesAndListsGetMarkers() {
        let text = String(MarkdownText.attributed("# Plan\n\nFirst paragraph.\n\n- one\n- two\n\n1. alpha\n2. beta\n\n> quoted").characters)
        XCTAssertEqual(text, "Plan\n\nFirst paragraph.\n\n• one\n• two\n\n1. alpha\n2. beta\n\n▍ quoted")
    }
    func testInlineStylesAndLinksSurvive() throws {
        let attributed = MarkdownText.attributed("See **this** and [the guide](https://example.com/guide).")
        XCTAssertEqual(String(attributed.characters), "See this and the guide.")
        let link = attributed.runs.compactMap(\.link).first
        XCTAssertEqual(link?.absoluteString, "https://example.com/guide", "links stay tappable")
        XCTAssertTrue(attributed.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
    }
    func testCJKEmphasisIssueTable() {
        let examples = [
            ("**对，就是这个意思。**按建议的改法", "对，就是这个意思。", "按建议的改法", ""),
            ("**结论：**这是", "结论：", "这是", ""),
            ("中文**「引用」**中文", "「引用」", "中文", "中文"),
            ("**对，就是这个意思**。按建议的改法", "对，就是这个意思", "。按建议的改法", ""),
            ("**结论**：这是", "结论", "：这是", ""),
            ("**结论。**\n", "结论。", "", ""),
            ("**Done.** Next sentence", "Done.", " Next sentence", "")
        ]
        for (source, bold, suffix, prefix) in examples {
            let rendered = MarkdownText.attributed(source)
            let strong = rendered.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
                .map { String(rendered[$0.range].characters) }.joined()
            XCTAssertEqual(strong, bold, source)
            XCTAssertEqual(String(rendered.characters), prefix + bold + suffix, source)
            XCTAssertEqual(MarkdownText.segments(source), [.text(rendered)], source)
        }
    }
    func testCJKEmphasisKeepsCodeLinksAndMathAndSupportsItalicAndStrike() {
        let original = """
        `**结论。**按` [**结论。**按](https://example.org/(x(y)z)/结论。**按) $**结论。**按$

        ```
        **结论。**按
        ```

        中文*「斜体」*中文 中文~~「删除」~~中文
        """
        let rendered = MarkdownText.attributed(original)
        let runs = rendered.runs
        XCTAssertEqual(String(rendered.characters), "**结论。**按 **结论。**按 $**结论。**按$\n\n**结论。**按\n\n中文「斜体」中文 中文「删除」中文")
        XCTAssertEqual(runs.compactMap(\.link).first?.absoluteString.removingPercentEncoding,
                       "https://example.org/(x(y)z)/结论。**按")
        XCTAssertTrue(runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
        XCTAssertTrue(runs.contains { $0.inlinePresentationIntent?.contains(.emphasized) == true })
        XCTAssertTrue(runs.contains { $0.inlinePresentationIntent?.contains(.strikethrough) == true })
        XCTAssertFalse(String(rendered.characters).unicodeScalars.contains { $0.properties.generalCategory == .privateUse })
    }
    func testCJKEmphasisAlsoWorksInTableCells() {
        let source = "| **结论：**这是 |\n|---|\n| 中文**「引用」**中文 |"
        guard case .table(let table)? = MarkdownText.segments(source).first else { return XCTFail("Expected a Markdown table") }
        XCTAssertEqual(table.header.map { String($0.characters) }, ["结论：这是"])
        XCTAssertEqual(table.rows.first?.map { String($0.characters) }, ["中文「引用」中文"])
    }
    func testBrokenMarkdownFallsBackToItsText() {
        let source = "Unclosed **bold and `code and [link]("
        XCTAssertTrue(String(MarkdownText.attributed(source).characters).contains("Unclosed"))
        XCTAssertFalse(String(MarkdownText.attributed(source).characters).isEmpty)
    }
    func testCodeBlocksKeepTheirLines() {
        let text = String(MarkdownText.attributed("Before\n\n```\nlet a = 1\nlet b = 2\n```\n\nAfter").characters)
        XCTAssertEqual(text, "Before\n\nlet a = 1\nlet b = 2\n\nAfter")
    }
}

final class GoalGroupsTests: XCTestCase {
    private func goal(_ id: String, _ phase: String, order: Int, parent: String? = nil, starred: Bool = false, status: String = "active", actions: [String] = [], leadNeedsYou: Bool = false) -> HostAPI.GoalSummary {
        let titles = ["needsYou": "Needs you", "working": "Working", "waiting": "Waiting", "idle": "Idle", "snoozed": "Snoozed", "done": "Done"]
        return HostAPI.GoalSummary(id: id, title: id, parentID: parent, status: status, viewStatus: phase == "snoozed" ? "snoozed" : status, phase: phase, phaseTitle: titles[phase]!,
                                   needsYouCount: actions.count, humanActions: actions, unseen: false, unseenUpdates: false, unseenReviewReplies: false, running: false,
                                   starred: starred, attentionNote: nil, projectIDs: [], projectName: nil,
                                   lead: leadNeedsYou ? HostAPI.Lead(sessionID: "s", title: "Lead", phase: "needsYou", phaseTitle: "Needs you") : nil,
                                   order: order, updatedAt: Date(timeIntervalSince1970: Double(order)), finishedAt: status == "done" ? Date(timeIntervalSince1970: Double(order)) : nil)
    }
    func testRequestsCountEveryCardAndOnlyUseLeadFallbackWithoutCards() {
        var both = goal("a", "needsYou", order: 1, actions: ["Review"], leadNeedsYou: true)
        let worker = HostAPI.PendingApproval(id: "w", sessionID: "worker", agentName: "Work", method: "agy/requestPermission", title: "Run", detail: "")
        var question = worker
        question.id = "q"
        both.pendingApprovals = [worker]
        both.pendingRequests = [question]
        let requests = GoalGroups.requests([both])
        XCTAssertEqual(requests.map(\.text), ["Review", "Run", "Run"])
        XCTAssertEqual(Set(requests.map(\.id)).count, 3)
        both.lead = nil
        XCTAssertEqual(GoalGroups.requests(for: both).count, 3)
        both.viewStatus = "snoozed"
        XCTAssertTrue(GoalGroups.requests([both]).isEmpty)
        both.viewStatus = "active"; both.status = "done"
        XCTAssertTrue(GoalGroups.requests([both]).isEmpty)
    }

    func testRequestsListActionsAndWaitingAgents() {
        let requests = GoalGroups.requests([goal("a", "needsYou", order: 2, actions: ["One", "Two"]), goal("b", "needsYou", order: 1, leadNeedsYou: true),
                                            goal("z", "snoozed", order: 0, actions: ["Later"])])
        XCTAssertEqual(requests.map(\.text), ["One", "Two", "Lead is waiting for your input"], "newest goal first; a snoozed goal's actions wait")
    }
}

final class StorageTests: XCTestCase {
    func testTheCacheAndQueueRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-cache-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = CacheStore(url: url)
        let entry = HostAPI.Entry(id: "e", author: "Lead", authorID: "lead", kind: "message", markdown: "**Hi**", actions: [], quotedAction: nil,
                                  createdAt: Date(timeIntervalSince1970: 1_800_000_000), editedAt: nil, deletedAt: nil, revision: 0)
        let reply = HostClient.Command.reply(HostAPI.Reply(goalID: "g", text: "Written offline", requestID: UUID().uuidString))
        let snapshot = HostClient.Snapshot(hello: nil, goals: [:], details: [:], discussions: ["g": HostClient.Discussion(entries: [entry], before: "x", total: 40)],
                                           watched: ["g"], queue: [reply], outcomes: [:], updatedAt: Date(timeIntervalSince1970: 1_800_000_100), projects: [], models: [])
        let cache = AppCache(client: snapshot, sent: [reply.requestID: reply], hostName: "Studio")
        store.save(cache, wait: true)
        XCTAssertEqual(store.load(), cache)
        store.delete()
        XCTAssertNil(store.load())
    }
    func testThePairingRoundTripsThroughTheKeychain() throws {
        let store = PairingStore(service: "dev.yixunx.ymux.ios.tests.\(UUID().uuidString)")
        defer { store.delete() }
        let pairing = HostPairing(name: "Studio", dnsName: "studio.tail.ts.net", address: "100.64.0.1", port: 47815, token: HostPairing.newToken(), hostID: UUID().uuidString)
        XCTAssertTrue(store.save(pairing))
        XCTAssertEqual(store.load(), pairing)
        store.delete()
        XCTAssertNil(store.load())
    }
}
