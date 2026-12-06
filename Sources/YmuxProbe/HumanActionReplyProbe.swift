import Foundation
import YmuxCore

extension Probe {
    @MainActor static func humanActionReplyProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-action-reply-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects"), path = projects.appendingPathComponent("meta").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let manager = try await c.createSession(projectID: path, title: "Reply Alpha manager", workspace: path, manager: true, readOnly: true)
        let beta = try await c.createSession(projectID: path, title: "Reply Beta manager", workspace: path, manager: true, readOnly: true)
        let detail = "Private reply integration check. Read and acknowledge the user's contextual inbox message, then reconcile the feedback by replacing human_actions with exactly the corrected action they specify, acknowledge received inbox message IDs, and keep the goal active. Do not delegate, mark actions complete, do actual booking or do other work. This test only changes goal metadata."
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Plan launch", "detail": detail, "human_actions": ["Book Friday"]])
        let other = try c.updateGoal(managerID: beta, args: ["title": "Other launch", "human_actions": ["Book Friday"]])
        if CommandLine.arguments.contains("--seed") {
            let snoozed = try c.updateGoal(managerID: beta, args: ["title": "Snoozed reply", "human_actions": ["Choose a launch date"]])
            try c.setGoalStatus(snoozed.id, status: "snoozed", until: Date().addingTimeInterval(86400))
            for i in c.state.goals!.indices where c.state.goals![i].status == "active" { c.state.goals?[i].reviewState = "unknown" }
            for i in c.state.sessions.indices { c.state.sessions[i].x = 240 + Double(i) * 330; c.state.sessions[i].y = 200 }
            try c.persist("probe.reply_seed"); try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("seed.json"))
            print("REPLY UI SEED \(root.path)"); return
        }
        // A goal's lead: only a lead gets reviews once maintenance runs.
        if let i = c.state.goals?.firstIndex(where: { $0.id == goal.id }), let m = c.state.sessions.firstIndex(where: { $0.id == manager }) {
            c.state.goals?[i].automaticOwner = true; c.state.goals?[i].coordinatorGeneration = 1; c.state.goals?[i].projectIDs = [path]; c.state.goals?[i].workState = "human"
            c.state.sessions[m].coordinatorGoalID = goal.id; c.state.sessions[m].coordinatorGeneration = 1
        }
        try await c.send(manager, text: "Private integration check: read your goal \(goal.id), then end your turn and reply REPLY_READY. When human action feedback arrives later, read the indicated goal, follow its detail, and acknowledge the inbox messages while correcting the action. No other work or tools beyond goal and inbox operations.")
        try await waitFor("REPLY_READY", sessionID: manager, coordinator: c)
        let receipts = c.state.receipts.count
        c.startMaintenance()
        try c.replyToHumanAction(goal.id, action: "Book Friday", text: "Friday is incorrect. Replace the action with exactly: Book Saturday")
        guard c.state.goals?.first(where: { $0.id == goal.id })?.humanActions.isEmpty == true else { throw YmuxError.message("Reply did not remove the quoted action immediately") }
        try await awaitCondition("first reply reconciliation", timeout: 180) {
            c.state.goals?.first(where: { $0.id == goal.id })?.humanActions == ["Book Saturday"] && c.state.sessions.first(where: { $0.id == manager })?.activity == "Idle"
        }
        guard let changed = c.state.goals?.first(where: { $0.id == goal.id }), changed.humanActionReplies == nil, !(c.state.supervisorUpdates ?? []).contains(where: { $0.isHumanFeedback && $0.goalID == goal.id }), changed.humanActionCompletions == nil, c.state.receipts.count == receipts + 1 else { throw YmuxError.message("Manager did not reconcile the correction in one turn") }
        print("PASS idle manager reads exact user/action context in one new turn, changes Friday to Saturday, acknowledges feedback and creates a revised action")
        try c.replyToHumanAction(goal.id, action: "Book Saturday", text: "One further correction. Replace the action with exactly: Book Sunday")
        try await awaitCondition("second reply reconciliation", timeout: 180) {
            c.state.goals?.first(where: { $0.id == goal.id })?.humanActions == ["Book Sunday"] && c.state.sessions.first(where: { $0.id == manager })?.activity == "Idle"
        }
        guard c.state.goals?.first(where: { $0.id == other.id })?.revision == other.revision, c.state.receipts.count == receipts + 2 else { throw YmuxError.message("Reply changed unrelated goal or duplicated dispatch") }
        c.stopMaintenance(); try await c.restartHost()
        guard c.state.goals?.first(where: { $0.id == goal.id })?.humanActionReplies == nil && !(c.state.supervisorUpdates ?? []).contains(where: { $0.isHumanFeedback && $0.goalID == goal.id }) else { throw YmuxError.message("Restart lost acknowledged feedback state") }
        print("PASS idle manager gets one affected-goal review; other manager in same workspace untouched; no goal reply history is created; inbox acknowledgements survive restart")
        for goal in c.state.goals ?? [] { try c.setGoalStatus(goal.id, status: "done") }
        print("HUMAN ACTION REPLY PROBE PASS \(root.path)")
    }
}
