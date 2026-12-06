import XCTest
@testable import YmuxCore

final class GoalDirectTurnTests: XCTestCase {
    @MainActor func testHumanWorkerTurnsRespectConversationButNotGoalAutomationPause() async throws {
        for status in ["snoozed", "done"] {
            for ancestor in [false, true] {
                for terminal in [false, true] {
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: dir) }
                    let c = try Coordinator(directory: dir); let peer = try WebSocketFixture()
                    try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
                    defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
                    var manager = Session(projectID: "p", title: "Manager", workspace: "/tmp", manager: true); manager.threadID = "manager"
                    var goal = Goal(managerID: manager.id, title: "Paused work")
                    var parent = Goal(managerID: manager.id, title: "Ancestor"); parent.status = status; parent.snoozedUntil = .distantFuture
                    goal.status = ancestor ? "active" : status; goal.snoozedUntil = .distantFuture
                    if ancestor { goal.parentGoalID = parent.id }
                    var worker = Session(projectID: "p", title: "Worker", workspace: "/tmp"); worker.threadID = "worker"; worker.parentID = manager.id; worker.goalID = goal.id
                    worker.goalArchiveRevision = worker.revision // Pending cleanup must not erase newer human input.
                    c.state.sessions = [manager, worker]; c.state.goals = ancestor ? [parent, goal] : [goal]
                    do { try await c.send(worker.id, text: "Automation", caller: "manager:" + manager.id); XCTFail("Paused automation dispatched") }
                    catch { XCTAssertTrue(error.localizedDescription.contains("paused/done")) }
                    XCTAssertTrue(c.state.receipts.isEmpty)
                    let statuses = c.state.goals!.map(\.status)
                    if terminal { _ = try await c.terminalRequest(worker.id, method: "turn/start", params: ["threadId": worker.threadID, "input": [["type": "text", "text": "Human question"]]]) }
                    else { try await c.send(worker.id, text: "Human question") }
                    XCTAssertEqual(c.state.sessions[1].intent, "Human question"); XCTAssertEqual(c.state.sessions[1].revision, 1)
                    XCTAssertEqual(c.state.receipts.count, 1); XCTAssertEqual(c.state.receipts[0].state, "Accepted")
                    XCTAssertEqual(c.state.goals!.map(\.status), statuses); XCTAssertEqual(c.state.sessions[1].goalID, goal.id)
                    c.state.sessions[1].activity = "Idle"; c.state.sessions[1].activeTurn = nil
                    try c.reconcileGoals(); try await c.deliverGoalReviews()
                    XCTAssertFalse(c.state.sessions[1].archived); XCTAssertEqual(c.state.receipts.count, 1)
                    XCTAssertEqual(c.state.goals!.map(\.status), statuses)
                }
            }
        }
    }
    @MainActor func testHumanCoordinatorTurnDoesNotResumeGoalOrRelaxItsToolFence() async throws {
        for status in ["snoozed", "done"] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let c = try Coordinator(directory: dir); let peer = try WebSocketFixture()
            try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
            defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
            var coordinator = Session(projectID: "/tmp", title: "Coordinator", workspace: "/tmp", manager: true); coordinator.threadID = "coordinator"
            var goal = Goal(managerID: coordinator.id, title: "Assigned"); goal.projectIDs = ["/tmp"]; goal.status = status; goal.snoozedUntil = .distantFuture; goal.coordinatorGeneration = 1
            coordinator.coordinatorGoalID = goal.id; coordinator.coordinatorGeneration = 1
            c.state.sessions = [coordinator]; c.state.goals = [goal]
            XCTAssertThrowsError(try c.validateCoordinatorDispatch(coordinator))
            XCTAssertThrowsError(try c.validateCoordinatorTool(coordinator, name: "ymux_start_worker", args: ["goal_id": goal.id]))
            _ = try await c.terminalRequest(coordinator.id, method: "turn/start", params: ["threadId": coordinator.threadID, "input": [["type": "text", "text": "Explain the result"]]])
            XCTAssertEqual(c.state.goals![0].status, status); XCTAssertEqual(c.state.receipts.count, 1)
            XCTAssertThrowsError(try c.validateCoordinatorTool(c.state.sessions[0], name: "ymux_start_worker", args: ["goal_id": goal.id]))
            c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
            try await c.deliverGoalReviews(); XCTAssertEqual(c.state.receipts.count, 1)
        }
    }
    @MainActor func testHiddenTitleHelperCannotReplaceConversationOrConsumeItsNextTurn() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir); let peer = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        var session = Session(projectID: "p", title: "Current conversation", workspace: "/tmp")
        session.threadID = "original"; session.intent = "User's question"; session.latestOutput = "User's answer"; session.lastOutcome = "completed"
        c.state.sessions = [session]
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let before = try encoder.encode(c.state.sessions)
        do { _ = try await c.terminalRequest(session.id, method: "thread/start", params: ["ephemeral": true]); XCTFail("Hidden helper replaced session") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Auxiliary ephemeral")) }
        XCTAssertEqual(try encoder.encode(c.state.sessions), before); XCTAssertTrue(c.state.receipts.isEmpty)
        _ = try await c.terminalRequest(session.id, method: "turn/start", params: ["threadId": "original", "input": [["type": "text", "text": "Next human question"]]])
        XCTAssertEqual(c.state.sessions[0].threadID, "original"); XCTAssertEqual(c.state.sessions[0].intent, "Next human question")
        XCTAssertEqual(c.state.receipts.count, 1)
    }
    @MainActor func testHumanBypassStillRejectsArchivedBusyStaleAndForeignThread() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir); let peer = try WebSocketFixture()
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        var worker = Session(projectID: "p", title: "Worker", workspace: "/tmp"); worker.threadID = "worker"
        c.state.sessions = [worker]
        for mode in ["archived", "busy", "stale"] {
            c.state.sessions = [worker]
            if mode == "archived" { c.state.sessions[0].archived = true }
            if mode == "busy" { c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "existing" }
            do { try await c.send(worker.id, text: "Do not dispatch", expectedRevision: mode == "stale" ? 99 : 0); XCTFail("Accepted \(mode)") } catch {}
        }
        c.state.sessions = [worker]
        do { _ = try await c.terminalRequest(worker.id, method: "turn/start", params: ["threadId": "foreign"]); XCTFail("Accepted foreign thread") } catch {}
        XCTAssertTrue(c.state.receipts.isEmpty)
    }
}
