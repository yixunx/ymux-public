import Foundation
import YmuxCore

extension Probe {
    /// An ordinary file question, with an available worker, must not require a relay.
    @MainActor static func ownerRepliesProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-owner-replies-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/fixture")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try "# Fixture\nThe launch color is amber. The count is 37.\n".write(to: project.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("DATA " + root.path)
        let front = try await c.createSession(projectID: project.path, title: "Goal manager", workspace: project.path, manager: true, readOnly: true)
        let goal = try c.createGoal(title: "Read the fixture", detail: "Answer questions about README.md in this project. Keep the goal open for follow-up questions, with work_state=human and human_actions=[Ask another question] after answering in its discussion.", projectIDs: [project.path], workState: .human, humanAction: "Ask another question")
        for _ in 0..<5 { await Task.yield() }
        let owner: String
        owner = try await c.createSession(projectID: project.path, title: "Goal · Read the fixture", workspace: project.path, manager: true, readOnly: true, parentID: front, coordinatorGoalID: goal.id, coordinatorGeneration: 1)
        c.state.goals?[0].managerID = owner; c.state.goals?[0].coordinatorGeneration = 1
        let worker = try await c.createSession(projectID: project.path, title: "Available fixture reader", workspace: project.path, manager: false, readOnly: true, parentID: owner)
        try c.assignGoal(worker, goalID: goal.id, managerID: owner, expectedRevision: 0)
        try c.persist("probe.owner_replies_seed")
        let binding = c.state.sessions.first { $0.id == owner }!.threadID
        let originalRequest = c.client.onRequest
        var calls: [Object] = []
        c.client.onRequest = { id, method, params in
            if method == "item/tool/call" { calls.append(["thread": string(params["threadId"]), "tool": string(params["tool"]), "arguments": object(params["arguments"])]) }
            await originalRequest?(id, method, params)
        }
        c.startMaintenance()
        let observe = CommandLine.arguments.contains("--observe-owner-replies")
        for phase in observe ? ["baseline"] : ["fresh", "restart"] {
            if phase == "restart" { try await c.restartHost() }
            let receiptCount = c.state.receipts.count
            calls = []
            try c.postGoalLedgerReply(goal.id, text: "Please read README.md and tell me the launch color and count in the discussion. Include OWNER_REPLY_\(phase.uppercased()) in your answer.", action: phase == "restart" ? "Ask another question" : nil)
            try await awaitCondition("owner answers " + phase, timeout: 180) {
                c.goalLedger(goal.id).contains { $0.authorID == owner && $0.body.contains("OWNER_REPLY_" + phase.uppercased()) } && c.state.sessions.allSatisfy { $0.activeTurn == nil }
            }
            let turns = c.state.receipts.dropFirst(receiptCount).filter { $0.operation == "turn/start" || $0.operation == "turn/steer" }
            let relays = calls.filter { ["ymux_start_worker", "ymux_send_instruction", "ymux_reuse_worker", "ymux_message_goal"].contains(string($0["tool"])) }
            let result: Object = ["phase": phase, "calls": calls, "turn_sessions": turns.map(\.sessionID), "operations": turns.map(\.operation), "relay_calls": relays.count, "owner": owner, "front": front, "worker": worker]
            try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent(phase + ".json"))
            print("\(phase): starts=\(turns.filter { $0.operation == "turn/start" }.count), steers=\(turns.filter { $0.operation == "turn/steer" }.count), relay calls=\(relays.count)")
            if !observe {
                guard relays.isEmpty, turns.filter({ $0.operation == "turn/start" }).count == 1, turns.allSatisfy({ $0.sessionID == owner }),
                      c.state.sessions.count == 3, c.state.sessions.first(where: { $0.id == owner })?.threadID == binding,
                      c.state.sessions.first(where: { $0.id == front })?.intent.isEmpty == true,
                      c.state.supervisorUpdates?.contains(where: { $0.sourceID == "human" }) != true else { throw YmuxError.message("Goal reply used a relay or changed its owner conversation") }
            }
        }
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("evidence.json"))
        print("OWNER REPLIES \(observe ? "OBSERVED" : "PROBE PASS") " + root.path)
    }
}
