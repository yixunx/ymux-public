import Foundation
import YmuxCore

/// #396: a goal whose agents show each state the phone's goal page lists, and that take the
/// phone's prompts through stand-in plugins (`connectFixtureTerminalAgent`). The fixture's
/// `/agents?on=1` adds it (`on=0` removes it), so the other tests' lists stay as they were;
/// `/prompts?session=…` says what that agent received: `count=N last=<base64 of the last text>`.
@MainActor enum PhoneFixtureAgents {
    static let goalTitle = "Paint the shed"
    static let titles: Set<String> = ["Shed lead", "Primer buyer", "Brush washer", "Colour picker", "Old helper", "Sander"]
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
        try c.persist()
    }

    static func prompts(_ title: String) -> String {
        let list = received[title] ?? []
        return "count=\(list.count) last=" + (list.last.map { Data($0.utf8).base64EncodedString() } ?? "")
    }
}
