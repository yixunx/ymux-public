import XCTest
@testable import YmuxCore

final class StandaloneSessionTests: XCTestCase {
    @MainActor func testBlankCreationStaysUnassignedAcrossPersistenceAndAdoption() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var id = ""
        do {
            let projectRoot = dir.appendingPathComponent("projects")
            try FileManager.default.createDirectory(at: projectRoot.appendingPathComponent("Alpha"), withIntermediateDirectories: true)
            let c = try Coordinator(directory: dir.appendingPathComponent("data"))
            c.state.settings.projectRoot = projectRoot.path; c.discoverProjects()
            let manager = Session(projectID: "meta", title: "Manager", workspace: "/tmp", manager: true)
            c.state.sessions = [manager]
            let fixture = try WebSocketFixture(threadLifecycle: true)
            try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
            defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
            id = try await c.createStandaloneSession(projectID: c.projects[0].id)
            let session = try XCTUnwrap(c.state.sessions.first { $0.id == id })
            XCTAssertTrue(session.isStandalone); XCTAssertFalse(session.manager); XCTAssertFalse(session.readOnly)
            XCTAssertNil(session.parentID); XCTAssertNil(session.goalID); XCTAssertNil(session.coordinatorGoalID)
            XCTAssertEqual(session.workspace, c.projects[0].path); XCTAssertEqual(session.activity, "Idle")
            XCTAssertTrue(session.canAttachTerminal); XCTAssertEqual(session.intent, ""); XCTAssertNil(session.activeTurn)
            XCTAssertTrue(c.state.receipts.isEmpty); XCTAssertTrue((c.state.supervisorUpdates ?? []).isEmpty)
            XCTAssertTrue((c.state.goals ?? []).isEmpty)
            var legacy = Session(projectID: "legacy", title: "Old worker", workspace: "/tmp")
            legacy.threadID = "old-worker"; c.state.sessions.append(legacy)
            c.adoptUnassignedSessions()
            XCTAssertNil(c.state.sessions.first { $0.id == id }?.parentID)
            XCTAssertEqual(c.state.sessions.last?.parentID, manager.id)
            XCTAssertFalse(legacy.canAttachTerminal)
            try c.persist()
        }
        let loaded = try Coordinator(directory: dir.appendingPathComponent("data"))
        loaded.adoptUnassignedSessions()
        let session = try XCTUnwrap(loaded.state.sessions.first { $0.id == id })
        XCTAssertTrue(session.isStandalone); XCTAssertNil(session.parentID)
        XCTAssertFalse(loaded.state.sessions.last?.isStandalone ?? true) // Current format writes false explicitly.
    }
    @MainActor func testNoAppPromptOrToolsWhileRetainingPermissionPolicy() throws {
        var session = Session(projectID: "p", title: "Standalone", workspace: "/tmp", readOnly: true)
        session.standalone = true; session.threadID = "current"
        let start = Coordinator.startParameters(session, model: "chosen-model")
        XCTAssertNil(start["developerInstructions"]); XCTAssertNil(start["dynamicTools"])
        XCTAssertEqual(start["sandbox"] as? String, "read-only"); XCTAssertEqual(start["approvalPolicy"] as? String, "on-request")
        XCTAssertEqual(start["cwd"] as? String, "/tmp"); XCTAssertEqual(start["model"] as? String, "chosen-model")
        XCTAssertNil(Coordinator.resumeParameters(session)["developerInstructions"])
        let turn: Object = ["input": [["type": "text", "text": "Question"]], "additionalContext": ["user": "Keep this"]]
        XCTAssertEqual(jsonText(Coordinator.withSessionPolicy(turn, session: session)), jsonText(turn))
        let reset = try Coordinator.terminalStartParameters(session, requested: ["dynamicTools": Coordinator.tools, "developerInstructions": "Manager", "approvalPolicy": "never", "permissions": ":full-access"], model: "", effective: ["activePermissionProfile": ["id": ":read-only"], "approvalPolicy": "untrusted", "approvalsReviewer": "user"])
        XCTAssertNil(reset["developerInstructions"]); XCTAssertNil(reset["dynamicTools"]); XCTAssertNil(reset["sandbox"])
        XCTAssertEqual(reset["permissions"] as? String, ":read-only"); XCTAssertEqual(reset["approvalPolicy"] as? String, "untrusted")
        XCTAssertEqual(reset["approvalsReviewer"] as? String, "user")
    }
    @MainActor func testManagersCannotInspectDispatchAdoptMessageOrRetireStandalone() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        let manager = Session(projectID: "p", title: "Manager", workspace: "/tmp", manager: true)
        var session = Session(projectID: "p", title: "Standalone", workspace: "/tmp"); session.standalone = true
        c.state.sessions = [manager, session]
        XCTAssertEqual(c.sessionsVisibleTo(manager).map(\.id), [manager.id])
        for tool in ["ymux_inspect_session", "ymux_send_instruction", "ymux_interrupt", "ymux_assign_manager", "ymux_send_message", "ymux_retire_worker", "ymux_assign_goal"] {
            XCTAssertThrowsError(try c.validateCoordinatorTool(manager, name: tool, args: ["session_id": session.id]))
        }
        XCTAssertThrowsError(try ControlPolicy.validate(session: session, expectedRevision: 0, caller: "manager"))
        XCTAssertNoThrow(try ControlPolicy.validate(session: session, expectedRevision: 0, caller: "human"))
        XCTAssertThrowsError(try c.assignManager(session.id, parentID: manager.id, expectedRevision: 0))
        XCTAssertThrowsError(try c.retireWorker(session.id, expectedRevision: 0))
        XCTAssertThrowsError(try c.sendMessage(from: manager.id, to: session.id, text: "Must not send"))
        XCTAssertThrowsError(try c.sendMessage(from: session.id, to: manager.id, text: "Must not send"))
        c.enqueueUpdate(from: session.id, kind: "Turn completed", detail: "Private result")
        XCTAssertNil(c.state.sessions[1].parentID); XCTAssertFalse(c.state.sessions[1].archived)
        XCTAssertTrue((c.state.supervisorUpdates ?? []).isEmpty); XCTAssertTrue(c.state.receipts.isEmpty)
    }
    @MainActor func testBlankRecoveryResumeClearAndForkPreserveStandalone() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir); let fixture = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
        var session = Session(projectID: "p", title: "Standalone", workspace: "/tmp"); session.standalone = true
        session.threadID = "blank-before-restart"; c.state.sessions = [session]
        try await c.refresh(session.id)
        XCTAssertEqual(c.state.sessions[0].threadID, "replacement-thread"); XCTAssertTrue(c.state.sessions[0].isStandalone)
        var result = try await c.terminalRequest(session.id, method: "thread/resume", params: ["threadId": "replacement-thread"])
        XCTAssertNil(object(result["observed"])["developerInstructions"])
        // Fork first so the fixture's clear result has a different thread ID.
        result = try await c.terminalRequest(session.id, method: "thread/fork", params: ["threadId": "replacement-thread"])
        XCTAssertNil(object(result["observed"])["developerInstructions"]); XCTAssertNil(object(result["observed"])["dynamicTools"])
        result = try await c.terminalRequest(session.id, method: "thread/start", params: [:])
        XCTAssertNil(object(result["observed"])["developerInstructions"]); XCTAssertNil(object(result["observed"])["dynamicTools"])
        XCTAssertTrue(c.state.sessions[0].isStandalone); XCTAssertNil(c.state.sessions[0].parentID)
        XCTAssertEqual(c.state.sessions[0].id, session.id); XCTAssertTrue(c.state.sessions[0].canAttachTerminal)
        XCTAssertTrue(c.state.receipts.allSatisfy { $0.operation.hasPrefix("terminal.thread/") })
    }
    @MainActor func testFreshTerminalModeRequiresNoEvidenceOfAnyWork() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var s = Session(projectID: "p", title: "Blank", workspace: "/tmp"); s.standalone = true
        XCTAssertTrue(c.shouldStartBlankTerminal(s))
        s.intent = "A question"; XCTAssertFalse(c.shouldStartBlankTerminal(s)); s.intent = ""
        s.latestOutput = "A result"; XCTAssertFalse(c.shouldStartBlankTerminal(s)); s.latestOutput = ""
        s.activeTurn = "active"; XCTAssertFalse(c.shouldStartBlankTerminal(s)); s.activeTurn = nil
        s.lastOutcome = "Unknown"; XCTAssertFalse(c.shouldStartBlankTerminal(s)); s.lastOutcome = ""
        c.state.receipts = [ActionReceipt(sessionID: s.id, operation: "turn/start", detail: "Uncertain dispatch")]
        XCTAssertFalse(c.shouldStartBlankTerminal(s))
        s.threadStartedAt = Date(timeIntervalSinceNow: 1)
        XCTAssertTrue(c.shouldStartBlankTerminal(s)) // /clear has a new, blank binding.
        s.standalone = nil; XCTAssertFalse(c.shouldStartBlankTerminal(s))
    }
    @MainActor func testUncertainCreationRetainsStandalonePlaceholderWithoutDispatch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Alpha"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.path; c.discoverProjects()
        let fixture = try WebSocketFixture(threadLifecycle: true, dropStarts: true)
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
        do { _ = try await c.createStandaloneSession(projectID: c.projects[0].id); XCTFail("Expected lost response") } catch {}
        XCTAssertEqual(c.state.sessions.count, 1); XCTAssertTrue(c.state.sessions[0].isStandalone)
        XCTAssertEqual(c.state.sessions[0].activity, "Unknown"); XCTAssertNil(c.state.sessions[0].parentID)
        XCTAssertTrue(c.state.receipts.isEmpty)
    }
}
