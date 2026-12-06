import Foundation
import YmuxCore

extension Probe {
    @MainActor static func clearProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-clear-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/meta"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        try await c.connect()
        defer { c.client.disconnect(); try? c.host.stopOwned() }
        let project = c.projects[0]
        let id = try await c.createSession(projectID: project.id, title: "Issue 14 clear", workspace: project.path, manager: true, readOnly: true)
        try await c.send(id, text: "Reply exactly CLEAR_BASELINE. This is a brief coordination check; do not call tools.")
        try await waitFor("CLEAR_BASELINE", sessionID: id, coordinator: c)
        if !CommandLine.arguments.contains("--seed") {
            let original = c.state.sessions.first { $0.id == id }!.threadID
            let peer = try await c.createSession(projectID: project.id, title: "Same workspace peer", workspace: project.path, manager: true, readOnly: true)
            let peerThread = c.state.sessions.first { $0.id == peer }!.threadID
            let goal = try c.updateGoal(managerID: id, args: ["title": "Preserved goal", "human_actions": ["Review this fixture"]])
            try await c.prepareTerminal(id)
            let terminal = RPCClient()
            try await terminal.connect(endpoint: c.terminalEndpoint(id), token: c.host.token)
            defer { terminal.disconnect() }
            let reset = try await terminal.call("thread/start", ["cwd": "/", "developerInstructions": NSNull(), "dynamicTools": NSNull()])
            let newThread = string(object(reset["thread"])["id"])
            guard newThread != original, c.state.sessions.first(where: { $0.id == id })?.threadID == newThread,
                  c.state.sessions.first(where: { $0.id == peer })?.threadID == peerThread,
                  c.state.sessions.first(where: { $0.id == id })?.previousThreadIDs == [original],
                  c.state.goals?.contains(where: { $0.id == goal.id && $0.managerID == id }) == true,
                  string(reset["cwd"]) == project.path, string(object(reset["sandbox"])["type"]) == "readOnly",
                  string(reset["approvalPolicy"]) == "on-request" else { throw YmuxError.message("Clear lost session identity, goal or permissions") }
            print("PASS reset replaces only its session thread, retaining goal/previous thread/workspace/read-only/on-request")
            _ = try await terminal.call("turn/start", ["threadId": newThread, "input": [["type": "text", "text": "Brief coordination check: state your role, call ymux_list_goals exactly once, then reply CLEAR_MANAGER_OK and the preserved goal title. No other tools or work."]]])
            try await waitFor("CLEAR_MANAGER_OK", sessionID: id, coordinator: c)
            guard c.state.sessions.first(where: { $0.id == id })!.latestOutput.contains("Preserved goal"), !c.state.toolResults.isEmpty else { throw YmuxError.message("Fresh manager cannot read owned goals") }
            print("PASS fresh terminal turn uses manager goal tools and routes output to same ymux session")
            _ = try await terminal.call("thread/unsubscribe", ["threadId": newThread])
            terminal.disconnect()
            try await c.send(id, text: "Reply AFTER_TERMINAL_DETACH only, no tools.")
            try await waitFor("AFTER_TERMINAL_DETACH", sessionID: id, coordinator: c)
            try await c.restartHost()
            guard c.state.sessions.first(where: { $0.id == id })?.threadID == newThread else { throw YmuxError.message("Restart restored the old conversation") }
            try await c.send(id, text: "Brief check: call ymux_list_goals exactly once, then reply CLEAR_RESTART_OK. No other tools or work.")
            try await waitFor("CLEAR_RESTART_OK", sessionID: id, coordinator: c)
            print("PASS terminal detach preserves coordinator subscription; host restart retains new conversation and tools")
            try await c.prepareTerminal(id)
            let questionThread = c.state.sessions.first { $0.id == id }!.threadID
            let resumed = try await c.client.call("thread/resume", ["threadId": questionThread])
            _ = try await c.client.call("turn/start", ["threadId": questionThread, "collaborationMode": ["mode": "plan", "settings": ["model": string(resumed["model"])]], "input": [["type": "text", "text": "This is a user-input transport check. Call request_user_input exactly once to ask which color, Blue or Green. No other tools. After my answer reply CLEAR_ANSWER_OK."]]])
            try await awaitCondition("pending question before terminal attach", timeout: 90) { !c.attention.isEmpty }
            let answering = RPCClient()
            answering.onRequest = { wireID, method, params in
                guard method == "item/tool/requestUserInput" else { await answering.reject(wireID, message: "Fixture does not grant approvals"); return }
                var answers: Object = [:]
                for question in params["questions"] as? [Object] ?? [] { answers[string(question["id"])] = ["answers": ["Blue"]] }
                try? await answering.respond(wireID, result: ["answers": answers])
            }
            try await answering.connect(endpoint: c.terminalEndpoint(id), token: c.host.token)
            _ = try await answering.call("thread/resume", ["threadId": questionThread])
            try await waitFor("CLEAR_ANSWER_OK", sessionID: id, coordinator: c)
            guard c.attention.isEmpty else { throw YmuxError.message("Terminal answer did not resolve coordinator attention") }
            answering.disconnect()
            print("PASS pending human question replays on terminal attach and answer resolves through coordinator")
            try c.setGoalStatus(goal.id, status: "done")
            let blankTerminal = RPCClient()
            try await blankTerminal.connect(endpoint: c.terminalEndpoint(id), token: c.host.token)
            _ = try await blankTerminal.call("thread/start", [:]); blankTerminal.disconnect()
            try await c.restartHost()
            try await c.prepareTerminal(id)
            guard c.errorMessage == nil, c.state.sessions.first(where: { $0.id == id })?.activity == "Idle" else { throw YmuxError.message("Blank clear did not recover") }
            // Codex does not persist a rollout until the first turn. The app
            // composer initializes that blank conversation before TUI resume.
            try await c.send(id, text: "Brief check: call ymux_list_projects exactly once, then reply BLANK_CLEAR_RESTART_OK. No other tools or work.")
            try await waitFor("BLANK_CLEAR_RESTART_OK", sessionID: id, coordinator: c)
            try await c.prepareTerminal(id)
            _ = try c.embeddedTerminalCommand(id)
            let blankThread = c.state.sessions.first { $0.id == id }!.threadID
            try await blankTerminal.connect(endpoint: c.terminalEndpoint(id), token: c.host.token)
            _ = try await blankTerminal.call("thread/resume", ["threadId": blankThread])
            blankTerminal.disconnect()
            print("PASS blank clear recovers after restart; first app instruction initializes manager tools and terminal resume")
        }
        print("SEEDED \(root.path) SESSION \(id)")
        try root.path.write(toFile: "/private/tmp/ymux-issue14-root", atomically: true, encoding: .utf8)
    }
}
