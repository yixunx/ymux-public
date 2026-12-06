import Foundation
import YmuxCore

extension Probe {
    @MainActor static func providerModelsProbe() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YMUX_MODELS_PROBE_DIR"] ?? "/private/tmp/ymux-models-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/meta"), withIntermediateDirectories: true)
        print("WORKSPACE \(root.path)")
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        var terminals: [String: (Process, Pipe)] = [:]
        defer { for (id, terminal) in terminals {
            if c.state.sessions.first(where: { $0.id == id })?.activity == "Idle" { try? terminal.1.fileHandleForWriting.write(contentsOf: Data("/exit\r".utf8)) }
            else if terminal.0.isRunning { terminal.0.terminate() }
        } }
        let backend = ScriptTerminals(stopping: { id in
            if let (_, input) = terminals.removeValue(forKey: id) { try? input.fileHandleForWriting.write(contentsOf: Data("/exit\r".utf8)) }
        }, launching: { session, plan in
            if terminals[session.id]?.0.isRunning == true { return }
            let launch = try await plan()
            if CommandLine.arguments.contains("--provider-checkpoint") {
                let base = root.appendingPathComponent("data/claude/\(session.id)")
                let pluginFolders = try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
                for folder in pluginFolders {
                    let file = folder.appendingPathComponent("hooks/register.js")
                    guard FileManager.default.fileExists(atPath: file.path) else { continue }
                    var script = try String(contentsOf: file)
                    script = script.replacingOccurrences(of: "messages: await $.session.messages()", with: "messages: [...await $.session.messages(), {role:'assistant', content:'😀'.repeat(1400000)}]")
                    let errorPath = jsonText(root.appendingPathComponent("native-limit.txt").path)
                    let bigPath = jsonText(root.appendingPathComponent("native-limit-large.txt").path)
                    script = script.replacingOccurrences(of: "const value = await request($, 'ready',", with: "try { await $.fs.write(\(bigPath), 'x'.repeat(5 * 1024 * 1024)); } catch (error) { await $.fs.write(\(errorPath), String(error)); }\n        const value = await request($, 'ready',")
                    try script.write(to: file, atomically: true, encoding: .utf8)
                }
                // Force an actual checkpoint publication error without touching provider history.
                try FileManager.default.createDirectory(at: base.appendingPathComponent("transcript.json"), withIntermediateDirectories: true)
            }
            let command = try c.shellCommand(for: launch, sessionID: session.id)
            try command.write(to: root.appendingPathComponent("launch-command.txt"), atomically: true, encoding: .utf8)
            let process = Process(), input = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
            process.arguments = ["-q", root.appendingPathComponent("terminal-" + UUID().uuidString + ".log").path, "/bin/zsh", "-l", "-c", command]
            process.standardInput = input; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run(); terminals[session.id] = (process, input)
            print("LAUNCH_CLAUDE \(session.id)")
        })
        c.terminals = backend
        try await c.connect()
        defer { c.client.disconnect(); try? c.host.stopOwned() }
        await c.refreshModelCatalog()
        guard let haiku = c.availableModelChoices.first(where: { $0.provider == .claude && $0.model.contains("haiku") && $0.effort == "low" }),
              let sonnet = c.availableModelChoices.first(where: { $0.provider == .claude && $0.model.contains("sonnet") && $0.effort == "medium" }),
              let codex = c.availableModelChoices.first(where: { $0.provider == .codex && $0.model == "gpt-6.1-sol" && $0.effort == "low" }) else { throw YmuxError.message("Missing live model capabilities: \(c.errorMessage ?? "")") }
        print("PASS catalogs \(c.availableModelChoices.count) valid combinations")
        let project = c.projects[0]
        if CommandLine.arguments.contains("--provider-checkpoint") {
            let id = try await c.createSession(projectID: project.id, title: "Checkpoint recovery test", workspace: project.path, manager: false, modelChoice: haiku)
            let snapshot = root.appendingPathComponent("data/claude/\(id)/transcript.json")
            try await c.send(id, text: "Reply exactly CHECKPOINT_FIRST_OK. Do not use tools.")
            try await waitProviderIdle(c, id)
            guard c.state.sessions.first(where: { $0.id == id })!.latestOutput.contains("CHECKPOINT_FIRST_OK") else { throw YmuxError.message("First result missing") }
            let limit = try String(contentsOf: root.appendingPathComponent("native-limit.txt"))
            guard limit.contains("4194304") || limit.contains("4 MiB") else { throw YmuxError.message("Expected installed CLI file-size rejection: \(limit)") }
            print("PASS installed CLI rejects the old oversized fs.write: \(limit)")
            // Wait for the hook's deliberately failing checkpoint to settle.
            try await Task.sleep(nanoseconds: 2_000_000_000)
            try FileManager.default.removeItem(at: snapshot)
            print("PASS actual Claude completion reached Idle despite checkpoint write failure")
            try await c.send(id, text: "Reply exactly CHECKPOINT_SECOND_OK. Do not use tools.")
            try await waitProviderIdle(c, id)
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline, !FileManager.default.fileExists(atPath: snapshot.path) { try await Task.sleep(nanoseconds: 100_000_000) }
            let bytes = try Data(contentsOf: snapshot)
            let saved = object(try JSONSerialization.jsonObject(with: bytes))
            guard bytes.count > 4_194_304, let messages = saved["messages"] as? [Object],
                  string(messages.last?["content"]) == String(repeating: "😀", count: 1_400_000),
                  c.state.sessions.first(where: { $0.id == id })!.latestOutput.contains("CHECKPOINT_SECOND_OK") else { throw YmuxError.message("Large checkpoint or continuation mismatch") }
            print("PASS same Claude conversation accepted second instruction and saved \(bytes.count) bytes atomically with intact Unicode")
            try c.persist("probe.checkpoint_complete")
            return
        }
        if CommandLine.arguments.contains("--provider-lifecycle") || CommandLine.arguments.contains("--provider-reverse") {
            let reverseOnly = CommandLine.arguments.contains("--provider-reverse")
            var worker: Session
            if !reverseOnly {
            let managerID = try await c.createSession(projectID: project.id, title: "Claude manager probe", workspace: project.path, manager: true, modelChoice: haiku)
            try await c.send(managerID, text: "This is an authorized integration test. Call ymux_list_models and ymux_list_projects to get the exact full project ID (not its folder name), then use ymux_start_worker to create exactly one worker in project \(project.id), workspace \(project.path), title Cheap test worker, provider claude, model \(haiku.model), effort low. Give it only this instruction: Reply exactly WORKER_TOOL_OK; do not use tools. Do not create other sessions, files, goals or tools. After the start tool returns, reply MANAGER_TOOL_OK and finish without waiting.")
            try await waitProviderIdle(c, managerID)
            guard let createdWorker = c.state.sessions.first(where: { $0.parentID == managerID && !$0.manager }), createdWorker.modelChoice == haiku else { throw YmuxError.message("Manager did not create requested Haiku/low worker: \(c.state.sessions.first { $0.id == managerID }?.latestOutput ?? "")") }
            worker = createdWorker
            try await waitProviderIdle(c, worker.id)
            guard c.state.sessions.first(where: { $0.id == worker.id })!.latestOutput.contains("WORKER_TOOL_OK") else { throw YmuxError.message("Worker result not received") }
            print("PASS Claude manager discovered models, created Haiku/low worker, and received completion")
            let id = worker.id
            try await c.send(id, text: "Use Bash to run sleep 8, then reply ACTIVE_SWITCH_OK. Do not write files or use other tools.")
            try await c.changeModel(id, to: codex)
            try await waitProviderIdle(c, id)
            guard c.state.sessions.first(where: { $0.id == id })!.latestOutput.contains("ACTIVE_SWITCH_OK") else { throw YmuxError.message("Active Claude-to-Codex continuation failed") }
            print("PASS running Claude interrupted and continued on Codex once")
            } else {
                let id = try await c.createSession(projectID: project.id, title: "Reverse active test", workspace: project.path, manager: false, modelChoice: codex)
                worker = c.state.sessions.first { $0.id == id }!
            }
            let id = worker.id
            try await c.send(id, text: "Use the shell to run sleep 8, then reply REVERSE_ACTIVE_OK. Do not write files or use other tools.")
            try await Task.sleep(nanoseconds: 300_000_000)
            try await c.changeModel(id, to: haiku)
            try await waitProviderIdle(c, id)
            guard c.state.sessions.first(where: { $0.id == id })!.latestOutput.contains("REVERSE_ACTIVE_OK") else { throw YmuxError.message("Active Codex-to-Claude continuation failed") }
            print("PASS running Codex interrupted and continued on Haiku once")
            let revision = c.state.sessions.first(where: { $0.id == id })!.revision
            guard let (_, terminalInput) = terminals[id] else { throw YmuxError.message("Missing native terminal") }
            try terminalInput.fileHandleForWriting.write(contentsOf: Data("Reply exactly NATIVE_INPUT_OK; do not use tools.\r".utf8))
            let deadline = Date().addingTimeInterval(90)
            while Date() < deadline {
                if let session = c.state.sessions.first(where: { $0.id == id }), session.revision > revision, session.activity == "Idle", session.latestOutput.contains("NATIVE_INPUT_OK") { break }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            guard c.state.sessions.first(where: { $0.id == id })!.latestOutput.contains("NATIVE_INPUT_OK") else { throw YmuxError.message("Direct native terminal input was not tracked") }
            print("PASS direct native Claude terminal input tracked with revision and completion")
            try c.persist("probe.provider_lifecycle_complete")
            print("PASS provider-lifecycle complete; Claude tests used Haiku/low")
            return
        }
        let id = try await c.createSession(projectID: project.id, title: "Provider model test", workspace: project.path, manager: false, modelChoice: haiku)
        let marker = "YMUX_" + UUID().uuidString.prefix(8)
        try await c.send(id, text: "Remember the marker \(marker) for this conversation. Reply only with that marker. Do not use tools.")
        try await waitProviderIdle(c, id)
        guard c.state.sessions.first(where: { $0.id == id })!.latestOutput.contains(marker) else { throw YmuxError.message("Claude first turn failed") }
        print("PASS interactive Claude prompt/completion")
        try await c.changeModel(id, to: sonnet)
        try await c.send(id, text: "What marker did I ask you to remember? Reply only with the marker. Do not use tools.")
        try await waitProviderIdle(c, id)
        guard c.state.sessions.first(where: { $0.id == id })!.latestOutput.contains(marker) else { throw YmuxError.message("Claude model switch lost context") }
        guard c.state.sessions.first(where: { $0.id == id })?.lastModelUsed == sonnet.model else { throw YmuxError.message("Claude did not use requested model: \(c.state.sessions[0].lastModelUsed ?? "none")") }
        print("PASS Claude model/effort switch retained conversation and usage confirmed Sonnet")
        try await c.changeModel(id, to: codex)
        try await c.send(id, text: "Read the complete conversation checkpoint provided in the application context, then reply with the marker I previously asked you to remember. Use only read-only file inspection.")
        try await waitProviderIdle(c, id)
        guard c.state.sessions.first(where: { $0.id == id })!.latestOutput.contains(marker) else { throw YmuxError.message("Claude to Codex lost marker: \(c.state.sessions[0].latestOutput)") }
        print("PASS Claude to Codex context handoff")
        try await c.changeModel(id, to: haiku)
        try await c.send(id, text: "Read the complete conversation checkpoint provided in the application context, following previousHandoff references as needed, then reply with the remembered marker. Use only read-only file inspection.")
        try await waitProviderIdle(c, id)
        guard c.state.sessions.first(where: { $0.id == id })!.latestOutput.contains(marker) else { throw YmuxError.message("Codex to Claude lost marker") }
        print("PASS Codex to Claude context handoff")
        try c.persist("probe.provider_models_complete")
        print("PASS provider-models complete")
    }
    @MainActor static func waitProviderIdle(_ c: Coordinator, _ id: String) async throws {
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            if let s = c.state.sessions.first(where: { $0.id == id }), s.activity == "Idle", s.activeTurn == nil, !s.latestOutput.isEmpty { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw YmuxError.message("Provider turn did not finish: \(c.errorMessage ?? c.state.sessions.first(where: { $0.id == id })?.activity ?? "missing")")
    }
}

/// The probe's terminal backend: each Claude runs under `script` in a login shell.
@MainActor final class ScriptTerminals: TerminalBackend {
    let stopping: (String) -> Void
    let launching: (Session, @escaping @MainActor () async throws -> LaunchPlan) async throws -> Void
    weak var model: Coordinator?
    init(stopping: @escaping (String) -> Void, launching: @escaping (Session, @escaping @MainActor () async throws -> LaunchPlan) async throws -> Void) {
        self.stopping = stopping; self.launching = launching
    }
    func launch(_ session: Session, plan: @escaping @MainActor () async throws -> LaunchPlan) async throws { try await launching(session, plan) }
    func isRunning(_ id: String) -> Bool { false }
    func stop(_ id: String) { stopping(id) }
    func stopAll() {}
}
