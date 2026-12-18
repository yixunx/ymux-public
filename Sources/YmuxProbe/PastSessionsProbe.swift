import Foundation
import YmuxCore

extension Probe {
    /// `--past-sessions codex|claude|pi [--pi PATH] [--manager-only]` (#479): a real goal manager and quick chat
    /// on a private host and the cheapest model, in a throwaway workspace. Each one is told a word,
    /// cleared, told another in a new conversation, and then has the first conversation restored:
    /// it must know the first word. Restoring the second one back must not duplicate anything.
    /// Then ymux starts again on the same data without the saved conversations, as an upgrade
    /// would: they're read from the provider's transcripts, and one of those is restored too.
    @MainActor static func pastSessionsProbe() async throws {
        let args = CommandLine.arguments
        let provider: AgentProvider = args.contains("claude") ? .claude : args.contains("pi") ? .pi : .codex
        let root = URL(fileURLWithPath: "/private/tmp/ymux-479-\(provider.rawValue)-\(UUID().uuidString.prefix(8))")
        let start = Date()
        var failures = 0
        func elapsed() -> String { String(format: "%.1f s", Date().timeIntervalSince(start)) }
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
        print("WORKSPACE \(root.path)")
        for name in ["Manager check", "Quick check"] { try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/" + name), withIntermediateDirectories: true) }

        var cheap: ModelChoice?
        func launch(_ data: String) async throws -> (Coordinator, PTYTerminalBackend) {
            let c = try Coordinator(directory: root.appendingPathComponent(data))
            c.state.settings.projectRoot = root.appendingPathComponent("projects").path
            if provider != .codex { c.state.settings.executable = root.appendingPathComponent("no-codex").path }
            if provider == .pi {
                c.state.settings.claudeExecutable = root.appendingPathComponent("no-claude").path
                if let i = args.firstIndex(of: "--pi"), args.indices.contains(i + 1) { c.state.settings.piExecutable = args[i + 1] }
            }
            c.discoverProjects()
            let backend = PTYTerminalBackend(model: c); c.terminals = backend
            if provider == .codex { try await c.connect() } else { c.startMaintenance() }
            await c.refreshModelCatalog()
            if cheap == nil {
                let all = provider == .pi ? (c.state.settings.modelCatalog ?? []).flatMap(\.choices) : c.availableModelChoices
                let choices = all.filter { $0.provider == provider }
                let small = provider == .claude ? "haiku" : provider == .pi ? "moonshotai/kimi-k2.6" : "luna"
                cheap = choices.first { $0.model.contains(small) && ["low", "off", "minimal"].contains($0.effort) } ?? choices.first { $0.model.contains(small) }
                guard let cheap else { throw YmuxError.message("No cheap model in \(choices.map(\.id).prefix(20)) \(c.errorMessage ?? "")") }
                print("MODEL \(cheap.id)")
                if provider == .pi { c.state.settings.allowedModels = [cheap] }
            }
            return (c, backend)
        }
        func stop(_ c: Coordinator, _ backend: PTYTerminalBackend) {
            let processes = c.state.sessions.compactMap { backend.process($0.id) }
            backend.stopAll(); c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned(); c.flushSaves()
            let deadline = Date().addingTimeInterval(5)
            while processes.contains(where: { !$0.hasExited }), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        }
        var (c, backend) = try await launch("data")
        defer { stop(c, backend) }
        func wait(_ what: String, seconds: TimeInterval = 180, _ done: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() {
                guard Date() < deadline else {
                    for s in c.state.sessions { print("TERMINAL \(s.title): " + (backend.process(s.id)?.text(characters: 1500) ?? "none")) }
                    throw YmuxError.message("Timed out after \(elapsed()): \(what); \(c.errorMessage ?? "")")
                }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            print("STEP \(what): \(elapsed())")
        }
        let kinds: [SessionDiscussionKind] = args.contains("--manager-only") ? [.goalManager] : [.goalManager, .quickChat]
        func current(_ kind: SessionDiscussionKind) -> Session? { kind == .goalManager ? c.topManager : c.view.quickChat }
        func entries(_ kind: SessionDiscussionKind) -> [GoalLedgerEntry] { kind == .goalManager ? c.view.managerDiscussion : c.view.quickChatDiscussion }
        func idle(_ kind: SessionDiscussionKind) -> Bool { current(kind).map { $0.activeTurn == nil && $0.activity == "Idle" } == true }
        func summary(_ kind: SessionDiscussionKind) -> String { entries(kind).map { "\($0.authorID == "human" ? "you" : $0.kind): \($0.body.prefix(60))" }.joined(separator: " | ") }
        func ask(_ kind: SessionDiscussionKind, _ text: String) async throws -> String {
            let before = entries(kind).filter { $0.kind == "message" }.count
            _ = kind == .goalManager ? try await c.messageGoalManager(text) : try await c.messageQuickChat(text)
            try await wait("\(kind.rawValue) answered") { idle(kind) && entries(kind).filter { $0.kind == "message" }.count > before }
            return entries(kind).last { $0.kind == "message" }?.body ?? ""
        }
        let question = "This is a ymux check. Which animal did I tell you to remember in this conversation? Reply with only its name, or NONE if I told you none. Don't call tools."

        let projects = Dictionary(uniqueKeysWithValues: c.projects.map { ($0.name, $0) })
        _ = try await c.createSession(projectID: projects["Manager check"]!.id, title: "Goal manager", workspace: projects["Manager check"]!.path, manager: true, modelChoice: cheap)
        if kinds.contains(.quickChat) {
            c.state.settings.quickChatModel = cheap
            try c.setQuickChatProject(projects["Quick check"]!.id)
            _ = try await c.quickChatSession()
        }
        var firstThreads: [SessionDiscussionKind: String] = [:]
        for kind in kinds {
            let words = kind == .goalManager ? ["PELICAN", "BADGER"] : ["OTTER", "HERON"]
            if provider != .codex { _ = try await c.refresh(current(kind)!.id); try await wait("\(kind.rawValue) connected") { c.restoreBlocker(kind) == nil || idle(kind) } }
            _ = try await ask(kind, "This is a ymux check. Remember this animal: \(words[0]). Reply with exactly OK. Don't call tools.")
            firstThreads[kind] = current(kind)!.threadID
            if kind == .goalManager { _ = try await c.clearGoalManager(requestID: nil) } else { try await c.clearQuickChat() }
            try await wait("\(kind.rawValue) cleared", seconds: 60) { idle(kind) && c.restoreBlocker(kind) == nil }
            var past = try await c.pastSessions(kind)
            check(entries(kind).isEmpty && past.count == 1 && past[0].threadID == firstThreads[kind] && past[0].messages == 2, "\(kind.rawValue): Clear keeps the conversation (“\(past.first?.title ?? "-")”)")
            let fresh = try await ask(kind, question)
            check(fresh.contains("NONE"), "\(kind.rawValue): the next conversation doesn't know the word: \(fresh)")
            _ = try await ask(kind, "This is a ymux check. Remember this animal: \(words[1]). Reply with exactly OK. Don't call tools.")
            let problem = await c.restoreProblem(past[0])
            check(problem == nil, "\(kind.rawValue): the first one can be restored \(problem ?? "")")

            let second = current(kind)!.threadID
            try await c.restorePastSession(past[0].id)
            print("RESTORED \(elapsed()): " + summary(kind))
            check(current(kind)?.threadID == firstThreads[kind] && entries(kind).count == 2, "\(kind.rawValue): Restore brings back its discussion and thread")
            past = try await c.pastSessions(kind)
            check(past.count == 1 && past[0].threadID == second && past[0].messages == 4, "\(kind.rawValue): the replaced conversation is in Past Sessions")
            let remembered = try await ask(kind, question)
            check(remembered.contains(words[0]) && !remembered.contains(words[1]), "\(kind.rawValue): the restored agent remembers \(words[0]): \(remembered)")
            check(current(kind)?.threadID == firstThreads[kind], "\(kind.rawValue): it continued the same provider conversation")

            try await wait("\(kind.rawValue) ready", seconds: 60) { c.restoreBlocker(kind) == nil }
            try await c.restorePastSession(past[0].id)
            let other = try await ask(kind, question)
            past = try await c.pastSessions(kind)
            check(other.contains(words[1]) && past.count == 1 && past[0].messages == 4, "\(kind.rawValue): restoring the second one back works, without duplicates: \(other)")
        }

        // An upgrade: the same workspace in a new folder (this process still holds the old one's
        // lock), without the file this version saves to.
        stop(c, backend)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("upgraded"), withIntermediateDirectories: true)
        for name in try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("data").path) where name.hasPrefix("ymux.sqlite") && !name.hasSuffix(".lock") {
            try FileManager.default.copyItem(at: root.appendingPathComponent("data/" + name), to: root.appendingPathComponent("upgraded/" + name))
        }
        (c, backend) = try await launch("upgraded")
        for kind in kinds {
            await c.importEarlierSessions(kind)
            let past = try await c.pastSessions(kind)
            for p in past { print("IMPORTED \(kind.rawValue) “\(p.title)” \(p.model?.shortLabel ?? "-") \(p.messages) messages, \(p.startedAt.formatted(date: .omitted, time: .standard)) to \(p.lastUsedAt.formatted(date: .omitted, time: .standard))") }
            guard let first = past.first(where: { $0.threadID == firstThreads[kind] }) else { check(false, "\(kind.rawValue): the first conversation is read from its transcript"); continue }
            let read = try await c.pastSessionEntries(first.id)
            check(first.fromTranscript == true && read.count == 4 && read[0].authorID == "human" && read[0].body.hasPrefix("This is a ymux check. Remember") && read[1].body.contains("OK"),
                  "\(kind.rawValue): the transcript gives the messages and answers: " + read.map { "\($0.authorID == "human" ? "you" : "agent"): \($0.body.prefix(50))" }.joined(separator: " | "))
            if provider != .codex { _ = try await c.refresh(current(kind)!.id) }
            try await wait("\(kind.rawValue) ready after the restart") { c.restoreBlocker(kind) == nil }
            try await c.restorePastSession(first.id)
            let remembered = try await ask(kind, question)
            check(remembered.contains(kind == .goalManager ? "PELICAN" : "OTTER"), "\(kind.rawValue): the conversation from the transcript continues: \(remembered)")
        }
        print(failures == 0 ? "ALL PASS (\(elapsed()))" : "FAILURES \(failures)")
        if failures > 0 { exit(1) }
    }
}
