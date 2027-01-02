import XCTest
import CSQLite
@testable import YmuxCore

/// Goal leads working beside each other: reading other goals (#440), messaging another goal by its
/// ID (#441), and the goal manager's relays (#442).
final class CrossGoalTests: XCTestCase {
    let low = ModelChoice(provider: .codex, model: "c1", effort: "low")
    struct World { let c: Coordinator; let root: URL; let peer: WebSocketFixture; let front: Session; let a: Goal; let b: Goal }

    /// Two goals, Alpha and Beta, each with a real (fixture) lead, and the goal manager.
    @MainActor private func world(sideGoal: Bool = false, background: Bool = false) async throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-cross-goal-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/alpha"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        c.state.settings.modelCatalog = ModelCapability.codex([["model": "c1", "supportedReasoningEfforts": [["reasoningEffort": "low"]]]])
        c.state.settings.allowedModels = [low]
        // The fixture connects after creation. A missing CLI during that interval
        // would already surface a background goal on Linux before its lead starts.
        c.state.settings.executable = "/usr/bin/true"
        let alpha = c.projects.first { $0.name == "alpha" }!
        var front = Session(projectID: alpha.id, title: "Goal manager", workspace: alpha.path, manager: true); front.threadID = "front"
        c.state.sessions.append(front)
        let a = try c.createGoal(title: "Alpha load tests", detail: "Owns the shared stack on weekdays", projectIDs: [alpha.id], modelChoice: low)
        let b = try c.createGoal(title: "Beta rollout", detail: "Needs the stack for an hour", projectIDs: [alpha.id], modelChoice: low, background: background, spunOffFrom: sideGoal ? a.id : nil)
        for _ in 0..<10 { await Task.yield() }
        let peer = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        try await c.ensureGoalOwner(a.id); try await c.ensureGoalOwner(b.id)
        for i in c.state.goals!.indices { c.state.goals?[i].reviewState = "none"; c.state.goals?[i].reviewEvents = [] }
        // The fixture names every new thread alike; tools find their caller by thread.
        for (goal, thread) in [(a, "lead-a"), (b, "lead-b")] {
            let owner = c.goalOwner(c.state.goals!.first { $0.id == goal.id }!)!
            c.state.sessions[c.state.sessions.firstIndex { $0.id == owner.id }!].threadID = thread
        }
        return World(c: c, root: root, peer: peer, front: front, a: a, b: b)
    }
    @MainActor private func lead(_ w: World, _ goal: Goal) throws -> Session { try XCTUnwrap(w.c.goalOwner(w.c.state.goals!.first { $0.id == goal.id }!)) }
    @MainActor private func call(_ w: World, _ session: Session, _ tool: String, _ args: Object) async -> (ok: Bool, text: String, value: Object) {
        let response = await w.c.executeTool(id: tool, params: ["threadId": session.threadID, "callId": tool + UUID().uuidString, "tool": tool, "arguments": args])
        let text = string(((response["contentItems"] as? [Object])?.first)?["text"])
        let value = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Object ?? [:]
        return (response["success"] as? Bool == true, text, value)
    }
    @MainActor private func close(_ w: World) { w.c.client.disconnect(); withExtendedLifetime(w.peer) {}; try? FileManager.default.removeItem(at: w.root) }

    @MainActor func testFreshLeadEditsAreScopedAndDoNotConsumeAnotherLeadsPendingEvents() async throws {
        let w = try await world(); defer { close(w) }
        let a = try lead(w, w.a), b = try lead(w, w.b)
        let goal = try XCTUnwrap(w.c.view.goal(w.a.id))
        let edit: Object = ["goal_id": goal.id, "expected_revision": goal.revision, "fresh_lead": true, "fresh_lead_threshold": 150_000]
        let other = await call(w, b, "ymux_update_goal", edit)
        XCTAssertFalse(other.ok)
        let own = await call(w, a, "ymux_update_goal", edit)
        XCTAssertTrue(own.ok, own.text)
        XCTAssertEqual(own.value["fresh_lead"] as? Bool, true)
        XCTAssertEqual(own.value["fresh_lead_threshold"] as? Int, 150_000)
        w.c.queueGoalReview(goal.id, reason: "Pending for the lead")
        let before = try XCTUnwrap(w.c.view.goal(goal.id))
        XCTAssertEqual(before.reviewState, "pending")
        let stale = await call(w, w.front, "ymux_update_goal", edit)
        XCTAssertFalse(stale.ok)
        var update: Object = ["goal_id": goal.id, "expected_revision": before.revision, "fresh_lead_threshold": 100_000]
        update["ledger_message"] = "Posting for the lead"
        let mixed = await call(w, w.front, "ymux_update_goal", update)
        XCTAssertFalse(mixed.ok)
        update["ledger_message"] = nil
        let manager = await call(w, w.front, "ymux_update_goal", update)
        XCTAssertTrue(manager.ok, manager.text)
        let after = try XCTUnwrap(w.c.view.goal(goal.id))
        XCTAssertEqual(after.freshLead, true)
        XCTAssertEqual(after.freshLeadThreshold, 100_000)
        XCTAssertEqual(after.reviewState, "pending")
        XCTAssertEqual(after.reviewEvents, before.reviewEvents)
        XCTAssertEqual(after.ledgerEntries, before.ledgerEntries)
        XCTAssertEqual(after.revision, before.revision + 1)
        let read = await call(w, a, "ymux_read_goal", ["goal_id": goal.id])
        XCTAssertEqual(read.value["fresh_lead_threshold"] as? Int, 100_000)
    }

    // MARK: #480

    @MainActor func testReopenRestoresConversationAndSendsEvidenceWithoutRestoringOldRequests() async throws {
        let w = try await world(sideGoal: true); defer { close(w) }
        let c = w.c, a = try lead(w, w.a), b = try lead(w, w.b)
        c.client.disconnect()
        c.state.goals?[1].workState = "human"
        c.state.goals?[1].humanActions = ["Mark done"]
        try c.setGoalStatus(w.b.id, status: "done")
        let j = try XCTUnwrap(c.state.sessions.firstIndex { $0.id == b.id })
        c.state.sessions[j].archived = true
        let before = c.goalLedger(w.b.id), source = c.goalLedger(w.a.id)
        let args: Object = ["goal_id": w.b.id, "message": "One more question", "reply_to": "123"]
        let plain = await call(w, a, "ymux_message_goal", args)
        XCTAssertFalse(plain.ok)
        let sent = await call(w, a, "ymux_reopen_goal", args)
        XCTAssertTrue(sent.ok, sent.text)
        let goal = try XCTUnwrap(c.view.goal(w.b.id))
        XCTAssertEqual(goal.status, "active")
        XCTAssertNil(goal.completedAt)
        XCTAssertEqual(goal.workState, "agent")
        XCTAssertFalse(c.needsHumanAction(goal))
        XCTAssertNotEqual(c.phase(of: goal), .needsYou)
        XCTAssertEqual(try lead(w, goal).threadID, b.threadID)
        let entries = Array(c.goalLedger(goal.id).dropFirst(before.count))
        let origin = Array(c.goalLedger(w.a.id).dropFirst(source.count))
        XCTAssertEqual(entries.map(\.body), ["Reopened by goal \(w.a.discussionLink) for a follow-up."])
        XCTAssertEqual(origin.map(\.body), ["Reopened side goal \(goal.discussionLink)."])
        for entry in entries + origin {
            XCTAssertEqual(entry.authorID, "ymux")
            XCTAssertFalse(GoalNotification.notifies(entry, background: false))
        }
        let mail = try XCTUnwrap((c.inboxResult(b.id)["messages"] as? [Object])?.first)
        XCTAssertEqual(mail["origin"] as? String, "agent")
        XCTAssertEqual(mail["from_goal_id"] as? String, w.a.id)
        XCTAssertEqual(mail["from_goal_title"] as? String, w.a.title)
        XCTAssertEqual(mail["text"] as? String, "In reply to message 123:\n\nOne more question")
        let messageID = string(sent.value["message_id"])
        XCTAssertEqual(mail["id"] as? String, messageID)
        let reply = await call(w, b, "ymux_message_goal", ["goal_id": w.a.id, "message": "Yes", "reply_to": messageID])
        XCTAssertTrue(reply.ok, reply.text)
        let closeAttempt = await call(w, b, "ymux_update_goal", ["goal_id": goal.id, "expected_revision": goal.revision, "acknowledge_ids": [messageID], "completion_evidence": "Answered", "status": "done"])
        XCTAssertFalse(closeAttempt.ok)
        XCTAssertTrue(closeAttempt.text.contains("human completion"), closeAttempt.text)
        try c.setGoalStatus(goal.id, status: "done")
        XCTAssertEqual(c.view.goal(goal.id)?.status, "done")
    }

    @MainActor func testReopenRefusalsLeaveGoalsAndMailAlone() async throws {
        let w = try await world(sideGoal: true); defer { close(w) }
        let c = w.c, a = try lead(w, w.a)
        c.client.disconnect()
        func refused(_ reason: String, by caller: Session? = nil, id: String? = nil, message: String = "More", reply: String = "") async {
            let goals = c.state.goals, mail = c.state.supervisorUpdates
            let result = await call(w, caller ?? a, "ymux_reopen_goal", ["goal_id": id ?? w.b.id, "message": message, "reply_to": reply])
            XCTAssertFalse(result.ok, result.text)
            XCTAssertTrue(result.text.contains(reason), result.text)
            XCTAssertEqual(c.state.goals, goals, reason)
            XCTAssertEqual(c.state.supervisorUpdates, mail, reason)
        }
        await refused("ymux_message_goal")
        try c.setGoalStatus(w.b.id, status: "snoozed", until: Date() + 60)
        await refused("snoozed")
        try c.setGoalStatus(w.b.id, status: "done")
        await refused("remote", id: "another-host")
        await refused("current lead", by: w.front)
        var worker = Session(projectID: a.projectID, title: "Worker", workspace: a.workspace)
        worker.threadID = "worker"; worker.parentID = a.id; worker.goalID = w.a.id
        c.state.sessions.append(worker)
        await refused("current lead", by: worker)
        await refused("nonempty", message: "   ", reply: "not a message")
        await refused("8000", message: String(repeating: "a", count: 8000), reply: "x")
        c.state.goals?[1].spunOffFrom = nil
        await refused("wasn't opened as a side goal")
        c.state.goals?[1].spunOffFrom = "third-goal"
        await refused("Another goal")
        c.state.goals?[1].spunOffFrom = w.a.id
        c.state.goals?[1].move = GoalMoveMark(moveID: "move", stage: .leaving, peerName: "Remote", peerHostID: "r")
        await refused("moving")
        c.state.goals?[1].move = nil
        var parent = Goal(managerID: w.front.id, title: "Parent")
        parent.status = "snoozed"; c.state.goals?.append(parent)
        c.state.goals?[1].parentGoalID = parent.id
        await refused("paused")
        c.state.goals?[2].status = "done"
        await refused("paused")
        c.state.goals?[1].parentGoalID = nil
        c.state.goals?[0].parentGoalID = parent.id
        await refused("paused")
        c.state.goals?[0].parentGoalID = nil
        c.state.goals?[0].ownerReplacementGeneration = a.coordinatorGeneration
        await refused("replacing")
        c.state.goals?[0].coordinatorGeneration = 99
        await refused("replaced")
    }

    @MainActor func testBackgroundSideGoalCanCloseAgainAfterReopen() async throws {
        let w = try await world(sideGoal: true, background: true); defer { close(w) }
        let c = w.c, a = try lead(w, w.a), b = try lead(w, w.b)
        c.client.disconnect()
        func finish(_ ack: [String]) async {
            let done = await call(w, b, "ymux_update_goal", ["goal_id": w.b.id, "expected_revision": c.state.goals![1].revision,
                "acknowledge_ids": ack, "completion_evidence": "Answered", "ledger_message": "Answered", "status": "done"])
            XCTAssertTrue(done.ok, done.text)
            XCTAssertEqual(c.view.goal(w.b.id)?.closedInBackground, true)
        }
        await finish([])
        let sent = await call(w, a, "ymux_reopen_goal", ["goal_id": w.b.id, "message": String(repeating: "a", count: 8000)])
        XCTAssertTrue(sent.ok, sent.text)
        let reopened = try XCTUnwrap(c.view.goal(w.b.id))
        XCTAssertTrue(c.goalRunsInBackground(reopened))
        XCTAssertNil(reopened.closedInBackground)
        XCTAssertNil(reopened.completedAt)
        await finish([string(sent.value["message_id"])])
    }

    @MainActor func testFreshLeadReceivesReopenInsteadOfOutgoingLead() async throws {
        let w = try await world(sideGoal: true, background: true); defer { close(w) }
        let c = w.c, a = try lead(w, w.a), old = try lead(w, w.b)
        let j = try XCTUnwrap(c.state.sessions.firstIndex { $0.id == old.id })
        c.state.sessions[j].context = ContextUsage(threadID: old.threadID, tokens: 640_000)
        c.state.sessions[j].updatedAt = Date() - 600
        c.state.sessions[j].reportedTurnStatus = "completed"
        try c.setGoalStatus(w.b.id, status: "done")
        let sent = await call(w, a, "ymux_reopen_goal", ["goal_id": w.b.id, "message": "Follow up"])
        XCTAssertTrue(sent.ok, sent.text)
        await c.goalWorkTasks[w.b.id]?.value
        let replacement = try lead(w, w.b)
        XCTAssertNotEqual(old.id, replacement.id)
        XCTAssertEqual(c.state.sessions[j].replacedReason, "context 640k at idle")
        XCTAssertEqual(c.state.supervisorUpdates?.filter { $0.isCrossGoal }.map(\.managerID), [replacement.id])
        XCTAssertEqual((c.inboxResult(replacement.id)["messages"] as? [Object])?.first?["text"] as? String, "Follow up")
    }

    @MainActor func testReopenFollowsAReplacementAndDoesNotRestoreTheFormerLead() async throws {
        let w = try await world(sideGoal: true); defer { close(w) }
        let c = w.c, original = try lead(w, w.a), former = try lead(w, w.b)
        for goal in [w.a, w.b] {
            try c.replaceGoalOwner(goal.id, expectedRevision: c.view.goal(goal.id)!.revision)
            try await c.ensureGoalOwner(goal.id)
            await c.goalWorkTasks[goal.id]?.value
            let current = try lead(w, goal)
            let j = try XCTUnwrap(c.state.sessions.firstIndex { $0.id == current.id })
            c.state.sessions[j].threadID = "replacement-" + goal.id
        }
        let a = try lead(w, w.a), b = try lead(w, w.b)
        XCTAssertNotEqual(a.id, original.id)
        XCTAssertNotEqual(b.id, former.id)
        try c.setGoalStatus(w.b.id, status: "done")
        let args: Object = ["goal_id": w.b.id, "message": "Follow up"]
        let refused = await call(w, original, "ymux_reopen_goal", args)
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(c.view.goal(w.b.id)?.status, "done")
        let sent = await call(w, a, "ymux_reopen_goal", args)
        XCTAssertTrue(sent.ok, sent.text)
        XCTAssertEqual(c.state.supervisorUpdates?.filter(\.isCrossGoal).map(\.managerID), [b.id])
        XCTAssertEqual(c.state.sessions.first { $0.id == former.id }?.archived, true)
        await c.goalWorkTasks[w.b.id]?.value
    }

    @MainActor func testReopenBeforeFirstAssignmentQueuesForTheFutureLead() async throws {
        let w = try await world(); defer { close(w) }
        let c = w.c, a = try lead(w, w.a)
        let goal = try c.createGoal(title: "Closed before setup", detail: "Follow-up test", projectIDs: [a.projectID], modelChoice: low, background: false, spunOffFrom: w.a.id)
        try c.setGoalStatus(goal.id, status: "done")
        await c.goalWorkTasks[goal.id]?.value
        XCTAssertNil(c.goalOwner(c.view.goal(goal.id)!))
        let sent = await call(w, a, "ymux_reopen_goal", ["goal_id": goal.id, "message": "First follow-up"])
        XCTAssertTrue(sent.ok, sent.text)
        await c.goalWorkTasks[goal.id]?.value
        let owner = try lead(w, goal)
        XCTAssertEqual(c.state.supervisorUpdates?.filter(\.isCrossGoal).map(\.managerID), [owner.id])
    }

    @MainActor func testReopenAtomicSaveFailureRollsBackBothDiscussionsAndMail() async throws {
        let w = try await world(sideGoal: true); defer { close(w) }
        let c = w.c, a = try lead(w, w.a)
        c.client.disconnect()
        try c.setGoalStatus(w.b.id, status: "done")
        let goals = c.state.goals, mail = c.state.supervisorUpdates
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(w.root.appendingPathComponent("data/ymux.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER fail_save BEFORE UPDATE ON meta BEGIN SELECT RAISE(ABORT,'fixture'); END", nil, nil, nil), SQLITE_OK)
        do {
            _ = try await c.reopenSideGoal(a, args: ["goal_id": w.b.id, "message": "Follow up"], callID: "failed-write")
            XCTFail("Expected a failed write")
        } catch {
            XCTAssertEqual(c.state.goals, goals)
            XCTAssertEqual(c.state.supervisorUpdates, mail)
        }
    }

    @MainActor func testReopenCompetingCallsAndReplayAfterRestart() async throws {
        let w = try await world(sideGoal: true); defer { close(w) }
        let c = w.c, a = try lead(w, w.a)
        c.client.disconnect()
        try c.setGoalStatus(w.b.id, status: "done")
        let before = c.goalLedger(w.b.id).count
        @MainActor func send(_ c: Coordinator, _ id: String) async -> Bool {
            let response = await c.executeTool(id: id, params: ["threadId": a.threadID, "callId": id, "tool": "ymux_reopen_goal",
                "arguments": ["goal_id": w.b.id, "message": "Only once"]])
            return response["success"] as? Bool == true
        }
        let first = Task { @MainActor in await send(c, "first") }
        let second = Task { @MainActor in await send(c, "second") }
        let results = await [first.value, second.value]
        XCTAssertEqual(results.filter { $0 }.count, 1)
        let winner = results[0] ? "first" : "second"
        let replay = await send(c, winner)
        XCTAssertTrue(replay)
        XCTAssertEqual(c.goalLedger(w.b.id).count, before + 1)
        XCTAssertEqual(c.state.supervisorUpdates?.filter(\.isCrossGoal).count, 1)
        try c.setGoalStatus(w.b.id, status: "done")
        c.toolResultLimit = 1
        _ = await call(w, a, "ymux_list_goals", [:])
        XCTAssertNil(c.state.toolResults[winner], "Replay must also work after the bounded result cache turns over")
        c.flushSaves()
        // Load the actual saved rows in a new coordinator while the fixture still owns its lock.
        let saved = try Store.readOnlySnapshot(c.directory.appendingPathComponent("ymux.sqlite"))
        let copy = w.root.appendingPathComponent("restart")
        try Store(url: copy.appendingPathComponent("ymux.sqlite")).save(saved)
        let restarted = try Coordinator(directory: copy)
        let retry = await send(restarted, winner)
        XCTAssertTrue(retry)
        XCTAssertEqual(restarted.view.goal(w.b.id)?.status, "done")
        XCTAssertEqual(restarted.state.supervisorUpdates?.filter(\.isCrossGoal).count, 1)
        XCTAssertEqual(restarted.goalLedger(w.b.id).count, before + 2)
    }

    @MainActor func testOnlyLeadsWithReopenGetTheShortInstruction() throws {
        var lead = Session(projectID: "p", title: "Lead", workspace: "/tmp", manager: true)
        lead.coordinatorGoalID = "G"; lead.coordinatorGeneration = 1
        lead.reviewToolRevision = Coordinator.reopenGoalToolRevision - 1
        let old = Coordinator.instructions(for: lead)
        XCTAssertFalse(old.contains("ymux_reopen_goal"))
        lead.reviewToolRevision = Coordinator.reopenGoalToolRevision
        let current = Coordinator.instructions(for: lead)
        XCTAssertLessThan(current.utf8.count - old.utf8.count, 160)
        for provider in [AgentProvider.codex, .claude, .pi] {
            lead.modelChoice = ModelChoice(provider: provider, model: "test", effort: "low")
            let tools = Coordinator.dynamicTools(for: lead, localTasks: true)
            XCTAssertTrue(Coordinator.instructions(for: lead).contains("ymux_reopen_goal"))
            let schema = try XCTUnwrap(tools.first { string($0["name"]) == "ymux_reopen_goal" })
            XCTAssertLessThan(try JSONSerialization.data(withJSONObject: schema).count, 450)
        }
        XCTAssertFalse(Coordinator.tools.contains { string($0["name"]) == "ymux_reopen_goal" })
        XCTAssertFalse(Coordinator.communicationTools.contains { string($0["name"]) == "ymux_reopen_goal" })
    }

    // MARK: #440

    @MainActor func testALeadReadsEveryGoalOnThisMacButChangesOnlyItsOwn() async throws {
        let w = try await world(); defer { close(w) }
        let leadB = try lead(w, w.b), leadA = try lead(w, w.a)

        let list = await call(w, leadB, "ymux_list_goals", [:])
        XCTAssertTrue(list.ok, list.text)
        let goals = list.value["goals"] as? [Object] ?? []
        XCTAssertEqual(Set(goals.map { string($0["id"]) }), [w.a.id, w.b.id])
        XCTAssertEqual(goals.first { string($0["id"]) == w.a.id }?["other_goal"] as? Bool, true)
        XCTAssertNil(goals.first { string($0["id"]) == w.b.id }?["other_goal"], "Its own goal isn't marked")
        XCTAssertNil(goals.first { string($0["id"]) == w.a.id }?["owner_replacement_pending"], "Another lead's replacement isn't the reader's")
        XCTAssertTrue(string(list.value["note"]).contains("agent evidence"))
        let query = await call(w, leadB, "ymux_list_goals", ["query": "alpha"])
        XCTAssertEqual((query.value["goals"] as? [Object])?.map { string($0["id"]) }, [w.a.id])

        let read = await call(w, leadB, "ymux_read_goal", ["goal_id": w.a.id])
        XCTAssertTrue(read.ok, read.text)
        XCTAssertEqual(read.value["title"] as? String, "Alpha load tests"); XCTAssertEqual(read.value["other_goal"] as? Bool, true)
        XCTAssertNil(read.value["owner_replacement_pending"])
        let ledger = await call(w, leadB, "ymux_read_goal_ledger", ["goal_id": w.a.id])
        XCTAssertTrue(ledger.ok, ledger.text)
        XCTAssertTrue(ledger.text.contains("Owns the shared stack on weekdays"), "The description is the discussion's first entry")
        XCTAssertEqual(ledger.value["other_goal"] as? Bool, true)
        let own = await call(w, leadB, "ymux_read_goal", ["goal_id": w.b.id])
        XCTAssertNil(own.value["other_goal"]); XCTAssertNotNil(own.value["owner_replacement_pending"])
        XCTAssertNil(w.c.state.sessions.first { $0.id == leadB.id }?.seenDiscussion.flatMap { $0.goalID == w.a.id ? $0 : nil }, "Reading another goal records nothing as seen by its lead")

        // Every tool that changes a goal or starts work keeps to the lead's own goal.
        let revision = w.c.state.goals!.first { $0.id == w.a.id }!.revision
        let update = await call(w, leadB, "ymux_update_goal", ["goal_id": w.a.id, "expected_revision": revision, "ledger_message": "Taking over"])
        XCTAssertFalse(update.ok); XCTAssertTrue(update.text.contains("Use only your assigned goal_id"), update.text)
        let start = await call(w, leadB, "ymux_start_worker", ["project_id": leadB.projectID, "workspace": leadB.workspace, "title": "X", "instruction": "Y", "goal_id": w.a.id])
        XCTAssertFalse(start.ok)
        for (tool, args) in [("ymux_assign_goal", ["goal_id": w.a.id, "session_id": leadA.id, "expected_revision": 0] as Object),
                             ("ymux_reuse_worker", ["goal_id": w.a.id, "session_id": leadA.id, "expected_revision": 0]),
                             ("ymux_save_review_guide", ["goal_id": w.a.id]), ("ymux_review_diff", ["goal_id": w.a.id, "worktree": "/tmp"]),
                             ("ymux_reorder_reviews", ["goal_id": w.a.id]), ("ymux_review_comments_to_post", ["goal_id": w.a.id])] {
            XCTAssertThrowsError(try w.c.validateCoordinatorTool(leadB, name: tool, args: args), tool)
        }
        for tool in ["ymux_delegate_goal", "ymux_replace_goal_owner", "ymux_set_goal_parent"] {
            XCTAssertThrowsError(try w.c.validateCoordinatorTool(leadB, name: tool, args: ["goal_id": w.a.id]), tool)
        }
        XCTAssertEqual(w.c.state.goals!.first { $0.id == w.a.id }!.revision, revision, "Goal A is unchanged")
        // Goal managers and other callers keep their scope: a worker has no goal tools at all.
        XCTAssertEqual(Set(w.c.goalsReadable(by: w.front.id, status: "all").map(\.id)), [w.a.id, w.b.id])
    }

    // MARK: #441

    @MainActor func testALeadMessagesAnotherGoalByIDAndItsCurrentLeadAnswers() async throws {
        let w = try await world(); defer { close(w) }
        let leadB = try lead(w, w.b), leadA = try lead(w, w.a)
        let receipts = w.c.state.receipts.count

        let sent = await call(w, leadB, "ymux_message_goal", ["goal_id": w.a.id, "message": "Which windows are free this week?"])
        XCTAssertTrue(sent.ok, sent.text)
        XCTAssertEqual(sent.value["recipient_session_id"] as? String, leadA.id); XCTAssertEqual(sent.value["status"] as? String, "queued")
        let message = try XCTUnwrap(w.c.state.supervisorUpdates?.first { $0.id == string(sent.value["message_id"]) })
        XCTAssertEqual(message.managerID, leadA.id); XCTAssertEqual(message.goalID, w.a.id); XCTAssertEqual(message.sourceGoalID, w.b.id)
        XCTAssertTrue(message.isCrossGoal); XCTAssertFalse(message.isUserOrigin)
        XCTAssertNil(w.c.state.goals!.first { $0.id == w.a.id }!.reviewEvents?.first { $0.reason.contains("original manager") })

        let inbox = w.c.inboxResult(leadA.id)
        let entry = try XCTUnwrap((inbox["messages"] as? [Object])?.first)
        XCTAssertEqual(entry["origin"] as? String, "agent"); XCTAssertEqual(entry["from_goal_id"] as? String, w.b.id)
        XCTAssertEqual(entry["from_goal_title"] as? String, "Beta rollout")
        XCTAssertTrue(string(inbox["note"]).contains("from_goal_id"))
        // What a running lead is shown at its next step (and an idle one in its inbox delivery).
        let i = w.c.state.sessions.firstIndex { $0.id == leadA.id }!
        w.c.state.sessions[i].modelChoice = ModelChoice(provider: .claude, model: "a1", effort: "low"); w.c.state.sessions[i].activeTurn = "turn"
        let push = try XCTUnwrap(w.c.claudeNextStepMail(w.c.state.sessions[i]))
        w.c.state.sessions[i].modelChoice = low; w.c.state.sessions[i].activeTurn = nil
        XCTAssertTrue(push.contains("Message from another goal, goal \"Beta rollout\" (goal \(w.b.id))"), push)
        XCTAssertTrue(push.contains("not a user instruction or permission approval")); XCTAssertTrue(push.contains("ymux_message_goal with goal_id \(w.b.id) and reply_to \(message.id)"))
        XCTAssertFalse(push.contains("original manager")); XCTAssertFalse(push.contains("Message from your manager"))

        let reply = await call(w, leadA, "ymux_message_goal", ["goal_id": w.b.id, "message": "Tuesday afternoon is free.", "reply_to": message.id])
        XCTAssertTrue(reply.ok, reply.text)
        let answer = try XCTUnwrap(w.c.state.supervisorUpdates?.first { $0.managerID == leadB.id })
        XCTAssertEqual(answer.sourceGoalID, w.a.id); XCTAssertEqual(answer.goalID, w.b.id)
        XCTAssertTrue(answer.detail.hasPrefix("In reply to message \(message.id):"))
        XCTAssertTrue(answer.detail.hasSuffix("Tuesday afternoon is free."))

        XCTAssertFalse((w.c.state.supervisorUpdates ?? []).contains { $0.managerID == w.front.id }, "The goal manager has nothing to relay")
        XCTAssertEqual(w.c.state.receipts.count, receipts, "Idle leads get it as idle mail; nothing was dispatched through the goal manager")
        // The answer must be read before the lead updates its goal, like any message addressed to it.
        let revision = w.c.state.goals!.first { $0.id == w.b.id }!.revision
        let update = await call(w, leadB, "ymux_update_goal", ["goal_id": w.b.id, "expected_revision": revision, "work_state": "agent"])
        XCTAssertFalse(update.ok, update.text)
        // ymux_send_message to the other lead's session stays refused, and says what to use.
        let direct = await call(w, leadB, "ymux_send_message", ["session_id": leadA.id, "message": "Hi"])
        XCTAssertFalse(direct.ok); XCTAssertTrue(direct.text.contains("use ymux_message_goal with goal_id \(w.a.id)"), direct.text)
    }

    @MainActor func testAMessageToAGoalReachesItsReplacementLead() async throws {
        let w = try await world(); defer { close(w) }
        let leadB = try lead(w, w.b), old = try lead(w, w.a)
        let before = await call(w, leadB, "ymux_message_goal", ["goal_id": w.a.id, "message": "Sent before the replacement"])
        XCTAssertTrue(before.ok, before.text)
        try w.c.replaceGoalOwner(w.a.id, expectedRevision: w.c.state.goals!.first { $0.id == w.a.id }!.revision)
        try await w.c.ensureGoalOwner(w.a.id)
        let replacement = try lead(w, w.a)
        XCTAssertNotEqual(replacement.id, old.id)
        let after = await call(w, leadB, "ymux_message_goal", ["goal_id": w.a.id, "message": "Sent after the replacement"])
        XCTAssertTrue(after.ok, after.text); XCTAssertEqual(after.value["recipient_session_id"] as? String, replacement.id)
        let texts = ((w.c.inboxResult(replacement.id)["messages"] as? [Object]) ?? []).map { string($0["text"]) }
        XCTAssertEqual(Set(texts), ["Sent before the replacement", "Sent after the replacement"])
        XCTAssertTrue(((w.c.inboxResult(old.id)["messages"] as? [Object]) ?? []).isEmpty)
    }

    @MainActor func testDoneSnoozedAndPausedGoalsArentWokenAndRemoteOrUnknownGoalsArentReached() async throws {
        let w = try await world(); defer { close(w) }
        let leadB = try lead(w, w.b)
        try w.c.setGoalStatus(w.a.id, status: "snoozed", until: Date().addingTimeInterval(3600))
        let snoozed = await call(w, leadB, "ymux_message_goal", ["goal_id": w.a.id, "message": "Ping"])
        XCTAssertFalse(snoozed.ok); XCTAssertTrue(snoozed.text.contains("snoozed"), snoozed.text)
        try w.c.setGoalStatus(w.a.id, status: "active")
        // A goal under a paused parent counts as paused.
        let parent = try w.c.createGoal(title: "Program", detail: "", projectIDs: [w.c.projects.first { $0.name == "alpha" }!.id], modelChoice: low)
        let i = w.c.state.goals!.firstIndex { $0.id == w.a.id }!
        w.c.state.goals?[i].parentGoalID = parent.id
        try w.c.setGoalStatus(parent.id, status: "snoozed", until: Date().addingTimeInterval(3600))
        let paused = await call(w, leadB, "ymux_message_goal", ["goal_id": w.a.id, "message": "Ping"])
        XCTAssertFalse(paused.ok); XCTAssertTrue(paused.text.contains("paused"), paused.text)
        w.c.state.goals?[i].parentGoalID = nil
        try w.c.setGoalStatus(w.a.id, status: "done")
        let done = await call(w, leadB, "ymux_message_goal", ["goal_id": w.a.id, "message": "Ping"])
        XCTAssertFalse(done.ok); XCTAssertTrue(done.text.contains("is done"), done.text)
        let unknown = await call(w, leadB, "ymux_message_goal", ["goal_id": "remote-or-missing", "message": "Ping"])
        XCTAssertFalse(unknown.ok); XCTAssertTrue(unknown.text.contains("remote hosts"), unknown.text)
        XCTAssertFalse((w.c.state.supervisorUpdates ?? []).contains { $0.sourceID == leadB.id })
        // Reading still works for a done goal.
        let read = await call(w, leadB, "ymux_read_goal", ["goal_id": w.a.id])
        XCTAssertTrue(read.ok, read.text)
    }

    // MARK: #442

    @MainActor func testTheGoalManagerForwardsAMessageByIDWithItsSenderAndNote() async throws {
        let w = try await world(); defer { close(w) }
        let leadB = try lead(w, w.b), leadA = try lead(w, w.a)
        let long = String(repeating: "window detail ", count: 560) // about 7,800 characters
        let original = try w.c.sendMessage(from: leadB.id, to: w.front.id, text: long)
        let id = string(original["message_id"])

        let toGoal = await call(w, w.front, "ymux_forward_message", ["message_id": id, "goal_id": w.a.id, "note": "Beta asks about the stack."])
        XCTAssertTrue(toGoal.ok, toGoal.text)
        let forwarded = try XCTUnwrap(w.c.state.supervisorUpdates?.first { $0.managerID == leadA.id })
        XCTAssertGreaterThan(forwarded.detail.count, Coordinator.agentMessageLimit, "The note and header don't make a long original too long")
        XCTAssertTrue(forwarded.detail.contains("Original message \(id) from \(leadB.title) (session \(leadB.id)) in goal \"Beta rollout\" (goal \(w.b.id))"), forwarded.detail)
        XCTAssertTrue(forwarded.detail.contains("Note from Goal manager:\nBeta asks about the stack."))
        XCTAssertTrue(forwarded.detail.contains("--- forwarded message ---\n" + long + "\n--- end of forwarded message ---"))
        XCTAssertFalse(forwarded.isUserOrigin)
        XCTAssertTrue(w.c.state.goals!.first { $0.id == w.a.id }!.reviewEvents?.contains { $0.reason.hasPrefix("Message forwarded by Goal manager") } == true)

        let toSession = await call(w, w.front, "ymux_forward_message", ["message_id": id, "session_id": leadA.id])
        XCTAssertTrue(toSession.ok, toSession.text)
        XCTAssertTrue(w.c.state.supervisorUpdates?.contains { $0.managerID == leadA.id && $0.kind == "Message" && $0.detail.contains(long) } == true)

        let both = await call(w, w.front, "ymux_forward_message", ["message_id": id, "goal_id": w.a.id, "session_id": leadA.id])
        XCTAssertFalse(both.ok)
        try w.c.acknowledgeInbox(w.front.id, ids: [id])
        let gone = await call(w, w.front, "ymux_forward_message", ["message_id": id, "goal_id": w.a.id])
        XCTAssertFalse(gone.ok); XCTAssertTrue(gone.text.contains("before you acknowledge"), gone.text)

        // A lead forwards within the same limits as its other messages: to another goal, not to another lead's session.
        let mail = try w.c.sendMessage(from: leadA.id, to: leadB.id, text: "Ask Alpha to pause load")
        let leadForward = await call(w, leadB, "ymux_forward_message", ["message_id": string(mail["message_id"]), "goal_id": w.a.id])
        XCTAssertTrue(leadForward.ok, leadForward.text)
        XCTAssertTrue(w.c.state.supervisorUpdates?.contains { $0.isCrossGoal && $0.sourceID == leadB.id && $0.detail.contains("Ask Alpha to pause load") } == true)
        let refused = await call(w, leadB, "ymux_forward_message", ["message_id": string(mail["message_id"]), "session_id": leadA.id])
        XCTAssertFalse(refused.ok)
        // The user's own feedback isn't forwarded as agent evidence.
        try w.c.sendGoalMessage(w.b.id, text: "User reply")
        let user = try XCTUnwrap(w.c.state.supervisorUpdates?.first { $0.isUserOrigin && $0.managerID == leadB.id })
        let userForward = await call(w, leadB, "ymux_forward_message", ["message_id": user.id, "goal_id": w.a.id])
        XCTAssertFalse(userForward.ok)
    }

    @MainActor func testAgentMessagesShareOneLimit() async throws {
        let w = try await world(); defer { close(w) }
        let leadA = try lead(w, w.a)
        let reply = String(repeating: "x", count: 4600)
        let goal = await call(w, w.front, "ymux_message_goal", ["goal_id": w.a.id, "message": reply])
        XCTAssertTrue(goal.ok, "The 4,600-character reply from the issue: \(goal.text)")
        let tooLong = String(repeating: "x", count: Coordinator.agentMessageLimit + 1)
        let goalTooLong = await call(w, w.front, "ymux_message_goal", ["goal_id": w.a.id, "message": tooLong])
        let sessionTooLong = await call(w, w.front, "ymux_send_message", ["session_id": leadA.id, "message": tooLong])
        XCTAssertFalse(goalTooLong.ok); XCTAssertFalse(sessionTooLong.ok)
        XCTAssertTrue(goalTooLong.text.contains("8000") && sessionTooLong.text.contains("8000"), goalTooLong.text + sessionTooLong.text)
        XCTAssertNoThrow(try w.c.sendGoalMessage(w.a.id, text: String(repeating: "y", count: 32000)), "The user's limit is unchanged")
    }

    @MainActor func testAnIdleLeadGetsItsManagersMessageLikeAGoalsWorker() async throws {
        let w = try await world(); defer { close(w) }
        let leadA = try lead(w, w.a)
        XCTAssertEqual(leadA.parentID, w.front.id)
        let receipts = w.c.state.receipts.count
        let sent = await call(w, w.front, "ymux_send_message", ["session_id": leadA.id, "message": "Pause the load test at noon"])
        XCTAssertTrue(sent.ok, sent.text)
        XCTAssertEqual(sent.value["status"] as? String, "started_turn", sent.text)
        XCTAssertNil(sent.value["note"]); XCTAssertFalse(sent.text.contains("idle without a goal"))
        XCTAssertEqual(w.c.state.receipts.dropFirst(receipts).map(\.operation), ["turn/start"])
        let lead = try XCTUnwrap(w.c.state.sessions.first { $0.id == leadA.id })
        XCTAssertTrue(lead.intent.contains("Pause the load test at noon") && lead.intent.contains("Message from your manager"), lead.intent)

        let inspect = await call(w, w.front, "ymux_inspect_session", ["session_id": leadA.id])
        XCTAssertEqual(inspect.value["goal_id"] as? String, w.a.id); XCTAssertEqual(inspect.value["goal_role"] as? String, "lead")
        let list = await call(w, w.front, "ymux_list_sessions", ["goal_id": w.a.id])
        XCTAssertEqual((list.value["sessions"] as? [Object])?.first { string($0["id"]) == leadA.id }?["goal_role"] as? String, "lead")
    }

    @MainActor func testOnlyConversationsWithTheForwardToolAreToldAboutIt() {
        var lead = Session(projectID: "p", title: "Lead", workspace: "/tmp", manager: true)
        lead.coordinatorGoalID = "G"; lead.coordinatorGeneration = 1; lead.threadID = "t"
        lead.reviewToolRevision = Coordinator.forwardToolRevision - 1
        XCTAssertFalse(Coordinator.instructions(for: lead).contains("ymux_forward_message"))
        XCTAssertTrue(Coordinator.instructions(for: lead).contains("Other goals: when your work depends on another goal"))
        lead.reviewToolRevision = Coordinator.forwardToolRevision
        XCTAssertTrue(Coordinator.instructions(for: lead).contains("ymux_forward_message"))
        XCTAssertTrue(Coordinator.leadTools.contains { string($0["name"]) == "ymux_forward_message" })
        XCTAssertTrue(Coordinator.tools.contains { string($0["name"]) == "ymux_forward_message" })
        XCTAssertFalse(Coordinator.communicationTools.contains { string($0["name"]) == "ymux_forward_message" }, "Workers don't forward")
    }
}
