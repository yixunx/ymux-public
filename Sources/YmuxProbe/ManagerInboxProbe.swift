import Foundation
import YmuxCore

extension Probe {
    /// --manager-inbox-fixture DIR or --manager-inbox-live DIR (#349).
    @MainActor static func managerInboxProbe(live: Bool) async throws {
        let flag = live ? "--manager-inbox-live" : "--manager-inbox-fixture"
        guard let i = CommandLine.arguments.firstIndex(of: flag), CommandLine.arguments.indices.contains(i + 1) else { throw YmuxError.message("Pass a private harness directory") }
        let root = URL(fileURLWithPath: CommandLine.arguments[i + 1])
        let project = root.appendingPathComponent("projects/Inbox check")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.state.settings.executable = root.appendingPathComponent("agents-off/codex").path
        if !live {
            c.state.settings.claudeExecutable = root.appendingPathComponent("agents-off/claude").path
            c.state.settings.piExecutable = root.appendingPathComponent("agents-off/pi").path
        }
        c.discoverProjects()
        let backend = PTYTerminalBackend(model: c); c.terminals = backend
        defer { backend.stopAll(); c.stopMaintenance(); c.client.disconnect() }
        func until(_ name: String, _ done: () -> Bool) async throws {
            for _ in 0..<900 { if done() { print("PASS " + name); return }; try await Task.sleep(nanoseconds: 200_000_000) }
            throw YmuxError.message("Timed out: " + name)
        }
        var choice: ModelChoice?
        if live {
            c.startMaintenance()
            try await until("Claude catalog ready") { c.availableModelChoices.contains { $0.provider == .claude && $0.model.contains("haiku") } }
            choice = c.availableModelChoices.filter { $0.provider == .claude && $0.model.contains("haiku") }.min { $0.effort.count < $1.effort.count }
        }
        var manager = Session(projectID: project.path, title: "Goal manager", workspace: project.path, manager: true)
        manager.activity = "Idle"; manager.threadID = "fixture-manager"
        let managerID: String
        if let choice {
            print("MODEL " + choice.id)
            managerID = try await c.createSession(projectID: project.path, title: "Goal manager", workspace: project.path, manager: true, modelChoice: choice)
            _ = try await c.refresh(managerID)
            try await until("Manager connected") { c.claudeIsConnected(managerID) && c.state.sessions.first { $0.id == managerID }?.activity == "Idle" }
        } else { managerID = manager.id; c.state.sessions = [manager] }
        var lead = Session(projectID: project.path, title: "Inbox delivery lead", workspace: project.path, manager: true)
        lead.threadID = "fixture-lead"; lead.parentID = managerID; lead.activity = "Idle"
        c.state.sessions.append(lead)
        let goal = try c.createGoal(title: "Plan the next run", detail: "Private inbox delivery check", projectIDs: [project.path], workState: .human, humanAction: "Review the inbox delivery check")
        if let i = c.state.goals?.firstIndex(where: { $0.id == goal.id }) { c.state.goals?[i].managerID = lead.id }
        if let i = c.state.sessions.firstIndex(where: { $0.id == lead.id }) { c.state.sessions[i].coordinatorGoalID = goal.id }
        let result = try await c.deliverMessage(from: lead.id, to: managerID, text: "The next run can be on Tuesday or Thursday. Please ask the user which day they want. Reference INBOX_349 in your reply.")
        print("DELIVERY " + jsonText(result))
        guard c.view.managerInboxCount == 1, c.state.sessions.first(where: { $0.id == managerID })?.activeTurn == nil else { throw YmuxError.message("Mail unexpectedly started a manager turn") }
        print("PASS Message queued without starting a turn")
        if !live { try c.persist("fixture.manager_inbox"); c.flushSaves(); print("DATA " + c.directory.path); return }
        _ = try await c.messageGoalManager("Hello. Any updates?")
        try await until("Manager finished and acknowledged inbox") {
            c.view.managerInboxCount == 0 && c.state.sessions.first { $0.id == managerID }?.activeTurn == nil && c.managerDiscussion.contains { $0.authorID == managerID }
        }
        let answer = c.managerDiscussion.last?.body ?? ""
        print("ANSWER " + answer)
        let tuesday = answer.localizedCaseInsensitiveContains("Tuesday") || answer.contains("周二") || answer.contains("星期二")
        let thursday = answer.localizedCaseInsensitiveContains("Thursday") || answer.contains("周四") || answer.contains("星期四")
        guard tuesday, thursday else { throw YmuxError.message("The manager's answer omitted the request") }
        print("PASS Real Claude Haiku read, acknowledged and surfaced the lead request")
        try c.persist("probe.manager_inbox"); c.flushSaves()
    }
}
