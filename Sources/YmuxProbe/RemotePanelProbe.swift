import Foundation
import YmuxCore
import YmuxProtocol

extension Probe {
    /// `--panel-host DIR codex|claude|pi…`: a host with one goal and a real agent of each kind in its terminal, as ymuxd
    /// has them, on the socket DIR/host.sock until DIR/stop appears. DIR/mac is a data folder for ymux Dev that has this host.
    /// Its own data and Codex host, cheapest models; unlike ymuxd it doesn't mark folders trusted in the user's settings.
    @MainActor static func panelHost() async throws {
        let args = CommandLine.arguments, at = args.firstIndex(of: "--panel-host")!
        let root = URL(fileURLWithPath: args[at + 1]), kinds = args[(at + 2)...].compactMap(AgentProvider.init(rawValue:))
        let project = root.appendingPathComponent("projects/Greeter")
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try "# Greeter\n\n## Goal\n\nA small command that greets people in their own language.\n".write(to: project.appendingPathComponent("PROJECT.md"), atomically: true, encoding: .utf8)
        try jsonText(["permissions": ["defaultMode": "acceptEdits", "ask": ["Bash(touch:*)"]]] as Object).write(to: project.appendingPathComponent(".claude/settings.json"), atomically: true, encoding: .utf8)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        if !kinds.contains(.codex) { c.state.settings.executable = root.appendingPathComponent("no-codex-here").path }
        c.discoverProjects()
        let backend = PTYTerminalBackend(model: c); c.terminals = backend
        func stop() async {
            c.stopMaintenance(); c.terminals?.stopAll(); try? await Task.sleep(nanoseconds: 3_000_000_000)
            if kinds.contains(.codex) { c.client.disconnect(); try? c.host.stopOwned() }
        }
        // Data for a Mac app that has this host. Closed again: only one process can have it open.
        func writeMacData() throws {
            let mac = try Coordinator(directory: root.appendingPathComponent("mac")), projects = root.appendingPathComponent("mac-projects")
            try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
            mac.state.settings.projectRoot = projects.path
            mac.state.settings.remoteHosts = [RemoteHostConfig(name: "Build server", command: "nc -U '\(root.appendingPathComponent("host.sock").path)'")]
            try mac.persist("fixture")
        }
        try writeMacData()
        do {
            c.startMaintenance()
            try await awaitCondition("models", timeout: 120) { kinds.allSatisfy { kind in kind == .pi || c.availableModelChoices.contains { $0.provider == kind } } && (!kinds.contains(.codex) || c.client.connected) }
            func cheap(_ provider: AgentProvider) -> ModelChoice? {
                if provider == .pi { return ModelChoice(provider: .pi, model: "google/gemini-3.5-flash-lite", effort: "low") }
                return c.availableModelChoices.filter { $0.provider == provider && $0.model.contains(provider == .claude ? "haiku" : "luna") }.first { $0.effort == "low" }
            }
            let models = kinds.compactMap(cheap); c.state.settings.allowedModels = models
            guard let home = c.projects.first, models.count == kinds.count else { throw YmuxError.message("No project or model") }
            let manager = Session(projectID: home.path, title: "Greeter lead", workspace: home.path, manager: true); c.state.sessions.append(manager)
            let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Greet people from the server", "detail": "-", "project_ids": [home.id], "work_state": "human", "human_actions": ["Compare the three greeters."]])
            for model in models {
                let id = try await c.createSession(projectID: home.id, title: "Greeter with \(model.provider.rawValue)", workspace: home.path, manager: false, readOnly: false, modelChoice: model)
                c.state.sessions[c.state.sessions.firstIndex { $0.id == id }!].goalID = goal.id
                print("AGENT \(model.id) \(id)")
            }
            let service = HostService(model: c, hostName: "greenhouse", ymuxVersion: "probe")
            let socket = try HostSocket(path: root.appendingPathComponent("host.sock").path)
            socket.start { fd, _ in
                let connection = StreamHostConnection(input: fd, output: fd)
                Task { @MainActor in await service.serve(connection, caller: .human(via: "probe")).value; connection.close() }
            }
            print("SERVING")
            while !FileManager.default.fileExists(atPath: root.appendingPathComponent("stop").path) {
                // Its lead doesn't run, so nothing comes back to it.
                if let i = c.state.goals?.firstIndex(where: { $0.id == goal.id }), c.state.goals?[i].workState != "human" { c.state.goals?[i].workState = "human" }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            socket.stop()
        } catch { print("FAILED \(error.localizedDescription)"); await stop(); throw error }
        await stop(); print("STOPPED")
    }

    /// `--remote-panel DIR codex|claude|pi`: that host's agent in Chat UI, from a Mac's side of the connection and, at the
    /// same time, from a phone's.
    @MainActor static func remotePanelProbe() async throws {
        let args = CommandLine.arguments, at = args.firstIndex(of: "--remote-panel")!
        let root = URL(fileURLWithPath: args[at + 1]), provider = AgentProvider(rawValue: args[at + 2])!
        func pass(_ ok: Bool, _ what: String, _ detail: String = "") { print((ok ? "PASS " : "FAIL ") + what + (detail.isEmpty ? "" : " — " + detail)) }
        final class Taps: @unchecked Sendable { var last: EventTap? }
        let taps = Taps(), connect = "nc -U '\(root.path)/host.sock'", link = RemoteHost.processConnector()
        let remote = RemoteHost(config: RemoteHostConfig(id: "greenhouse", name: "greenhouse", command: connect), cacheDirectory: nil, baseSettings: { Settings() }) { command in
            let real = try link(command), tap = EventTap(real.connection); taps.last = tap
            return RemoteLink(connection: tap, stop: real.stop)
        }
        remote.start()
        defer { remote.stop() }
        try await awaitCondition("connected", timeout: 30) { remote.link == .connected && remote.view.state.sessions.contains { $0.provider == provider && $0.goalID != nil } }
        let id = remote.view.state.sessions.first { $0.provider == provider && $0.goalID != nil }!.id
        func session() -> Session { remote.view.session(id)! }
        func feed() -> AgentFeedState { remote.liveOutput.feedState(for: id) }
        func idle(_ timeout: Int = 150) async throws { try await awaitCondition("idle", timeout: timeout) { session().activity == "Idle" && session().activeTurn == nil } }
        func card() -> Attention? { remote.view.attention.first { $0.sessionID == id && $0.holdsAgent } }
        func ask(_ text: String) async throws {
            let turn = session().reportedTurnID; _ = try await remote.promptSession(id, text: text)
            try await awaitCondition("turn", timeout: 60) { session().activeTurn != nil || session().reportedTurnID != turn }; try await idle()
            try await Task.sleep(nanoseconds: 800_000_000)
        }
        func reply() -> String { feed().items.last { $0.kind == .assistant }?.text ?? "" }

        // The phone, with its own connection and only what it's told.
        let phoneLink = try link(connect), phone = HostClient(timeout: 30), tap = EventTap(phoneLink.connection)
        try await phone.connect(tap)
        guard let goal = session().goalID else { throw YmuxError.message("No goal") }
        @MainActor final class Phone { var shown: HostAPI.SessionFeedSnapshot?; var answers = 0, bytes = 0, whole = 0, problem: String? }
        let seen = Phone()

        // `--switches N`: only back and forth, at different moments of the program's start. No model runs.
        if let at = args.firstIndex(of: "--switches") {
            for n in 0..<(Int(args[at + 1]) ?? 10) {
                let pause = Double(n % 8) * 0.4, panel = !session().usesNativeFeed, start = Date()
                try await Task.sleep(nanoseconds: UInt64(pause * 1e9))
                do { try await remote.setHeadless(id, panel); print(String(format: "SWITCH to %@ after %.1f s: %.1f s", panel ? "Chat UI" : "Terminal", pause, Date().timeIntervalSince(start) - pause)) }
                catch { print("SWITCH to \(panel ? "Chat UI" : "Terminal") after \(pause) s: \(error.localizedDescription)") }
                try await awaitCondition("switched", timeout: 30) { session().usesNativeFeed == panel }
            }
            return
        }
        try await idle(60)
        let start = Date(); try await remote.setHeadless(id, true)
        try await awaitCondition("Chat UI", timeout: 30) { session().usesNativeFeed }
        pass(true, "switches to Chat UI from the Mac", String(format: "%.1f s", Date().timeIntervalSince(start)))
        do { _ = try await remote.client.attachTerminal(sessionID: id, columns: 80, rows: 24); pass(false, "has no terminal then") } catch { pass(true, "has no terminal then", "\(error)") }
        let following = Task { @MainActor in
            while !Task.isCancelled {
                do {
                    var next = try await phone.sessionTimeline(goalID: goal, sessionID: id, known: seen.shown)
                    seen.answers += 1; seen.bytes += (try? JSONEncoder().encode(next).count) ?? 0; if next.base == nil { seen.whole += 1 }
                    guard let items = next.items(changing: seen.shown?.items ?? []) else { seen.problem = "an answer didn't fit"; seen.shown = nil; continue }
                    next.items = items; next.base = nil; seen.shown = next
                } catch { if !Task.isCancelled, session().usesNativeFeed { seen.problem = "\(error)" }; try? await Task.sleep(nanoseconds: 500_000_000) }
            }
        }
        defer { following.cancel(); phoneLink.stop() }

        let file = provider == .claude ? "greet.py" : provider == .codex ? "greet.rb" : "greet.js"
        // What it asks is allowed, except where that's what is checked.
        var allows = true
        let approving = Task { @MainActor in
            while !Task.isCancelled {
                if allows, let request = card() { try? await remote.answer(request, response: ["decision": provider == .claude ? "allow_once" : "accept"]) }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        defer { approving.cancel() }
        try await ask("Create \(file) in this folder: it prints a greeting for the name given as its argument. Run it once. Then write about 250 words on how greetings differ between languages, with a small Markdown table.")
        pass(feed().items.contains { $0.kind == .tool && $0.diffNew != nil } && feed().items.contains { $0.output?.isEmpty == false } && reply().count > 200, "a turn with an edit, a command and text", "\(feed().items.count) items, reply \(reply().count) characters")
        for item in feed().items { print("  - \(item.kind.rawValue) \(item.toolStatus?.rawValue ?? "") \(item.kind == .tool ? item.text : String(item.text.prefix(60)).replacingOccurrences(of: "\n", with: "⏎")) | \((item.title ?? "").prefix(60)) diff=\(item.diffNew?.count ?? 0) out=\(item.output?.count ?? 0)") }
        let events = taps.last?.counts ?? [:], bytes = taps.last?.bytes ?? [:]
        let whole = (try? JSONEncoder().encode(feed().items).count) ?? 0
        print("  events: changes \(events["session.feed.changed"] ?? 0) (\(bytes["session.feed.changed"] ?? 0) bytes), whole feeds \(events["session.feed"] ?? 0); the feed is \(whole) bytes")
        pass((events["session.feed.changed"] ?? 0) > 3 && events["session.feed"] == nil, "streams as changes")

        let live = feed()
        await remote.loadSessionFeed(id)
        pass(feed() == live, "the changes add up to the whole feed")
        try await awaitCondition("phone", timeout: 10) { seen.shown?.revision == feed().revision }
        pass(seen.shown?.items.map(\.id) == feed().items.suffix(80).map(\.id) && seen.shown?.items.last?.text == feed().items.last?.text && seen.problem == nil, "the phone shows the same", "\(seen.answers) answers, \(seen.whole) whole, \(seen.bytes) bytes\(seen.problem.map { ", " + $0 } ?? "")")

        if provider == .claude {
            allows = false
            _ = try await remote.promptSession(id, text: "Run exactly: touch approved.txt")
            try await awaitCondition("card", timeout: 60) { card() != nil }
            print("  card: \(card()?.card?.title ?? "-") | \(card()?.card?.command ?? "-")")
            try await remote.answer(card()!, response: ["decision": "allow_once"]); try await idle()
            pass(FileManager.default.fileExists(atPath: root.appendingPathComponent("projects/Greeter/approved.txt").path), "an approval from the Mac"); allows = true
        }
        _ = try await remote.promptSession(id, text: "Run `sleep 40` as one command in the foreground, then reply LATE.")
        try await awaitCondition("command", timeout: 60) { feed().items.contains { $0.toolStatus == .inProgress } }
        do { try await remote.setHeadless(id, false); pass(provider == .codex, "doesn't switch while it works") } catch { pass(provider != .codex, "doesn't switch while it works", error.localizedDescription) }
        if provider == .codex { try await remote.setHeadless(id, true); await remote.loadSessionFeed(id) }
        let stopping = Date(); try await remote.interrupt(id); try await idle(30)
        try await Task.sleep(nanoseconds: 800_000_000)
        pass(!feed().items.contains { $0.toolStatus == .inProgress } && !reply().contains("LATE"), "stops", String(format: "%.1f s", Date().timeIntervalSince(stopping)))

        try await ask("Remember the word LARCH. Reply only OK.")
        try await remote.setHeadless(id, false)
        try await awaitCondition("terminal", timeout: 30) { !session().usesNativeFeed }
        try await Task.sleep(nanoseconds: 4_000_000_000)
        let terminal = try await remote.client.attachTerminal(sessionID: id, columns: 100, rows: 30).1
        pass(true, "moves back to its terminal, which the Mac attaches"); terminal.detach()
        try await idle(60); try await remote.setHeadless(id, true); try await awaitCondition("Chat UI", timeout: 30) { session().usesNativeFeed }
        try await awaitCondition("history", timeout: 30) { !feed().items.isEmpty }
        pass(feed().items.contains { $0.text.contains("LARCH") }, "and back to Chat UI with its history", "\(feed().items.count) items")
        try await ask("Which word did I ask you to remember? Reply with it only.")
        pass(reply().contains("LARCH"), "the same conversation", String(reply().prefix(60)))
        try await awaitCondition("phone", timeout: 40) { seen.shown?.items.last?.text == feed().items.last?.text }
        pass(seen.shown?.items.map(\.id) == feed().items.suffix(80).map(\.id), "the phone followed through both switches", seen.problem ?? "")
        print("DONE")
    }
}
