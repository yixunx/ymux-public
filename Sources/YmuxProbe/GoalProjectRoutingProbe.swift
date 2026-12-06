import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalProjectRoutingProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-project-routing-live-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects")
        for name in ["meta", "alpha", "beta"] {
            let path = projects.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            try "# \(name)\n\n## Goal\n\nIsolated arithmetic verification in \(name).\n".write(to: path.appendingPathComponent("PROJECT.md"), atomically: true, encoding: .utf8)
        }
        let alpha = projects.appendingPathComponent("alpha"), beta = projects.appendingPathComponent("beta")
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects()
        try c.persist("probe.project_routing")
        print("NATIVE_DATA " + c.directory.path)
        if CommandLine.arguments.contains("--native-project-routing-fixture") { return }
        try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let front = try await c.createSession(projectID: projects.appendingPathComponent("meta").path, title: "Idle front", workspace: projects.appendingPathComponent("meta").path, manager: true, readOnly: true)
        c.startMaintenance()
        let goal = try c.createGoal(title: "Route arithmetic", detail: "Isolated routing test. If this goal has no project, find the existing alpha project in the catalog and assign it as primary, recording your decision in the discussion. End the routing turn when the app says replacement is pending. Once assigned and running in its primary project, compute 3 times 7 yourself and post ROUTED_ALPHA_21 in this discussion. Set work_state=human and human_actions=[Review 21]. No workers, other goals, shell writes or other work. Later user discussion instructions supersede this initial task.", projectIDs: [])
        print("GOAL " + goal.id)
        try await awaitCondition("project routing and execution", timeout: 240) {
            guard let current = c.state.goals?.first(where: { $0.id == goal.id }), let owner = c.goalOwner(current) else { return false }
            return owner.projectID == alpha.path && owner.activeTurn == nil && owner.activity == "Idle" && current.workState == "human" && c.goalLedger(goal.id).contains { $0.authorID == owner.id && $0.body.contains("ROUTED_ALPHA_21") }
        }
        let first = c.goalOwner(c.state.goals!.first { $0.id == goal.id }!)!
        guard c.state.sessions.filter({ $0.coordinatorGoalID == goal.id }).count == 2,
              c.state.sessions.filter({ $0.coordinatorGoalID == goal.id && $0.archived }).count == 1 else { throw YmuxError.message("Routing duplicated or retained an active old owner") }
        print("PASS projectless goal chose alpha through its routing owner, replaced the owner and answered in the discussion")
        try c.postGoalLedgerReply(goal.id, text: "Move this goal's primary project to beta using ymux_update_goal and leave a handoff in ledger_message. End this turn when replacement is pending. The replacement should compute 7 times 7 itself and post MOVED_BETA_49 in this same discussion, set work_state=human and human_actions=[Review 49], and do no other work. This replaces the original alpha arithmetic task.", action: "Review 21")
        try await awaitCondition("agent changes primary and hands off", timeout: 240) {
            guard let current = c.state.goals?.first(where: { $0.id == goal.id }), let owner = c.goalOwner(current) else { return false }
            return owner.projectID == beta.path && owner.activeTurn == nil && owner.activity == "Idle" && current.workState == "human" && c.goalLedger(goal.id).contains { $0.authorID == owner.id && $0.body.contains("MOVED_BETA_49") }
        }
        let second = c.goalOwner(c.state.goals!.first { $0.id == goal.id }!)!
        guard second.id != first.id, second.workspace == beta.path, c.state.sessions.first(where: { $0.id == first.id })?.archived == true,
              c.state.sessions.filter({ $0.coordinatorGoalID == goal.id && !$0.archived }).count == 1,
              c.state.supervisorUpdates?.contains(where: { $0.goalID == goal.id && $0.isHumanFeedback }) != true else { throw YmuxError.message("Primary handoff lost feedback or retained old owner") }
        print("PASS owner-initiated project change settled old turn, retained ledger and routed execution to beta")
        try c.setGoalProjects(goal.id, projectIDs: [beta.path, alpha.path], expectedRevision: c.state.goals!.first { $0.id == goal.id }!.revision)
        try await Task.sleep(for: .seconds(2))
        guard c.goalOwner(c.state.goals!.first { $0.id == goal.id }!)?.id == second.id else { throw YmuxError.message("Secondary project changed owner") }
        c.stopMaintenance(); try await c.restartHost(); c.startMaintenance()
        try c.postGoalLedgerReply(goal.id, text: "Post ROUTING_RESTART_OK to this discussion, acknowledge this feedback, keep the goal waiting for me with action Review 49, and do no other work.")
        try await awaitCondition("replacement owner survives restart", timeout: 180) {
            guard let current = c.state.goals?.first(where: { $0.id == goal.id }), let owner = c.goalOwner(current) else { return false }
            return owner.id == second.id && owner.threadID == second.threadID && owner.activeTurn == nil && c.goalLedger(goal.id).contains { $0.authorID == second.id && $0.body.contains("ROUTING_RESTART_OK") }
        }
        guard c.state.receipts.allSatisfy({ $0.sessionID != front }), c.state.goals!.count == 1 else { throw YmuxError.message("Front manager was dispatched or a duplicate goal was created") }
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("evidence.json"))
        print("PASS secondary project edit kept the owner; same owner/thread after private-host restart; front never dispatched")
        print("PROJECT ROUTING PROBE PASS " + root.path)
    }
}
