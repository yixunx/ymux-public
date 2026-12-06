import XCTest
@testable import YmuxCore

final class DrainingRecoveryTests: XCTestCase {
    func testOnlyKnownProviderErrorIsClassifiedAsDraining() {
        XCTAssertTrue(CodexRPCError.decode(["code": -32600, "message": "Server is draining; retry after reconnecting"]) is CodexRPCError)
        XCTAssertFalse(CodexRPCError.decode(["code": -32001, "message": "Server is draining; retry after reconnecting"]) is CodexRPCError)
        XCTAssertFalse(CodexRPCError.decode(["code": -32600, "message": "Invalid thread"]) is CodexRPCError)
    }
    @MainActor func testDrainKeepsTransportAvailableWithoutRetryingResume() async throws {
        let fixture = try WebSocketFixture(drainResumes: true), client = RPCClient()
        defer { client.disconnect(); withExtendedLifetime(fixture) {} }
        var drains = 0; client.onServerDraining = { drains += 1 }
        try await client.connect(endpoint: fixture.endpoint, token: "fixture")
        do { _ = try await client.call("thread/resume", ["threadId": "existing"]); XCTFail("Resume must be rejected") }
        catch { XCTAssertTrue(error is CodexRPCError) }
        XCTAssertEqual(drains, 1); XCTAssertTrue(client.connected)
        let result = try await client.call("small")
        XCTAssertEqual(result["alive"] as? Bool, true); XCTAssertEqual(drains, 1)
    }
    @MainActor func testTerminalPreflightExposesDrainAndPreservesConversationAndPendingWait() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fixture = try WebSocketFixture(drainResumes: true)
        // A live PID proves maintenance must wait; it must never signal this PID.
        let host = HostRecord(endpoint: fixture.endpoint, pid: getpid(), executable: "/unused", version: "fixture", instanceID: "original-host")
        try JSONEncoder().encode(host).write(to: dir.appendingPathComponent("host.json"))
        let c = try Coordinator(directory: dir)
        defer { c.stopMaintenance(); c.client.disconnect(); withExtendedLifetime(fixture) {} }
        var session = Session(projectID: "fixture", title: "Existing", workspace: dir.path)
        session.threadID = "saved-thread"; session.intent = "Existing assignment"; session.activity = "Running"; session.activeTurn = "saved-turn"
        c.state.sessions = [session]; try c.persist()
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        let wait = Task { await c.waitForInbox(session.id, sources: [], timeout: 30) }
        await Task.yield(); XCTAssertTrue(c.waitingSessionIDs.contains(session.id))
        do { try await c.prepareTerminal(session.id); XCTFail("Do not launch terminal on a draining host") } catch { XCTAssertTrue(error is CodexRPCError) }
        XCTAssertTrue(c.hostDraining); XCTAssertFalse(c.canStartWork); XCTAssertTrue(c.client.connected)
        XCTAssertEqual(c.connection, "Codex stopping"); XCTAssertTrue(c.connectionDetail.contains("automatically"))
        XCTAssertEqual(c.state.sessions[0].threadID, "saved-thread"); XCTAssertEqual(c.state.sessions[0].activeTurn, "saved-turn")
        XCTAssertTrue(c.state.receipts.isEmpty); XCTAssertTrue(c.waitingSessionIDs.contains(session.id))
        c.maintenanceEnabled = true
        try await c.connect(); await c.maintenanceTick()
        XCTAssertEqual(c.host.record?.instanceID, "original-host"); XCTAssertTrue(c.client.connected)
        XCTAssertTrue(c.waitingSessionIDs.contains(session.id))
        c.finishInboxWait(session.id, reason: "test completed"); _ = await wait.value
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        do { try await c.send(session.id, text: "New work"); XCTFail("Draining host must reject new work locally") } catch { XCTAssertTrue(error.localizedDescription.contains("not sent")) }
        XCTAssertTrue(c.state.receipts.isEmpty); XCTAssertEqual(c.state.sessions[0].revision, session.revision)
        XCTAssertEqual(c.state.sessions[0].intent, session.intent)
        XCTAssertThrowsError(try c.embeddedTerminalCommand(session.id))
    }
    @MainActor func testDisconnectDuringDrainKeepsWaitingState() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var session = Session(projectID: "fixture", title: "Existing", workspace: dir.path)
        session.threadID = "saved-thread"; session.activeTurn = "uncertain-turn"; c.state.sessions = [session]
        c.client.onServerDraining?(); c.client.onDisconnect?("fixture lost connection")
        XCTAssertTrue(c.hostDraining); XCTAssertEqual(c.connection, "Codex stopping")
        XCTAssertEqual(c.state.sessions[0].activity, "Unknown"); XCTAssertEqual(c.state.sessions[0].activeTurn, "uncertain-turn")
        XCTAssertTrue(c.connectionDetail.contains("Existing work can finish"))
    }
}
