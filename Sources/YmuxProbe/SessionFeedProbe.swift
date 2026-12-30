import Foundation
import YmuxCore
import YmuxProtocol

extension Probe {
    /// `--session-feed codex|claude|pi OUT`: a real agent without a terminal, shown in the panel Antigravity uses.
    /// Throwaway workspace, data and Codex host, cheapest model. OUT gets the timelines as JSON.
    @MainActor static func sessionFeedProbe() async throws {
        let args = CommandLine.arguments, at = args.firstIndex(of: "--session-feed")!
        let kind = args[at + 1], out = URL(fileURLWithPath: args[at + 2])
        let root = URL(fileURLWithPath: "/private/tmp/ymux-session-feed-\(UUID().uuidString.prefix(8))")
        let project = root.appendingPathComponent("projects/Session feed")
        for folder in [project, out] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try "# Greeter\n\nPrints a greeting.\n".write(to: project.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "def greet(name):\n    return \"Hello \" + name\n\n\nif __name__ == \"__main__\":\n    print(greet(\"world\"))\n".write(to: project.appendingPathComponent("greet.py"), atomically: true, encoding: .utf8)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        if kind != "codex" {
            c.state.settings.executable = root.appendingPathComponent("no-codex-here").path
            let settings: Object = ["permissions": ["defaultMode": "acceptEdits", "ask": ["Bash(touch:*)"]]]
            let folder = project.appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try jsonText(settings).write(to: folder.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        }
        c.discoverProjects()
        let backend = PTYTerminalBackend(model: c); c.terminals = backend
        let provider: AgentProvider = kind == "claude" ? .claude : kind == "pi" ? .pi : .codex
        print("WORKSPACE \(root.path)")
        func stop() async {
            c.stopMaintenance()
            let processes = c.state.sessions.compactMap { backend.process($0.id) }
            c.terminals?.stopAll()
            for _ in 0..<50 where processes.contains(where: { !$0.hasExited }) { try? await Task.sleep(nanoseconds: 100_000_000) }
            if kind == "codex" { c.client.disconnect(); try? c.host.stopOwned() }
        }
        do {
            c.startMaintenance()
            try await awaitCondition("models", timeout: 90) { (kind == "pi" || c.availableModelChoices.contains { $0.provider == provider }) && (kind != "codex" || c.client.connected) }
            let cheap = kind == "pi" ? [ModelChoice(provider: .pi, model: "google/gemini-3.5-flash-lite", effort: "low")] : c.availableModelChoices.filter { $0.provider == provider && $0.model.contains(kind == "claude" ? "haiku" : "luna") }
            let order = ["minimal", "low", "medium", "high", "xhigh"]
            guard let model = cheap.min(by: { (order.firstIndex(of: $0.effort) ?? 9) < (order.firstIndex(of: $1.effort) ?? 9) }) else { throw YmuxError.message("No cheap model") }
            if kind == "pi" { c.state.settings.allowedModels = [model] }
            print("MODEL \(model.id)")
            guard let home = c.projects.first else { throw YmuxError.message("No project") }
            let id = try await c.createSession(projectID: home.id, title: "Session feed", workspace: home.path, manager: false, readOnly: false, modelChoice: model)
            try await c.setHeadless(id, true)
            func session() -> Session { c.state.sessions.first { $0.id == id }! }
            func feed() -> AgentFeedState { c.liveOutput.feedState(for: id) }
            func idle(_ timeout: Int = 120) async throws { try await awaitCondition("idle", timeout: timeout) { session().activity == "Idle" && session().activeTurn == nil } }
            func brief(_ item: AgentFeedItem) -> String {
                let detail = [item.title, item.subtitle].compactMap { $0 }.joined(separator: " | ")
                let status = item.toolStatus.map { " [\($0.rawValue)]" } ?? "", diff = item.diffNew.map { " diff -\((item.diffOld ?? "").count) +\($0.count)" } ?? ""
                let text = item.kind == .tool ? item.text : String(item.text.prefix(90)).replacingOccurrences(of: "\n", with: "⏎")
                return "\(item.kind.rawValue)\(status) \(text) \(detail.prefix(110).replacingOccurrences(of: "\n", with: "⏎"))\(diff) out=\((item.output ?? "").count)"
            }
            func dump(_ name: String) throws {
                let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
                try encoder.encode(HostAPI.SessionFeedSnapshot(sessionID: id, revision: feed().revision, items: feed().items, steps: feed().steps, activeStatus: feed().activeStatus)).write(to: out.appendingPathComponent(name + ".json"))
                print("FEED \(name): \(feed().items.count) items, \(feed().steps.count) steps, status=\(feed().activeStatus ?? "-")")
                for item in feed().items { print("  - " + brief(item)) }
            }
            /// Follows one turn: when each kind of thing was first shown, and how often the panel changed.
            func follow(_ start: Date, _ what: String, timeout: Double = 180) async throws {
                var first: [String: Double] = [:], statuses: [String] = [], revisions = 0, last = feed().revision, before = Set(feed().items.map(\.id)), grown = 0, length = 0, ran = false
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    let now = feed(), t = Date().timeIntervalSince(start)
                    if now.revision != last { revisions += now.revision - last; last = now.revision }
                    for item in now.items where !before.contains(item.id) { before.insert(item.id); let key = item.kind.rawValue + (item.kind == .tool ? ":" + item.text : ""); if first[key] == nil { first[key] = t } }
                    if let text = now.items.last(where: { $0.kind == .assistant })?.text, text.count != length { if text.count > length { grown += 1 }; length = text.count }
                    if let status = now.activeStatus, statuses.last != status { statuses.append(status) }
                    if session().activeTurn != nil { ran = true }
                    if ran, session().activeTurn == nil, session().activity == "Idle" { break }
                    try await Task.sleep(nanoseconds: 30_000_000)
                }
                try await Task.sleep(nanoseconds: 700_000_000)
                print("TURN \(what): \(String(format: "%.1f", Date().timeIntervalSince(start))) s, \(revisions) panel updates, text grew \(grown) times, first shown: " + first.sorted { $0.value < $1.value }.map { "\($0.key) \(String(format: "%.1f", $0.value))s" }.joined(separator: ", "))
                print("  statuses: " + statuses.joined(separator: " → "))
            }

            func texts(_ items: [AgentFeedItem]) -> [String] { items.filter { $0.kind == .assistant || $0.kind == .user }.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) } }
            func pass(_ ok: Bool, _ what: String, _ detail: String = "") { print((ok ? "PASS " : "FAIL ") + what + (detail.isEmpty ? "" : " — " + detail)) }
            func ask(_ text: String, _ what: String) async throws { let start = Date(); _ = try await c.promptSession(id, text: text, steers: true); try await follow(start, what) }

            // Commands before step 6 are allowed as they're asked about: a new folder isn't trusted, so its own rules don't count.
            var allowed = 0
            let allowing = Task { @MainActor in
                while !Task.isCancelled {
                    if let request = c.attention.first(where: { $0.sessionID == id }) { allowed += 1; try? await c.answer(request, response: ["decision": "allow_once"]) }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            defer { allowing.cancel() }

            // 1. ymux hands it a message, as it does to a worker; the panel opens afterwards.
            try await c.send(id, text: "Read README.md and greet.py, then reply with one sentence about what they do.")
            try await awaitCondition("first turn", timeout: 60) { session().activeTurn != nil || session().reportedTurnID != nil }
            try await idle()
            pass(session().reportedTurnStatus == "completed" && !session().latestOutput.isEmpty, "a turn ymux started", String(session().latestOutput.prefix(80)))
            pass(backend.process(id) == nil, "no terminal process")
            var start = Date()
            await c.loadSessionFeed(id); try await awaitCondition("history", timeout: 15) { !feed().items.isEmpty }
            print("OPENED in \(String(format: "%.2f", Date().timeIntervalSince(start))) s"); try dump("1-history")

            // 2. Reads, edits, a new file, a long output, a failing command, streamed text.
            try await ask("Make greet() in greet.py end the greeting with an exclamation mark by editing the file; create test_greet.py with one unittest for it; run `python3 test_greet.py`; run `seq 1 6000`; run `ls /no/such/folder`. Finish with a summary of about 100 words that has a Markdown table of the steps.", "live"); try dump("2-live")
            let live = feed().items
            await c.reloadSessionFeed(id); try await awaitCondition("history again", timeout: 15) { !feed().items.isEmpty }; try dump("3-reloaded")
            func calls(_ items: [AgentFeedItem]) -> [String] { items.filter { $0.kind == .tool || $0.kind == .background }.map { "\($0.id)|\($0.toolStatus?.rawValue ?? "")|\($0.title ?? "")|\(($0.output ?? "").count)" } }
            pass(calls(live) == calls(feed().items), "live tool calls equal the saved ones", calls(live) == calls(feed().items) ? "" : "\n  live \(calls(live))\n  saved \(calls(feed().items))")
            pass(texts(live) == texts(feed().items), "live messages equal the saved ones", texts(live) == texts(feed().items) ? "" : "\n  live \(texts(live).map { $0.prefix(60) })\n  saved \(texts(feed().items).map { $0.prefix(60) })")

            // 3. ymux's own tools.
            try await ask("Call the ymux_read_inbox tool once (no arguments), then reply INBOX_READ.", "a ymux tool")
            pass(feed().items.contains { $0.title == "ymux_read_inbox" && $0.toolStatus == .completed }, "ymux's tools", feed().items.last { $0.title == "ymux_read_inbox" }.map(brief) ?? "not called")

            // 4. A message during a turn.
            start = Date()
            _ = try await c.promptSession(id, text: "Run `sleep 5`, then run `sleep 5` again as a separate command, then reply with FIRST_DONE and anything I asked for meanwhile.", steers: true)
            try await awaitCondition("command running", timeout: 60) { feed().items.contains { $0.toolStatus == .inProgress } }
            let steered = try await c.promptSession(id, text: "Also include the word STEERED in your reply.", steers: true)
            try await follow(start, "with a message during it"); try await idle()
            pass(texts(feed().items).suffix(2).contains { $0.contains("STEERED") && $0.contains("FIRST_DONE") }, "message during a turn", steered.rawValue)

            // 5. Stop.
            _ = try await c.promptSession(id, text: "Run `sleep 40`, then reply LATE.", steers: true)
            try await awaitCondition("command running", timeout: 60) { feed().items.contains { $0.toolStatus == .inProgress } }
            start = Date(); try await c.interrupt(id); try await idle(30)
            pass(session().reportedTurnStatus == "interrupted", "stop", String(format: "%.1f s, ", Date().timeIntervalSince(start)) + (session().reportedTurnStatus ?? "-"))
            try await Task.sleep(nanoseconds: 800_000_000)
            pass(!feed().items.contains { $0.toolStatus == .inProgress } && feed().activeStatus == nil, "nothing left running in the panel")

            allowing.cancel(); print("  approved meanwhile: \(allowed)")
            if kind == "claude" {
                // 6. An approval and a question, answered from ymux's cards.
                func answer(_ what: String, _ response: Object) async throws {
                    try await awaitCondition(what, timeout: 60) { c.attention.contains { $0.sessionID == id } }
                    let request = c.attention.first { $0.sessionID == id }!
                    print("CARD \(request.title): \(jsonText(request.params).prefix(400))")
                    try await c.answer(request, response: response)
                }
                _ = try await c.promptSession(id, text: "Run exactly: touch approved.txt", steers: true)
                try await answer("approval", ["decision": "allow_once"]); try await idle()
                pass(FileManager.default.fileExists(atPath: project.appendingPathComponent("approved.txt").path) && c.attention.isEmpty, "approval in ymux")
                _ = try await c.promptSession(id, text: "Use AskUserQuestion to ask me one question, exactly \"Which color?\", with options Blue and Green. Then reply PICKED_ plus my answer in capitals.", steers: true)
                try await answer("question", ["answers": ["Which color?": ["answers": ["Green"]]]]); try await idle()
                pass(texts(feed().items).last?.contains("PICKED_GREEN") == true, "question in ymux")
                // 7. It goes on by itself when a background command ends.
                _ = try await c.promptSession(id, text: "Run `sleep 6; echo BGDONE` with Bash using run_in_background true. Then reply STARTED and end your turn; don't wait for it.", steers: true)
                try await awaitCondition("background work", timeout: 60) { c.claudeBackgroundTasks[id]?.isEmpty == false }; try await idle()
                print("  background work: \(c.claudeBackgroundTasks[id] ?? [])"); let turn = session().reportedTurnID
                try await awaitCondition("its own turn", timeout: 60) { session().reportedTurnID != turn && session().activeTurn == nil }
                pass(c.claudeBackgroundTasks[id] == nil, "background command wakes it", String(session().latestOutput.prefix(80)))
                // 8. Another model without a restart, then a new conversation.
                let other = c.availableModelChoices.first { $0.provider == .claude && $0.model.contains("sonnet") && $0.effort == "low" } ?? model
                try await c.changeModel(id, to: other); try await ask("Reply MODEL_OK.", "another model")
                pass(session().lastModelUsed?.contains("sonnet") == true, "change the model", session().lastModelUsed ?? "-"); try await c.changeModel(id, to: model)
                // 9. To the terminal and back, on the same conversation.
                let thread = session().threadID
                try await c.setHeadless(id, false)
                pass(backend.process(id) != nil && session().threadID == thread, "opens in the terminal")
                try await c.send(id, text: "Which color did I pick? One word."); try await awaitCondition("terminal turn", timeout: 60) { session().activeTurn != nil }; try await idle()
                pass(session().latestOutput.lowercased().contains("green"), "the terminal has the conversation", String(session().latestOutput.prefix(60)))
                try await c.setHeadless(id, true); await c.loadSessionFeed(id)
                pass(backend.process(id) == nil && texts(feed().items).last?.lowercased().contains("green") == true, "back in the panel with the terminal's turn")
                try await ask("/clear", "clear"); try await awaitCondition("new conversation", timeout: 20) { session().threadID != thread }
                try await ask("Reply with exactly NEW_OK.", "after clear")
                pass(texts(feed().items).last?.contains("NEW_OK") == true && feed().items.count < 8, "/clear", "\(feed().items.count) items")
                // 10. Hibernation: held off by its own schedule, also after a restart, and allowed without one.
                c.hibernatesOnThisHost = true
                let manager = Session(projectID: home.path, title: "Lead", workspace: home.path, manager: true); c.state.sessions.append(manager)
                let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Session feed", "detail": "-", "project_ids": [home.id], "work_state": "human", "human_actions": ["Wait"]])
                if let i = c.state.sessions.firstIndex(where: { $0.id == id }) { c.state.sessions[i].goalID = goal.id }
                func hibernate() async -> String? { // Why it isn't, once it has been idle long enough.
                    // A worker's turn hands the goal back to its lead, which this fixture doesn't run.
                    if let i = c.state.goals?.firstIndex(where: { $0.id == goal.id }) { c.state.goals?[i].workState = "human" }
                    for _ in 0..<150 {
                        let blockers = c.hibernationBlockers(id, manual: true).filter { $0.kind != .recentlyActive }
                        if let first = blockers.first { return first.reason }
                        if c.hibernationBlockers(id, manual: true).isEmpty { break }
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                    do { try await c.hibernateNow(id); return nil } catch { return error.localizedDescription }
                }
                let again = Task { @MainActor in // Allows what it asks about.
                    while !Task.isCancelled { if let request = c.attention.first { try? await c.answer(request, response: ["decision": "allow_once"]) }; try? await Task.sleep(nanoseconds: 100_000_000) }
                }
                defer { again.cancel() }
                try await ask("Call CronCreate with cron '7 3 * * *', prompt 'Reply NIGHTLY.', recurring true. Then reply DONE.", "a schedule")
                var why = await hibernate(); pass(why?.contains("work of its own") == true, "a schedule keeps it from hibernating", why ?? "hibernated")
                try await c.setHeadless(id, false); try await c.setHeadless(id, true); try await Task.sleep(nanoseconds: 2_000_000_000)
                why = await hibernate(); pass(why?.contains("work of its own") == true, "also after a restart", why ?? "hibernated")
                try await ask("Delete every scheduled job with CronList and CronDelete. Then reply DONE.", "no schedule")
                why = await hibernate(); pass(why == nil && session().isHibernated, "hibernates without one", why ?? "")
                try await Task.sleep(nanoseconds: 4_000_000_000); pass(c.terminals?.isRunning(id) != true, "its process is gone")
                try await c.send(id, text: "Which word did you reply right after the conversation started? One word."); try await awaitCondition("woken", timeout: 60) { session().activeTurn != nil }; try await idle()
                pass(!session().isHibernated && session().latestOutput.contains("NEW_OK"), "a message wakes it, in the panel", String(session().latestOutput.prefix(60)))
            }
            try dump("4-end")
            print("DONE")
        } catch { print("FAILED \(error.localizedDescription)"); await stop(); throw error }
        await stop()
        try? FileManager.default.removeItem(at: root)
    }
    /// `--session-feed-fixture DIR`: a data folder with one goal and a Claude Code, a Codex and a Pi agent without
    /// a terminal, each after one real turn, for the app's capture commands. The caller deletes DIR.
    @MainActor static func sessionFeedFixture() async throws {
        let args = CommandLine.arguments, root = URL(fileURLWithPath: args[args.firstIndex(of: "--session-feed-fixture")! + 1])
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        let project = root.appendingPathComponent("projects/Greeter")
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try "# Greeter\n\n## Goal\n\nA small command that greets people in their own language.\n".write(to: project.appendingPathComponent("PROJECT.md"), atomically: true, encoding: .utf8)
        try jsonText(["permissions": ["defaultMode": "acceptEdits", "ask": ["Bash(touch:*)", "Bash(git push:*)"]]] as Object).write(to: project.appendingPathComponent(".claude/settings.json"), atomically: true, encoding: .utf8)
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.discoverProjects()
        let backend = PTYTerminalBackend(model: c); c.terminals = backend
        let gemini = ModelChoice(provider: .pi, model: "google/gemini-3.5-flash-lite", effort: "low")
        c.startMaintenance()
        try await awaitCondition("models", timeout: 120) { c.client.connected && c.availableModelChoices.contains { $0.provider == .claude } && c.availableModelChoices.contains { $0.provider == .codex } }
        func cheap(_ provider: AgentProvider, _ name: String) -> ModelChoice? { c.availableModelChoices.filter { $0.provider == provider && $0.model.contains(name) }.first { $0.effort == "low" } }
        guard let home = c.projects.first, let haiku = cheap(.claude, "haiku"), let luna = cheap(.codex, "luna") else { throw YmuxError.message("No project or model") }
        c.state.settings.allowedModels = [haiku, luna, gemini]
        var ids: [String] = []
        for (title, model, file) in [("Greeter in Python", haiku, "greet.py"), ("Greeter in Ruby", luna, "greet.rb"), ("Greeter in JavaScript", gemini, "greet.js")] {
            let id = try await c.createSession(projectID: home.id, title: title, workspace: home.path, manager: false, readOnly: false, modelChoice: model)
            try await c.setHeadless(id, true); await c.loadSessionFeed(id); ids.append(id)
            _ = try await c.promptSession(id, text: "Create \(file): a small command that greets the name given as its argument in English, French or Japanese (`--lang en|fr|ja`, default en). Run it once per language. Then change it so an unknown language prints a clear error and exits with status 2, and run that case too. Finish with a short summary and a Markdown table of the commands and their output.", steers: true)
        }
        try await awaitCondition("first turns", timeout: 240) {
            if let request = c.attention.first { Task { @MainActor in try? await c.answer(request, response: ["decision": "allow_once"]) } }
            return ids.allSatisfy { id in c.state.sessions.contains { $0.id == id && $0.activeTurn == nil && $0.reportedTurnStatus != nil } }
        }
        for id in ids { let s = c.state.sessions.first { $0.id == id }!; print("SESSION \(s.title): \(s.reportedTurnStatus ?? "-"), \(c.liveOutput.feedState(for: id).items.count) items") }
        c.stopMaintenance(); c.terminals?.stopAll(); try await Task.sleep(nanoseconds: 3_000_000_000)
        c.client.disconnect(); try? c.host.stopOwned()
        let manager = Session(projectID: home.path, title: "Greeter lead", workspace: home.path, manager: true)
        c.state.sessions.insert(manager, at: 0)
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Greet people in their language", "detail": "Write the greeter in three languages and compare them.", "project_ids": [home.id], "work_state": "human", "human_actions": ["Pick the version to keep"]])
        for id in ids { if let i = c.state.sessions.firstIndex(where: { $0.id == id }) { c.state.sessions[i].goalID = goal.id } }
        try c.persist("fixture")
        print("NATIVE_DATA \(root.path)/data")
    }
}
