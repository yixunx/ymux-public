import XCTest
#if canImport(Combine)
import Combine
#endif
@testable import YmuxCore

/// Streaming output must not publish the workspace for every token (#112).
final class StreamingOutputTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var root = Session(projectID: "meta", title: "Top", workspace: dir.path, manager: true)
        root.threadID = "manager-thread"
        var worker = Session(projectID: "other", title: "Worker", workspace: dir.path)
        worker.parentID = root.id; worker.threadID = "worker-thread"
        c.state.sessions = [root, worker]
        return (c, dir, worker.id)
    }
    @MainActor func testDeltasReachOutputViewsWithoutPublishingState() async throws {
        let (c, dir, worker) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        c.client.onNotification?("turn/started", ["threadId": "worker-thread", "turn": ["id": "t1"]])
        var publications = 0, livePublications = 0
        let subscriptions = [c.$state.dropFirst().sink { _ in publications += 1 }, c.liveOutput.$text.dropFirst().sink { _ in livePublications += 1 }]
        defer { subscriptions.forEach { $0.cancel() } }
        for n in 0..<200 {
            c.client.onNotification?("item/agentMessage/delta", ["threadId": "worker-thread", "delta": "w\(n) "])
            c.client.onNotification?("item/reasoning/textDelta", ["threadId": "worker-thread", "delta": "thinking"])
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(publications, 0)
        XCTAssertEqual(livePublications, 1)
        let live = c.liveOutput.text[worker] ?? ""
        XCTAssertTrue(live.hasPrefix("w0 w1 ") && live.hasSuffix("w199 "))
        XCTAssertEqual(c.sessionInfo(c.state.sessions[1])["latestOutput"] as? String, live)
        // Saving writes running output to disk without publishing the workspace (#116).
        try c.persist()
        XCTAssertEqual(publications, 0)
        XCTAssertEqual(c.liveOutput.text[worker], live)
        XCTAssertEqual(try StoreReadback.snapshot(dir.appendingPathComponent("ymux.sqlite")).sessions.first { $0.id == worker }?.latestOutput, live)
    }
    @MainActor func testRepeatedStatusAndEmptyInboxReadsDoNotPublishOrSave() async throws {
        let (c, dir, worker) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        c.client.onNotification?("thread/status/changed", ["threadId": "worker-thread", "status": ["type": "active"]])
        c.flushSaves()
        let saved = try StoreReadback.snapshot(dir.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(saved.sessions.first { $0.id == worker }?.activity, "Running")
        var publications = 0
        let subscription = c.$state.dropFirst().sink { _ in publications += 1 }
        defer { subscription.cancel() }
        for _ in 0..<20 { c.client.onNotification?("thread/status/changed", ["threadId": "worker-thread", "status": ["type": "active"]]) }
        try c.acknowledgeInbox(worker, ids: [])
        XCTAssertEqual(publications, 0)
        c.flushSaves()
        XCTAssertEqual(try StoreReadback.snapshot(dir.appendingPathComponent("ymux.sqlite")).sessions.first { $0.id == worker }?.updatedAt, saved.sessions.first { $0.id == worker }?.updatedAt)
    }
    @MainActor func testCompletionWithoutItemsReportsStreamedOutput() throws {
        let (c, dir, worker) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        c.client.onNotification?("turn/started", ["threadId": "worker-thread", "turn": ["id": "t1"]])
        for word in ["Evidence ", "from ", "stream"] { c.client.onNotification?("item/agentMessage/delta", ["threadId": "worker-thread", "delta": word]) }
        c.client.onNotification?("turn/completed", ["threadId": "worker-thread", "turn": ["id": "t1", "status": "completed", "items": []]])
        XCTAssertEqual(c.state.sessions.first { $0.id == worker }?.latestOutput, "Evidence from stream")
        XCTAssertEqual(c.state.supervisorUpdates?.first?.detail, "Evidence from stream")
    }
    @MainActor func testOutputFromAnEndedTurnIsDropped() throws {
        let (c, dir, worker) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        c.client.onNotification?("turn/started", ["threadId": "worker-thread", "turn": ["id": "t1"]])
        c.client.onNotification?("item/agentMessage/delta", ["threadId": "worker-thread", "delta": "stale"])
        let i = c.state.sessions.firstIndex { $0.id == worker }!
        c.state.sessions[i].activeTurn = nil; c.state.sessions[i].latestOutput = ""
        c.flushOutput()
        XCTAssertEqual(c.state.sessions[i].latestOutput, "")
    }
    @MainActor func testRepeatedClaudePollOutputDoesNotRepublish() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var session = Session(projectID: "/p", title: "Claude", workspace: "/p")
        session.modelChoice = ModelChoice(provider: .claude, model: "a1", effort: "low"); session.threadID = "thread"; session.activeTurn = "t1"
        c.state.sessions = [session]; c.claudePlugins[session.id] = dir.appendingPathComponent("binding")
        _ = try await c.claudeRequest(session.id, operation: "poll", body: ["binding": "binding", "output": "Working"])
        c.flushOutput()
        XCTAssertEqual(c.state.sessions[0].latestOutput, "Working")
        var publications = 0
        let subscription = c.$state.dropFirst().sink { _ in publications += 1 }
        defer { subscription.cancel() }
        for _ in 0..<5 { _ = try await c.claudeRequest(session.id, operation: "poll", body: ["binding": "binding", "output": "Working"]) }
        c.flushOutput()
        XCTAssertEqual(publications, 0)
    }
}
