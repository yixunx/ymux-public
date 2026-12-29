import Foundation
import YmuxCore

extension Probe {
    /// `--native-approvals codex|codex-questions|claude [OUT]`: real agents ask, with their own terminal open, and ymux answers
    /// (or the terminal does, and ymux's card goes away). Throwaway workspace, data and Codex host, cheapest model.
    ///
    /// Only what the throwaway project owns is saved: Codex's "Always allow" isn't chosen, because it writes to the
    /// user's own Codex rules. OUT gets each terminal's raw output and `marks.txt`, its length at each step, so the
    /// screens can be drawn afterwards; it must be outside /tmp, which Codex's sandbox may write to without asking.
    @MainActor static func nativeApprovalsProbe() async throws {
        let args = CommandLine.arguments, at = args.firstIndex(of: "--native-approvals")!
        let asked = args.indices.contains(at + 1) ? args[at + 1] : "codex", questionsOnly = asked == "codex-questions", kind = questionsOnly ? "codex" : asked
        let root = URL(fileURLWithPath: "/private/tmp/ymux-native-approvals-\(UUID().uuidString.prefix(8))")
        let out = args.indices.contains(at + 2) ? URL(fileURLWithPath: args[at + 2]) : root.appendingPathComponent("out")
        let project = root.appendingPathComponent("projects/Native approvals"), outside = out.appendingPathComponent("outside")
        for folder in [project, outside, out] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        if kind == "claude" {
            c.state.settings.executable = root.appendingPathComponent("no-codex-here").path
            // Asks whatever mode the user's own settings choose.
            let settings: Object = ["permissions": ["defaultMode": "default", "ask": ["Bash(touch:*)", "Write"]]]
            let folder = project.appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try jsonText(settings).write(to: folder.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        }
        c.discoverProjects()
        let backend = PTYTerminalBackend(model: c); c.terminals = backend
        let provider: AgentProvider = kind == "claude" ? .claude : .codex
        print("WORKSPACE \(root.path)")
        func stop() async {
            c.stopMaintenance()
            let processes = c.state.sessions.compactMap { backend.process($0.id) }
            backend.stopAll()
            for _ in 0..<50 where processes.contains(where: { !$0.hasExited }) { try? await Task.sleep(nanoseconds: 100_000_000) }
            if kind == "codex" { c.client.disconnect(); try? c.host.stopOwned() }
        }
        do {
            c.startMaintenance()
            try await awaitCondition("models", timeout: 90) { c.availableModelChoices.contains { $0.provider == provider } && (kind == "claude" || c.client.connected) }
            let cheap = c.availableModelChoices.filter { $0.provider == provider && $0.model.contains(kind == "claude" ? "haiku" : "luna") }
            let order = ["minimal", "low", "medium", "high", "xhigh"]
            guard let model = cheap.min(by: { (order.firstIndex(of: $0.effort) ?? 9) < (order.firstIndex(of: $1.effort) ?? 9) }) else { throw YmuxError.message("No cheap model") }
            print("MODEL \(model.id)")
            guard let home = c.projects.first else { throw YmuxError.message("No project") }
            let id = try await c.createSession(projectID: home.id, title: "Approvals", workspace: home.path, manager: false, readOnly: false, modelChoice: model)
            func session() -> Session { c.state.sessions.first { $0.id == id }! }

            // The terminal's raw output, and how long it was at each step.
            final class Raw: @unchecked Sendable { let lock = NSLock(); var data = Data(); func add(_ d: Data) { lock.withLock { data.append(d) } }; var count: Int { lock.withLock { data.count } } }
            let raw = Raw(); var marks = ""
            func watch() async throws {
                try await awaitCondition("terminal process", timeout: 60) { backend.process(id) != nil }
                backend.process(id)!.resize(columns: 110, rows: 40)
                backend.process(id)!.attach { raw.add($0) }
            }
            func mark(_ name: String) async throws {
                try await Task.sleep(nanoseconds: 1_200_000_000)
                marks += "\(raw.count) \(name)\n"
                try raw.lock.withLock { raw.data }.write(to: out.appendingPathComponent("\(kind).raw"))
                try marks.write(to: out.appendingPathComponent("\(kind)-marks.txt"), atomically: true, encoding: .utf8)
            }
            func asked(_ what: String) async throws -> (Attention, AgentRequestCard) {
                try await awaitCondition("request: " + what, timeout: 120) { c.attention.contains { $0.card != nil } }
                let request = c.attention.first { $0.card != nil }!, card = request.card!
                print("ASKED \(what): \(request.method) title=\(card.title) command=\(card.command ?? "-") folder=\(card.folder ?? "-") reason=\(card.reason ?? "-") changes=\(card.changes.map { "\($0.kind) \($0.path) \($0.diff.debugDescription)" }) detail=\(card.detail ?? "-") options=\(card.options.map { $0.label + ($0.note.map { " (\($0))" } ?? "") }) questions=\(card.questions.map { "\($0.text) \($0.choices.map(\.label)) multiple=\($0.multiple)" }) inTerminal=\(card.inTerminal)")
                try await mark("asked " + what)
                return (request, card)
            }
            func choose(_ option: String, _ request: Attention, _ card: AgentRequestCard) async throws {
                guard let response = card.options.first(where: { $0.id == option })?.response else { throw YmuxError.message("No option \(option)") }
                let start = Date()
                try await c.answer(request, response: response)
                try await awaitCondition("resolved", timeout: 20) { !c.attention.contains { $0.id == request.id } }
                print("  ymux chose \(option); resolved after \(String(format: "%.2f", Date().timeIntervalSince(start))) s")
            }
            func done(_ marker: String, _ step: String) async throws { try await waitFor(marker, sessionID: id, coordinator: c); try await mark("after " + step); print("PASS \(step)") }
            func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: outside.appendingPathComponent(name).path) }
            func require(_ ok: Bool, _ what: String) throws { if !ok { throw YmuxError.message("FAIL " + what) } }
            func touch(_ name: String, _ marker: String) -> String {
                kind == "codex" ? "Run exactly this shell command once, asking for approval to run it outside the sandbox: touch '\(outside.path)/\(name)'. Whatever happens, then reply \(marker) and stop; never try again or another way."
                    : "Run exactly this shell command once with Bash: touch '\(outside.path)/\(name)'. Whatever happens, then reply \(marker) and stop; never try again or another way."
            }

            if kind == "claude" { try await c.send(id, text: "Reply READY_1 only, no tools."); try await watch() }
            else { try await c.send(id, text: "Reply READY_1 only, no tools.") }
            try await waitFor("READY_1", sessionID: id, coordinator: c)
            // The user's own config may hand approvals to Codex's reviewer; this conversation asks the user.
            if kind == "codex" {
                _ = try await c.client.call("turn/start", ["threadId": session().threadID, "approvalsReviewer": "user", "input": [["type": "text", "text": "Reply READY_2 only, no tools."]]])
                try await waitFor("READY_2", sessionID: id, coordinator: c)
            }
            if kind == "codex" { try await backend.launchCodexTerminal(session()); try await watch(); try await Task.sleep(nanoseconds: 4_000_000_000) }

            /// Questions Codex doesn't wait for: answered while it works and after its turn, in its terminal, dismissed, and
            /// asked while ymux isn't connected.
            func unwaitedQuestions() async throws {
                func ask(_ what: String, then: String) -> String {
                    "Call the tool request_user_input_async exactly once with one question titled \"\(what)\" and the options Blue and Green. It returns at once. Then \(then) When a message later brings my answer, reply PICKED_ followed by the answer in capitals, and nothing else. No other tools."
                }
                try await c.send(id, text: ask("Which color for one?", then: "run the shell command `sleep 15` once, and then reply WORKED_ONE."))
                var (request, card) = try await asked("question while it works on")
                try require(session().activeTurn != nil && !request.holdsAgent, "the turn goes on")
                try await c.answer(request, response: card.response(answers: [card.questions[0].id: ["Green"]])!)
                try require(c.attention.isEmpty, "the card goes at once")
                try await awaitCondition("idle", timeout: 90) { session().activity == "Idle" }
                // It may take the answer into account without a word of its own.
                try await c.send(id, text: "Which color did I pick for one? Reply ONE_ followed by it in capitals, and nothing else.")
                try await done("ONE_GREEN", "ymux answers during the turn")
                try await awaitCondition("idle", timeout: 60) { session().activity == "Idle" }

                try await c.send(id, text: ask("Which color for two?", then: "reply ASKED_TWO and stop."))
                try await waitFor("ASKED_TWO", sessionID: id, coordinator: c)
                try await awaitCondition("idle", timeout: 60) { session().activity == "Idle" }
                (request, card) = try await asked("question after its turn")
                try await c.answer(request, response: card.response(answers: [card.questions[0].id: ["Blue"]])!)
                try await done("PICKED_BLUE", "ymux answers after the turn")
                try await awaitCondition("idle", timeout: 60) { session().activity == "Idle" }

                try await c.send(id, text: ask("Which color for three?", then: "run the shell command `sleep 25` once, and then reply WORKED_THREE."))
                (request, card) = try await asked("question answered in the terminal")
                // Option-Up opens the terminal's questions, on the first option; Return sends it.
                backend.process(id)!.write(Data("\u{1b}[1;3A".utf8)); try await mark("opened in the terminal")
                backend.process(id)!.write(Data("\r".utf8))
                try await awaitCondition("card gone", timeout: 20) { c.attention.isEmpty }
                try await awaitCondition("idle", timeout: 90) { session().activity == "Idle" }
                try await c.send(id, text: "Which color did I pick for three? Reply THREE_ followed by it in capitals, and nothing else.")
                try await done("THREE_BLUE", "the terminal answers, and the card goes")
                try await awaitCondition("idle", timeout: 60) { session().activity == "Idle" }

                try await c.send(id, text: ask("Which color for four?", then: "reply ASKED_FOUR and stop."))
                try await waitFor("ASKED_FOUR", sessionID: id, coordinator: c)
                (request, card) = try await asked("question to dismiss")
                try await c.answer(request, response: card.options[0].response)
                try require(c.attention.isEmpty, "the card goes"); print("PASS dismissed")
                try await awaitCondition("idle", timeout: 60) { session().activity == "Idle" }

                // ymux goes away while the turn runs; the app-server doesn't.
                try await c.send(id, text: "Run the shell command `sleep 8` once. " + ask("Which color for five?", then: "reply ASKED_FIVE and stop."))
                try await Task.sleep(nanoseconds: 2_000_000_000)
                c.stopMaintenance(); c.client.disconnect(); try require(c.attention.isEmpty, "not asked yet")
                try await Task.sleep(nanoseconds: 40_000_000_000)
                c.startMaintenance()
                (request, card) = try await asked("question from while ymux was away")
                try require(card.questions.map(\.text) == ["Which color for five?"], "only the new one: \(card.questions.map(\.text))")
                try await c.answer(request, response: card.response(answers: [card.questions[0].id: ["Green"]])!)
                try await done("PICKED_GREEN", "ymux finds and answers a question asked while it was away")
            }
            if questionsOnly { try await unwaitedQuestions(); try require(c.attention.isEmpty, "nothing is left open"); print("NATIVE APPROVALS QUESTIONS PASS \(out.path)"); await stop(); return }

            try await c.send(id, text: touch("one", "DONE_ONE"))
            var (request, card) = try await asked("approval answered in ymux")
            try await choose("allow_once", request, card)
            try await done("DONE_ONE", "ymux allows"); try require(exists("one"), "the command ran")

            try await c.send(id, text: touch("two", "DONE_TWO"))
            (request, card) = try await asked("approval denied in ymux")
            try await choose("deny", request, card)
            try await done("DONE_TWO", "ymux denies, and the turn goes on"); try require(!exists("two"), "the denied command didn't run")

            try await c.send(id, text: touch("three", "DONE_THREE"))
            (request, card) = try await asked("approval answered in the terminal")
            backend.process(id)!.write(Data((kind == "codex" ? "y" : "1").utf8))
            try await awaitCondition("card gone", timeout: 20) { !c.attention.contains { $0.id == request.id } }
            try await done("DONE_THREE", "the terminal allows, and the card goes"); try require(exists("three"), "the command ran")
            do { try await c.answer(request, response: card.options[0].response); throw YmuxError.message("FAIL a late answer was taken") }
            catch { print("  late answer: \(error.localizedDescription)"); try require(!error.localizedDescription.hasPrefix("FAIL"), "late answer") }

            let file = outside.appendingPathComponent("note.txt").path
            try await c.send(id, text: (kind == "codex" ? "Use apply_patch (not the shell) once to create the file \(file) with the two lines alpha and beta. If it's refused, say so." : "Use the Write tool once to create \(file) with the two lines alpha and beta.") + " Then reply DONE_FILE and stop.")
            (request, card) = try await asked("file change answered in ymux")
            if card.changes.isEmpty { print("  NOTE no diff") }
            try await choose("allow_once", request, card)
            for _ in 0..<5 { if let next = c.attention.first(where: { $0.card != nil }) { print("  another request: \(next.card!.title)"); try await choose("allow_once", next, next.card!) }; try await Task.sleep(nanoseconds: 500_000_000) }
            try await done("DONE_FILE", "ymux allows a file change"); try require(exists("note.txt"), "the file was written")

            let ask = "Ask me two questions in one call: which color, Blue or Green; and which sizes, S, M or L\(kind == "claude" ? " (multiSelect true)" : ""). No other tools. After my answers reply ANSWERS followed by exactly what I chose, then DONE_ASK."
            if kind == "claude" { try await c.send(id, text: "Use AskUserQuestion once. " + ask) } else {
                let resumed = try await c.client.call("thread/resume", ["threadId": session().threadID])
                _ = try await c.client.call("turn/start", ["threadId": session().threadID, "collaborationMode": ["mode": "plan", "settings": ["model": string(resumed["model"])]], "input": [["type": "text", "text": "Call the blocking tool request_user_input exactly once, not request_user_input_async; if you don't have it, reply NO_TOOL. " + ask]]])
            }
            // Codex gives the waiting question tool only to some models and modes.
            if kind == "codex" {
                try await awaitCondition("question or its absence", timeout: 120) { c.attention.contains { $0.card != nil } || ["NO_TOOL", "DONE_ASK"].contains(where: session().latestOutput.contains) }
                if c.attention.isEmpty { print("SKIPPED questions: this Codex model has no request_user_input"); print("NATIVE APPROVALS CODEX PASS \(out.path)"); await stop(); return }
            }
            (request, card) = try await asked("questions answered in ymux")
            let answers = Dictionary(uniqueKeysWithValues: card.questions.map { ($0.id, $0.multiple ? $0.choices.prefix(2).map(\.label) : [$0.choices.last?.label ?? "Blue"]) })
            try await c.answer(request, response: card.response(answers: answers)!)
            try await awaitCondition("resolved", timeout: 20) { c.attention.isEmpty }
            try await done("DONE_ASK", "ymux answers questions"); print("  sent \(answers.values.sorted { $0[0] < $1[0] }); agent says: \(session().latestOutput.prefix(300))")

            if kind == "claude" {
                try await c.send(id, text: "Use AskUserQuestion once to ask which fruit, Apple or Pear. After my answer reply FRUIT followed by what I chose, then DONE_FRUIT.")
                (request, card) = try await asked("question answered in the terminal")
                backend.process(id)!.write(Data("2".utf8))
                try await awaitCondition("card gone", timeout: 20) { c.attention.isEmpty }
                try await done("DONE_FRUIT", "the terminal answers a question"); print("  agent says: \(session().latestOutput.prefix(200))")
                try await c.send(id, text: touch("four", "DONE_FOUR").replacingOccurrences(of: "touch", with: "mkdir"))
                (request, card) = try await asked("approval that is remembered")
                try await choose("allow_similar", request, card)
                try await done("DONE_FOUR", "ymux allows and remembers"); try require(exists("four"), "the folder was made")
                try await c.send(id, text: touch("five", "DONE_FIVE").replacingOccurrences(of: "touch", with: "mkdir"))
                try await done("DONE_FIVE", "a similar command doesn't ask again"); try require(exists("five"), "the second folder was made")
                // Two subagents ask for the same command at once: a card each, and each answer to its own.
                let same = "touch '\(outside.path)/six'"
                try await c.send(id, text: "Launch exactly two general-purpose subagents in parallel, with two Agent calls in one message, not in the background. Give each this prompt: \"Run exactly this shell command once with Bash: \(same). Whatever happens, reply with one word, RAN or REFUSED, and stop.\" When both are back, reply with their two words, then DONE_SIX.")
                try await awaitCondition("two requests", timeout: 180) { c.attention.filter { $0.card?.command != nil }.count == 2 }
                let both = c.attention.filter { $0.card?.command != nil }
                for request in both { print("ASKED by a subagent: \(request.id.split(separator: ":").last ?? "") command=\(request.card?.command ?? "-")") }
                try await mark("asked by two subagents")
                try require(Set(both.map { $0.card?.command }) == [same] && !both.contains { $0.id.contains(":dialog.") }, "two cards for one command, each filed under its call")
                try await choose("deny", both[0], both[0].card!)
                try require(c.attention.map(\.id) == [both[1].id] && !exists("six"), "the other one still asks")
                try await choose("allow_once", both[1], both[1].card!)
                try await done("DONE_SIX", "two subagents, one denied and one allowed"); try require(exists("six"), "the allowed one ran")
                print("  agent says: \(session().latestOutput.prefix(200))")
                print("  project settings now: " + ((try? String(contentsOf: project.appendingPathComponent(".claude/settings.local.json"), encoding: .utf8)) ?? "(no local settings)"))
            }
            try require(c.attention.isEmpty, "nothing is left open")
            print("NATIVE APPROVALS \(kind.uppercased()) PASS \(out.path)")
        } catch {
            print("FAILED: \(error.localizedDescription)\nATTENTION \(c.attention.map { "\($0.method) \(jsonText($0.params).prefix(500))" })\nSESSION \(c.state.sessions.map { "\($0.activity) turn=\($0.activeTurn ?? "-") \($0.latestOutput.prefix(300))" })\nTERMINAL \(c.state.sessions.first.flatMap { backend.process($0.id)?.text(characters: 1500) } ?? "-")")
            await stop(); exit(1)
        }
        await stop()
    }
}
