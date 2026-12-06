import Foundation
import YmuxCore

extension Probe {
    /// `--headless-claude [--restart DIR]`: a Claude lead with no UI, on the PTY terminal
    /// backend (step 4 of the remote plan). A throwaway workspace whose goal's lead is
    /// Claude Haiku, no Codex (its CLI path doesn't exist), and nothing on screen.
    ///
    /// The first run creates the goal and waits for the lead to connect, post with
    /// ymux_update_goal and finish its turn, then stops it. `--restart DIR` opens the same
    /// data again in a new process (a host restart), sends the goal a message and checks
    /// the lead resumes its conversation (`--resume`). Each step is timed; on a timeout the
    /// terminal's last text is printed, which shows a trust or login prompt.
    @MainActor static func headlessClaudeProbe() async throws {
        let args = CommandLine.arguments
        let restart = args.firstIndex(of: "--restart").flatMap { args.indices.contains($0 + 1) ? URL(fileURLWithPath: args[$0 + 1]) : nil }
        // YMUX_HEADLESS_PARENT puts the workspace elsewhere, for example in a folder Claude Code
        // hasn't been told to trust, to see what it shows with nobody at its terminal.
        let parent = ProcessInfo.processInfo.environment["YMUX_HEADLESS_PARENT"] ?? "/private/tmp"
        let root = restart ?? URL(fileURLWithPath: parent + "/ymux-headless-\(UUID().uuidString.prefix(8))")
        let project = root.appendingPathComponent("projects/Headless check")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.state.settings.executable = root.appendingPathComponent("no-codex-here").path
        c.discoverProjects()
        let backend = PTYTerminalBackend(model: c)
        c.terminals = backend
        let start = Date()
        func elapsed() -> String { String(format: "%.1f s", Date().timeIntervalSince(start)) }
        func tail(_ id: String?) -> String { id.flatMap { backend.process($0)?.text(characters: 1500) } ?? "(no terminal)" }
        func wait(_ what: String, seconds: TimeInterval, lead: () -> String?, _ done: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() {
                guard Date() < deadline else {
                    print("TIMEOUT \(what) after \(elapsed())\nLAST TERMINAL TEXT:\n\(tail(lead()))\nSTART PROBLEM: \(lead().flatMap { c.claudeStartProblems[$0] } ?? "-")")
                    let processes = c.state.sessions.compactMap { backend.process($0.id) }
                    backend.stopAll(); c.stopMaintenance()
                    // terminate() sends SIGKILL after its grace period: stay until they're gone.
                    let deadline = Date().addingTimeInterval(5)
                    while processes.contains(where: { !$0.hasExited }), Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
                    exit(1)
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            print("STEP \(what): \(elapsed())")
        }
        print("WORKSPACE \(root.path)")
        c.startMaintenance()

        if restart == nil {
            try await wait("Claude models loaded", seconds: 90, lead: { nil }) { c.availableModelChoices.contains { $0.provider == .claude } }
            print("CLAUDE MODELS " + c.availableModelChoices.filter { $0.provider == .claude }.map(\.id).joined(separator: ", "))
            let haikus = c.availableModelChoices.filter { $0.provider == .claude && $0.model.contains("haiku") }
            guard let haiku = (haikus.filter { $0.model.contains("5-5") }.isEmpty ? haikus : haikus.filter { $0.model.contains("5-5") }).min(by: { $0.effort.count < $1.effort.count }) else {
                print("FAIL no Claude Haiku in \(c.availableModelChoices.map(\.id))"); exit(1)
            }
            print("MODEL \(haiku.id)")
            let goal = try c.createGoal(title: "Headless check", detail: """
                This is a connectivity check of a headless ymux host. Do only this: call ymux_update_goal once on this goal \
                with ledger_message "HEADLESS_OK", work_state "human" and human_actions ["Confirm the headless check"]. \
                Don't read files, run commands or start workers.
                """, projectIDs: c.projects.prefix(1).map(\.id), modelChoice: haiku)
            print("GOAL \(goal.id)")
            func lead() -> String? { c.state.goals?.first { $0.id == goal.id }.map(\.managerID).flatMap { $0.isEmpty ? nil : $0 } }
            try await wait("lead process started", seconds: 60, lead: lead) { lead().map(backend.isRunning) == true }
            // YMUX_HEADLESS_RAW=<file> keeps the lead's raw terminal output, through a viewer.
            if let raw = ProcessInfo.processInfo.environment["YMUX_HEADLESS_RAW"], let id = lead() {
                while backend.process(id) == nil { try await Task.sleep(nanoseconds: 20_000_000) }
                FileManager.default.createFile(atPath: raw, contents: nil)
                let file = FileHandle(forWritingAtPath: raw)
                backend.process(id)?.attach { data in file?.write(data) }
            }
            try await wait("lead connected through the plugin", seconds: Double(ProcessInfo.processInfo.environment["YMUX_HEADLESS_CONNECT_TIMEOUT"] ?? "") ?? 90, lead: lead) { lead().map { c.claudeIsConnected($0) } == true }
            try await wait("lead posted HEADLESS_OK", seconds: 180, lead: lead) { c.goalLedger(goal.id).contains { $0.body.contains("HEADLESS_OK") && $0.authorID == lead() } }
            try await wait("turn completed", seconds: 120, lead: lead) {
                lead().flatMap { id in c.state.sessions.first { $0.id == id } }.map { $0.activeTurn == nil && $0.activity == "Idle" } == true
            }
            let id = lead()!
            print("POST " + (c.goalLedger(goal.id).last { $0.authorID == id }?.body ?? "-"))
            let pid = backend.process(id)!.pid
            print("ARGS " + commandLine(pid))
            c.stopMaintenance()
            let process = backend.process(id)!
            backend.stop(id)
            try await wait("stopped cleanly", seconds: 10, lead: { nil }) { process.hasExited }
            print("SESSION \(c.state.sessions.first { $0.id == id }!.lastOutcome ?? "-")")
            try c.persist("probe.headless_first"); c.flushSaves()
            print("PASS first run; restart with: ymux-probe --headless-claude --restart \(root.path)")
        } else {
            guard let goal = c.state.goals?.first(where: { $0.title == "Headless check" }) else { print("FAIL no goal"); exit(1) }
            func lead() -> String? { goal.managerID.isEmpty ? nil : goal.managerID }
            // Restoring sessions after a restart starts the lead again, resuming its conversation.
            try await wait("lead connected after restart", seconds: 120, lead: lead) { lead().map { c.claudeIsConnected($0) } == true }
            let id = lead()!
            print("ARGS " + commandLine(backend.process(id)!.pid))
            try c.sendGoalMessage(goal.id, text: "Call ymux_update_goal once on this goal with ledger_message \"HEADLESS_RESUMED: \" followed by the exact text you posted earlier in this conversation, keeping work_state human and the same action. Nothing else.")
            try await wait("lead posted HEADLESS_RESUMED", seconds: 180, lead: lead) { c.goalLedger(goal.id).contains { $0.body.contains("HEADLESS_RESUMED") && $0.authorID == lead() } }
            print("POST " + (c.goalLedger(goal.id).last { $0.body.contains("HEADLESS_RESUMED") && $0.authorID == id }?.body ?? "-"))
            try await wait("turn completed", seconds: 120, lead: lead) {
                c.state.sessions.first { $0.id == id }.map { $0.activeTurn == nil && $0.activity == "Idle" } == true
            }
            c.stopMaintenance()
            let process = backend.process(id)!
            backend.stop(id)
            try await wait("stopped cleanly", seconds: 10, lead: { nil }) { process.hasExited }
            try c.persist("probe.headless_restart"); c.flushSaves()
            print("PASS restart run")
        }
    }

    /// A process's command line, as `ps` shows it.
    static func commandLine(_ pid: Int32) -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps"); process.arguments = ["-o", "args=", "-p", String(pid)]
        process.standardOutput = output
        try? process.run(); process.waitUntilExit()
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
