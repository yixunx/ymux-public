import Foundation
import YmuxCore

extension Probe {
    /// `--manager-discussion codex|claude` (#280): a real goal manager on a private host
    /// (Codex) or the headless PTY backend (Claude Haiku), in a throwaway workspace. It
    /// checks that the goal manager's discussion records the user's messages (its page's
    /// path and its terminal) and the manager's answers, that Clear starts a new
    /// conversation and empties the discussion, that a repeated clear request does
    /// nothing, and that `/clear` in the terminal empties it too.
    @MainActor static func managerDiscussionProbe() async throws {
        let claude = CommandLine.arguments.contains("claude")
        let root = URL(fileURLWithPath: "/private/tmp/ymux-manager-discussion-\(UUID().uuidString.prefix(8))")
        let project = root.appendingPathComponent("projects/Manager check")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        if claude { c.state.settings.executable = root.appendingPathComponent("no-codex-here").path }
        c.discoverProjects()
        let backend = PTYTerminalBackend(model: c)
        c.terminals = backend
        let start = Date()
        var failures = 0
        func elapsed() -> String { String(format: "%.1f s", Date().timeIntervalSince(start)) }
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
        func wait(_ what: String, seconds: TimeInterval, _ done: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() {
                guard Date() < deadline else { throw YmuxError.message("Timed out after \(elapsed()): \(what)") }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            print("STEP \(what): \(elapsed())")
        }
        func summary() -> String { c.managerDiscussion.map { "\($0.kind)[\($0.authorID == "human" ? "you" : "mgr")]:\($0.body.prefix(40))" }.joined(separator: " | ") }
        print("WORKSPACE \(root.path)")
        var manager = ""
        defer {
            let processes = c.state.sessions.compactMap { backend.process($0.id) }
            backend.stopAll(); c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned()
            // terminate() sends SIGKILL after its grace period: stay until they're gone.
            let deadline = Date().addingTimeInterval(5)
            while processes.contains(where: { !$0.hasExited }), Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        }
        if claude {
            c.startMaintenance()
            try await wait("Claude models loaded", seconds: 90) { c.availableModelChoices.contains { $0.provider == .claude } }
        } else {
            try await c.connect()
            await c.refreshModelCatalog()
        }
        let choices = c.availableModelChoices.filter { $0.provider == (claude ? .claude : .codex) }
        let cheap = claude ? choices.filter { $0.model.contains("haiku") }.min { $0.effort.count < $1.effort.count }
                           : choices.first { $0.effort == "low" && $0.model.contains("luna") } ?? choices.first { $0.effort == "low" }
        guard let cheap else { throw YmuxError.message("No cheap model in \(choices.map(\.id))") }
        print("MODEL \(cheap.id)")
        manager = try await c.createSession(projectID: c.projects[0].id, title: "Goal manager", workspace: project.path, manager: true, modelChoice: cheap)
        func session() -> Session? { c.state.sessions.first { $0.id == manager } }
        func idle() -> Bool { session().map { $0.activeTurn == nil && $0.activity == "Idle" } == true }
        if claude {
            // Claude Code starts when ymux first needs it.
            _ = try await c.refresh(manager)
            try await wait("manager connected", seconds: 120) { c.claudeIsConnected(manager) && idle() }
        }

        _ = try await c.messageGoalManager("This is a ymux check. Reply with exactly MGR_ONE and nothing else. Don't call tools.")
        try await wait("first answer", seconds: 180) { idle() && c.managerDiscussion.contains { $0.body.contains("MGR_ONE") } }
        print("DISCUSSION " + summary())
        check(c.managerDiscussion.count == 2 && c.managerDiscussion[0].authorID == "human" && c.managerDiscussion[1].kind == "message" && c.managerDiscussion[1].authorID == manager,
              "the page's message and the manager's answer are recorded")

        let thread = session()!.threadID
        let cleared = try await c.clearGoalManager(requestID: "probe-clear-1")
        try await wait("clear settled", seconds: 30) { idle() }
        check(cleared && c.managerDiscussion.isEmpty && c.view.managerDiscussionClears == 1, "Clear empties the discussion")
        check(try await c.clearGoalManager(requestID: "probe-clear-1") == false && c.view.managerDiscussionClears == 1, "a repeated clear request does nothing")

        _ = try await c.messageGoalManager("This is a ymux check. What exact word did I ask you to reply with earlier in this conversation? If there was no earlier request, reply exactly MGR_FRESH. Don't call tools.")
        try await wait("answer after clear", seconds: 180) { idle() && c.managerDiscussion.count >= 2 }
        print("DISCUSSION " + summary())
        check(c.managerDiscussion.count == 2 && c.managerDiscussion[1].body.contains("MGR_FRESH"), "the manager starts fresh after Clear")
        // Claude Code reports the new conversation's ID with its next turn.
        check(session()!.threadID != thread && session()!.previousThreadIDs?.contains(thread) == true, "Clear started a new conversation and kept the old one in history")

        // The terminal: a typed message is the user's, and /clear empties the discussion.
        if claude {
            guard let process = backend.process(manager) else { throw YmuxError.message("No Claude terminal") }
            process.write(Data("This is a ymux check. Reply with exactly MGR_TERM and nothing else.".utf8))
            try await Task.sleep(nanoseconds: 500_000_000); process.write(Data("\r".utf8))
            try await wait("terminal answer", seconds: 180) { idle() && c.managerDiscussion.contains { $0.body.contains("MGR_TERM") && $0.authorID == manager } }
            print("DISCUSSION " + summary())
            check(c.managerDiscussion.contains { $0.authorID == "human" && $0.body.contains("Reply with exactly MGR_TERM") }, "a message typed in the terminal is recorded as the user's")
            process.write(Data("/clear".utf8)); try await Task.sleep(nanoseconds: 500_000_000); process.write(Data("\r".utf8))
            try await wait("terminal /clear", seconds: 30) { c.view.managerDiscussionClears == 2 }
            check(c.managerDiscussion.isEmpty, "/clear in the terminal empties the discussion")
        } else {
            try await c.prepareTerminal(manager)
            let terminal = RPCClient()
            try await terminal.connect(endpoint: c.terminalEndpoint(manager), token: c.host.token)
            defer { terminal.disconnect() }
            _ = try await terminal.call("turn/start", ["threadId": session()!.threadID, "input": [["type": "text", "text": "This is a ymux check. Reply with exactly MGR_TERM and nothing else. Don't call tools."]]])
            try await wait("terminal answer", seconds: 180) { idle() && c.managerDiscussion.contains { $0.body.contains("MGR_TERM") && $0.authorID == manager } }
            print("DISCUSSION " + summary())
            check(c.managerDiscussion.contains { $0.authorID == "human" && $0.body.contains("Reply with exactly MGR_TERM") }, "a message typed in the terminal is recorded as the user's")
            _ = try await terminal.call("thread/start", ["cwd": "/", "developerInstructions": NSNull(), "dynamicTools": NSNull()])
            check(c.managerDiscussion.isEmpty && c.view.managerDiscussionClears == 2, "/clear in the terminal empties the discussion")
        }
        print(failures == 0 ? "ALL PASS (\(elapsed()))" : "FAILURES \(failures)")
        if failures > 0 { exit(1) }
    }
}
