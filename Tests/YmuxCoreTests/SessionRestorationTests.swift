import XCTest
#if canImport(Combine)
import Combine
#endif
@testable import YmuxCore

final class SessionRestorationTests: XCTestCase {
    @MainActor private func fixture(_ root: URL, peer: WebSocketFixture) throws -> Coordinator {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let host = HostRecord(endpoint: peer.endpoint, pid: peer.process.processIdentifier, executable: "/unused", version: "fixture", instanceID: UUID().uuidString)
        try JSONEncoder().encode(host).write(to: root.appendingPathComponent("host.json"))
        try Data("fixture".utf8).write(to: root.appendingPathComponent("host-token"))
        let c = try Coordinator(directory: root)
        c.state.settings.claudeExecutable = "/no-claude-for-fixture"
        return c
    }
    private func session(_ id: String, root: URL) -> Session {
        var s = Session(projectID: root.path, title: id, workspace: root.path)
        s.threadID = id
        return s
    }
    @MainActor func testConnectPublishesSuccessfulRestoresAndExcludesArchivedAndBlankSessions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let peer = try WebSocketFixture(threadLifecycle: true)
        let c = try fixture(root, peer: peer)
        defer { c.client.disconnect(); withExtendedLifetime(peer) {}; try? FileManager.default.removeItem(at: root) }
        var archived = session("archived", root: root); archived.archived = true
        c.state.sessions = [session("one", root: root), session("two", root: root), archived, session("", root: root)]
        var observed: [SessionRestorationProgress] = []
        let subscription = c.$sessionRestoration.compactMap { $0 }.sink { observed.append($0) }
        defer { subscription.cancel() }
        try await c.connect()
        XCTAssertEqual(observed.map(\.total), [2, 2, 2])
        XCTAssertEqual(observed.map(\.restored), [0, 1, 2])
        XCTAssertEqual(observed.map(\.failed), [0, 0, 0])
        XCTAssertEqual(observed[1].status, "1/2 sessions restored")
        XCTAssertNil(c.sessionRestoration)
        XCTAssertEqual(c.connectionStatus, "Connected")
        XCTAssertFalse(c.busy)
    }
    @MainActor func testFailureDoesNotCountAsRestoredOrStopLaterSessions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let peer = try WebSocketFixture(threadLifecycle: true, restoreOutcomes: ["bad": "error"])
        let c = try fixture(root, peer: peer)
        defer { c.client.disconnect(); withExtendedLifetime(peer) {}; try? FileManager.default.removeItem(at: root) }
        c.state.sessions = [session("one", root: root), session("bad", root: root), session("three", root: root)]
        var observed: [SessionRestorationProgress] = []
        let subscription = c.$sessionRestoration.compactMap { $0 }.sink { observed.append($0) }
        defer { subscription.cancel() }
        try await c.connect()
        // Sessions restore concurrently, so only the totals and one step per session are fixed.
        XCTAssertEqual(observed.map { $0.restored + $0.failed }, [0, 1, 2, 3])
        XCTAssertEqual(observed.last?.restored, 2)
        XCTAssertEqual(observed.last?.failed, 1)
        XCTAssertEqual(c.connection, "Connected")
        XCTAssertEqual(c.connectionDetail, "1 session could not be restored.")
        XCTAssertNil(c.sessionRestoration)
    }
    @MainActor func testTransportLossAndDrainingReplaceProgressWithoutClaimingConnected() async throws {
        for outcome in ["drop", "drain"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let peer = try WebSocketFixture(threadLifecycle: true, restoreOutcomes: ["bad": outcome])
            let c = try fixture(root, peer: peer)
            defer { c.client.disconnect(); withExtendedLifetime(peer) {}; try? FileManager.default.removeItem(at: root) }
            c.state.sessions = [session("bad", root: root), session("unreached", root: root)]
            _ = c.ui  // a window, whose default selection (the first session) restores first
            // One at a time: "bad" ends the connection before "unreached" is asked for. With
            // more, both resumes can be in flight and which the fixture answers first varies.
            c.restoreConcurrency = 1
            var observed: [SessionRestorationProgress] = []
            let subscription = c.$sessionRestoration.compactMap { $0 }.sink { observed.append($0) }
            defer { subscription.cancel() }
            try await c.connect()
            XCTAssertEqual(observed.map(\.restored), [0])
            XCTAssertNil(c.sessionRestoration)
            XCTAssertEqual(c.connectionStatus, outcome == "drop" ? "Disconnected" : "Codex stopping")
            XCTAssertFalse(c.busy)
        }
    }
    @MainActor func testEmptyRestoreDoesNotShowZeroOfZero() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let peer = try WebSocketFixture(threadLifecycle: true)
        let c = try fixture(root, peer: peer)
        defer { c.client.disconnect(); withExtendedLifetime(peer) {}; try? FileManager.default.removeItem(at: root) }
        var observed: [SessionRestorationProgress] = []
        let subscription = c.$sessionRestoration.compactMap { $0 }.sink { observed.append($0) }
        defer { subscription.cancel() }
        try await c.connect()
        XCTAssertTrue(observed.isEmpty)
        XCTAssertNil(c.sessionRestoration)
        XCTAssertEqual(c.connection, "Connected")
    }
    /// #127: restores run concurrently, and new work can start while they do.
    @MainActor func testSessionsRestoreConcurrentlyWithoutBlockingNewWork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let peer = try WebSocketFixture(threadLifecycle: true, restoreDelay: 0.3)
        let c = try fixture(root, peer: peer)
        defer { c.client.disconnect(); withExtendedLifetime(peer) {}; try? FileManager.default.removeItem(at: root) }
        c.state.sessions = (1...12).map { session("s\($0)", root: root) }
        var sawWorkAllowed = false
        let subscription = c.$sessionRestoration.compactMap { $0 }.sink { _ in if c.canStartWork && c.isConnecting { sawWorkAllowed = true } }
        defer { subscription.cancel() }
        let started = Date()
        try await c.connect()
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 2.0, "12 restores of 0.3 s each run six at a time, not one after another (3.6 s)")
        XCTAssertTrue(sawWorkAllowed, "New sessions can start while others restore")
        XCTAssertTrue(c.restoringSessionIDs.isEmpty)
        XCTAssertFalse(c.isConnecting)
        XCTAssertEqual(c.state.sessions.filter { $0.activity == "Idle" }.count, 12)
    }
    @MainActor func testRestoreOrderPutsSelectedRunningAndOwnersFirst() {
        let root = URL(fileURLWithPath: "/tmp")
        var old = session("old", root: root); old.updatedAt = Date(timeIntervalSince1970: 1)
        var recent = session("recent", root: root); recent.updatedAt = Date(timeIntervalSince1970: 3)
        var running = session("running", root: root); running.activeTurn = "t"; running.updatedAt = Date(timeIntervalSince1970: 0)
        var owner = session("owner", root: root); owner.manager = true; owner.updatedAt = Date(timeIntervalSince1970: 0)
        var selected = session("selected", root: root); selected.updatedAt = Date(timeIntervalSince1970: 0)
        let goal = Goal(managerID: owner.id, title: "Active")
        let order = Coordinator.restoreOrder([old, recent, owner, running, selected], goals: [goal], selectedID: selected.id)
        XCTAssertEqual(order, [selected.id, running.id, owner.id, recent.id, old.id])
    }
    @MainActor func testDispatchWaitsForThatSessionsRestore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root)
        c.restoringSessionIDs = ["pending"]
        Task { @MainActor in try await Task.sleep(nanoseconds: 300_000_000); c.restoringSessionIDs.remove("pending") }
        let started = Date()
        try await c.waitForRestore("other")
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.1, "Other sessions are not held")
        try await c.waitForRestore("pending")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.25)
    }
}
