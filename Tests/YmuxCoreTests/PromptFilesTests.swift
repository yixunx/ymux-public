import XCTest
@testable import YmuxCore
import YmuxPrompts
import YmuxProtocol

/// The Markdown in `prompts/` is what ymux sends (#507), and `prompts/rendered/` shows the complete
/// text of each kind of session. `scripts/render-prompts.sh` writes those files, with this test.
@MainActor final class PromptFilesTests: XCTestCase {
    private static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("prompts")
    private static let updates = ProcessInfo.processInfo.environment["YMUX_RENDER_PROMPTS"] == "1"

    /// As bytes: strings that differ only in how an accent is composed count as equal.
    private func markdown(in folder: URL) throws -> [String: Data] {
        let files = try XCTUnwrap(FileManager.default.subpaths(atPath: folder.path)).filter { $0.hasSuffix(".md") }
        return try Dictionary(uniqueKeysWithValues: files.map { ($0, try Data(contentsOf: folder.appendingPathComponent($0))) })
    }

    /// Every file is in the build as it is on disk, is used, and has no mistake in its markers.
    func testEveryFileIsInTheBuildAndUsed() throws {
        let files = try markdown(in: Self.folder).filter { $0.key != "README.md" && !$0.key.hasPrefix("rendered/") }
        XCTAssertEqual(Set(files.keys), Set(Prompt.allCases.map { $0.rawValue + ".md" }), "each file needs a case in prompts/loader/Prompt.swift")
        let readme = try String(contentsOf: Self.folder.appendingPathComponent("README.md"), encoding: .utf8)
        var included = Set<String>()
        for prompt in Prompt.allCases {
            XCTAssertEqual(Data(prompt.source.utf8), files[prompt.rawValue + ".md"], prompt.rawValue)
            XCTAssertTrue(prompt.source.hasPrefix("{%#"), "\(prompt.rawValue).md starts with a note on who gets it")
            XCTAssertTrue(readme.contains("(\(prompt.rawValue).md)"), "\(prompt.rawValue).md is missing from prompts/README.md")
            let template = try prompt.template()
            included.formUnion(template.includes)
            for name in template.includes { XCTAssertNotNil(Prompt(rawValue: name), "\(prompt.rawValue).md includes \(name).md") }
            for name in template.names { XCTAssertTrue(readme.contains("`\(name)`"), "\(name) (\(prompt.rawValue).md) is missing from prompts/README.md") }
        }
        XCTAssertEqual(included.filter { $0.hasPrefix("shared/") }, Set(Prompt.allCases.map(\.rawValue).filter { $0.hasPrefix("shared/") }), "a shared file nothing includes is never sent")
    }

    func testTheRenderedFilesAreCurrent() throws {
        let expected = try rendered().mapValues { Data($0.utf8) }, folder = Self.folder.appendingPathComponent("rendered")
        if Self.updates {
            try? FileManager.default.removeItem(at: folder)
            for (path, data) in expected {
                let url = folder.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
            }
        }
        let found = try markdown(in: folder)
        let stale = Set(found.keys).union(expected.keys).filter { found[$0] != expected[$0] }.sorted()
        XCTAssertEqual(stale, [], "prompts/rendered is out of date: run scripts/render-prompts.sh and commit what it changes")
        let readme = try String(contentsOf: Self.folder.appendingPathComponent("README.md"), encoding: .utf8)
        for path in expected.keys { XCTAssertTrue(readme.contains("(rendered/\(path))"), "rendered/\(path) is missing from prompts/README.md") }
    }

    // MARK: Rendering

    private func session(_ provider: AgentProvider, manager: Bool = false, revision: Int = Coordinator.reviewToolRevision, _ change: (inout Session) -> Void = { _ in }) -> Session {
        var s = Session(projectID: "/p", title: "Example", workspace: "/p", manager: manager)
        s.id = "‹session ID›"; s.threadID = "thread"; s.reviewToolRevision = revision
        s.modelChoice = ModelChoice(provider: provider, model: "m", effort: "low")
        change(&s)
        return s
    }
    private func lead(_ provider: AgentProvider, revision: Int = Coordinator.reviewToolRevision) -> Session {
        session(provider, manager: true, revision: revision) { $0.coordinatorGoalID = "‹goal ID›"; $0.coordinatorGeneration = 1 }
    }
    private func worker(_ provider: AgentProvider) -> Session { session(provider) { $0.parentID = "‹session ID of its lead or manager›" } }
    private func quickChat(_ provider: AgentProvider, revision: Int = Coordinator.reviewToolRevision) -> Session { session(provider, revision: revision) { $0.standalone = true; $0.quickChat = true } }
    private var sideChat: Session {
        session(.claude) { $0.standalone = true; $0.sideChatGoalID = "‹goal ID›"; $0.sideChatOrientation = "‹the goal's title, status, projects, description and open requests›" }
    }

    private func rendered() throws -> [String: String] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-prompts-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root)
        let routing = "‹the user's routing instructions, from Settings›"
        c.state.settings.goalRoutingInstructions = routing
        /// The text as a prompt carries it, from the functions that send it.
        func context(_ s: Session) -> String {
            c.state.sessions = [s]
            return s.provider == .codex ? c.currentInstructions(s) : c.terminalContext(s).text
        }
        func guide(_ topic: String, _ s: Session) throws -> String { string(try Coordinator.guide(topic, for: s, routing: routing)["guide"]) }
        let claude = lead(.claude), older = 0
        var goal = Goal(managerID: claude.id, title: "Example"); goal.id = "‹goal ID›"; goal.projectIDs = []
        c.state.goals = [goal]
        let olderLead = lead(.codex, revision: older)
        c.state.sessions = [olderLead]
        let olderRouting = try XCTUnwrap(c.olderLeadRouting(olderLead))
        c.state.goals = []

        var files: [String: String] = [:]
        func add(_ path: String, _ title: String, _ source: Prompt, _ text: String) {
            files[path + ".md"] = Self.page(title, sources: Self.sources(source, in: text), text)
        }
        add("sessions/goal-manager", "Goal manager", .goalManager, context(session(.claude, manager: true)))
        add("sessions/subordinate-manager", "Subordinate manager (ymux_start_manager)", .subordinateManager, context(session(.claude, manager: true) { $0.parentID = "‹session ID of its manager›" }))
        add("sessions/goal-lead", "Goal lead", .goalLead, context(claude))
        add("sessions/worker-claude-code", "Worker on Claude Code", .worker, context(worker(.claude)))
        add("sessions/worker-codex", "Worker on Codex", .worker, context(worker(.codex)))
        add("sessions/worker-pi", "Worker on Pi", .worker, context(worker(.pi)))
        files["sessions/worker-agy.md"] = Self.page("Worker on Antigravity CLI", sources: [.worker, .agy], context(worker(.agy)))
        add("sessions/quick-chat", "Quick chat", .quickChat, context(quickChat(.claude)))
        add("sessions/side-chat", "Side chat", .sideChat, context(sideChat))
        add("older-codex/goal-manager", "Goal manager in a Codex conversation from before any of the tools the conditions name", .goalManager, context(session(.codex, manager: true, revision: older)))
        add("older-codex/goal-lead", "Goal lead in a Codex conversation from before any of the tools the conditions name", .goalLead, context(olderLead))
        add("older-codex/goal-lead-routing", "Goal lead in an older Codex conversation: sent with each prompt while its goal has no project", .olderCodexRouting, olderRouting)
        add("older-codex/quick-chat", "Quick chat in a Codex conversation from before ymux_guide", .quickChat, context(quickChat(.codex, revision: older)))
        add("notes/linux-server", "Added after every session's instructions on a remote Linux host", .linuxServer, ServerNode.preamble(hostName: "‹host name›", projectsFolder: "‹projects folder›"))
        add("guides/inline-apps", "ymux_guide inline_apps, as a goal lead gets it", .inlineAppsGuide, try guide(Coordinator.inlineAppTopic, claude))
        add("guides/pr-review", "ymux_guide pr_review", .pullRequestGuide, try guide(Coordinator.pullRequestTopic, claude))
        add("guides/review-comments", "ymux_guide review_comments", .reviewCommentsGuide, try guide(Coordinator.reviewCommentsTopic, claude))
        add("guides/background-goals", "ymux_guide background_goals", .backgroundGoalsGuide, try guide(Coordinator.backgroundTopic, claude))
        add("guides/goal-routing", "ymux_guide goal_routing", .goalRoutingGuide, try guide(Coordinator.routingTopic, claude))
        add("guides/review-writing", "The writing guide ymux_review_diff returns", .reviewWritingGuide, ReviewWritingGuide.text)
        files["tools.md"] = Self.toolsPage([
            ("goal manager", Coordinator.dynamicTools(for: session(.claude, manager: true))),
            ("subordinate manager", Coordinator.dynamicTools(for: session(.claude, manager: true) { $0.parentID = "front" })),
            ("goal lead", Coordinator.dynamicTools(for: claude)),
            ("goal lead on a remote Linux host", Coordinator.dynamicTools(for: claude, localTasks: true)), ("worker", Coordinator.dynamicTools(for: worker(.claude))),
            ("quick chat", Coordinator.dynamicTools(for: quickChat(.claude))), ("side chat", Coordinator.dynamicTools(for: sideChat)),
            ("any session after a model change", Coordinator.handoffTools)])
        return files
    }

    /// The file and what it includes, directly or not, as far as `text` has it: an older Codex
    /// conversation's branches aren't in the others.
    private static func sources(_ prompt: Prompt, in text: String) -> [Prompt] {
        guard let template = try? prompt.template() else { return [prompt] }
        let included = template.includes.sorted().compactMap(Prompt.init(rawValue:)).filter { part in
            // The longest stretch between markers says whether the part is there.
            let stretches = part.source.components(separatedBy: "%}").map { $0.components(separatedBy: "{%")[0].trimmingCharacters(in: .newlines) }
            return stretches.max { $0.count < $1.count }.map(text.contains) == true
        }
        return included.reduce(into: [prompt]) { all, part in for source in sources(part, in: text) where !all.contains(source) { all.append(source) } }
    }
    private static let notice = "<!-- Generated by scripts/render-prompts.sh from prompts/. Don't edit. -->\n"
    private static func page(_ title: String, sources: [Prompt], _ text: String) -> String {
        notice + "> **\(title)**\\\n> Edit: " + sources.map { "[\($0.rawValue).md](../../\($0.rawValue).md)" }.joined(separator: ", ")
            + "\\\n> ‹Angle quotes› stand for what ymux fills in. The text sent starts below the line.\n\n---\n\n" + text + "\n"
    }

    /// Each tool once, with who has it; a tool whose description differs by role is there once for each.
    private static func toolsPage(_ roles: [(name: String, tools: [Object])]) -> String {
        var order: [String] = [], entries: [String: (tool: Object, roles: [String])] = [:]
        for (role, tools) in roles {
            for tool in tools {
                let key = jsonText(tool)
                if entries[key] == nil { order.append(key); entries[key] = (tool, []) }
                // The Linux lead's are the lead's, and more.
                if !(role.hasPrefix("goal lead on") && entries[key]!.roles.contains("goal lead")) { entries[key]!.roles.append(role) }
            }
        }
        var page = notice + "> **Tool descriptions, as every provider's agents get them**\\\n> The text is in the Swift code, beside each tool's parameters and checks (`tool(\"ymux_…\"` in Sources/YmuxCore), not in Markdown.\n"
        page += "\n| Tool | Who has it |\n| --- | --- |\n" + order.map { "| [\(string(entries[$0]!.tool["name"]))](#\(string(entries[$0]!.tool["name"]))) | \(entries[$0]!.roles.joined(separator: ", ")) |\n" }.joined()
        for key in order {
            let (tool, roles) = entries[key]!, schema = object(tool["inputSchema"])
            page += "\n## \(string(tool["name"]))\n\n*\(roles.joined(separator: ", "))*\n\n\(string(tool["description"]))\n"
            let parameters = parameters(schema, indent: "")
            if !parameters.isEmpty { page += "\n" + parameters }
        }
        return page
    }
    private static func parameters(_ schema: Object, indent: String) -> String {
        let required = Set(schema["required"] as? [String] ?? [])
        return object(schema["properties"]).sorted { $0.key < $1.key }.map { name, value in
            let value = object(value), items = object(value["items"])
            var type = (value["type"] as? String) ?? (value["type"] as? [String])?.joined(separator: " or ") ?? "any"
            if type == "array", let item = items["type"] as? String { type = "array of \(item)" }
            var notes = [type] + (required.contains(name) ? ["required"] : [])
            for source in [value, items] {
                for (key, limit) in source.sorted(by: { $0.key < $1.key }) where !["type", "description", "items", "properties", "required", "additionalProperties"].contains(key) {
                    notes.append(key == "enum" ? "one of " + ((limit as? [Any])?.map { "\($0)" } ?? []).joined(separator: ", ") : "\(key) \(limit)")
                }
            }
            let description = [value["description"], items["description"]].compactMap { $0 as? String }.joined(separator: " ").replacingOccurrences(of: "\n", with: "\n\(indent)  ")
            return "\(indent)- `\(name)` (\(notes.joined(separator: "; ")))" + (description.isEmpty ? "" : ": " + description) + "\n"
                + parameters(value, indent: indent + "  ") + parameters(items, indent: indent + "  ")
        }.joined()
    }
}
