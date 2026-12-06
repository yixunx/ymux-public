import XCTest
@testable import YmuxCore

/// #237: saved tool results answer retried calls, so only recent ones are worth keeping.
final class ToolResultRetentionTests: XCTestCase {
    @MainActor private func fixture(limit: Int) throws -> (Coordinator, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-tool-results-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        c.toolResultLimit = limit
        var manager = Session(projectID: "meta", title: "Manager", workspace: dir.path, manager: true); manager.threadID = "manager-thread"
        c.state.sessions = [manager]
        return (c, dir)
    }
    @MainActor private func call(_ c: Coordinator, _ id: String, title: String) async {
        await c.client.onRequest?(1, "item/tool/call", ["threadId": "manager-thread", "callId": id, "tool": "ymux_update_goal", "arguments": ["title": title]])
    }
    private func savedRows(_ dir: URL) throws -> [String: String] {
        try Store.readOnlySnapshot(dir.appendingPathComponent("ymux.sqlite")).toolResults
    }

    @MainActor func testOldResultsGoFromMemoryAndDiskAndARecentRetryDoesNotRunAgain() async throws {
        let (c, dir) = try fixture(limit: 3); defer { try? FileManager.default.removeItem(at: dir) }
        for n in 0..<5 { await call(c, "call-\(n)", title: "Goal \(n)") }
        XCTAssertEqual(c.state.goals?.count, 5)
        XCTAssertEqual(Set(c.state.toolResults.keys), ["call-2", "call-3", "call-4"])
        XCTAssertEqual(c.state.toolResultOrder, ["call-2", "call-3", "call-4"])
        c.flushSaves()
        XCTAssertEqual(Set(try savedRows(dir).keys), ["call-2", "call-3", "call-4"], "Pruned rows leave the database")
        // A retry of a kept call gets the same answer without acting twice.
        let saved = c.state.toolResults["call-4"]
        await call(c, "call-4", title: "Goal 4")
        XCTAssertEqual(c.state.goals?.count, 5)
        XCTAssertEqual(c.state.toolResults["call-4"], saved)
    }

    /// A pending call's outcome is unknown, so that answer has to survive any amount of later work.
    @MainActor func testAPendingCallIsKeptAndStillReportsAnUnknownOutcome() async throws {
        let (c, dir) = try fixture(limit: 2); defer { try? FileManager.default.removeItem(at: dir) }
        c.beginToolCall("interrupted")
        for n in 0..<4 { await call(c, "call-\(n)", title: "Goal \(n)") }
        XCTAssertEqual(c.state.toolResults["interrupted"], Coordinator.pendingToolResult)
        XCTAssertEqual(Set(c.state.toolResults.keys), ["interrupted", "call-2", "call-3"])
        let goals = c.state.goals?.count
        await call(c, "interrupted", title: "Must not run")
        XCTAssertEqual(c.state.goals?.count, goals)
    }

    /// Stores from earlier releases have results but no order, and a restart keeps the order.
    @MainActor func testExistingResultsArePrunedOnLoadAndOrderSurvivesARestart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-tool-results-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let store = try Store(url: dir.appendingPathComponent("ymux.sqlite"))
            var snapshot = try store.load()
            for n in 0..<600 { snapshot.toolResults["old-\(n)"] = "{\"n\":\(n)}" }
            snapshot.toolResults["old-pending"] = Coordinator.pendingToolResult
            try store.save(snapshot)
        }
        var c: Coordinator? = try Coordinator(directory: dir)
        XCTAssertEqual(c!.state.toolResults.count, c!.toolResultLimit + 1, "The limit counts settled results")
        XCTAssertEqual(c!.state.toolResults["old-pending"], Coordinator.pendingToolResult)
        XCTAssertEqual(Set(c!.state.toolResultOrder ?? []), Set(c!.state.toolResults.keys))
        try c!.persist(); c!.flushSaves()
        XCTAssertEqual(try savedRows(dir).count, 501)
        c!.beginToolCall("newest")
        let order = c!.state.toolResultOrder
        XCTAssertEqual(order?.last, "newest")
        try c!.persist(); c!.flushSaves()
        c = nil
        XCTAssertEqual(try Coordinator(directory: dir).state.toolResultOrder, order)
    }

    func testPruningIgnoresOrderEntriesWithoutAResult() {
        let pruned = Coordinator.prunedToolResults(["a": "1", "b": "2"], order: ["gone", "a", "b"], limit: 1)
        XCTAssertEqual(pruned.results, ["b": "2"])
        XCTAssertEqual(pruned.order, ["b"])
    }
}
