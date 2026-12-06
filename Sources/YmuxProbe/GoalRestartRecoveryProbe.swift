import Foundation
import YmuxCore

extension Probe {
    @MainActor private static func seedInterruptedOwner(root: URL, keepHost: Bool) async throws -> (String, String, String, String) {
        let project = root.appendingPathComponent("projects/fixture")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        try await c.connect()
        var handedOff = false
        defer { c.stopMaintenance(); c.client.disconnect(); if !handedOff { try? c.host.stopOwned() } }
        var goal = Goal(managerID: "", title: "Interrupted owner recovery fixture")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "agent"; goal.coordinatorGeneration = 1
        goal.detail = "Isolated read-only verification. On the FIRST review, after reading this goal, run /bin/sleep 90 once before updating the goal. If the previous turn was interrupted and this conversation is resumed, do NOT repeat the sleep: immediately post RECOVERED_60 in ledger_message, record verified recovery as completion_evidence, clear resolved checks and set work_state=human with human_actions=[Review the recovery result and mark done or reply]. No other work, files, workers or delegation are authorized."
        c.state.goals = [goal]
        let owner = try await c.createSession(projectID: project.path, title: "Recovery owner", workspace: project.path, manager: true, readOnly: true, coordinatorGoalID: goal.id, coordinatorGeneration: 1)
        c.state.goals?[0].managerID = owner; try c.ensureGoalLedger(goal.id)
        let threadID = c.state.sessions[0].threadID
        var commandStarted = false
        let original = c.client.onNotification
        c.client.onNotification = { method, params in
            original?(method, params)
            if method == "item/started", string(object(params["item"])["type"]) == "commandExecution" { commandStarted = true }
        }
        try c.requestGoalReview(goal.id)
        try await awaitCondition("owner executing before interruption", timeout: 180) { commandStarted && c.state.sessions[0].activeTurn != nil }
        let turnID = c.state.sessions[0].activeTurn!
        c.stopMaintenance()
        try await c.interruptForQuit()
        try await awaitCondition("confirmed owner interruption", timeout: 30) { c.state.sessions[0].activeTurn == nil && c.state.sessions[0].lastOutcome == "interrupted" }
        guard c.state.goals![0].workState == "agent", c.state.goals![0].status == "active" else { throw YmuxError.message("Fixture ended before interruption") }
        try c.recordQuit()
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("before-restart.json"))
        print("PASS interrupted actual owner turn; review=" + c.state.goals![0].reviewState)
        c.client.onNotification = original
        c.client.disconnect()
        if !keepHost {
            try c.host.stopOwned()
            try await awaitCondition("private host exit", timeout: 15) { !c.host.isRunning }
        }
        handedOff = true
        return (goal.id, owner, threadID, turnID)
    }

    @MainActor static func goalRestartRecoveryProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-restart-live-" + UUID().uuidString)
        let keepHost = CommandLine.arguments.contains("--keep-host")
        print("DATA " + root.path)
        let (goalID, owner, threadID, interrupted) = try await seedInterruptedOwner(root: root, keepHost: keepHost)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        c.discoverProjects()
        try await c.connect()
        guard c.state.sessions[0].threadID == threadID, c.state.sessions[0].activeTurn == nil,
              c.state.goals![0].reviewState == "pending", c.state.goals![0].recoveredInterruptionTurnID == interrupted else {
            try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("failed-recovery.json"))
            throw YmuxError.message("Restart did not inspect and recover the interrupted owner")
        }
        let starts = c.state.receipts.filter { $0.operation == "turn/start" }.count
        c.startMaintenance()
        try await awaitCondition("recovered goal result", timeout: 180) {
            c.state.goals![0].status == "active" && c.state.goals![0].workState == "human" && c.goalLedger(goalID).contains { $0.authorID == owner && $0.body.contains("RECOVERED_60") } && c.state.sessions[0].activeTurn == nil
        }
        try await Task.sleep(for: .seconds(6))
        guard c.state.sessions.count == 1, c.state.sessions[0].threadID == threadID,
              c.state.receipts.filter({ $0.operation == "turn/start" }).count == starts + 1,
              c.goalLedger(goalID).filter({ $0.authorID == owner && $0.body.contains("RECOVERED_60") }).count == 1 else {
            throw YmuxError.message("Recovery duplicated a conversation, turn or result")
        }
        c.stopMaintenance(); try c.setGoalStatus(goalID, status: "done"); try c.archive(owner)
        let evidence: Object = ["kept_host": keepHost, "same_owner": true, "same_thread": true, "continuation_turns": 1,
                                "result_posts": 1, "human_review_before_cleanup": true, "done": true, "archived": true]
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("evidence.json"))
        print("GOAL RESTART RECOVERY PASS " + jsonText(evidence))
    }
}
