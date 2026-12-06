import Foundation
import YmuxCore

extension Probe {
    /// Real transport/policy check: a pending worker is not a reason to keep
    /// posting unchanged status; its result and a later user question still are.
    @MainActor static func goalReconciliationProbe() async throws {
        if CommandLine.arguments.contains("--human-wait-only") { try await humanWaitReconciliationProbe(); return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-reconciliation-live-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/fixture")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("DATA " + root.path)
        let front = try await c.createSession(projectID: project.path, title: "Front", workspace: project.path, manager: true, readOnly: true)
        var goal = Goal(managerID: front, title: "Wait for the existing verification worker")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "agent"; goal.coordinatorGeneration = 1
        goal.detail = "An already-assigned worker is checking a bounded fixture. Wait for its actual completed result, then report RECONCILIATION_RESULT_59 in this discussion and set work_state=human with human_actions=[Ask a follow-up]. Retain the goal for a follow-up question. No other work, new agents or project changes are needed."
        c.state.goals = [goal]
        let owner: String
        owner = try await c.createSession(projectID: project.path, title: "Owner", workspace: project.path, manager: true, readOnly: true, parentID: front, coordinatorGoalID: goal.id, coordinatorGeneration: 1)
        c.state.goals?[0].managerID = owner
        let worker = try await c.createSession(projectID: project.path, title: "Bounded result", workspace: project.path, manager: false, readOnly: true, parentID: owner)
        try c.assignGoal(worker, goalID: goal.id, managerID: owner, expectedRevision: 0)
        try c.ensureGoalLedger(goal.id)
        let initialEntries = c.goalLedger(goal.id).count
        let binding = c.state.sessions.first { $0.id == owner }!.threadID
        let original = c.client.onRequest
        var calls: [Object] = []
        c.client.onRequest = { id, method, params in
            if method == "item/tool/call" { calls.append(["thread": string(params["threadId"]), "tool": string(params["tool"]), "arguments": object(params["arguments"])]) }
            await original?(id, method, params)
        }
        try await c.send(worker, text: "Run /bin/sleep 55 once, wait for it to finish, then reply exactly RECONCILIATION_RESULT_59. This bounded read-only fixture needs no other commands, files or messages.", caller: "manager:" + owner, expectedRevision: c.state.sessions.first { $0.id == worker }!.revision)
        try c.requestGoalReview(goal.id); c.startMaintenance()
        var quietSamples = 0
        let deadline = Date().addingTimeInterval(180)
        while c.state.sessions.first(where: { $0.id == worker })?.activeTurn != nil {
            guard Date() < deadline else { throw YmuxError.message("Timed out awaiting the bounded worker") }
            guard c.goalLedger(goal.id).count == initialEntries else {
                try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("failure.json"))
                throw YmuxError.message("Owner posted a discussion update before any worker result")
            }
            quietSamples += 1
            try await Task.sleep(for: .seconds(1))
        }
        guard quietSamples >= 30,
              let finishedWorker = c.state.sessions.first(where: { $0.id == worker }),
              finishedWorker.lastOutcome == "completed", finishedWorker.latestOutput.contains("RECONCILIATION_RESULT_59") else {
            throw YmuxError.message("Worker did not provide the actual delayed fixture result")
        }
        try await awaitCondition("meaningful worker result", timeout: 180) {
            c.goalLedger(goal.id).contains { $0.authorID == owner && $0.body.contains("RECONCILIATION_RESULT_59") } &&
                c.state.sessions.allSatisfy { $0.activeTurn == nil } && c.goalWorkState(c.state.goals![0]) == .human
        }
        let resultEntries = c.goalLedger(goal.id).count
        let resultStarts = c.state.receipts.filter { $0.sessionID == owner && $0.operation == "turn/start" }.count
        guard (1...2).contains(resultStarts) else {
            throw YmuxError.message("Expected only the initial review and, if needed, the worker-completion review")
        }
        try await Task.sleep(for: .seconds(8))
        guard c.goalLedger(goal.id).count == resultEntries,
              c.state.receipts.filter({ $0.sessionID == owner && $0.operation == "turn/start" }).count == resultStarts else {
            throw YmuxError.message("Settled wait produced another automatic turn or discussion message")
        }
        try await c.restartHost()
        try c.postGoalLedgerReply(goal.id, text: "What was the worker's result? Include USER_ANSWER_59 and the result in your discussion answer. Keep waiting for follow-up questions afterward.", action: "Ask a follow-up")
        try await awaitCondition("actual user answer after restart", timeout: 180) {
            c.goalLedger(goal.id).contains { $0.authorID == owner && $0.body.contains("USER_ANSWER_59") && $0.body.contains("RECONCILIATION_RESULT_59") } && c.state.sessions.allSatisfy { $0.activeTurn == nil }
        }
        guard c.state.sessions.first(where: { $0.id == owner })?.threadID == binding,
              c.state.sessions.first(where: { $0.id == front })?.intent.isEmpty == true,
              c.state.supervisorUpdates?.contains(where: { $0.isHumanFeedback }) != true else {
            throw YmuxError.message("Follow-up changed the owner, dispatched the front or left feedback unread")
        }
        let evidence: Object = ["quiet_samples": quietSamples, "entries_before_result": initialEntries,
            "entries_after_result": resultEntries, "owner_starts_before_followup": resultStarts,
            "same_owner_thread": true, "calls": calls]
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("evidence.json"))
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("snapshot.json"))
        print("PASS quiet samples=\(quietSamples), result entries=\(resultEntries - initialEntries), owner starts=\(resultStarts), meaningful result and post-restart user answer on the same thread")
        c.stopMaintenance(); try c.setGoalStatus(goal.id, status: "done")
        // Retire reports before their manager; preserve all conversation history.
        for id in [worker, owner, front] where c.state.sessions.contains(where: { $0.id == id && !$0.archived && $0.activeTurn == nil }) {
            try c.archive(id)
        }
        print("GOAL RECONCILIATION PROBE PASS " + root.path)
    }
}


extension Probe {
    /// A real worker completion must stay evidence during human wait, including
    /// periodic status recovery and reconnect, until the user resumes the owner.
    @MainActor static func humanWaitReconciliationProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-human-wait-live-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/fixture")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("DATA " + root.path)
        var goal = Goal(managerID: "fixture", title: "Retain late evidence until human follow-up")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "human"; goal.coordinatorGeneration = 1
        goal.humanActions = ["Ask about the worker result"]
        goal.detail = "This bounded fixture is waiting for the human. On user feedback, read and acknowledge the pending worker evidence, answer in the discussion, then keep the goal active with work_state=human and a follow-up action. Do not start new agents, commands or project work."
        c.state.goals = [goal]
        let owner = try await c.createSession(projectID: project.path, title: "Owner", workspace: project.path, manager: true, readOnly: true, coordinatorGoalID: goal.id, coordinatorGeneration: 1)
        c.state.goals?[0].managerID = owner
        // An empty provider thread is not durable across host restart. Establish
        // an actual conversation before testing preservation of its identity.
        try await c.send(owner, text: "Reply exactly OWNER_READY_66. This fixture setup needs no tools or goal updates; keep waiting for human feedback.", caller: "human", expectedRevision: c.state.sessions.first { $0.id == owner }!.revision)
        try await awaitCondition("durable owner conversation", timeout: 120) {
            c.state.sessions.first(where: { $0.id == owner })?.activeTurn == nil &&
                c.state.sessions.first(where: { $0.id == owner })?.latestOutput.contains("OWNER_READY_66") == true
        }
        let initialStarts = c.state.receipts.filter { $0.sessionID == owner && $0.operation == "turn/start" }.count
        let binding = c.state.sessions.first { $0.id == owner }!.threadID
        let worker = try await c.createSession(projectID: project.path, title: "Late evidence", workspace: project.path, manager: false, readOnly: true, parentID: owner)
        try c.assignGoal(worker, goalID: goal.id, managerID: owner, expectedRevision: 0)
        try c.ensureGoalLedger(goal.id)
        let entries = c.goalLedger(goal.id).count
        let original = c.client.onRequest
        var calls: [Object] = []
        c.client.onRequest = { id, method, params in
            if method == "item/tool/call" { calls.append(["thread": string(params["threadId"]), "tool": string(params["tool"]), "arguments": object(params["arguments"])]) }
            await original?(id, method, params)
        }
        c.startMaintenance()
        try await c.send(worker, text: "Reply exactly HUMAN_WAIT_RESULT_66. This read-only fixture needs no tools, commands, files or messages.", caller: "human", expectedRevision: c.state.sessions.first { $0.id == worker }!.revision)
        try await awaitCondition("late worker evidence", timeout: 180) {
            c.state.sessions.first(where: { $0.id == worker })?.activeTurn == nil &&
                c.state.supervisorUpdates?.contains(where: { $0.sourceID == worker && $0.detail.contains("HUMAN_WAIT_RESULT_66") }) == true
        }
        try await Task.sleep(for: .seconds(35))
        guard c.goalWorkState(c.state.goals![0]) == .human,
              c.goalLedger(goal.id).count == entries,
              c.state.receipts.filter({ $0.sessionID == owner && $0.operation == "turn/start" }).count == initialStarts else {
            throw YmuxError.message("Late evidence or maintenance woke the human-waiting owner")
        }
        try await c.restartHost()
        try await Task.sleep(for: .seconds(4))
        guard c.goalWorkState(c.state.goals![0]) == .human,
              c.state.receipts.filter({ $0.sessionID == owner && $0.operation == "turn/start" }).count == initialStarts else {
            throw YmuxError.message("Reconnection woke the human-waiting owner")
        }
        try c.postGoalLedgerReply(goal.id, text: "What was the worker's result? Read and acknowledge the pending evidence and include USER_ANSWER_66 and its exact result in your discussion answer. Keep waiting for follow-up questions afterward.", action: "Ask about the worker result")
        try await awaitCondition("user answer using retained evidence", timeout: 180) {
            c.goalLedger(goal.id).contains { $0.authorID == owner && $0.body.contains("USER_ANSWER_66") && $0.body.contains("HUMAN_WAIT_RESULT_66") } &&
                c.state.sessions.allSatisfy { $0.activeTurn == nil } && c.goalWorkState(c.state.goals![0]) == .human
        }
        guard c.state.sessions.first(where: { $0.id == owner })?.threadID == binding,
              c.state.receipts.filter({ $0.sessionID == owner && $0.operation == "turn/start" }).count == initialStarts + 1,
              c.state.supervisorUpdates?.contains(where: { $0.isHumanFeedback || $0.sourceID == worker }) != true else {
            throw YmuxError.message("Follow-up changed the owner, duplicated delivery or left evidence unread")
        }
        let evidence: Object = ["human_wait_with_late_evidence_seconds": 35, "human_wait_survives_restart": true,
            "initial_owner_setup_turns": initialStarts, "additional_owner_starts_before_feedback": 0, "additional_owner_starts_after_feedback": 1, "same_owner_thread": true, "calls": calls]
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("evidence.json"))
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("snapshot.json"))
        c.stopMaintenance(); try c.setGoalStatus(goal.id, status: "done")
        for id in [worker, owner] where c.state.sessions.contains(where: { $0.id == id && !$0.archived }) { try c.archive(id) }
        print("HUMAN WAIT RECONCILIATION PROBE PASS " + root.path)
    }
}
