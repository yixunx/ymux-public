import Foundation
import YmuxCore

/// Background goals for the phone's Goals tab (#295), added by `/background?on=1` and removed by
/// `/background?on=0`, so other tests' lists don't change. Each runs in the background:
/// - "Watch the weather feed": waits on a check, its lead idle. In Background.
/// - "Water the seedlings 11-11": its lead is in a turn. In Background, running.
/// - "Check the soil sensors": waits on a check while a worker has a turn. In Background, running.
/// - "Order compost": asks the user to approve an order. Needs you.
/// - "Back up garden photos": its lead's last turn failed. Surfaced, with the reason.
/// - "Garden digest 11-10": its schedule skipped a run because it's still open. Surfaced.
/// - "Water the seedlings 11-10": closed by its lead with nothing for the user. Background history.
/// - "Order compost 11-09": closed by the user. Done.
extension Probe {
    static let backgroundTitles = ["Watch the weather feed", "Water the seedlings 11-11", "Check the soil sensors", "Order compost",
                                   "Back up garden photos", "Garden digest 11-10", "Water the seedlings 11-10", "Order compost 11-09"]
    static let backgroundAgentTitles = ["Weather lead", "Seedlings lead", "Sensors lead", "Sensor reader", "Compost lead", "Photos lead", "Digest lead", "Done lead"]

    @MainActor static func addPhoneBackgroundGoals(_ c: Coordinator, frontID: String, project: URL) throws {
        removePhoneBackgroundGoals(c)
        let hour: TimeInterval = 3600
        func make(_ title: String, lead leadTitle: String, turn: String? = nil, outcome: String = "completed", configure: (inout Goal) -> Void = { _ in }) throws -> (Goal, Session) {
            let created = try c.updateGoal(managerID: frontID, args: ["title": title, "project_ids": [project.path], "ledger_message": "Started the run."])
            var lead = Session(projectID: project.path, title: leadTitle, workspace: project.path, manager: true)
            lead.threadID = "fixture-" + leadTitle.lowercased().replacingOccurrences(of: " ", with: "-"); lead.parentID = frontID
            lead.coordinatorGoalID = created.id; lead.coordinatorGeneration = 1
            lead.activeTurn = turn; lead.activity = turn == nil ? "Idle" : "Running"; lead.lastOutcome = outcome
            if outcome.hasPrefix("failed") { lead.reportedTurnID = leadTitle + "-turn"; lead.reportedTurnStatus = "failed" }
            c.state.sessions.append(lead)
            guard let i = c.state.goals?.firstIndex(where: { $0.id == created.id }) else { throw YmuxError.message("no goal") }
            c.state.goals![i].managerID = lead.id; c.state.goals![i].coordinatorGeneration = 1
            c.state.goals![i].background = true; c.state.goals![i].workState = "agent"
            c.state.goals![i].completionEvidence = "Run in progress."
            configure(&c.state.goals![i])
            let month = Date().addingTimeInterval(-30 * 86400)
            c.state.goals![i].updatedAt = month
            for j in (c.state.goals![i].ledgerEntries ?? []).indices { c.state.goals![i].ledgerEntries![j].createdAt = month }
            c.markGoalUpdatesSeen(created.id)
            return (c.state.goals![i], lead)
        }
        let check = { (condition: String) in GoalCheck(condition: condition, method: "Look at the feed", nextCheck: Date().addingTimeInterval(6 * hour)) }
        _ = try make("Watch the weather feed", lead: "Weather lead") { $0.workState = "external"; $0.checks = [check("Frost warning in the feed")] }
        _ = try make("Water the seedlings 11-11", lead: "Seedlings lead", turn: "seedlings-turn")
        let (sensors, sensorsLead) = try make("Check the soil sensors", lead: "Sensors lead") { $0.workState = "external"; $0.checks = [check("All sensors report")] }
        var reader = Session(projectID: project.path, title: "Sensor reader", workspace: project.path)
        reader.threadID = "fixture-sensor-reader"; reader.parentID = sensorsLead.id; reader.goalID = sensors.id
        reader.activeTurn = "reader-turn"; reader.activity = "Running"
        c.state.sessions.append(reader)
        _ = try make("Order compost", lead: "Compost lead") { $0.workState = "human"; $0.humanActions = ["Approve the compost order"] }
        _ = try make("Back up garden photos", lead: "Photos lead", outcome: "failed: {\"message\":\"The disk is full\"}")
        let (digest, _) = try make("Garden digest 11-10", lead: "Digest lead")
        var schedule = ScheduledGoal(schedule: GoalRepeat(kind: .daily, start: Date().addingTimeInterval(20 * hour)))
        schedule.title = "Garden digest {{timestamp}}"; schedule.detail = "Summarize the day in the garden."; schedule.background = true
        schedule = try c.saveScheduledGoal(schedule, expectedRevision: nil)
        if let i = c.state.scheduledGoals?.firstIndex(where: { $0.id == schedule.id }) {
            c.state.scheduledGoals![i].lastGoalID = digest.id; c.state.scheduledGoals![i].lastRun = Date().addingTimeInterval(-27 * hour)
            c.state.scheduledGoals![i].runCount = 3
            c.state.scheduledGoals![i].lastError = "Skipped the run at 07:00: the previous run's goal is still open"
            c.state.scheduledGoals![i].skippedRunAt = Date().addingTimeInterval(-3 * hour); c.state.scheduledGoals![i].skippedRuns = 1
        }
        _ = try make("Water the seedlings 11-10", lead: "Done lead") {
            $0.status = "done"; $0.completedAt = Date().addingTimeInterval(-20 * hour); $0.completionEvidence = "Watered all trays."; $0.closedInBackground = true
        }
        _ = try make("Order compost 11-09", lead: "Done lead") {
            $0.status = "done"; $0.completedAt = Date().addingTimeInterval(-44 * hour); $0.completionEvidence = "Ordered."
        }
        try c.persist()
        // The problems now, rather than after the next change.
        c.reconcileBackgroundGoals()
    }

    @MainActor static func removePhoneBackgroundGoals(_ c: Coordinator) {
        let ids = Set((c.state.goals ?? []).filter { backgroundTitles.contains($0.title) }.map(\.id))
        c.state.sessions.removeAll { backgroundAgentTitles.contains($0.title) }
        c.state.goals?.removeAll { ids.contains($0.id) }
        c.state.scheduledGoals?.removeAll { $0.title == "Garden digest {{timestamp}}" }
    }
}
