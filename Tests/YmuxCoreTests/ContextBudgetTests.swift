import XCTest
@testable import YmuxCore

final class ContextBudgetTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var root = Session(projectID: "meta", title: "Top", workspace: dir.path, manager: true)
        root.threadID = "manager-thread"
        var worker = Session(projectID: "other", title: "Worker", workspace: dir.path)
        worker.parentID = root.id; worker.threadID = "worker-thread"
        c.state.sessions = [root, worker]
        return (c, dir, root.id, worker.id)
    }
    @MainActor private func call(_ c: Coordinator, _ tool: String, _ args: Object, thread: String = "manager-thread") async throws -> Object {
        let response = await c.executeTool(id: 1, params: ["threadId": thread, "callId": UUID().uuidString, "tool": tool, "arguments": args])
        let text = string(((response["contentItems"] as? [Object]) ?? []).first?["text"])
        XCTAssertEqual(response["success"] as? Bool, true, text)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
    }
    @MainActor private func complete(_ c: Coordinator, _ thread: String, _ turn: String, _ text: String) {
        c.client.onNotification?("turn/completed", ["threadId": thread, "turn": ["id": turn, "status": "completed", "items": [["type": "agentMessage", "text": text]]]])
    }

    @MainActor func testWorkerEvidenceOutlivesAcknowledgementAndPagesNewestFirst() async throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Investigate"])
        try c.assignGoal(worker, goalID: goal.id, managerID: manager, expectedRevision: 0)
        for n in 1...7 { complete(c, "worker-thread", "t\(n)", "FINDING \(n)") }
        complete(c, "worker-thread", "t7", "FINDING 7")
        complete(c, "manager-thread", "m1", "The owner's own answer")
        complete(c, "worker-thread", "long", "HEAD " + String(repeating: "x", count: 5000) + " TAIL")
        _ = try await call(c, "ymux_read_inbox", ["acknowledge_ids": c.state.supervisorUpdates!.map(\.id)])
        XCTAssertEqual(c.state.supervisorUpdates?.count, 0)

        let first = object(try await call(c, "ymux_read_goal", ["goal_id": goal.id])["worker_evidence"])
        let entries = first["entries"] as? [Object] ?? []
        XCTAssertEqual(first["total"] as? Int, 8, "One entry per reported turn; the owner's turns are not worker evidence")
        XCTAssertEqual(entries.count, 8, "The default view indexes every retained result")
        XCTAssertEqual(entries[3]["text"] as? String, "FINDING 5", "Short older results fit their preview")
        XCTAssertTrue(string(entries[0]["text"]).hasPrefix("HEAD ") && string(entries[0]["text"]).hasSuffix(" TAIL"))
        XCTAssertEqual(entries[0]["truncated"] as? Bool, true)
        XCTAssertEqual(entries[1]["text"] as? String, "FINDING 7")
        XCTAssertEqual(entries[1]["session_id"] as? String, worker)
        let older = object(try await call(c, "ymux_read_goal", ["goal_id": goal.id, "evidence_before_id": string(first["next_before_id"])])["worker_evidence"])
        XCTAssertEqual((older["entries"] as? [Object])?.compactMap { $0["text"] as? String }, ["FINDING 5", "FINDING 4", "FINDING 3", "FINDING 2", "FINDING 1"])
        XCTAssertTrue(older["next_before_id"] is NSNull)

        for n in 1...50 { complete(c, "worker-thread", "bulk\(n)", "BULK \(n)") }
        XCTAssertEqual(c.state.goals?.first?.workerEvidence?.count, Coordinator.goalEvidenceLimit)
        XCTAssertEqual(c.state.goals?.first?.workerEvidence?.last?.text, "BULK 50")
    }

    @MainActor func testRepeatedReadsOmitContentTheThreadHoldsUntilCompaction() async throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let detail = "The codename is heron-41. " + String(repeating: "Background. ", count: 40)
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Investigate", "detail": detail, "ledger_message": "Plan: " + String(repeating: "step ", count: 60)])
        try c.assignGoal(worker, goalID: goal.id, managerID: manager, expectedRevision: 0)
        complete(c, "worker-thread", "t1", "FINDING " + String(repeating: "evidence ", count: 40))

        let first = try await call(c, "ymux_read_goal", ["goal_id": goal.id])
        XCTAssertEqual(first["detail"] as? String, detail)
        XCTAssertNil(first["unchanged_fields"])
        let second = try await call(c, "ymux_read_goal", ["goal_id": goal.id])
        XCTAssertNil(second["detail"])
        XCTAssertTrue((second["unchanged_fields"] as? [String])?.contains("detail") == true)
        XCTAssertNil(second["ledger_path"], "Small unchanged fields are omitted too")
        XCTAssertNotNil(second["revision"]); XCTAssertNotNil(second["work_state"])
        let evidence = object(second["worker_evidence"])
        XCTAssertEqual((evidence["unchanged_ids"] as? [String])?.count, 1); XCTAssertEqual((evidence["entries"] as? [Object])?.count, 0)
        XCTAssertNotNil(second["repeated_content"])
        let update = try await call(c, "ymux_update_goal", ["goal_id": goal.id, "expected_revision": c.state.goals!.first!.revision, "work_state": "agent"])
        XCTAssertNil(update["detail"], "An update's reply is abbreviated like a read")
        let page = try await call(c, "ymux_read_goal", ["goal_id": goal.id, "after_worker_id": "0"])
        XCTAssertNil(page["detail"]); XCTAssertNotNil(page["workers"], "Another page of workers is a separate read")

        _ = try await call(c, "ymux_read_goal_ledger", ["goal_id": goal.id])
        let ledger = try await call(c, "ymux_read_goal_ledger", ["goal_id": goal.id])
        XCTAssertFalse((ledger["unchanged_ids"] as? [String] ?? []).isEmpty)
        XCTAssertFalse((ledger["entries"] as? [Object] ?? []).contains { string($0["markdown"]).hasPrefix("Plan:") })

        _ = try await call(c, "ymux_read_inbox", [:])
        let inbox = try await call(c, "ymux_read_inbox", [:])
        XCTAssertEqual((inbox["unchanged_ids"] as? [String])?.count, 1); XCTAssertEqual((inbox["messages"] as? [Object])?.count, 0)
        let third = try await call(c, "ymux_read_inbox", [:])
        XCTAssertNil(third["note"], "The fixed note is sent once")

        // Changed content is sent again.
        _ = try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": c.state.goals!.first!.revision, "detail": detail + " Updated."])
        let changed = try await call(c, "ymux_read_goal", ["goal_id": goal.id])
        XCTAssertEqual(changed["detail"] as? String, detail + " Updated.")

        // Compaction drops tool output, so everything is sent again.
        c.client.onNotification?("item/started", ["threadId": "manager-thread", "turnId": "x", "item": ["type": "contextCompaction", "id": "c"]])
        let after = try await call(c, "ymux_read_goal", ["goal_id": goal.id])
        XCTAssertEqual(after["detail"] as? String, detail + " Updated.")
        XCTAssertNotNil((object(after["worker_evidence"])["entries"] as? [Object])?.first?["text"])
        let mail = try await call(c, "ymux_read_inbox", [:])
        XCTAssertNotNil((mail["messages"] as? [Object])?.first?["text"])
    }

    @MainActor func testTurnParametersOmitPolicyAndDeveloperInstructionsSurviveCompaction() throws {
        let (c, dir, _, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        func policyKeys() -> Int {
            let session = c.state.sessions.first { $0.id == worker }!
            return object(c.turnParameters(["threadId": session.threadID], session: session)["additionalContext"]).keys.filter { $0.hasPrefix("ymux.session-policy") }.count
        }
        XCTAssertEqual(policyKeys(), 0, "Codex never injects ymux.session-policy into per-turn additionalContext")
        XCTAssertFalse(c.threadHoldsPolicy(c.state.sessions[1]), "An untracked thread needs developerInstructions refresh")
        c.notePolicy(c.state.sessions[1], threadID: "worker-thread")
        XCTAssertTrue(c.threadHoldsPolicy(c.state.sessions[1]), "A thread started with current developer instructions holds it")
        c.client.onNotification?("thread/compacted", ["threadId": "worker-thread", "turnId": "x"])
        XCTAssertTrue(c.threadHoldsPolicy(c.state.sessions[1]), "Developer instructions survive compaction")
        c.state.sessions[1].parentID = "another-manager"
        XCTAssertFalse(c.threadHoldsPolicy(c.state.sessions[1]), "Changed policy triggers idle developerInstructions refresh")
        c.notePolicy(c.state.sessions[1], threadID: "worker-thread")
        XCTAssertTrue(c.threadHoldsPolicy(c.state.sessions[1]))
        c.client.onNotification?("thread/compacted", ["threadId": "worker-thread", "turnId": "y"])
        XCTAssertTrue(c.threadHoldsPolicy(c.state.sessions[1]), "Developer instructions survive subsequent compaction too")
        c.state.sessions[1].modelChoice = ModelChoice(provider: .claude, model: "sonnet", effort: "")
        c.notePolicy(c.state.sessions[1], threadID: "worker-thread")
        XCTAssertFalse(c.threadHoldsPolicy(c.state.sessions[1]), "Only Codex threads are tracked here")
    }

    @MainActor func testSessionListingSummarizesInternalMarkupButInspectKeepsOriginal() async throws {
        let (c, dir, _, worker) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let intent = """
        <agent-message from="Reviewer">
        [Subagent hand-back] Checked the fixture.
        </agent-message>
        <task-notification><task-id>private-id</task-id><summary>Tests pass.</summary></task-notification>
        <ymux-application-context>Full context is unnecessary here.</ymux-application-context>
        <review_comment>Looks good.</review_comment>
        """
        c.state.sessions[1].intent = intent
        c.state.sessions[1].latestOutput = "<agent-message from=\"Reviewer\">Quoted in an answer.</agent-message>"
        c.state.sessions[1].lastOutcome = "failed: <task-notification><summary>Build failed.</summary></task-notification>"
        let listed = try await call(c, "ymux_list_sessions", [:])
        let sessions = try XCTUnwrap(listed["sessions"] as? [Object])
        let preview = try XCTUnwrap(sessions.first { string($0["id"]) == worker })
        XCTAssertEqual(string(preview["intent"]), "message from Reviewer: [Subagent hand-back] Checked the fixture. task notification: Tests pass. application context review comment: Looks good.")
        XCTAssertEqual(string(preview["lastOutcome"]), "failed: task notification: Build failed.")
        XCTAssertNil(preview["latestOutput"])
        let inspected = try await call(c, "ymux_inspect_session", ["session_id": worker])
        XCTAssertEqual(string(inspected["intent"]), intent)
        XCTAssertEqual(string(inspected["latestOutput"]), c.state.sessions[1].latestOutput)
    }

    /// #126: a long-lived workspace's listing stays small; archived history is opt-in.
    @MainActor func testSessionListingIsCompactAndOmitsArchivedByDefault() async throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let long = String(repeating: "x", count: 20_000)
        c.state.sessions[1].intent = long; c.state.sessions[1].latestOutput = long
        for n in 0..<50 {
            var old = Session(projectID: "other", title: "Old \(n)", workspace: dir.path)
            old.parentID = manager; old.archived = true; old.intent = long; old.latestOutput = long
            c.state.sessions.append(old)
        }
        let listed = try await call(c, "ymux_list_sessions", [:])
        let sessions = try XCTUnwrap(listed["sessions"] as? [Object])
        XCTAssertEqual(Set(sessions.map { string($0["id"]) }), [manager, worker])
        XCTAssertEqual(listed["archived_not_listed"] as? Int, 50)
        XCTAssertLessThan(jsonText(listed).count, 3_000, "No output and a short intent per session")
        XCTAssertEqual(string(sessions.first { string($0["id"]) == worker }?["intent"]).count, 301)
        let all = try await call(c, "ymux_list_sessions", ["include_archived": true])
        XCTAssertEqual((all["sessions"] as? [Object])?.count, 2 + Coordinator.listedArchivedLimit, "Archived history is bounded too")
        XCTAssertEqual(all["archived_not_listed"] as? Int, 50 - Coordinator.listedArchivedLimit)
        let meta = try await call(c, "ymux_list_sessions", ["project_id": "meta"])
        XCTAssertEqual((meta["sessions"] as? [Object])?.count, 1)
        let inspected = try await call(c, "ymux_inspect_session", ["session_id": worker])
        XCTAssertEqual(string(inspected["intent"]).count, 20_000, "Inspect keeps the full record")
    }
}
