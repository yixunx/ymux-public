import Foundation
import YmuxCore

extension Probe {
    /// #168: a reply reaches an idle lead in its prompt while a worker report is
    /// pending; the lead reads its inbox for the report, acknowledges it and
    /// updates the goal at the revision that read gave.
    @MainActor static func pendingWorkReplyProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-pending-reply-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/fixture")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try "# Fixture\nThe launch color is amber.\n".write(to: project.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("DATA " + root.path)
        await c.refreshModelCatalog()
        let choice = try cheapCodexChoice(c.availableModelChoices, preferred: nil)
        print("MODEL \(choice.model) \(choice.effort)")
        let front = try await c.createSession(projectID: project.path, title: "Goal manager", workspace: project.path, manager: true, readOnly: true, modelChoice: choice)
        let goal = try c.createGoal(title: "Read the fixture", detail: "Answer questions about README.md in this project. Keep the goal open for follow-up questions, with work_state=human and human_actions=[Ask another question] after answering in its discussion.", projectIDs: [project.path], workState: .human, humanAction: "Ask another question", modelChoice: choice)
        for _ in 0..<5 { await Task.yield() }
        let owner = try await c.createSession(projectID: project.path, title: "Goal · Read the fixture", workspace: project.path, manager: true, readOnly: true, parentID: front, coordinatorGoalID: goal.id, coordinatorGeneration: 1, modelChoice: choice)
        c.state.goals?[0].managerID = owner; c.state.goals?[0].coordinatorGeneration = 1
        let worker = try await c.createSession(projectID: project.path, title: "Build checker", workspace: project.path, manager: false, readOnly: true, parentID: owner, select: false, modelChoice: choice)
        try c.assignGoal(worker, goalID: goal.id, managerID: owner, expectedRevision: 0)
        _ = try c.sendMessage(from: worker, to: owner, text: "Build check finished: all 12 tests pass.")
        try c.persist("probe.pending_reply_seed")
        let originalRequest = c.client.onRequest
        var calls: [Object] = []
        c.client.onRequest = { id, method, params in
            if method == "item/tool/call" { calls.append(["tool": string(params["tool"]), "arguments": object(params["arguments"])]) }
            await originalRequest?(id, method, params)
        }
        let receiptCount = c.state.receipts.count
        try c.postGoalLedgerReply(goal.id, text: "What is the launch color in README.md? Answer in the discussion, include PENDING_REPLY_OK, and say how many tests the build check passed.")
        c.startMaintenance()
        try await awaitCondition("lead answers", timeout: 300) {
            c.goalLedger(goal.id).contains { $0.authorID == owner && $0.body.contains("PENDING_REPLY_OK") } && c.state.sessions.allSatisfy { $0.activeTurn == nil }
        }
        let turns = c.state.receipts.dropFirst(receiptCount).filter { $0.operation == "turn/start" || $0.operation == "turn/steer" }
        let answer = c.goalLedger(goal.id).last { $0.authorID == owner && $0.body.contains("PENDING_REPLY_OK") }?.body ?? ""
        let tools = calls.map { string($0["tool"]) }
        let goalNow = c.state.goals!.first { $0.id == goal.id }!
        let result: Object = ["model": choice.model, "turns": turns.map { ["op": $0.operation, "session": $0.sessionID, "detail": $0.detail] }, "tools": tools, "answer": answer,
                              "inbox_left": (c.state.supervisorUpdates ?? []).filter { $0.managerID == owner }.map(\.detail),
                              "events": (goalNow.reviewEvents ?? []).map { ["reason": $0.reason, "delivery": $0.delivery] }]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("result.json"))
        let first = turns.first?.detail ?? ""
        let readInbox = tools.firstIndex(of: "ymux_read_inbox"), update = tools.lastIndex(of: "ymux_update_goal")
        print("turns=\(turns.map(\.operation)) tools=\(tools)")
        print("answer: " + answer.prefix(300))
        guard first.contains("<user_reply"), first.contains("Also waiting for you"), turns.allSatisfy({ $0.sessionID == owner }),
              let readInbox, let update, readInbox < update,
              answer.localizedCaseInsensitiveContains("amber"), answer.contains("12"),
              (c.state.supervisorUpdates ?? []).filter({ $0.managerID == owner }).isEmpty,
              (goalNow.reviewEvents ?? []).allSatisfy({ $0.delivery == "consumed" }) else {
            throw YmuxError.message("Pending-work reply probe failed; see " + root.appendingPathComponent("result.json").path)
        }
        print("PENDING WORK REPLY PROBE PASS " + root.path)
    }
}
