import Foundation
import YmuxCore

extension Probe {
    @MainActor static func clearRolesProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-clear-roles-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/fixture")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("CLEAR ROLES FIXTURE " + root.path)
        var calls: [Object] = []
        let originalRequest = c.client.onRequest
        c.client.onRequest = { id, method, params in
            if method == "item/tool/call" { calls.append(["thread": string(params["threadId"]), "tool": string(params["tool"]), "arguments": object(params["arguments"])]) }
            await originalRequest?(id, method, params)
        }
        let front = try await c.createSession(projectID: project.path, title: "Clear role manager", workspace: project.path, manager: true, readOnly: true)
        var goal = Goal(managerID: "", title: "Retained checkpoint")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "human"; goal.coordinatorGeneration = 7
        goal.humanActions = ["Review this private fixture"]; goal.detail = "A private role-recovery fixture; no project work is requested."
        c.state.goals = [goal]
        let owner = try await c.createSession(projectID: project.path, title: "Clear role owner", workspace: project.path, manager: true, readOnly: true, parentID: front, coordinatorGoalID: goal.id, coordinatorGeneration: 7)
        c.state.goals?[0].managerID = owner; c.state.goals?[0].originManagerID = front
        try c.ensureGoalLedger(goal.id)
        let checkpoint = "CHECKPOINT_68_" + UUID().uuidString.prefix(8)
        c.state.goals?[0].ledgerEntries?[0].body = "The retained checkpoint is \(checkpoint). This fact appears only in the saved discussion."
        try c.persist("probe.clear_roles_seeded")
        var results: [Object] = []
        for (role, sid) in [("manager", front), ("owner", owner)] {
            try await c.send(sid, text: "Private setup check: reply INITIAL_ROLE_READY only, without tools or other work.")
            try await waitFor("INITIAL_ROLE_READY", sessionID: sid, coordinator: c)
            let before = c.state.sessions.first { $0.id == sid }!
            let savedGoal = c.state.goals![0]
            try await c.prepareTerminal(sid)
            let terminal = RPCClient()
            try await terminal.connect(endpoint: c.terminalEndpoint(sid), token: c.host.token)
            let reset = try await terminal.call("thread/start", ["cwd": "/", "developerInstructions": NSNull(), "dynamicTools": NSNull()])
            let tid = string(object(reset["thread"])["id"])
            let after = c.state.sessions.first { $0.id == sid }!
            guard tid != before.threadID, after.id == before.id, after.coordinatorGoalID == before.coordinatorGoalID,
                  after.coordinatorGeneration == before.coordinatorGeneration, after.parentID == before.parentID,
                  after.readOnly == before.readOnly, after.workspace == before.workspace,
                  after.previousThreadIDs?.contains(before.threadID) == true,
                  jsonText(c.goalInfo(c.state.goals![0], details: true)) == jsonText(c.goalInfo(savedGoal, details: true)),
                  c.goalLedger(goal.id).contains(where: { $0.body.contains(checkpoint) }),
                  string(object(reset["sandbox"])["type"]) == "readOnly", string(reset["approvalPolicy"]) == "on-request" else {
                throw YmuxError.message("Reset lost \(role) identity, role, goal, discussion or permission policy")
            }
            _ = try await terminal.call("turn/start", ["threadId": tid, "input": [["type": "text", "text": "After this conversation reset, identify your ymux role and session ID from your instructions. Inspect the relevant retained goal and its saved discussion using ymux tools, and report the checkpoint recorded there. Do not create agents, change goals, start project work, write files, or use non-ymux tools. End your response with CLEAR_ROLE_OK."]]])
            try await waitFor("CLEAR_ROLE_OK", sessionID: sid, coordinator: c)
            let result = c.state.sessions.first { $0.id == sid }!.latestOutput
            guard result.contains(checkpoint), result.contains(sid),
                  (role == "manager" ? result.localizedCaseInsensitiveContains("goal manager") :
                    (result.localizedCaseInsensitiveContains("lead of goal") || result.localizedCaseInsensitiveContains("goal lead") || result.localizedCaseInsensitiveContains("goal's lead"))),
                  calls.contains(where: { string($0["thread"]) == tid && string($0["tool"]) == "ymux_read_goal_ledger" }) else {
                throw YmuxError.message("Fresh \(role) did not recover role/session/discussion checkpoint: \(result)")
            }
            terminal.disconnect()
            results.append(["role": role, "session": sid, "old_thread": before.threadID, "new_thread": tid, "output": result])
            print("PASS \(role): fresh terminal turn recovered role, same session and ledger-only checkpoint")
        }
        try await c.restartHost()
        for result in results {
            let sid = string(result["session"])
            guard let session = c.state.sessions.first(where: { $0.id == sid }), session.threadID == string(result["new_thread"]),
                  session.activity == "Idle", c.goalLedger(goal.id).contains(where: { $0.body.contains(checkpoint) }) else {
                throw YmuxError.message("Role/ledger binding did not survive private host restart")
            }
        }
        print("PASS private host restart retains both reset conversations and durable discussion")
        if CommandLine.arguments.contains("--review-after-clear") {
            let starts = c.state.receipts.filter { $0.sessionID == owner && $0.operation == "turn/start" }.count
            let steers = c.state.receipts.filter { $0.sessionID == owner && $0.operation == "turn/steer" }.count
            try c.postGoalLedgerReply(goal.id, text: "Private fixture: compute six times seven and record CLEAR_REVIEW_71 and its value in the discussion and completion evidence. This completes the requested work. Follow your current goal completion policy; do not use shell commands, files or workers.")
            c.startMaintenance()
            try await awaitCondition("short review after clear and restart", timeout: 180) {
                c.goalLedger(goal.id).contains { $0.authorID == owner && $0.body.contains("CLEAR_REVIEW_71") && $0.body.contains("42") } &&
                    c.goalWorkState(c.state.goals![0]) == .human && c.state.sessions.first(where: { $0.id == owner })?.activeTurn == nil
            }
            try await Task.sleep(for: .seconds(6))
            guard c.state.goals![0].status == "active", !c.state.goals![0].humanActions.isEmpty,
                  c.state.goals![0].completionEvidence.contains("42"),
                  c.state.receipts.filter({ $0.sessionID == owner && $0.operation == "turn/start" }).count == starts + 1,
                  c.state.receipts.filter({ $0.sessionID == owner && $0.operation == "turn/steer" }).count == steers,
                  c.state.supervisorUpdates?.contains(where: { $0.isHumanFeedback }) != true else {
                throw YmuxError.message("Clear/restart lost review policy, duplicated feedback, or failed acknowledgement")
            }
            print("PASS compact review after clear/restart: one start, no duplicate steer, inbox acknowledged, result and human review retained")
            c.stopMaintenance()
        }

        let evidence: Object = ["goal": goal.id, "checkpoint": checkpoint, "results": results, "calls": calls]
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("evidence.json"))
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("snapshot.json"))
        if !CommandLine.arguments.contains("--keep-ui") {
            try c.setGoalStatus(goal.id, status: "done")
            for sid in [owner, front] where c.state.sessions.first(where: { $0.id == sid })?.archived == false { try c.archive(sid) }
        }
        c.client.disconnect(); try c.host.stopOwned()
        try await awaitCondition("private clear-role host exit", timeout: 15) { !c.host.isRunning }
        print("CLEAR ROLES PASS " + root.path)
    }
}
