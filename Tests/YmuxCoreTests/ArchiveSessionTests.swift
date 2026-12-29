import XCTest
@testable import YmuxCore

final class ArchiveSessionTests: XCTestCase {
    private let thread = "worker-thread"
    private let turn = "refused-turn"
    private var refusal: Object {
        ["codexErrorInfo": "cyberPolicy", "message": "Fixture provider denial", "additionalDetails": NSNull()]
    }

    @MainActor private func fixture(_ root: URL) throws -> (Coordinator, String) {
        let c = try Coordinator(directory: root)
        var worker = Session(projectID: "fixture", title: "Worker", workspace: root.path)
        worker.threadID = thread
        c.state.sessions = [worker]
        return (c, worker.id)
    }

    @MainActor private func start(_ c: Coordinator) {
        c.client.onNotification?("turn/started", ["threadId": thread, "turn": ["id": turn, "status": "inProgress"]])
    }

    @MainActor func testCodexPolicyErrorSettlesTurnWithoutCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, id) = try fixture(root)
        start(c)
        await c.client.onRequest?(42, "item/commandExecution/requestApproval", ["threadId": thread, "turnId": turn])
        c.client.onNotification?("thread/status/changed", ["threadId": thread, "status": ["type": "systemError"]])
        c.client.onNotification?("error", ["threadId": thread, "turnId": turn, "willRetry": false, "error": refusal])
        XCTAssertNil(c.state.sessions[0].activeTurn)
        XCTAssertEqual(c.state.sessions[0].activity, "Idle")
        XCTAssertEqual(c.state.sessions[0].reportedTurnStatus, "failed")
        XCTAssertTrue(c.state.sessions[0].lastOutcome.contains("Codex blocked this turn"))
        XCTAssertEqual(c.state.sessions[0].latestOutput, "Codex blocked this turn under its safety policy.")
        XCTAssertTrue(c.attention.isEmpty)

        // A scheduled request handler can run after the notification, followed by the actual completion.
        await c.client.onRequest?(43, "item/tool/requestUserInput", ["threadId": thread, "turnId": turn])
        let settled = c.state.sessions[0].updatedAt
        c.client.onNotification?("item/agentMessage/delta", ["threadId": thread, "turnId": turn, "delta": "Late fixture output"])
        XCTAssertEqual(c.currentOutput(c.state.sessions[0]), "Codex blocked this turn under its safety policy.")
        c.client.onNotification?("turn/completed", ["threadId": thread, "turn": ["id": turn, "status": "failed", "error": refusal]])
        XCTAssertTrue(c.attention.isEmpty)
        XCTAssertEqual(c.state.sessions[0].updatedAt, settled)
        XCTAssertTrue(c.canArchiveSettledSession(c.state.sessions[0]))
        try c.archiveSettledSession(id)
        XCTAssertTrue(c.state.sessions[0].archived)
    }

    @MainActor func testCodexFailedTurnRemainsArchivableAfterSystemErrorSnapshot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, id) = try fixture(root)
        start(c)
        let failed: Object = ["id": turn, "status": "failed", "items": [], "error": refusal]
        c.client.onNotification?("turn/completed", ["threadId": thread, "turn": failed])
        c.client.onNotification?("thread/status/changed", ["threadId": thread, "status": ["type": "systemError"]])
        XCTAssertEqual(c.state.sessions[0].activity, "Idle")
        c.reconcileObservedThread(["id": thread, "status": ["type": "systemError"], "turns": [failed]], sessionID: id)
        XCTAssertNil(c.state.sessions[0].activeTurn)
        XCTAssertEqual(c.state.sessions[0].activity, "Idle")
        XCTAssertEqual(c.state.sessions[0].reportedTurnStatus, "failed")
        try c.archiveSettledSession(id)
        XCTAssertTrue(c.state.sessions[0].archived)
    }

    @MainActor func testRetryAndUnrelatedPolicyErrorsDoNotClearActiveWork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, id) = try fixture(root)
        start(c)
        await c.client.onRequest?(5, "item/commandExecution/requestApproval", ["threadId": thread, "turnId": turn])
        await c.client.onRequest?(6, "item/commandExecution/requestApproval", ["threadId": thread, "turnId": "another-turn"])
        c.client.onNotification?("error", ["threadId": thread, "turnId": turn, "willRetry": true, "error": refusal])
        c.client.onNotification?("error", ["threadId": thread, "turnId": "old-turn", "willRetry": false, "error": refusal])
        XCTAssertEqual(c.state.sessions[0].activeTurn, turn)
        XCTAssertEqual(c.attention.map { jsonText($0.wireID) }, ["5", "6"])
        c.client.onNotification?("error", ["threadId": thread, "turnId": turn, "willRetry": false, "error": refusal])
        XCTAssertEqual(c.attention.map { jsonText($0.wireID) }, ["6"])
        XCTAssertFalse(c.canArchiveSettledSession(c.state.sessions[0]))
        c.client.onNotification?("serverRequest/resolved", ["requestId": 6])
        try c.archiveSettledSession(id)
    }

    @MainActor func testInterruptRecoversWhenCodexConfirmsStoppedWithoutCompletion() async throws {
        for status in ["idle", "systemError"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let (c, id) = try fixture(root)
            let peer = try WebSocketFixture(interruptThreadStatus: status)
            defer { c.client.disconnect(); withExtendedLifetime(peer) {}; try? FileManager.default.removeItem(at: root) }
            try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
            start(c)
            await c.client.onRequest?(42, "item/commandExecution/requestApproval", ["threadId": thread, "turnId": turn])
            try await c.interrupt(id)
            XCTAssertNil(c.state.sessions[0].activeTurn)
            XCTAssertEqual(c.state.sessions[0].activity, "Idle")
            XCTAssertTrue(c.attention.isEmpty)
            try c.archiveSettledSession(id)
            XCTAssertTrue(c.state.sessions[0].archived)
        }
    }

    @MainActor func testInterruptPreservesWorkWhenCodexStillReportsActive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (c, id) = try fixture(root)
        let peer = try WebSocketFixture(interruptThreadStatus: "active")
        defer { c.client.disconnect(); withExtendedLifetime(peer) {}; try? FileManager.default.removeItem(at: root) }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        start(c)
        do {
            try await c.interrupt(id)
            XCTFail("A rejected interrupt should surface its error while the thread is active")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Fixture rejected the interrupt"))
        }
        XCTAssertEqual(c.state.sessions[0].activeTurn, turn)
        XCTAssertFalse(c.canArchiveSettledSession(c.state.sessions[0]))
    }

    @MainActor func testArchiveExplainsRunningTurnApprovalAndExternalTerminal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, id) = try fixture(root)
        let marker = root.appendingPathComponent("terminal-\(id).pid")
        start(c)
        await c.client.onRequest?(1, "item/commandExecution/requestApproval", ["threadId": thread, "turnId": turn])
        try String(ProcessInfo.processInfo.processIdentifier).write(to: marker, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try c.archiveSettledSession(id)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("A turn is still running"), message)
            XCTAssertTrue(message.contains("An approval is waiting"), message)
            XCTAssertTrue(message.contains("Its external terminal is open"), message)
        }
        XCTAssertFalse(c.state.sessions[0].archived)
    }
}
