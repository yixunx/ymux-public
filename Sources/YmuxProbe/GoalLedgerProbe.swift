import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalLedgerProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-ledger-" + UUID().uuidString)
        print("GOAL LEDGER ROOT \(root.path)")
        let projects = root.appendingPathComponent("projects"), project = projects.appendingPathComponent("meta")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        var c: Coordinator? = try Coordinator(directory: root.appendingPathComponent("data"))
        c!.state.settings.projectRoot = projects.path; c!.discoverProjects(); try await c!.connect()
        defer { c?.stopMaintenance(); c?.client.disconnect(); try? c?.host.stopOwned() }
        let manager: String
        manager = try await c!.createSession(projectID: project.path, title: "Ledger manager", workspace: project.path, manager: true, readOnly: true)
        try await c!.send(manager, text: "Private goal-discussion fixture. Reply LEDGER_BASELINE only, no tools.")
        try await waitFor("LEDGER_BASELINE", sessionID: manager, coordinator: c!)
        let detail = """
        # Review the launch note

        This is a private UI/transport test. Work only on goal and inbox metadata; no delegation, file access or other work is needed. For every new user reply: read this goal's discussion ledger, read and acknowledge the contextual inbox feedback, then use ymux_update_goal with ledger_message containing a concise response including the exact marker from the user's latest reply. Set human_actions to ["Review the revised note"]. Keep active. If the user marks that action complete, post "LEDGER_COMPLETE_OK" in ledger_message, clear external_checks, set completion_evidence to "User confirmed the private fixture", and keep active with work_state=human and human_actions=[Review the final result and mark done or reply]. Posting a reply must never discard earlier ledger entries.

        - **Evidence** stays in this thread.
        - [Example link](https://example.com)

        | Check | Result |
        | --- | --- |
        | Thread | Ready |
        """
        let goal = try c!.updateGoal(managerID: manager, args: ["title": "Goal discussion fixture", "detail": detail, "human_actions": ["Review the launch note"], "ledger_message": "The note is ready. Please review **the evidence** and reply here.\n\n```text\nA small code sample\n```"])
        if CommandLine.arguments.contains("--seed") {
            try c!.persist("probe.ledger_seed"); try JSONEncoder().encode(c!.state).write(to: root.appendingPathComponent("seed.json"))
            print("GOAL LEDGER UI SEED \(root.path)"); return
        }
        // A goal's lead: only a lead gets reviews once maintenance runs.
        if let i = c!.state.goals?.firstIndex(where: { $0.id == goal.id }), let m = c!.state.sessions.firstIndex(where: { $0.id == manager }) {
            c!.state.goals?[i].automaticOwner = true; c!.state.goals?[i].coordinatorGeneration = 1; c!.state.goals?[i].projectIDs = [project.path]; c!.state.goals?[i].workState = "human"
            c!.state.sessions[m].coordinatorGoalID = goal.id; c!.state.sessions[m].coordinatorGeneration = 1
        }
        try await c!.send(manager, text: "Private test: read goal \(goal.id) and its ledger, then end your turn and reply LEDGER_READY. When feedback arrives later, follow the goal detail and finish the turn. No other work.")
        try await waitFor("LEDGER_READY", sessionID: manager, coordinator: c!)
        c!.startMaintenance()
        try c!.postGoalLedgerReply(goal.id, text: "LEDGER_WAIT_REPLY\n\nPlease clarify the **launch note**.", action: "Review the launch note")
        guard c!.state.goals!.first(where: { $0.id == goal.id })!.humanActions.isEmpty else { throw YmuxError.message("Action reply did not remove its source") }
        try await awaitCondition("new-turn ledger response", timeout: 180) {
            c!.state.sessions.first { $0.id == manager }?.activity == "Idle" && c!.goalLedger(goal.id).contains { $0.authorID == manager && $0.body.contains("LEDGER_WAIT_REPLY") }
        }
        guard c!.state.supervisorUpdates!.isEmpty else { throw YmuxError.message("Reply lost its acknowledgement") }
        let expected = c!.goalLedger(goal.id), thread = c!.state.sessions.first { $0.id == manager }!.threadID
        c!.stopMaintenance(); c!.client.disconnect(); try c!.host.stopOwned()
        try await awaitCondition("private host stopped", timeout: 30) { !c!.host.isRunning }
        c = nil
        c = try Coordinator(directory: root.appendingPathComponent("data"))
        guard c!.goalLedger(goal.id) == expected, c!.state.sessions.first(where: { $0.id == manager })!.threadID == thread else { throw YmuxError.message("Cold restart changed ledger or conversation") }
        try c!.postGoalLedgerReply(goal.id, text: "LEDGER_RESTART_REPLY: continue this same discussion after restart.")
        try await c!.connect(); c!.startMaintenance()
        try await awaitCondition("cold-restart ledger response", timeout: 180) {
            c!.state.sessions.first { $0.id == manager }?.activity == "Idle" && c!.goalLedger(goal.id).contains { $0.authorID == manager && $0.body.contains("LEDGER_RESTART_REPLY") }
        }
        try c!.completeHumanAction(goal.id, action: "Review the revised note")
        try await awaitCondition("ledger completion", timeout: 180) {
            c!.state.goals?.first { $0.id == goal.id }?.workState == "human" && c!.goalLedger(goal.id).contains { $0.body.contains("LEDGER_COMPLETE_OK") } && c!.state.sessions.first { $0.id == manager }?.activity == "Idle"
        }
        let entries = c!.goalLedger(goal.id)
        guard entries.filter({ $0.authorID == "human" }).count == 3, entries.contains(where: { $0.body.contains("LEDGER_COMPLETE_OK") }), c!.state.supervisorUpdates!.isEmpty,
              let url = c!.goalLedgerURL(goal.id), try String(contentsOf: url).contains("LEDGER_RESTART_REPLY") else { throw YmuxError.message("Ledger completion/history/archive failed") }
        try c!.setGoalStatus(goal.id, status: "done")
        print("PASS current real manager reads/posts ledger, same-turn feedback, cold disconnected reply, same conversation, durable acknowledgements, scoped completion and Markdown archive")
        print("GOAL LEDGER PROBE PASS \(root.path)")
    }
}
