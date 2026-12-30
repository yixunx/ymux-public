import Foundation
import YmuxCore
import YmuxProtocol

/// #396: a goal whose agents show each state the phone's goal page lists, and that take the
/// phone's prompts through stand-in plugins (`connectFixtureTerminalAgent`). The fixture's
/// `/agents?on=1` adds it (`on=0` removes it), so the other tests' lists stay as they were;
/// `/prompts?session=…` says what that agent received: `count=N last=<base64 of the last text>`.
@MainActor enum PhoneFixtureAgents {
    static let goalTitle = "Paint the shed"
    static let titles: Set<String> = ["Shed lead", "Primer buyer", "Brush washer", "Colour picker", "Old helper", "Sander", trellis]
    /// Claude Code in the panel, so the phone shows its conversation. `/agent-says?text=…&id=…` adds to it (`tool=1`: a command),
    /// and `/agent-asks?request=piEditor` makes it ask (`FixtureAgentRequest`).
    static let trellis = "Trellis builder"
    /// What each agent received, by its title.
    static var received: [String: [String]] = [:]

    static func remove(_ c: Coordinator) {
        let ids = Set((c.state.goals ?? []).filter { $0.title == goalTitle }.map(\.id))
        let agents = Set(c.state.sessions.filter { titles.contains($0.title) }.map(\.id))
        c.state.sessions.removeAll { agents.contains($0.id) }
        c.state.goals?.removeAll { ids.contains($0.id) }
        c.attention.removeAll { agents.contains($0.sessionID) }
        received = [:]
    }

    static func add(_ c: Coordinator, frontID: String, project: URL) throws {
        remove(c)
        c.state.settings.claudeExecutable = "/usr/bin/true"
        let goal = try c.updateGoal(managerID: frontID, args: ["title": goalTitle, "project_ids": [project.path],
            "ledger_message": "Primer is on its way; the brushes need washing first."])
        func agent(_ title: String, claude: Bool = true, turn: String? = nil) -> Session {
            var s = Session(projectID: project.path, title: title, workspace: project.path, manager: false)
            s.threadID = "fixture-" + title.lowercased().replacingOccurrences(of: " ", with: "-")
            s.goalID = goal.id; s.activeTurn = turn; s.activity = turn == nil ? "Idle" : "Running"
            s.modelChoice = claude ? ModelChoice(provider: .claude, model: "claude-opus-5-5", effort: "") : ModelChoice(provider: .codex, model: "gpt-6", effort: "high")
            return s
        }
        var lead = Session(projectID: project.path, title: "Shed lead", workspace: project.path, manager: true)
        lead.threadID = "fixture-shed-lead"; lead.activity = "Idle"; lead.modelChoice = ModelChoice(provider: .claude, model: "claude-opus-5-5", effort: "")
        lead.parentID = frontID; lead.goalID = nil; lead.coordinatorGoalID = goal.id
        let primer = agent("Primer buyer", turn: "primer-turn"), brush = agent("Brush washer", turn: "brush-turn")
        let colour = agent("Colour picker")
        let old = agent("Old helper"), sander = agent("Sander", claude: false)
        var workers = [primer, brush, colour, old, sander]
        for i in workers.indices { workers[i].parentID = lead.id }
        c.state.sessions += [lead] + workers
        c.markFixtureHibernated(colour.id)
        if let i = c.state.goals?.firstIndex(where: { $0.id == goal.id }) { c.state.goals?[i].managerID = lead.id }
        for s in [lead, primer, brush, old] {
            let title = s.title
            c.connectFixtureTerminalAgent(s.id, verbatim: title != "Old helper") { text in received[title, default: []].append(text) }
        }
        c.askFixtureUser(brush.id, .command)
        let builder = agent(trellis); c.state.sessions.append(builder); c.state.sessions[c.state.sessions.count - 1].parentID = lead.id
        c.addToFixtureConversation(builder.id, conversation(), steps: [
            AgentFeedStep(id: "1", title: "Measure the wall", status: .done), AgentFeedStep(id: "2", title: "Cut the slats", status: .inProgress), AgentFeedStep(id: "3", title: "Paint it", status: .pending)])
        var messages = 0
        c.connectFixtureTerminalAgent(builder.id, turnSeconds: 20) { [weak c] text in
            received[trellis, default: []].append(text); messages += 1
            c?.addToFixtureConversation(builder.id, [AgentFeedItem(id: "sent-\(messages)", kind: .user, text: text)], status: "Thinking…")
        }
        try c.persist()
    }

    /// Two turns: enough tool calls to group, an edit, a failure and a table.
    private static func conversation() -> [AgentFeedItem] {
        func tool(_ id: String, _ kind: String, _ title: String, _ subtitle: String? = nil, _ status: AgentFeedItem.ToolStatus = .completed, output: String? = nil) -> AgentFeedItem {
            AgentFeedItem(id: id, kind: .tool, text: kind, title: title, subtitle: subtitle, toolStatus: status, output: output)
        }
        var edit = tool("t4", "edit_file", "Edit trellis.scad", "trellis.scad")
        edit.diffPath = "trellis.scad"; edit.diffOld = "slats = 9;\ngap = 40;\n"; edit.diffNew = "slats = 12;\ngap = 40;\nwood = \"larch\";\n"
        return [
            AgentFeedItem(id: "u1", kind: .user, text: "Design a trellis for the shed's south wall. It's 2.4 m wide."),
            AgentFeedItem(id: "th", kind: .thought, text: "The wall is 2400 mm. Twelve slats leave even gaps, and larch lasts outdoors without paint.", title: "Thinking"),
            tool("t1", "read_file", "Read wall.md", "wall.md", output: "width: 2400\nheight: 1800"), tool("t2", "run_command", "ls plans", output: "wall.md\ntrellis.scad"),
            tool("t3", "run_command", "openscad --check trellis.scad", nil, .failed, output: "ERROR: slats don't cover the wall\nline 1"), edit,
            tool("t5", "run_command", "openscad --check trellis.scad", output: "OK, 12 slats"),
            AgentFeedItem(id: "a1", kind: .assistant, text: "The trellis has **12 slats** of larch, 160 mm apart.\n\n| Part | Number | Length |\n|---|---|---|\n| Slat | 12 | 1800 mm |\n| Rail | 3 | 2400 mm |\n\nThe first version, with 9 slats, didn't cover the wall."),
            AgentFeedItem(id: "u2", kind: .user, text: "Order the wood too."),
            tool("t6", "run_command", "python3 order.py --wood larch --slats 12 --rails 3", output: (1...60).map { "line \($0): 1800 x 44 x 20 mm" }.joined(separator: "\n")),
            AgentFeedItem(id: "a2", kind: .assistant, text: "Ordered. It arrives on Thursday, and I'll cut the slats then."),
        ]
    }
    static func says(_ c: Coordinator, id: String, text: String, tool: Bool) -> String {
        guard let session = c.state.sessions.first(where: { $0.title == trellis }) else { return "missing" }
        let item = tool ? AgentFeedItem(id: id, kind: .tool, text: "run_command", title: text, toolStatus: .inProgress) : AgentFeedItem(id: id, kind: .assistant, text: text)
        c.addToFixtureConversation(session.id, [item], status: tool ? "Running command…" : nil)
        return "said"
    }

    /// The agent in the panel asks this, in place of what it asked before.
    static func asks(_ c: Coordinator, _ request: String) -> String {
        guard let session = c.state.sessions.first(where: { $0.title == trellis }), let request = FixtureAgentRequest(rawValue: request) else { return "missing" }
        c.attention.removeAll { $0.sessionID == session.id }
        c.askFixtureUser(session.id, request)
        return "asked"
    }

    static func prompts(_ title: String) -> String {
        let list = received[title] ?? []
        return "count=\(list.count) last=" + (list.last.map { Data($0.utf8).base64EncodedString() } ?? "")
    }
}
