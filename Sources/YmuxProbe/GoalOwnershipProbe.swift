import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalOwnershipProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-ownership-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects"), alpha = projects.appendingPathComponent("alpha"), beta = projects.appendingPathComponent("beta")
        try FileManager.default.createDirectory(at: alpha, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: beta, withIntermediateDirectories: true)
        try "import time\ntime.sleep(35)\nprint('SLOW_FIXTURE_FINISHED')\n".write(to: alpha.appendingPathComponent("slow_fixture.py"), atomically: true, encoding: .utf8)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects()
        if CommandLine.arguments.contains("--native-ownership-fixture") {
            c.state.settings.metaProject = beta.path; try c.persist("ownership.native_fixture")
            print("NATIVE_DATA " + root.appendingPathComponent("data").path); return
        }
        try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("DATA \(root.path)")
        let front = try await c.createSession(projectID: beta.path, title: "On-demand goal manager", workspace: beta.path, manager: true, readOnly: true)
        let frontRevision = c.state.sessions.first { $0.id == front }!.revision
        c.startMaintenance()
        let goal = try c.createGoal(title: "Self-executing owner", detail: "Isolated verification. Compute 3 times 7 yourself; do not create workers or other goals. Read this discussion and any inbox messages. Post OWNER_SELF_21 as a ledger_message and keep this goal active with work_state=human and human_actions=[Review the 21-unit estimate]. No other work is authorized.", projectIDs: [alpha.path, beta.path])
        try await awaitCondition("automatic owner", timeout: 90) { c.state.goals?.first { $0.id == goal.id }?.coordinatorGeneration != nil }
        let owner = c.state.goals!.first { $0.id == goal.id }!.managerID
        try await awaitCondition("owner discussion response", timeout: 180) { c.goalLedger(goal.id).contains { $0.authorID == owner && $0.body.contains("OWNER_SELF_21") } && c.state.sessions.first { $0.id == owner }?.activeTurn == nil }
        guard c.state.sessions.count == 2, c.state.sessions.first(where: { $0.id == front })?.revision == frontRevision,
              c.state.goals?.first(where: { $0.id == goal.id })?.workState == "human" else { throw YmuxError.message("Owner did not execute independently or front was woken") }
        print("PASS manual goal created one owner; direct execution/discussion/human wait, front remained idle")
        let thread = c.state.sessions.first { $0.id == owner }!.threadID
        try c.postGoalLedgerReply(goal.id, text: "Run python3 slow_fixture.py exactly once in your current workspace and wait for it to finish. This is an isolated 35-second timing fixture. Then calculate 4 times 7, post OWNER_AFTER_28 in the ledger and set work_state=human with action Review 28. Do this yourself; no workers or other work.", action: "Review the 21-unit estimate")
        try await awaitCondition("owner running follow-up", timeout: 60) { c.state.sessions.first { $0.id == owner }?.activeTurn != nil }
        let turn = c.state.sessions.first { $0.id == owner }!.activeTurn
        try await Task.sleep(for: .seconds(8))
        try c.postGoalLedgerReply(goal.id, text: "Change the requested result to 6 times 7. After the already-running fixture finishes, post OWNER_STEERED_42 in this goal discussion instead of OWNER_AFTER_28, and wait for me with human_actions=[Review 42], work_state=human. Do not start a second fixture.")
        try await awaitCondition("steering accepted", timeout: 30) { c.state.receipts.contains { $0.sessionID == owner && $0.operation == "turn/steer" && $0.state == "Accepted" } }
        guard c.state.sessions.first(where: { $0.id == owner })?.activeTurn == turn else { throw YmuxError.message("Steering changed owner turn") }
        try await awaitCondition("steered ledger result", timeout: 180) { c.goalLedger(goal.id).contains { $0.authorID == owner && $0.body.contains("OWNER_STEERED_42") } && c.state.sessions.first { $0.id == owner }?.activeTurn == nil }
        guard c.state.sessions.first(where: { $0.id == owner })?.threadID == thread,
              c.state.sessions.first(where: { $0.id == front })?.revision == frontRevision else { throw YmuxError.message("Reply changed identity or woke front") }
        print("PASS two discussion replies including active-turn steering; same owner/thread/turn and idle front")
        let checkAt = Date().addingTimeInterval(65)
        try "EXTERNAL_READY".write(to: beta.appendingPathComponent("status.txt"), atomically: true, encoding: .utf8)
        let external = try c.updateGoal(managerID: front, args: ["title": "External fixture", "detail": "When due, read status.txt in this goal's primary project. If it says EXTERNAL_READY, post EXTERNAL_OWNER_READY in the discussion, record that evidence, clear checks and set work_state=human with human_actions=[Review the checked result and mark done or reply]. Do the check yourself, without workers, other work or shell writes.", "project_ids": [beta.path], "work_state": "external", "external_checks": [["condition": "Fixture ready", "check_method": "Read status.txt", "next_check_at": ISO8601DateFormatter().string(from: checkAt)]]], automaticOwner: true)
        try await Task.sleep(for: .seconds(2))
        guard c.state.goals?.first(where: { $0.id == external.id })?.coordinatorGeneration == nil else { throw YmuxError.message("External wait created an early owner") }
        try await awaitCondition("external owner checks at deadline", timeout: 200) { c.state.goals?.first { $0.id == external.id }?.workState == "human" }
        guard c.goalLedger(external.id).contains(where: { $0.body.contains("EXTERNAL_OWNER_READY") }), c.state.sessions.first(where: { $0.id == front })?.revision == frontRevision else { throw YmuxError.message("External check did not publish or occupied front") }
        print("PASS due external check provisioned its owner, checked evidence and requested human review without front turn")
        try await c.send(front, text: "Read my active and done goals with your ymux tools and tell me their current status. You must be able to see Self-executing owner and External fixture. Do not change anything or wait for events. End with GOAL_MANAGER_SUMMARY_OK.")
        try await waitFor("GOAL_MANAGER_SUMMARY_OK", sessionID: front, coordinator: c)
        c.stopMaintenance()
        try await awaitCondition("idle owners", timeout: 60) { c.state.sessions.allSatisfy { $0.activeTurn == nil } }
        try await c.restartHost(); c.startMaintenance()
        try c.postGoalLedgerReply(goal.id, text: "After restart, post OWNER_RESTART_OK in this discussion. Keep the goal active waiting for me with Review 42. Acknowledge my message, preserve this conversation, and do no other work.")
        try await awaitCondition("restarted owner replies", timeout: 180) { c.goalLedger(goal.id).contains { $0.authorID == owner && $0.body.contains("OWNER_RESTART_OK") } && c.state.sessions.first { $0.id == owner }?.activeTurn == nil }
        guard c.state.sessions.first(where: { $0.id == owner })?.threadID == thread else { throw YmuxError.message("Restart replaced owner conversation") }
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("evidence.json"))
        print("PASS on-demand manager reads all goals; same owner conversation after private-host restart")
        print("GOAL OWNERSHIP PROBE PASS \(root.path)")
    }

}
