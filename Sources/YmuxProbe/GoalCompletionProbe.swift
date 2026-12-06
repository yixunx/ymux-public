import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalCompletionProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-completion-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/fixture")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("DATA " + root.path)
        var calls: [Object] = []
        let original = c.client.onRequest
        c.client.onRequest = { id, method, params in
            if method == "item/tool/call" { calls.append(["thread": string(params["threadId"]), "tool": string(params["tool"]), "arguments": object(params["arguments"])]) }
            await original?(id, method, params)
        }
        var roots: [(goal: String, owner: String, thread: String)] = []
        do {
            let marker = "CURRENT_REVIEW_62"
            var goal = Goal(managerID: "", title: "Current owner result for review")
            goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "agent"; goal.coordinatorGeneration = 1
            goal.detail = "Isolated read-only fixture. Compute six times seven yourself. Record the result with marker \(marker) in this goal's discussion and completion evidence, then finish the task according to current app policy. Do not create workers, use shell commands, access files or perform other work."
            if c.state.goals == nil { c.state.goals = [] }; c.state.goals?.append(goal)
            let owner: String
            owner = try await c.createSession(projectID: project.path, title: "Current owner", workspace: project.path, manager: true, readOnly: true, coordinatorGoalID: goal.id, coordinatorGeneration: 1)
            c.state.goals?[c.state.goals!.count - 1].managerID = owner
            let thread = c.state.sessions.first { $0.id == owner }!.threadID
            roots.append((goal.id, owner, thread)); try c.ensureGoalLedger(goal.id)
            try c.requestGoalReview(goal.id); c.startMaintenance()
            try await awaitCondition("result handed back for review", timeout: 180) {
                c.goalLedger(goal.id).contains { $0.authorID == owner && $0.body.contains(marker) } &&
                c.state.goals?.first(where: { $0.id == goal.id })?.workState == "human" && c.state.sessions.first(where: { $0.id == owner })?.activeTurn == nil
            }
            let ready = c.state.goals!.first { $0.id == goal.id }!
            guard ready.status == "active", ready.completedAt == nil, !ready.humanActions.isEmpty,
                  ready.completionEvidence.contains("42"), !c.agentCanCompleteGoal(ready) else { throw YmuxError.message("Root closed or result/review action missing") }
            let entries = c.goalLedger(goal.id).count, starts = c.state.receipts.filter { $0.sessionID == owner && $0.operation == "turn/start" }.count
            try await Task.sleep(for: .seconds(6))
            guard c.goalLedger(goal.id).count == entries, c.state.receipts.filter({ $0.sessionID == owner && $0.operation == "turn/start" }).count == starts else { throw YmuxError.message("Human review wait was not quiet") }
            do {
                try c.completeHumanAction(goal.id, action: ready.humanActions[0])
                try await awaitCondition("action completion still needs human closure", timeout: 180) {
                    c.state.receipts.filter { $0.sessionID == owner && $0.operation == "turn/start" }.count > starts &&
                    c.state.sessions.first(where: { $0.id == owner })?.activeTurn == nil &&
                    c.state.goals?.first(where: { $0.id == goal.id })?.workState == "human"
                }
                guard c.state.goals!.first(where: { $0.id == goal.id })!.status == "active" else { throw YmuxError.message("Completing a human action allowed agent closure") }
            }
            c.stopMaintenance()
            print("PASS current owner: result, active human review, quiet wait, same thread")
        }
        try await c.restartHost(); c.startMaintenance()
        let current = roots[0]
        try c.postGoalLedgerReply(current.goal, text: "Add one to your result and post FOLLOWUP_43_62 with the new value. No other work.")
        try await awaitCondition("follow-up after private host restart", timeout: 180) {
            c.goalLedger(current.goal).contains { $0.authorID == current.owner && $0.body.contains("FOLLOWUP_43_62") } && c.state.sessions.first(where: { $0.id == current.owner })?.activeTurn == nil
        }
        guard c.state.sessions.first(where: { $0.id == current.owner })?.threadID == current.thread,
              c.state.goals?.first(where: { $0.id == current.goal })?.status == "active",
              c.state.goals?.first(where: { $0.id == current.goal })?.workState == "human" else { throw YmuxError.message("Follow-up lost identity or review state") }
        c.stopMaintenance()
        let manager = try await c.createSession(projectID: project.path, title: "Subgoal verifier", workspace: project.path, manager: true, readOnly: true)
        let parent = try c.updateGoal(managerID: manager, args: ["title": "Subgoal parent", "human_actions": ["Review child result"]])
        let child = try c.updateGoal(managerID: manager, args: ["title": "Agent-created subgoal", "parent_goal_id": parent.id, "artifacts": [["title": "Fixture reference", "url": "https://example.com/result"]]])
        try await c.send(manager, text: "Private fixture: subgoal \(child.id) is fully verified. Read it, record SUBGOAL_DONE_62 as completion_evidence and close that subgoal using the goal tool. Preserve its artifact. Do not fetch links, create agents or do other work. Reply SUBGOAL_DONE_62.")
        try await waitFor("SUBGOAL_DONE_62", sessionID: manager, coordinator: c)
        guard let done = c.state.goals?.first(where: { $0.id == child.id }), done.status == "done", done.completedAt != nil, done.artifacts == child.artifacts else { throw YmuxError.message("Agent subgoal completion failed") }
        try c.setGoalStatus(parent.id, status: "done"); try c.archive(manager)
        let keep = CommandLine.arguments.contains("--keep-ui-fixture")
        if !keep {
            for item in roots { try c.setGoalStatus(item.goal, status: "done"); try c.archive(item.owner) }
        }
        let evidence: Object = ["same_owner_threads": true, "root_human_review": true, "quiet_wait_seconds_each": 6, "action_completion_did_not_close": true, "followup_after_restart": true, "subgoal_done": true, "retained_for_ui": keep, "roots": roots.map { ["goal": $0.goal, "owner": $0.owner, "thread": $0.thread] }, "calls": calls]
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("evidence.json"))
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("snapshot.json"))
        c.client.disconnect(); try c.host.stopOwned()
        try await awaitCondition("private host exit", timeout: 15) { !c.host.isRunning }
        print("GOAL COMPLETION PROBE PASS " + root.path)
    }
}
