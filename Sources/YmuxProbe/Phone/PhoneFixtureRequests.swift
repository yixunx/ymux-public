import Foundation
import YmuxCore

/// A goal whose agents ask each kind of thing the phone's Needs you answers, or can only show. The
/// fixture's `/agent-requests?on=1` adds it (`on=0` removes it); `/agent-answer?session=…` is the
/// answer that agent got, in JSON, or `none`.
@MainActor enum PhoneFixtureRequests {
    static let goalTitle = "Build the fence"
    /// Who asks what. Two of one agent's requests would stand in one list, so each has its own.
    static let asks: [(title: String, claude: Bool, request: FixtureAgentRequest)] = [
        ("Post digger", true, .command), ("Panel buyer", true, .edit), ("Fence lead", true, .questions),
        ("Gate fitter", true, .terminal), ("Bookkeeper", false, .codexEdit), ("Permit clerk", false, .codexAsked)]
    static var answers: [String: String] = [:]

    static func addInbox(_ c: Coordinator, project: URL) throws {
        guard let manager = c.view.goalManagers.last else { throw YmuxError.message("Missing manager") }
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Check the build", "project_ids": [project.path],
            "ledger_message": "Review the working tree and run tests."])
        var lead = Session(projectID: project.path, title: "Build lead", workspace: project.path, manager: true)
        lead.parentID = manager.id; lead.coordinatorGoalID = goal.id
        c.state.sessions.append(lead)
        if let i = c.state.goals?.firstIndex(where: { $0.id == goal.id }) { c.state.goals?[i].managerID = lead.id }
        for (name, title, command) in [("chain", "Test runner", "git status && swift test 2>&1 | tail -20"),
                                        ("worker", "Reviewer", "git diff --stat")] {
            var worker = Session(projectID: project.path, title: title, workspace: project.path)
            worker.parentID = lead.id; worker.goalID = goal.id
            c.state.sessions.append(worker)
            try c.askFixtureCommand(worker.id, name: name, command: command, unsandboxed: name == "chain")
        }
        try c.askFixtureCommand(manager.id, name: "manager", command: "git log -5 --oneline")
        try c.persist()
    }

    static func remove(_ c: Coordinator) {
        let ids = Set((c.state.goals ?? []).filter { $0.title == goalTitle }.map(\.id)), titles = Set(asks.map(\.title))
        let agents = Set(c.state.sessions.filter { titles.contains($0.title) }.map(\.id))
        c.attention.removeAll { agents.contains($0.sessionID) }
        c.state.sessions.removeAll { agents.contains($0.id) }
        c.state.goals?.removeAll { ids.contains($0.id) }
        answers = [:]
    }
    static func add(_ c: Coordinator, frontID: String, project: URL) throws {
        remove(c)
        let goal = try c.updateGoal(managerID: frontID, args: ["title": goalTitle, "project_ids": [project.path],
            "ledger_message": "The plans are drawn. A few things need your go-ahead before we order."])
        var lead = Session(projectID: project.path, title: "Fence lead", workspace: "/Garden", manager: true)
        lead.parentID = frontID; lead.coordinatorGoalID = goal.id
        for ask in asks {
            var s = ask.title == lead.title ? lead : Session(projectID: project.path, title: ask.title, workspace: "/Garden", manager: false)
            if s.id != lead.id { s.parentID = lead.id; s.goalID = goal.id }
            s.threadID = "fixture-" + ask.title.lowercased().replacingOccurrences(of: " ", with: "-")
            s.activeTurn = "fixture-turn"; s.activity = "Running"
            s.modelChoice = ask.claude ? ModelChoice(provider: .claude, model: "claude-opus-5-5", effort: "") : ModelChoice(provider: .codex, model: "gpt-6", effort: "high")
            c.state.sessions.append(s)
            let title = ask.title
            c.askFixtureUser(s.id, ask.request) { answers[title] = $0 }
        }
        if let i = c.state.goals?.firstIndex(where: { $0.id == goal.id }) { c.state.goals?[i].managerID = lead.id }
        try c.persist()
    }
    /// Codex gets the answer to a question it didn't wait for as a message, which is then its instruction.
    static func answer(_ title: String, _ c: Coordinator) -> String {
        if let s = c.state.sessions.first(where: { $0.title == title }), s.modelChoice?.provider == .codex { return s.intent.isEmpty ? "none" : s.intent }
        return answers[title] ?? "none"
    }
}
