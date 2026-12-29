import XCTest
@testable import YmuxCore

final class WorkerTitleTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, Session, Session) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-title-test-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var manager = Session(projectID: "meta", title: "Manager", workspace: dir.path, manager: true); manager.threadID = "manager"
        var worker = Session(projectID: "meta", title: "Old assignment", workspace: dir.path, readOnly: true)
        worker.threadID = "worker"; worker.parentID = manager.id
        let goal = Goal(managerID: manager.id, title: "Related assignments")
        worker.goalID = goal.id; c.state.sessions = [manager, worker]; c.state.goals = [goal]
        return (c, dir, manager, worker)
    }
    @MainActor func testAssignmentTitlePreservesConversationAndOmissionRetainsIt() async throws {
        let (c, dir, manager, worker) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        try await c.send(worker.id, text: "New related task", caller: "manager:" + manager.id, expectedRevision: 0, title: "  New task  ")
        let saved = c.state.sessions[1]
        XCTAssertEqual(saved.title, "New task"); XCTAssertEqual(saved.intent, "New related task")
        XCTAssertEqual(saved.threadID, worker.threadID); XCTAssertEqual(saved.workspace, worker.workspace)
        XCTAssertEqual(saved.id, worker.id); XCTAssertEqual(saved.readOnly, worker.readOnly)
        c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"
        try await c.send(worker.id, text: "Continue", caller: "manager:" + manager.id, expectedRevision: 1)
        XCTAssertEqual(c.state.sessions[1].title, "New task"); XCTAssertEqual(c.state.receipts.count, 2)
    }
    @MainActor func testRejectedAssignmentsNeverRenameOrDispatch() async throws {
        let (c, dir, manager, worker) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        for condition in ["stale", "busy", "archived", "owner", "blank", "long"] {
            c.state.sessions[1] = worker
            if condition == "busy" { c.state.sessions[1].activeTurn = "busy" }
            if condition == "archived" { c.state.sessions[1].archived = true }
            do {
                try await c.send(worker.id, text: "New task", caller: "manager:" + (condition == "owner" ? "wrong" : manager.id), expectedRevision: condition == "stale" ? 99 : 0, title: condition == "blank" ? "  " : condition == "long" ? String(repeating: "x", count: 201) : "Changed")
                XCTFail("Accepted \(condition)")
            } catch {}
            XCTAssertEqual(c.state.sessions[1].title, worker.title, condition)
            XCTAssertEqual(c.state.sessions[1].revision, 0, condition)
            XCTAssertTrue(c.state.receipts.isEmpty, condition)
        }
        XCTAssertThrowsError(try Coordinator.assignmentTitle(42))
    }
    @MainActor func testDirectToolRouteRenamesTheTargetOnly() async throws {
        let (c, dir, manager, worker) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        do {
            c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"
            let title = "Current target task"
            let args: Object = ["session_id": worker.id, "instruction": "Different task", "expected_revision": c.state.sessions[1].revision, "title": title]
            await c.client.onRequest?(100, "item/tool/call", ["threadId": manager.threadID, "callId": title, "tool": "ymux_send_instruction", "arguments": args])
            XCTAssertEqual(c.state.sessions[1].title, title)
            XCTAssertEqual(c.state.sessions[0].title, manager.title)
            XCTAssertEqual(c.state.sessions[1].threadID, worker.threadID)
        }
        XCTAssertEqual(c.state.receipts.count, 1)
    }
    @MainActor func testWithSessionPolicyPreservesInputContextAndExecutionSettingsWithoutInjectingTurnPolicy() {
        var worker = Session(projectID: "meta", title: "Worker", workspace: "/tmp", readOnly: true)
        worker.handoffContext = "Handoff summary"
        let original: Object = ["threadId": "saved-thread", "input": [["type": "text", "text": "literal user input"]], "expectedTurnId": "active-turn", "permissions": "existing-profile", "approvalPolicy": "on-request", "model": "existing-model", "collaborationMode": ["mode": "plan"], "additionalContext": ["external": ["kind": "untrusted", "value": "external evidence"]]]
        let result = Coordinator.withSessionPolicy(original, session: worker)
        for key in original.keys where key != "additionalContext" { XCTAssertEqual(jsonText(result[key]!), jsonText(original[key]!)) }
        let context = object(result["additionalContext"])
        XCTAssertEqual(jsonText(context["external"]!), jsonText(object(original["additionalContext"])["external"]!))
        XCTAssertEqual(object(context["ymux.handoff"])["kind"] as? String, "application")
        XCTAssertEqual(object(context["ymux.handoff"])["value"] as? String, "Handoff summary")
        XCTAssertTrue(context.keys.filter { $0.hasPrefix("ymux.session-policy") }.isEmpty, "Stable instructions go via developerInstructions, not per-turn additionalContext")
    }
    @MainActor func testLongManagerContextChunksInBoundedOrderedParts() {
        let manager = Session(projectID: "meta", title: "Manager", workspace: "/tmp", manager: true)
        var context: Object = [:]
        Coordinator.addContext(Coordinator.instructions(for: manager), prefix: "ymux.chunk", to: &context)
        let parts = context.keys.sorted().map { object(context[$0]) }
        XCTAssertGreaterThan(parts.count, 1)
        XCTAssertTrue(parts.allSatisfy { ($0["kind"] as? String) == "application" && string($0["value"]).count <= 2500 })
        XCTAssertEqual(parts.map { string($0["value"]) }.joined(), Coordinator.instructions(for: manager))
    }
    @MainActor func testArchivedReuseUpdatesTitleWithOwnershipAndRevisionGuards() throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        c.state.sessions[1].archived = true
        for (owner, revision, title) in [(manager.id, 1, "New"), ("wrong", 0, "New"), (manager.id, 0, " ")] {
            XCTAssertThrowsError(try c.reuseWorker(worker.id, goalID: worker.goalID!, managerID: owner, expectedRevision: revision, title: title))
            XCTAssertEqual(c.state.sessions[1].title, worker.title); XCTAssertTrue(c.state.sessions[1].archived)
        }
        let reused = try c.reuseWorker(worker.id, goalID: worker.goalID!, managerID: manager.id, expectedRevision: 0, title: "Reused task")
        XCTAssertFalse(reused.archived); XCTAssertEqual(reused.title, "Reused task"); XCTAssertEqual(reused.revision, 1)
        XCTAssertEqual(reused.threadID, worker.threadID); XCTAssertEqual(reused.workspace, worker.workspace); XCTAssertTrue(reused.readOnly)
    }
}
