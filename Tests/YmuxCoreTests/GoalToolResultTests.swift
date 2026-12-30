import XCTest
@testable import YmuxCore

/// #180: a long goal's lead filled its context with goal records it already had.
final class GoalToolResultTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, Session, Goal) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-results-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/alpha")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        // A Claude lead: its results are never abbreviated, so they show what every call costs.
        var owner = Session(projectID: project.path, title: "Owner", workspace: project.path, manager: true)
        owner.threadID = "owner-thread"; owner.activity = "Idle"; owner.coordinatorGeneration = 1
        owner.modelChoice = ModelChoice(provider: .claude, model: "haiku", effort: "")
        var goal = Goal(managerID: owner.id, title: "Long goal"); goal.detail = String(repeating: "Background. ", count: 400)
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.coordinatorGeneration = 1; goal.workState = "agent"
        goal.artifacts = (0..<20).map { GoalArtifact(title: "PR \($0)", url: "https://example.com/pr/\($0)", detail: "PR \($0): " + String(repeating: "what changed and why. ", count: 60)) }
        goal.workerEvidence = (0..<40).map { GoalEvidence(sessionID: $0 % 4 == 0 ? "worker-a" : "worker-b", title: "Worker", turnID: "t\($0)", outcome: "completed", text: "FINDING \($0) " + String(repeating: "detail ", count: 1000)) }
        owner.coordinatorGoalID = goal.id
        c.state.sessions = [owner]; c.state.goals = [goal]
        try c.ensureGoalLedger(goal.id)
        return (c, root, owner, goal)
    }
    @MainActor private func call(_ c: Coordinator, _ owner: Session, _ tool: String, _ args: Object) async throws -> Object {
        let response = await c.executeTool(id: tool, params: ["threadId": owner.threadID, "callId": tool + UUID().uuidString, "tool": tool, "arguments": args])
        let text = string(((response["contentItems"] as? [Object]) ?? []).first?["text"])
        XCTAssertEqual(response["success"] as? Bool, true, "\(tool): \(text)")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object, text)
    }

    @MainActor func testUpdateReturnsTheSavedStateNotTheWholeGoal() async throws {
        let (c, root, owner, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let read = try await call(c, owner, "ymux_read_goal", ["goal_id": goal.id])
        let update = try await call(c, owner, "ymux_update_goal", ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "ledger_message": "Short post.", "work_state": "human", "human_actions": ["Review PR 3"]])
        XCTAssertLessThan(jsonText(update).count, 3_000, jsonText(update))
        XCTAssertGreaterThan(jsonText(read).count, 20_000, "The fixture is a long goal")
        XCTAssertEqual(update["revision"] as? Int, c.state.goals![0].revision)
        XCTAssertEqual(update["work_state"] as? String, "human")
        XCTAssertEqual(update["human_actions"] as? [String], ["Review PR 3"])
        XCTAssertNil(update["external_checks"]); XCTAssertEqual(update["owner_replacement_pending"] as? Bool, false)
        for field in ["detail", "worker_evidence", "artifacts", "workers", "coordinator_result"] { XCTAssertNil(update[field], field) }

        // Only the changed artifact comes back, with the new count (#315), not the whole list.
        let added = try await call(c, owner, "ymux_update_goal", ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "add_artifacts": [["title": "Doc", "url": "https://example.com/doc"]]])
        XCTAssertNil(added["artifacts"])
        XCTAssertEqual((added["changed_artifacts"] as? [Object])?.map { string($0["url"]) }, ["https://example.com/doc"])
        XCTAssertEqual(added["artifact_count"] as? Int, 21)
        XCTAssertLessThan(jsonText(added).count, 3_000, jsonText(added))
    }

    @MainActor func testFailedUpdateStillAcknowledgesReadIDsAndReportsConflict() async throws {
        let (c, root, owner, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.sendGoalMessage(goal.id, text: "New feedback")
        let inbox = try await call(c, owner, "ymux_read_inbox", [:])
        let message = try XCTUnwrap((inbox["messages"] as? [Object])?.first)
        XCTAssertEqual(message["origin"] as? String, "user")
        XCTAssertNil(inbox["goals_note"]); XCTAssertNil(inbox["note"])
        let revision = try XCTUnwrap((inbox["goals"] as? [Object])?.first?["revision"] as? Int)
        let args: Object = ["goal_id": goal.id, "expected_revision": revision - 1, "acknowledge_ids": [string(message["id"])]]
        let response = await c.executeTool(id: "conflict", params: ["threadId": owner.threadID, "callId": "conflict", "tool": "ymux_update_goal", "arguments": args])
        XCTAssertEqual(response["success"] as? Bool, false)
        XCTAssertTrue(string((response["contentItems"] as? [Object])?.first?["text"]).contains("current revision (\(revision))"))
        XCTAssertTrue(c.state.supervisorUpdates?.isEmpty ?? true)
        XCTAssertEqual(c.state.goals?[0].revision, revision)
    }

    @MainActor func testUpdateAcknowledgesMessagesTheLeadAlreadyRead() async throws {
        let (c, root, owner, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.sendGoalMessage(goal.id, text: "Please also cover the edge case")
        let waited = try await call(c, owner, "ymux_wait_for_updates", ["timeout_seconds": 1])
        let ids = (waited["messages"] as? [Object] ?? []).map { string($0["id"]) }
        XCTAssertEqual(ids.count, 1)
        let revision = c.state.goals![0].revision
        let refused = await c.executeTool(id: "u1", params: ["threadId": owner.threadID, "callId": "u1", "tool": "ymux_update_goal", "arguments": ["goal_id": goal.id, "expected_revision": revision, "ledger_message": "Will do."]])
        XCTAssertEqual(refused["success"] as? Bool, false, "Unread feedback still blocks an update")
        _ = try await call(c, owner, "ymux_update_goal", ["goal_id": goal.id, "expected_revision": revision, "ledger_message": "Will do.", "acknowledge_ids": ids])
        XCTAssertTrue(c.state.supervisorUpdates?.isEmpty ?? true)
        XCTAssertEqual(c.goalLedger(goal.id).last?.body, "Will do.")
    }

    @MainActor func testReadShortensLongArtifactDescriptionsWithoutLosingThem() async throws {
        let (c, root, owner, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let saved = try XCTUnwrap(c.state.goals![0].artifacts?.first?.detail)
        let read = try await call(c, owner, "ymux_read_goal", ["goal_id": goal.id])
        let first = try XCTUnwrap((read["artifacts"] as? [Object])?.first)
        XCTAssertNil(first["description"])
        XCTAssertEqual(first["description_characters"] as? Int, saved.count)
        XCTAssertLessThanOrEqual(string(first["description_preview"]).count, 201)
        // Sending the listed entries back, as a whole-list rewrite does, keeps every description.
        _ = try await call(c, owner, "ymux_update_goal", ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "artifacts": Array((read["artifacts"] as? [Object] ?? []).reversed())])
        XCTAssertEqual(c.state.goals![0].artifacts?.last?.detail, saved)
        let full = try await call(c, owner, "ymux_read_goal", ["goal_id": goal.id, "full_artifact_descriptions": true])
        XCTAssertEqual((full["artifacts"] as? [Object])?.last?["description"] as? String, saved)
    }

    @MainActor func testEvidenceCanBeReadForOneSession() async throws {
        let (c, root, owner, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let evidence = object(try await call(c, owner, "ymux_read_goal", ["goal_id": goal.id, "evidence_session_id": "worker-a"])["worker_evidence"])
        let entries = evidence["entries"] as? [Object] ?? []
        XCTAssertEqual(evidence["total"] as? Int, 10)
        XCTAssertEqual(Set(entries.map { string($0["session_id"]) }), ["worker-a"])
        XCTAssertTrue(string(entries.first?["text"]).hasPrefix("FINDING 36"), "Newest first")
        let older = object(try await call(c, owner, "ymux_read_goal", ["goal_id": goal.id, "evidence_session_id": "worker-a", "evidence_before_id": string(evidence["next_before_id"])])["worker_evidence"])
        XCTAssertTrue(string((older["entries"] as? [Object])?.first?["text"]).hasPrefix("FINDING 24"), "Paging stays within the session")
    }

    @MainActor func testUpdateReportsOnlySavedChangesAndWarnings() async throws {
        let (c, root, owner, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        func update(_ fields: Object) async throws -> Object {
            var args = fields
            args["goal_id"] = goal.id
            args["expected_revision"] = c.state.goals![0].revision
            return try await call(c, owner, "ymux_update_goal", args)
        }
        let future = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let check: Object = ["condition": " New issues ", "check_method": " Read ", "next_check_at": future,
                             "issue_watch": ["repo": "o/r", "authors": ["me"], "labels": ["bug"], "comments": false] as Object]
        let changed = try await update(["external_checks": [check]])
        let saved = try XCTUnwrap((changed["external_checks"] as? [Object])?.first)
        XCTAssertEqual(saved["id"] as? String, c.state.goals![0].checks.first?.id)
        XCTAssertEqual(saved["next_check_at"] as? String, future)
        XCTAssertEqual(saved["condition"] as? String, "New issues")
        XCTAssertNil(saved["issue_watch"])
        let trigger = object(saved["trigger"]), args = object(trigger["args"])
        XCTAssertEqual(trigger["name"] as? String, "github.issues")
        XCTAssertEqual(args["authors"] as? [String], ["me"])
        XCTAssertEqual(args["labels"] as? [String], ["bug"])
        XCTAssertEqual(args["comments"] as? Bool, false)
        let actions = try await update(["human_actions": [" Pick ", "Pick"], "action_choices": [
            ["action": 0, "options": ["Yes", "No"]], ["action": 4, "options": ["Invalid"]]
        ] as [Object]])
        XCTAssertEqual(actions["human_actions"] as? [String], ["Pick"])
        XCTAssertEqual((actions["action_choices"] as? [Object])?.count, 1)
        XCTAssertEqual((actions["action_choices_dropped"] as? [String])?.count, 1)
        XCTAssertNil(actions["external_checks"])
        let routine = try await update(["work_state": "agent"])
        XCTAssertEqual(Set(routine.keys), ["revision", "status", "work_state", "owner_replacement_pending"])
        XCTAssertEqual(routine["revision"] as? Int, c.state.goals![0].revision)
        let choices = try await update(["action_choices": [Object]()])
        XCTAssertEqual(choices["human_actions"] as? [String], ["Pick"])
        XCTAssertEqual((choices["action_choices"] as? [Object])?.count, 0)
        let incomplete = try await update(["external_checks": [["condition": "Where?"]]])
        XCTAssertEqual((incomplete["external_checks"] as? [Object])?.count, 0)
        XCTAssertEqual(incomplete["human_actions"] as? [String], ["Pick", "Clarify how and when to check: Where?"])
        let clear = try await update(["human_actions": [String](), "external_checks": [Object]()])
        XCTAssertEqual(clear["human_actions"] as? [String], [])
        XCTAssertEqual((clear["action_choices"] as? [Object])?.count, 0)
        XCTAssertEqual((clear["external_checks"] as? [Object])?.count, 0)
        let prefs = try await update(["fresh_lead": true, "fresh_lead_threshold": 150000])
        XCTAssertEqual(prefs["fresh_lead"] as? Bool, true)
        XCTAssertEqual(prefs["fresh_lead_threshold"] as? Int, 150000)
        XCTAssertNil(prefs["artifact_count"])
    }

    @MainActor func testPreviewIndexesFortyReportsAndKeepsFailureTail() async throws {
        let (c, root, owner, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        c.state.goals?[0].workerEvidence?[0].outcome = "failed"
        c.state.goals?[0].workerEvidence?[0].text += "FAILURE TAIL"
        let read = try await call(c, owner, "ymux_read_goal", ["goal_id": goal.id])
        let entries = try XCTUnwrap(object(read["worker_evidence"])["entries"] as? [Object])
        XCTAssertEqual(entries.compactMap { $0["id"] as? String }, goal.workerEvidence?.reversed().map(\.id))
        XCTAssertEqual(entries.count, 40)
        for (index, row) in entries.enumerated() {
            XCTAssertEqual(string(row["text"]).count, index < 3 ? 801 : 101)
            XCTAssertEqual(row["truncated"] as? Bool, true)
            XCTAssertNil(row["full_text"])
            XCTAssertNotNil(row["session_id"]); XCTAssertNotNil(row["session"])
        }
        XCTAssertEqual(entries.last?["outcome"] as? String, "failed")
        XCTAssertTrue(string(entries.last?["text"]).hasSuffix("FAILURE TAIL"))
        for index in [0, 1, 2] {
            let entry = try XCTUnwrap(goal.workerEvidence?[index])
            let single = try await call(c, owner, "ymux_read_goal", ["goal_id": goal.id, "evidence_id": entry.id])
            XCTAssertTrue(string((object(single["worker_evidence"])["entries"] as? [Object])?.first?["text"]).hasPrefix("FINDING \(index) "))
        }
    }

    @MainActor func testOnlyVisibleMatchingEventsReplaceTheReason() throws {
        let (c, root, _, original) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var g = original
        g.reviewReason = "pending"
        func info() -> Object { c.readGoalInfo(g, args: [:]) }
        XCTAssertEqual(info()["review_reason"] as? String, "pending")
        g.reviewEvents = [GoalReviewEvent(reason: "pending", generation: 1, observedRevision: 0)]
        XCTAssertNil(info()["review_reason"])
        g.reviewReason = "different"
        XCTAssertEqual(info()["review_reason"] as? String, "different")
        g.reviewReason = "pending"; g.reviewEvents?[0].delivery = "consumed"
        XCTAssertEqual(info()["review_reason"] as? String, "pending")
        g.reviewState = "pending"; g.ownerSetupError = "setup failed"; g.status = "snoozed"
        let result = c.goalUpdateInfo(g, previous: g, args: ["goal_id": g.id])
        XCTAssertEqual(result["effective_active"] as? Bool, false)
        XCTAssertEqual(result["review_state"] as? String, "pending")
        XCTAssertEqual(result["owner_setup_error"] as? String, "setup failed")
        XCTAssertEqual(result["attention"] as? String, "setup failed")
    }
}
