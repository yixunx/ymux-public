import Foundation
import YmuxCore

extension Probe {
    /// `--headless-requests claude|pi`: what an agent in the panel asks with cards of its own. Claude Code's folder
    /// trust (its settings file gets an entry for the throwaway folder), and the dialogs of a Pi extension.
    @MainActor static func headlessRequestsProbe() async throws {
        let args = CommandLine.arguments, claude = args[args.firstIndex(of: "--headless-requests")! + 1] == "claude"
        let root = URL(fileURLWithPath: "/private/tmp/ymux-headless-requests-\(UUID().uuidString.prefix(8))")
        let project = root.appendingPathComponent("projects/Requests")
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try "# Requests\n".write(to: project.appendingPathComponent("PROJECT.md"), atomically: true, encoding: .utf8)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.state.settings.executable = root.appendingPathComponent("no-codex-here").path
        if claude {
            try #"{"permissions": {"defaultMode": "default", "allow": ["Bash(touch allowed.txt)"]}}"#.write(to: project.appendingPathComponent(".claude/settings.json"), atomically: true, encoding: .utf8)
        } else {
            let dialogs = root.appendingPathComponent("dialogs.js"), wrapper = root.appendingPathComponent("pi")
            try """
            export default function (pi) {
              const tool = (name, description, run) => pi.registerTool({name, label: name, description, parameters: {type: 'object', properties: {}},
                async execute(id, args, signal, update, ctx) { return {content: [{type: 'text', text: JSON.stringify(await run(ctx.ui) ?? null)}], details: {}}; }});
              tool('survey', 'Asks the user everything', async ui => ({
                confirm: await ui.confirm('Water the garden?', 'It takes 20 litres.'), refused: await ui.confirm('Drain the pond?', 'It takes a day.'),
                select: await ui.select('Which wood?', ['Larch', 'Spruce']), input: await ui.input('How many posts?', 'A number'),
                editor: await ui.editor('Check the plan', 'Posts: 12\\nPanels: spruce'), dismissed: await ui.input('Anything else?') ?? 'nothing'}));
              tool('short_question', 'Asks a question that ends by itself', ui => ui.confirm('Still there?', 'Goes on after two seconds.', {timeout: 2000}));
              tool('long_question', 'Asks a question', ui => ui.confirm('Go on?', 'Waits for you.'));
            }
            """.write(to: dialogs, atomically: true, encoding: .utf8)
            let real = c.piExecutable
            try "#!/bin/sh\ncase \"$1\" in --session-id) exec '\(real)' -e '\(dialogs.path)' \"$@\";; esac\nexec '\(real)' \"$@\"\n".write(to: wrapper, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
            c.state.settings.piExecutable = wrapper.path
        }
        c.discoverProjects()
        c.terminals = PTYTerminalBackend(model: c)
        func pass(_ ok: Bool, _ what: String, _ detail: String = "") { print((ok ? "PASS " : "FAIL ") + what + (detail.isEmpty ? "" : " — " + detail)) }
        do {
            c.startMaintenance()
            try await awaitCondition("models", timeout: 90) { !claude || c.availableModelChoices.contains { $0.provider == .claude } }
            let model = claude ? c.availableModelChoices.first { $0.model.contains("haiku") && $0.effort == "low" } ?? c.availableModelChoices.first { $0.model.contains("haiku") } : ModelChoice(provider: .pi, model: "google/gemini-3.5-flash-lite", effort: "low")
            guard let model, let home = c.projects.first else { throw YmuxError.message("No model or project") }
            c.state.settings.allowedModels = [model]
            let id = try await c.createSession(projectID: home.id, title: "Requests", workspace: home.path, manager: false, readOnly: false, modelChoice: model)
            try await c.setHeadless(id, true); await c.loadSessionFeed(id)
            func session() -> Session { c.state.sessions.first { $0.id == id }! }
            func idle() async throws { try await awaitCondition("idle", timeout: 90) { session().activity == "Idle" && session().activeTurn == nil && c.attention.allSatisfy { !$0.holdsAgent } } }
            func card(_ what: String, _ matches: @escaping (Attention) -> Bool = { $0.holdsAgent }) async throws -> Attention {
                try await awaitCondition(what, timeout: 60) { c.attention.contains(where: matches) }
                let request = c.attention.first(where: matches)!, card = request.card
                print("CARD \(request.method): \(card?.title ?? "-") | \(card?.questions.first?.text ?? card?.detail ?? "-") | \((card?.options ?? []).map(\.label)) \((card?.questions.first?.choices ?? []).map(\.label))")
                return request
            }
            func say(_ text: String) async throws { _ = try await c.promptSession(id, text: text, steers: true) }
            func answers(_ text: String) -> Object { ["answers": ["answer": ["answers": [text]]]] }
            if claude {
                let trust = try await card("trust card") { $0.method == Attention.folderTrust }
                pass(!trust.holdsAgent && trust.card?.detail == "Bash(touch allowed.txt)" && trust.card?.path?.hasSuffix("projects/Requests") == true, "says which folder and rules")
                try await say("Run exactly this and nothing else: touch allowed.txt")
                let approval = try await card("approval")
                try await c.answer(trust, response: ["decision": "trust"])
                pass(!c.attention.contains { $0.method == Attention.folderTrust } && c.terminals?.isRunning(id) == true && session().activeTurn != nil, "trusting doesn't stop the running turn")
                try await c.answer(approval, response: ["decision": "allow_once"]); try await idle()
                try await Task.sleep(nanoseconds: 6_000_000_000); try await idle()
                try FileManager.default.removeItem(at: project.appendingPathComponent("allowed.txt"))
                var asked = false
                try await say("Run exactly the same command once more.")
                let end = Date().addingTimeInterval(60)
                while Date() < end, !(session().activeTurn == nil && FileManager.default.fileExists(atPath: project.appendingPathComponent("allowed.txt").path)) {
                    if let request = c.attention.first(where: \.holdsAgent) { asked = true; try await c.answer(request, response: ["decision": "allow_once"]) }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                pass(!asked && FileManager.default.fileExists(atPath: project.appendingPathComponent("allowed.txt").path), "the project's rule counts afterwards, in the same conversation")
                pass(!c.attention.contains { $0.method == Attention.folderTrust }, "and it doesn't ask again")
            } else {
                try await say("Call the survey tool once, then repeat its result exactly.")
                try await c.answer(try await card("confirm"), response: ["decision": "yes"])
                try await c.answer(try await card("second confirm") { $0.params["title"] as? String == "Drain the pond?" }, response: ["decision": "no"])
                let wood = try await card("select") { $0.params["method"] as? String == "select" }
                do { try await c.answer(wood, response: answers("Oak")); pass(false, "only listed answers") } catch { pass(true, "only listed answers", error.localizedDescription) }
                try await c.answer(wood, response: answers("Larch"))
                try await c.answer(try await card("input") { $0.params["method"] as? String == "input" }, response: answers("15"))
                let plan = try await card("editor") { $0.params["method"] as? String == "editor" }
                pass(plan.card?.questions.first?.prefill == "Posts: 12\nPanels: spruce", "an editor starts with its text")
                try await c.answer(plan, response: answers("Posts: 15\nPanels: larch"))
                try await c.answer(try await card("last input") { $0.params["title"] as? String == "Anything else?" }, response: ["decision": "dismiss"])
                try await idle()
                let result = c.liveOutput.feedState(for: id).items.last { $0.title == "survey" }?.output ?? ""
                pass(result.contains(#""confirm":true,"refused":false,"select":"Larch","input":"15","editor":"Posts: 15\nPanels: larch","dismissed":"nothing""#), "every answer arrives", result)
                try await say("Call the short_question tool once, then reply DONE.")
                _ = try await card("short question"); let shown = Date(); try await awaitCondition("closes by itself", timeout: 10) { c.attention.isEmpty }
                pass(true, "a question that ends by itself closes", String(format: "after %.1f s", Date().timeIntervalSince(shown))); try await idle()
                try await say("Call the long_question tool once, then reply DONE.")
                _ = try await card("long question"); try await c.interrupt(id); try await idle()
                pass(c.attention.isEmpty && session().reportedTurnStatus == "interrupted", "stopping closes the question", session().reportedTurnStatus ?? "-")
            }
            print("DONE")
        } catch { print("FAILED \(error.localizedDescription)") }
        c.stopMaintenance(); c.terminals?.stopAll()
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        try? FileManager.default.removeItem(at: root)
    }
}
