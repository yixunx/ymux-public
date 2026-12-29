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
        c.state.settings.piExecutable = "/no-pi-for-fixture"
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
    /// Closing an extra manager while agy is preparing its connection used to reinstall
    /// the binding after close, then fail in agyArguments with "Choose an active Antigravity session."
    @MainActor func testCloseDuringAgyPreparationCancelsRecoveryWithAndWithoutCodex() async throws {
        for withCodex in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let peer = try WebSocketFixture(threadLifecycle: true)
            let c = try fixture(root, peer: peer)
            defer { c.claudeTransport?.stop(); c.client.disconnect(); withExtendedLifetime(peer) {}; try? FileManager.default.removeItem(at: root) }
            let cli = root.appendingPathComponent("fake-agy")
            try "#!/bin/sh\ncase $1 in --version) echo 1.6.4;; models) printf 'gemini-4-neon-high\\tNeon (High)\\n';; *) exit 1;; esac\n"
                .write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            c.agyConfigDirectory = root.appendingPathComponent("config")
            c.state.settings.agyExecutable = cli.path
            var keep = session("keep", root: root); keep.manager = true
            var closing = Session(projectID: root.path, title: "Goal manager", workspace: root.path, manager: true)
            closing.threadID = UUID().uuidString.lowercased()
            closing.modelChoice = ModelChoice(provider: .agy, model: "gemini-4-neon", effort: "high")
            c.state.sessions = [keep, closing]
            c.recordDiscussionUserMessage(closing.id, text: "First message")
            c.fakeTerminals.buildsPlans = true
            c.fakeTerminals.onLaunch = { _ in XCTFail("Launched a closed session") }
            // prepareAgy awaits the login environment after starting the transport.
            let id = closing.id
            c.terminalEnvironmentLoad = Task { @MainActor in
                let deadline = Date().addingTimeInterval(30)
                while c.claudeTransport == nil && Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
                XCTAssertTrue(c.restoringSessionIDs.contains(id))
                try await c.closeManagerConversation(id)
                return ["HOME": root.path, "PATH": "/usr/bin:/bin"]
            }
            var observed: [SessionRestorationProgress] = []
            let subscription = c.$sessionRestoration.compactMap { $0 }.sink { observed.append($0) }
            defer { subscription.cancel() }
            if withCodex {
                try await c.connect()
                XCTAssertEqual(observed.last?.total, 1)
                XCTAssertEqual(observed.last?.restored, 1)
                XCTAssertEqual(observed.last?.failed, 0)
                XCTAssertEqual(c.connectionDetail, "")
            } else { await c.startClaudeWithoutCodex() }
            XCTAssertEqual(c.view.session(id)?.archived, true)
            XCTAssertNil(c.errorMessage)
            XCTAssertNil(c.claudeStartProblems[id])
            XCTAssertNil(c.claudePlugins[id])
            XCTAssertNil(c.agyACPSessions[id])
            XCTAssertTrue(c.restoringSessionIDs.isEmpty)
        }
    }

    @MainActor func testCloseWhileAttachingAlsoSkipsQueuedManagersAndKeepsRealFailures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let log = root.appendingPathComponent("methods")
        let peer = try WebSocketFixture(threadLifecycle: true, restoreOutcomes: ["queued": "error"], methodLog: log)
        let c = try fixture(root, peer: peer)
        defer { c.claudeTransport?.stop(); c.client.disconnect(); withExtendedLifetime(peer) {}; try? FileManager.default.removeItem(at: root) }
        var keep = session("keep", root: root); keep.manager = true
        var queued = session("queued", root: root); queued.manager = true
        var pi = session("pi", root: root); pi.manager = true
        pi.modelChoice = ModelChoice(provider: .pi, model: "fixture/pi", effort: "off")
        var claude = session("claude", root: root); claude.manager = true
        claude.modelChoice = ModelChoice(provider: .claude, model: "fixture", effort: "")
        var broken = session("broken", root: root); broken.modelChoice = claude.modelChoice
        c.state.sessions = [keep, queued, pi, claude, broken]
        c.claudePlugins[pi.id] = root
        c.restoreConcurrency = 1; c.prioritizedSessionIDs = [pi.id, claude.id, queued.id, broken.id]
        var errors = [String]()
        let subscription = c.$errorMessage.compactMap { $0 }.sink { errors.append($0) }
        defer { subscription.cancel() }
        c.fakeTerminals.onLaunch = { [unowned c] s in
            if s.id == broken.id { throw YmuxError.message("Real launch failure") }
            XCTAssertEqual(s.id, pi.id)
            try await c.closeManagerConversation(claude.id)
            try await c.closeManagerConversation(queued.id)
            try await c.closeManagerConversation(s.id)
            throw YmuxError.message("Connection changed while attaching")
        }
        try await c.connect()
        XCTAssertEqual(errors, ["Session recovery (\(c.sessionName(broken.id))): Real launch failure"])
        XCTAssertEqual(c.connectionDetail, "1 session could not be restored.")
        XCTAssertNil(c.claudeStartProblems[pi.id])
        XCTAssertNil(c.restoreFailures[queued.id])
        let sent = try String(contentsOf: log, encoding: .utf8)
        XCTAssertFalse(sent.contains("thread/read queued") || sent.contains("thread/resume queued"))
        XCTAssertTrue(sent.contains("thread/read keep"))
        XCTAssertTrue(c.restoringSessionIDs.isEmpty)
    }

    @MainActor func testCloseDuringCodexReadDoesNotResumeOrReplaceTheArchivedThread() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let log = root.appendingPathComponent("methods")
        let peer = try WebSocketFixture(threadLifecycle: true, restoreDelay: 0.4, methodLog: log)
        let c = try fixture(root, peer: peer)
        defer { c.client.disconnect(); withExtendedLifetime(peer) {}; try? FileManager.default.removeItem(at: root) }
        var keep = session("keep", root: root); keep.manager = true
        var closing = session("blank-before-restart", root: root); closing.manager = true; closing.activity = "Unknown"
        c.state.sessions = [keep, closing]
        let task = Task { try await c.connect() }
        let deadline = Date().addingTimeInterval(5)
        while !c.restoresInFlight.contains(closing.id) && Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(c.restoresInFlight.contains(closing.id))
        try await c.closeManagerConversation(closing.id)
        try await task.value
        XCTAssertTrue(c.deferredThreads.contains(closing.id))
        XCTAssertEqual(c.view.session(closing.id)?.threadID, closing.threadID)
        XCTAssertEqual(c.view.session(closing.id)?.activity, "Unknown")
        let sent = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(sent.contains("thread/read blank-before-restart"))
        XCTAssertFalse(sent.contains("thread/resume blank-before-restart") || sent.contains("thread/start"))
        XCTAssertNil(c.errorMessage)
        XCTAssertEqual(c.connectionDetail, "")
    }

    @MainActor func testCloseWhileWaitingForClaudeReadyEndsReconciliationQuietly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try Coordinator(directory: root)
        defer { c.stopMaintenance(); c.claudeTransport?.stop(); try? FileManager.default.removeItem(at: root) }
        var keep = session("keep", root: root); keep.manager = true
        var closing = session("closing", root: root); closing.manager = true; closing.activity = "Unknown"
        closing.modelChoice = ModelChoice(provider: .claude, model: "fixture", effort: "")
        c.state.sessions = [keep, closing]
        c.nextReconnect = .distantFuture; c.claudeStartedWithoutCodex = true
        c.terminalConnectTimeout = 0.2
        c.fakeTerminals.onLaunch = { [unowned c] s in try await c.closeManagerConversation(s.id) }
        c.maintenanceEnabled = true; c.lastReconciliation = .distantPast
        await c.maintenanceTick()
        XCTAssertEqual(c.view.session(closing.id)?.archived, true)
        XCTAssertFalse(c.claudeNotConnected.contains(closing.id))
        XCTAssertEqual(c.connectionDetail, "")
        XCTAssertNil(c.errorMessage)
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

    @MainActor func testMissingClaudeConversationRecoverySettlesQuietlyWithoutModalAlert() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let peer = try WebSocketFixture(threadLifecycle: true)
        let c = try fixture(root, peer: peer)
        defer { c.claudeTransport?.stop(); c.client.disconnect(); withExtendedLifetime(peer) {}; try? FileManager.default.removeItem(at: root) }
        c.state.settings.claudeExecutable = "/usr/bin/true"
        c.claudeProjectsDirectory = root.appendingPathComponent("claude-projects")
        c.terminalEnvironment = ["PATH": "/usr/bin:/bin"]

        var keep = session("keep", root: root); keep.manager = true
        var doneLead = session("done-missing", root: root); doneLead.manager = true
        doneLead.modelChoice = ModelChoice(provider: .claude, model: "claude-fixture", effort: "low")
        doneLead.reportedTurnID = "prior-turn"; doneLead.activeTurn = "stale-turn"; doneLead.activity = "Unknown"
        var doneGoal = Goal(managerID: doneLead.id, title: "Done goal"); doneGoal.status = "done"
        doneLead.coordinatorGoalID = doneGoal.id

        var activeLead = session("active-missing", root: root); activeLead.manager = true
        activeLead.modelChoice = ModelChoice(provider: .claude, model: "claude-fixture", effort: "low")
        activeLead.reportedTurnID = "prior-turn"; activeLead.activity = "Unknown"
        let activeGoal = Goal(managerID: activeLead.id, title: "Active goal")
        activeLead.coordinatorGoalID = activeGoal.id

        var exitedLead = session("exited-missing", root: root); exitedLead.manager = true
        exitedLead.modelChoice = ModelChoice(provider: .claude, model: "claude-fixture", effort: "low")
        exitedLead.reportedTurnID = "prior-turn"; exitedLead.activity = "Unknown"
        let exitedGoal = Goal(managerID: exitedLead.id, title: "Exited goal")
        exitedLead.coordinatorGoalID = exitedGoal.id

        // Give only exitedLead a native transcript file so it passes the pre-launch check and exercises exit detection.
        let projectFolder = c.claudeProjectsDirectory.appendingPathComponent("p")
        try FileManager.default.createDirectory(at: projectFolder, withIntermediateDirectories: true)
        try "{\"type\":\"user\"}\n".write(to: projectFolder.appendingPathComponent("exited-missing.jsonl"), atomically: true, encoding: .utf8)

        c.state.sessions = [keep, doneLead, activeLead, exitedLead]
        c.state.goals = [doneGoal, activeGoal, exitedGoal]
        var launched: [String] = []
        c.fakeTerminals.buildsPlans = true
        c.fakeTerminals.onLaunch = { [weak c] s in
            launched.append(s.id)
            guard let c else { return }
            Task { @MainActor in
                c.claudeTerminalExited(s.id, exited: (1, "No conversation found with session ID: \(s.threadID)\n"))
            }
        }
        var errors: [String] = []
        let subscription = c.$errorMessage.compactMap { $0 }.sink { errors.append($0) }
        defer { subscription.cancel() }

        try await c.connect()

        XCTAssertEqual(errors, [])
        XCTAssertNil(c.errorMessage)
        XCTAssertEqual(c.connectionDetail, "")
        XCTAssertEqual(launched, [exitedLead.id])

        let settledDone = try XCTUnwrap(c.view.session(doneLead.id))
        XCTAssertNil(settledDone.activeTurn)
        XCTAssertEqual(settledDone.activity, "Idle")
        XCTAssertTrue(c.view.waitsForFinishedGoal(settledDone))
        XCTAssertNil(c.claudeStartProblems[doneLead.id])
        XCTAssertTrue(c.lostConversationIDs.contains(doneLead.id))

        for id in [activeLead.id, exitedLead.id] {
            let s = try XCTUnwrap(c.view.session(id))
            XCTAssertTrue(c.lostConversationIDs.contains(id))
            XCTAssertTrue(c.claudeStartProblems[id]?.contains("Start New Lead") == true)
            XCTAssertFalse(c.shouldRestoreAutomatically(s))
            XCTAssertFalse(c.view.attachesTerminalWhenShown(s))
        }
    }
}
