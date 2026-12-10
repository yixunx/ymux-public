import XCTest
@testable import YmuxCore

/// #237: ymux's own resumes must not ask for a thread's whole history, which can pass
/// the WebSocket message limit and drop the connection for every session.
final class ThreadHistoryTests: XCTestCase {
    private func thread(turns: Int, status: String = "idle") -> Object {
        var list: [Object] = (0..<turns).map { ["id": "turn-\($0)", "status": "completed", "items": [["type": "agentMessage", "text": "Answer \($0)"]]] }
        if turns > 0 { list.append(["id": "compaction", "status": "completed", "items": [["type": "contextCompaction"]]]) }
        return ["id": "long-thread", "status": ["type": status], "turns": list]
    }
    @MainActor private func connected(_ peer: WebSocketFixture) async throws -> (Coordinator, URL, Session) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-thread-history-" + UUID().uuidString)
        let c = try Coordinator(directory: root)
        var session = Session(projectID: root.path, title: "Lead", workspace: root.path)
        session.threadID = "long-thread"; session.intent = "Work"; session.lastOutcome = "completed"
        c.state.sessions = [session]
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        return (c, root, session)
    }
    private func methods(_ log: URL) -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map { String($0.split(separator: " ")[0]) }.filter { $0.hasPrefix("thread/") }
    }

    @MainActor func testARefreshFetchesOnlyTheLatestTurnsAndReadsTheLastRealAnswer() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-thread-history-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: log) }
        let peer = try WebSocketFixture(resumedThread: thread(turns: 40), methodLog: log, pagedTurns: true)
        let (c, root, session) = try await connected(peer)
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root); withExtendedLifetime(peer) {} }
        let result = try await c.resumeWithRecentTurns(session)
        let turns = object(result["thread"])["turns"] as? [Object] ?? []
        XCTAssertEqual(turns.map { string($0["id"]) }, ["turn-38", "turn-39", "compaction"], "Oldest first, as a full resume gives them")
        // The turns' summaries, then the few items of the one with no answer, a compaction (#445).
        XCTAssertEqual(methods(log), ["thread/resume", "thread/turns/list", "thread/items/list"])
        XCTAssertEqual(turns.map { string($0["itemsView"]) }, ["summary", "summary", "summary"])
        try await c.refresh(session.id)
        XCTAssertEqual(c.state.sessions[0].latestOutput, "Answer 39", "A trailing compaction turn isn't the answer")
        XCTAssertEqual(c.state.sessions[0].activity, "Idle")
    }

    /// A provider change needs the whole conversation: all of it, in order, a page at a time:
    /// the turns without items, then each turn's items (#445).
    @MainActor func testAProviderHandoffPagesThroughEveryTurn() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-thread-history-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: log) }
        let peer = try WebSocketFixture(resumedThread: thread(turns: 12), methodLog: log, pagedTurns: true)
        let (c, root, session) = try await connected(peer)
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root); withExtendedLifetime(peer) {} }
        let result = try await c.resumeWithAllTurns(session)
        let turns = object(result["thread"])["turns"] as? [Object] ?? []
        XCTAssertEqual(turns.map { string($0["id"]) }, (0..<12).map { "turn-\($0)" } + ["compaction"])
        XCTAssertEqual(turns.map { ($0["items"] as? [Object])?.count }, Array(repeating: 1, count: 13))
        XCTAssertEqual(methods(log), ["thread/resume", "thread/turns/list"] + Array(repeating: "thread/items/list", count: 13))
    }

    /// An older Codex without the list method, or one that ignores excludeTurns, still resumes fully.
    @MainActor func testHostsWithoutPagingFallBackToAFullResume() async throws {
        let refusing = try WebSocketFixture(resumedThread: thread(turns: 6), pagedTurns: true, refusesTurnList: true)
        var (c, root, session) = try await connected(refusing)
        var result = try await c.resumeWithRecentTurns(session)
        XCTAssertEqual((object(result["thread"])["turns"] as? [Object])?.count, 7)
        result = try await c.resumeWithAllTurns(session)
        XCTAssertEqual((object(result["thread"])["turns"] as? [Object])?.count, 7)
        c.client.disconnect(); try? FileManager.default.removeItem(at: root); withExtendedLifetime(refusing) {}

        let log = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-thread-history-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: log) }
        let ignoring = try WebSocketFixture(resumedThread: thread(turns: 6), methodLog: log)
        (c, root, session) = try await connected(ignoring)
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root); withExtendedLifetime(ignoring) {} }
        result = try await c.resumeWithRecentTurns(session)
        XCTAssertEqual((object(result["thread"])["turns"] as? [Object])?.count, 7)
        XCTAssertEqual(methods(log), ["thread/resume"], "Turns that already came aren't fetched again")
    }
}
