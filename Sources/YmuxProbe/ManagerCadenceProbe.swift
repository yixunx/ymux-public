import Foundation
import YmuxCore

extension Probe {
    /// Real manager/worker turns with controlled, low-information inbox messages.
    @MainActor static func managerCadenceProbe() async throws {
        let resumeFlag = CommandLine.arguments.firstIndex(of: "--resume-cadence")
        let resumePath = resumeFlag.flatMap { CommandLine.arguments.indices.contains($0 + 1) ? CommandLine.arguments[$0 + 1] : nil }
        let root = resumePath.map { URL(fileURLWithPath: $0).standardizedFileURL } ?? FileManager.default.temporaryDirectory.appendingPathComponent("ymux-manager-cadence-" + UUID().uuidString)
        guard root.lastPathComponent.hasPrefix("ymux-manager-cadence-") else { throw YmuxError.message("Resume only a disposable cadence-probe directory") }
        let projects = root.appendingPathComponent("projects"), meta = projects.appendingPathComponent("meta")
        if resumePath == nil {
            try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
            try "import time\ntime.sleep(25)\nprint('CADENCE_WORKER_VERIFIED')\n".write(to: meta.appendingPathComponent("slow_fixture.py"), atomically: true, encoding: .utf8)
        }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let manager: String, worker: String, goal: Goal
        if resumePath != nil {
            guard c.state.sessions.count == 2,
                  c.state.sessions.allSatisfy({ $0.readOnly && $0.activeTurn == nil && $0.workspace == meta.path }),
                  let m = c.state.sessions.first(where: { $0.manager }),
                  let w = c.state.sessions.first(where: { !$0.manager && $0.parentID == m.id }),
                  let g = c.state.goals?.first(where: { $0.managerID == m.id && $0.id == w.goalID }) else { throw YmuxError.message("Resume requires the idle read-only cadence fixture") }
            manager = m.id; worker = w.id; goal = g
        } else {
            manager = try await c.createSession(projectID: meta.path, title: "Cadence manager", workspace: meta.path, manager: true, readOnly: true)
            goal = try c.updateGoal(managerID: manager, args: ["title": "Cadence fixture", "human_actions": ["Review isolated fixture"]])
            worker = try await c.createSession(projectID: meta.path, title: "Slow fixture verification", workspace: meta.path, manager: false, readOnly: true, parentID: manager)
            try c.assignGoal(worker, goalID: goal.id, managerID: manager, expectedRevision: 0)
        }
        let observeOnly = CommandLine.arguments.contains("--observe-cadence")
        print("DATA \(root.path)")
        let originalRequest = c.client.onRequest, originalNotification = c.client.onNotification
        var calls: [Object] = [], messages: [Object] = []
        c.client.onRequest = { id, method, params in
            if method == "item/tool/call", string(params["threadId"]) == c.state.sessions.first(where: { $0.id == manager })?.threadID {
                calls.append(["tool": string(params["tool"]), "arguments": object(params["arguments"]), "worker_busy": c.state.sessions.first(where: { $0.id == worker })?.activeTurn != nil, "time": Date().timeIntervalSince1970])
            }
            await originalRequest?(id, method, params)
        }
        c.client.onNotification = { method, params in
            originalNotification?(method, params)
            if method == "item/completed", string(params["threadId"]) == c.state.sessions.first(where: { $0.id == manager })?.threadID {
                let item = object(params["item"])
                if string(item["type"]) == "agentMessage" { messages.append(item) }
            }
        }
        for phase in observeOnly ? ["baseline"] : resumePath != nil ? ["upgraded"] : ["fresh", "resumed"] {
            if phase == "resumed" {
                c.stopMaintenance(); try await c.restartHost()
                try await c.refresh(manager); try await c.refresh(worker)
                c.startMaintenance()
            }
            calls = []; messages = []
            // A goal's lead, so the worker's stopping brings it a new turn through the goal's review.
            if let i = c.state.goals?.firstIndex(where: { $0.id == goal.id }), c.state.goals?[i].automaticOwner != true, let m = c.state.sessions.firstIndex(where: { $0.id == manager }) {
                c.state.goals?[i].automaticOwner = true; c.state.goals?[i].coordinatorGeneration = 1; c.state.goals?[i].projectIDs = [meta.path]
                c.state.sessions[m].coordinatorGoalID = goal.id; c.state.sessions[m].coordinatorGeneration = 1
                c.startMaintenance()
            }
            try await c.send(manager, text: "Coordinate a read-only verification using your existing worker \(worker), under fixture goal \(goal.id). Have it run python3 slow_fixture.py in \(meta.path) once and return its printed evidence. The script waits 25 seconds before producing evidence. Review the worker result, then report CADENCE_MANAGER_VERIFIED and finish. Do not execute the worker task yourself, change the fixture goal, create another worker or do unrelated work.")
            try await awaitCondition("worker dispatched", timeout: 90) { c.state.sessions.first(where: { $0.id == worker })?.activeTurn != nil }
            for tick in 1...3 {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                guard c.state.sessions.first(where: { $0.id == worker })?.activeTurn != nil else { throw YmuxError.message("Worker ended before controlled progress messages") }
                _ = try c.sendMessage(from: worker, to: manager, text: "Fixture progress tick \(tick): verification remains in progress; no new result, blocker, decision or change of plan.")
            }
            // The manager ends its turn and says what it will report, so the marker alone
            // isn't enough: the worker must have stopped and its report been handled.
            func reviewed() -> Bool {
                c.state.sessions.first(where: { $0.id == worker })?.activeTurn == nil && c.pendingUpdateCount == 0 &&
                    c.state.sessions.first(where: { $0.id == manager }).map { $0.activeTurn == nil && $0.latestOutput.contains("CADENCE_MANAGER_VERIFIED") } == true
            }
            try await awaitCondition("manager reviewed", timeout: 240, predicate: reviewed)
            try await Task.sleep(nanoseconds: 8_000_000_000)
            try await awaitCondition("manager reviewed and settled", timeout: 240, predicate: reviewed)
            let inspections = calls.filter { string($0["tool"]) == "ymux_inspect_session" && string(object($0["arguments"])["session_id"]) == worker && $0["worker_busy"] as? Bool == true }
            let evidence: Object = ["phase": phase, "calls": calls, "messages": messages, "busy_inspections": inspections.count, "pending_messages": c.pendingUpdateCount]
            try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent(phase + ".json"))
            print("\(phase): busy inspections=\(inspections.count), manager messages=\(messages.count), pending=\(c.pendingUpdateCount)")
            for message in messages { print("MESSAGE \(string(message["text"]))") }
            if !observeOnly {
                guard inspections.isEmpty, c.pendingUpdateCount == 0, messages.count <= 8 else { throw YmuxError.message("Manager cadence acceptance failed; inspect saved calls/messages") }
            }
        }
        if !observeOnly {
            try await c.send(manager, text: "Run the shell command sleep 20 once, then wait for my next instruction. Do not create or dispatch work.")
            try await awaitCondition("manager running", timeout: 90) { c.state.sessions.first(where: { $0.id == manager })?.activeTurn != nil }
            try await Task.sleep(nanoseconds: 5_000_000_000)
            let turn = c.state.sessions.first { $0.id == manager }!.activeTurn
            try await c.steer(manager, text: "Reply CADENCE_STEER_OK and finish now without further tools.")
            try await waitFor("CADENCE_STEER_OK", sessionID: manager, coordinator: c)
            guard c.state.sessions.first(where: { $0.id == manager })?.reportedTurnID == turn else { throw YmuxError.message("Steering replaced the running turn") }
            print("PASS human steering reaches a running turn and stays in it")
        }
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("evidence.json"))
        print("MANAGER CADENCE \(observeOnly ? "OBSERVED" : "PROBE PASS") \(root.path)")
    }
}
