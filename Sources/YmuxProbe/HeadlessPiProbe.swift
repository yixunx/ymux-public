import Foundation
import YmuxCore

extension Probe {
    /// --headless-pi --root DIR --pi PATH [--restart]: real local pi on a raw PTY.
    /// This smoke probe uses an inert parent fixture; the signed Dev scenario tests
    /// a real manager starting the worker through its tool.
    @MainActor static func headlessPiProbe() async throws {
        let args = CommandLine.arguments
        func argument(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        guard let folder = argument("--root"), let executable = argument("--pi") else { throw YmuxError.message("Use --headless-pi --root DIR --pi /path/to/pi [--restart]") }
        let root = URL(fileURLWithPath: folder)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.piExecutable = executable
        c.state.settings.executable = root.appendingPathComponent("no-codex").path
        c.state.settings.claudeExecutable = root.appendingPathComponent("no-claude").path
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path
        try FileManager.default.createDirectory(atPath: c.state.settings.projectRoot, withIntermediateDirectories: true)
        let backend = PTYTerminalBackend(model: c); c.terminals = backend
        defer { backend.stopAll(); c.stopMaintenance() }
        let start = Date()
        func note(_ text: String) { print(String(format: "%.1fs ", Date().timeIntervalSince(start)) + text) }
        func wait(_ label: String, id: String? = nil, seconds: Double = 120, until: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !until() {
                guard Date() < deadline else {
                    if let id { note("TERMINAL " + (backend.process(id)?.text(characters: 3000) ?? "none")) }
                    throw YmuxError.message("Timed out: " + label + "; " + (c.errorMessage ?? ""))
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            note("PASS " + label)
        }
        let id: String
        if args.contains("--restart") {
            guard let s = c.state.sessions.first(where: { $0.provider == .pi && !$0.archived }) else { throw YmuxError.message("No pi session to resume") }
            id = s.id; let thread = s.threadID
            _ = try await c.refresh(id)
            try await c.send(id, text: "What exact marker did you reply with earlier? Reply with just that marker.")
            try await wait("resumed reply", id: id) { c.state.sessions.first { $0.id == id }.map { $0.activeTurn == nil && $0.latestOutput.contains("PI_SMOKE_339") } == true }
            guard c.state.sessions.first(where: { $0.id == id })?.threadID == thread else { throw YmuxError.message("Resume changed the pi session ID") }
            note("PASS same session " + thread)
        } else {
            await c.refreshModelCatalog()
            guard let choice = (c.state.settings.modelCatalog ?? []).flatMap(\.choices).first(where: { $0.provider == .pi && $0.model == "moonshotai/kimi-k2.6" && $0.effort == "off" }) else { throw YmuxError.message("No Moonshot Kimi model: " + (c.errorMessage ?? "configure pi login/API key")) }
            c.state.settings.allowedModels = [choice]
            note("PASS model discovery (\(c.availableModelChoices.count) choices)")
            let project = try c.createProject(name: "Pi_smoke", goal: "Connectivity check")
            c.discoverProjects(); try await wait("project discovery") { c.projects.contains { $0.id == project.id } }
            var parent = Session(projectID: project.id, title: "Inert probe parent", workspace: project.path, manager: true)
            parent.threadID = "pi-probe-parent"; c.state.sessions.append(parent)
            id = try await c.createSession(projectID: project.id, title: "Pi smoke worker", workspace: project.path, manager: false, parentID: parent.id, modelChoice: choice)
            if ProcessInfo.processInfo.environment["YMUX_PI_PROBE_TYPED_HANDLED"] == "1" {
                // A fixture input extension handles PI_HANDLED after ymux's input hook.
                // It must not make ymux believe unappended context reached the model.
                _ = try await c.refresh(id)
                try await Task.sleep(nanoseconds: 500_000_000)
                backend.process(id)?.write(Data("PI_HANDLED\r".utf8))
                try await wait("typed input handled by user's extension", id: id) { c.state.sessions.first { $0.id == id }?.intent == "PI_HANDLED" }
                try await Task.sleep(nanoseconds: 300_000_000)
                guard c.state.sessions.first(where: { $0.id == id })?.claudeHeldContext == nil else { throw YmuxError.message("Handled input incorrectly established held context") }
                note("PASS handled input did not establish context")
            }
            try await c.send(id, text: "Call ymux_read_inbox once with no arguments. Then reply with exactly PI_SMOKE_339. Do nothing else.")
            try await wait("tool and final answer", id: id) { c.state.sessions.first { $0.id == id }.map { $0.activeTurn == nil && $0.latestOutput.contains("PI_SMOKE_339") } == true }
            guard c.state.toolResults.keys.contains(where: { $0.hasPrefix("pi:") }) else { throw YmuxError.message("Pi didn't call a ymux tool") }
            guard c.state.sessions.first(where: { $0.id == id })?.claudeHeldContext != nil else { throw YmuxError.message("Pi did not confirm the appended application context") }
            note("PASS appended application context recorded")
            note("PASS tool callback and completion")
        }
        note("SESSION " + id + " THREAD " + (c.state.sessions.first { $0.id == id }?.threadID ?? ""))
        backend.stopAll(); try c.persist("probe.pi"); c.flushSaves()
    }
}
