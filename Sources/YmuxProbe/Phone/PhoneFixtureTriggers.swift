import Foundation
import YmuxCore

/// Script triggers for the phone's Triggers segment, added by `/triggers?on=1` (the other tests'
/// Scheduled tab stays as it was). A goal "Track seed prices" whose lead proposed:
/// - `seed.prices`: approved, then a changed version waiting for approval, so its card shows a
///   diff; the goal's check waits on it with `{"crops": ["tomato", "pepper"]}`.
/// - `garden.rain`: a new trigger waiting for approval.
/// `/trigger?id=…` says each version's status in order, with the last decision's reason;
/// `/trigger-events?title=…` counts the goal's evidence events about a rejected or revoked trigger.
@MainActor enum PhoneFixtureTriggers {
    static let goalTitle = "Track seed prices"
    static let pricesV1 = "#!/bin/sh\n# Prints one line per crop's seed price.\nfor crop in tomato pepper; do\n  echo \"price $crop 2.40\"\ndone\n"
    static let pricesV2 = "#!/bin/sh\n# Prints one line per crop's seed price, and the shop's stock.\nfor crop in tomato pepper; do\n  echo \"price $crop 2.40\"\n  echo \"stock $crop 12\"\ndone\n"
    static let rain = "#!/bin/sh\n# Prints a line when rain is forecast for tomorrow.\necho \"rain tomorrow 4mm\"\n"

    static func add(_ c: Coordinator, frontID: String, project: URL) throws {
        let goal = try c.updateGoal(managerID: frontID, args: ["title": goalTitle, "project_ids": [project.path],
            "ledger_message": "I'll watch the seed shop's prices and buy when tomato seeds drop below 2.00."])
        var lead = Session(projectID: project.path, title: "Seed lead", workspace: project.path, manager: true)
        lead.threadID = "fixture-seed-lead"; lead.activity = "Idle"
        lead.parentID = frontID; lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1
        c.state.sessions.append(lead)
        if let i = c.state.goals?.firstIndex(where: { $0.id == goal.id }) { c.state.goals?[i].managerID = lead.id; c.state.goals?[i].coordinatorGeneration = 1 }
        let params: [[String: Any]] = [["name": "crops", "type": "string_list", "required": true, "description": "The crops to price"]]
        let first = try c.proposeTrigger(lead, args: ["id": "seed.prices", "title": "Seed prices", "description": "One line per crop: its seed price at the shop.",
                                                      "params": params, "every_seconds": 3600, "script": pricesV1])
        try c.decideTrigger(id: "seed.prices", version: first["version"] as? String ?? "", decision: .approve)
        let current = c.state.goals!.first { $0.id == goal.id }!
        _ = try c.updateGoal(managerID: lead.id, args: ["goal_id": goal.id, "expected_revision": current.revision, "work_state": "external",
            "external_checks": [["condition": "Tomato seeds cost less than 2.00", "check_method": "The seed shop's price list",
                                 "next_check_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(86400)),
                                 "trigger": ["name": "seed.prices", "args": ["crops": ["tomato", "pepper"]], "every_seconds": 3600]]]])
        _ = try c.proposeTrigger(lead, args: ["id": "seed.prices", "title": "Seed prices and stock", "description": "One line per crop: its seed price and how many packets the shop has.",
                                              "params": params, "every_seconds": 3600, "script": pricesV2])
        _ = try c.proposeTrigger(lead, args: ["id": "garden.rain", "title": "Rain tomorrow", "description": "A line when rain is forecast for tomorrow, so the lead can skip watering.",
                                              "every_seconds": 1800, "env": ["WEATHER_API_KEY", "WEATHER_REGION"], "script": rain])
        try c.persist()
    }

    // MARK: The whole flow (`/trigger-flow?step=…`)

    static let flowGoal = "Watch the frost list"
    static var flowFile: URL?

    /// One step of a script trigger's life, as a lead and the world drive it; each answers with
    /// `state` (and prints it, for the fixture's log):
    /// - `propose`: a goal whose lead proposes `frost.dates` (it prints a file's lines) and makes a
    ///   check wait on it. It's saved and pending; nothing runs.
    /// - `poll`: Poll now on the check, which does nothing while the version waits for approval.
    /// - `change`: a new line in the file, then Poll now: the lead's goal gets "A trigger fired: ".
    /// - `edit`: the lead proposes a changed script.
    /// - `state`: the versions, the check's wait, its lines, the goal's events and what ran.
    static func flow(_ c: Coordinator, step: String, frontID: String, project: URL) -> String {
        do {
            switch step {
            case "propose":
                let file = c.directory.deletingLastPathComponent().appendingPathComponent("frost-dates.txt")
                try "frost 2026-11-28 -2C\nfrost 2026-12-01 -1C\n".write(to: file, atomically: true, encoding: .utf8)
                flowFile = file
                let goal = try c.updateGoal(managerID: frontID, args: ["title": flowGoal, "project_ids": [project.path], "ledger_message": "I'll cover the seedlings on frost nights."])
                var lead = Session(projectID: project.path, title: "Frost lead", workspace: project.path, manager: true)
                lead.threadID = "fixture-frost-lead"; lead.activity = "Idle"; lead.parentID = frontID; lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1
                c.state.sessions.append(lead)
                if let i = c.state.goals?.firstIndex(where: { $0.id == goal.id }) { c.state.goals?[i].managerID = lead.id; c.state.goals?[i].coordinatorGeneration = 1 }
                _ = try c.proposeTrigger(lead, args: ["id": "frost.dates", "title": "Frost dates", "description": "One line per forecast frost night.", "every_seconds": 3600, "wake": "immediate",
                                                      "params": [["name": "below", "type": "integer", "default": 0, "description": "Only nights at or below this temperature"]],
                                                      "script": flowScript(file, extra: "")])
                let current = c.state.goals!.first { $0.id == goal.id }!
                _ = try c.updateGoal(managerID: lead.id, args: ["goal_id": goal.id, "expected_revision": current.revision, "work_state": "external",
                    "external_checks": [["condition": "A frost night is forecast", "check_method": "trigger frost.dates", "next_check_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(86400)),
                                         "trigger": ["name": "frost.dates", "args": ["below": 0], "every_seconds": 3600]]]])
            case "poll", "change":
                if step == "change", let file = flowFile { try (String(contentsOf: file, encoding: .utf8) + "frost 2026-12-04 -4C\n").write(to: file, atomically: true, encoding: .utf8) }
                guard let goal = c.state.goals?.first(where: { $0.title == flowGoal }), let check = goal.checks.first else { return "no goal" }
                c.pollPullRequestWatchNow(goalID: goal.id, checkID: check.id)
            case "edit":
                guard let goal = c.state.goals?.first(where: { $0.title == flowGoal }), let lead = c.state.sessions.first(where: { $0.id == goal.managerID }), let file = flowFile else { return "no goal" }
                _ = try c.proposeTrigger(lead, args: ["id": "frost.dates", "title": "Frost dates and wind", "description": "One line per forecast frost night, with the wind.", "every_seconds": 3600, "wake": "immediate",
                                                      "params": [["name": "below", "type": "integer", "default": 0, "description": "Only nights at or below this temperature"]],
                                                      "script": flowScript(file, extra: "curl -s https://wind.example.invalid/today || true\n")])
            default: break
            }
            try c.persist()
        } catch { return "error " + error.localizedDescription }
        let text = flowState(c)
        print("TRIGGER-FLOW \(step)\n" + text + "\nTRIGGER-FLOW END"); fflush(stdout)
        return text
    }

    private static func flowScript(_ file: URL, extra: String) -> String {
        "#!/bin/sh\n# Forecast frost nights, from the garden's weather file.\n\(extra)cat '\(file.path)'\n"
    }

    /// The flow's state, one fact per line.
    static func flowState(_ c: Coordinator) -> String {
        var lines = ["versions " + c.scriptVersions("frost.dates").map { "\($0.status.rawValue):\($0.shortVersion)" + ($0.reason.map { "(\($0))" } ?? "") }.joined(separator: " ")]
        if let goal = c.state.goals?.first(where: { $0.title == flowGoal }), let check = goal.checks.first, let wait = check.trigger {
            lines.append("wait \(c.resolve(wait).word) version=\(wait.version.map { String($0.prefix(8)) } ?? "nil")")
            lines.append("baseline " + (wait.watch.baseline.map { $0.joined(separator: " | ") } ?? "nil"))
            lines.append("polls \(wait.watch.lastPollAt == nil ? "none" : "yes") failures=\(wait.watch.failures)")
            lines.append("requests \(goal.humanActions.count)" + goal.humanActions.map { " [" + $0 + "]" }.joined())
            for event in goal.reviewEvents ?? [] { lines.append("event \(event.delivery) " + event.reason.replacingOccurrences(of: "\n", with: " ⏎ ")) }
        }
        let folder = c.directory.appendingPathComponent("triggers")
        let scripts = (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("scripts").path)) ?? []
        let states = (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("state").path)) ?? []
        lines.append("ran scripts=\(scripts.filter { $0.hasPrefix("frost.dates") }.count) state_dirs=\(states.filter { $0.contains("frost.dates") }.count)")
        return lines.joined(separator: "\n")
    }

    static func status(_ c: Coordinator, id: String) -> String {
        let versions = c.scriptVersions(id)
        return versions.map(\.status.rawValue).joined(separator: ",") + (versions.last(where: { [.rejected, .revoked].contains($0.status) })?.reason.map { " reason=" + $0 } ?? "")
    }

    static func waits(_ c: Coordinator, id: String) -> String { String(c.triggerWaiters(id).count) }

    static func events(_ c: Coordinator, title: String) -> String {
        let goal = c.state.goals?.first { $0.title == title }
        return String((goal?.reviewEvents ?? []).filter { $0.reason.contains("rejected trigger") || $0.reason.contains("revoked trigger") }.count)
    }
}
