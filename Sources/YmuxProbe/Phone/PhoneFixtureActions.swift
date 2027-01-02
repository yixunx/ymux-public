import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import YmuxCore
import YmuxProtocol
import YmuxMac

/// More goals for the phone fixture (#261): every sidebar section (the Starred group, made
/// from stars as an upgrade makes it (#373), with a subgoal whose parent isn't in it; a
/// second group, Home; Snoozed, several Done), and a goal with an unfinished subgoal, which
/// Mark as Done must refuse with the Mac's message.
extension Probe {
    @MainActor static func addPhoneActionGoals(_ c: Coordinator, managerID: String, project: URL) throws {
        let passport = try c.updateGoal(managerID: managerID, args: ["title": "Renew the passport", "project_ids": [project.path], "ledger_message": "The form is filled in."])
        c.setGoalStarred(passport.id, true)
        let bike = try c.updateGoal(managerID: managerID, args: ["title": "Fix the bike", "ledger_message": "The chain is worn."])
        let chain = try c.updateGoal(managerID: managerID, args: ["title": "Order a chain", "parent_goal_id": bike.id, "ledger_message": "Two shops have it."])
        c.setGoalStarred(chain.id, true)
        let house = try c.updateGoal(managerID: managerID, args: ["title": "Move house", "ledger_message": "Boxes are ordered."])
        c.migrateStarredGoalsToGroups()
        try c.setGoalGroup(house.id, to: try c.createGoalGroup(named: "Home").id)
        _ = try c.updateGoal(managerID: managerID, args: ["title": "Pack the books", "parent_goal_id": house.id, "ledger_message": "Half done."])
        let fence = try c.updateGoal(managerID: managerID, args: ["title": "Paint the fence", "ledger_message": "Waiting for dry weather."])
        try c.setGoalStatus(fence.id, status: "snoozed", until: Date().addingTimeInterval(3 * 86400))
        for title in ["Book the dentist", "File the taxes", "Return the library books"] {
            let goal = try c.updateGoal(managerID: managerID, args: ["title": title, "ledger_message": "Done."])
            try c.setGoalStatus(goal.id, status: "done")
        }
        // Activity and unread state differ from goal to goal, for the phone's ordering:
        // everything read so far, then a lead post on one goal (unread), then the user's
        // own message with an image pasted on the Mac on another (read, newest).
        for goal in c.state.goals ?? [] { c.markGoalUpdatesSeen(goal.id) }
        let current = c.state.goals!.first { $0.id == bike.id }!
        _ = try c.updateGoal(managerID: managerID, args: ["goal_id": bike.id, "expected_revision": current.revision, "ledger_message": "Found a chain tool too."])
        guard let reading = c.state.goals?.first(where: { $0.title == "Sort the reading list" }) else { return }
        // The Mac's paste: its importer converts the image to PNG and stores it with the goal.
        let image = try c.importGoalLedgerImage(reading.id, data: phoneFixturePNG(width: 1200, height: 800))
        try c.sendGoalMessage(reading.id, text: "This is the shelf, pasted on the Mac.\n\n" + image)
    }

    /// A goal whose agents are still running, for Mark as Done's question (#269): its own lead
    /// and a worker with turns, a worker still starting, and a worker of a finished subgoal.
    /// Nothing runs them (the fixture has no Codex); their state says they're running.
    @MainActor static func addPhoneRunningAgentsGoal(_ c: Coordinator, frontID: String, project: URL) throws {
        let goal = try c.updateGoal(managerID: frontID, args: ["title": "Repot the herbs", "project_ids": [project.path], "ledger_message": "The new pots arrive today."])
        let pots = try c.updateGoal(managerID: frontID, args: ["title": "Pick the pots", "parent_goal_id": goal.id, "ledger_message": "Terracotta it is."])
        try c.setGoalStatus(pots.id, status: "done")
        func agent(_ title: String, goalID: String?, parentID: String, turn: String?, activity: String) -> Session {
            var s = Session(projectID: project.path, title: title, workspace: project.path, manager: goalID == nil)
            s.threadID = "fixture-" + title.lowercased().replacingOccurrences(of: " ", with: "-"); s.parentID = parentID
            s.goalID = goalID; s.activeTurn = turn; s.activity = activity
            return s
        }
        var lead = agent("Herb lead", goalID: nil, parentID: frontID, turn: "herb-lead-turn", activity: "Running"); lead.coordinatorGoalID = goal.id
        let soil = agent("Soil buyer", goalID: goal.id, parentID: lead.id, turn: "soil-turn", activity: "Running")
        let labels = agent("Label maker", goalID: goal.id, parentID: lead.id, turn: nil, activity: "Creating")
        let finder = agent("Pot finder", goalID: pots.id, parentID: lead.id, turn: "pot-turn", activity: "Running")
        c.state.sessions += [lead, soil, labels, finder]
        for id in [goal.id, pots.id] { if let i = c.state.goals?.firstIndex(where: { $0.id == id }) { c.state.goals?[i].managerID = lead.id } }
    }

    /// Goals that need the user while an agent works on them (#293), as the Mac's sidebar marks
    /// them: "Prune the roses", whose lead is in a turn, and "Install the rain gauge", whose own
    /// lead is idle while a worker of its subgoal "Mount the bracket" (working only) has a turn.
    /// The fixture's `/needs-you-working?on=1` adds them and `on=0` removes them, so the other
    /// tests' lists stay as they were. Their activity is a month old, so they sort last.
    static let needsYouWorkingTitles: Set<String> = ["Prune the roses", "Install the rain gauge", "Mount the bracket"]
    @MainActor static func removePhoneNeedsYouWorkingGoals(_ c: Coordinator) {
        let ids = Set((c.state.goals ?? []).filter { needsYouWorkingTitles.contains($0.title) }.map(\.id))
        c.state.sessions.removeAll { ["Rose lead", "Gauge lead", "Bracket fitter"].contains($0.title) }
        c.state.goals?.removeAll { ids.contains($0.id) }
    }
    @MainActor static func addPhoneNeedsYouWorkingGoals(_ c: Coordinator, frontID: String, project: URL) throws {
        removePhoneNeedsYouWorkingGoals(c)
        func lead(_ title: String, of goalID: String, turn: String?) -> Session {
            var s = Session(projectID: project.path, title: title, workspace: project.path, manager: true)
            s.threadID = "fixture-" + title.lowercased().replacingOccurrences(of: " ", with: "-"); s.parentID = frontID
            s.coordinatorGoalID = goalID; s.coordinatorGeneration = 1
            s.activeTurn = turn; s.activity = turn == nil ? "Idle" : "Running"
            return s
        }
        let roses = try c.updateGoal(managerID: frontID, args: ["title": "Prune the roses", "project_ids": [project.path],
            "human_actions": ["Say which bushes to keep"], "ledger_message": "I'm checking each bush for disease while you decide."])
        let gauge = try c.updateGoal(managerID: frontID, args: ["title": "Install the rain gauge", "project_ids": [project.path],
            "human_actions": ["Bring the phone near the Mac's Wi-Fi so I can install the gauge's app"], "ledger_message": "The bracket is being fitted meanwhile."])
        let bracket = try c.updateGoal(managerID: frontID, args: ["title": "Mount the bracket", "parent_goal_id": gauge.id, "ledger_message": "Drilling the post."])
        let rosesLead = lead("Rose lead", of: roses.id, turn: "rose-lead-turn"), gaugeLead = lead("Gauge lead", of: gauge.id, turn: nil)
        var fitter = Session(projectID: project.path, title: "Bracket fitter", workspace: project.path)
        fitter.threadID = "fixture-bracket-fitter"; fitter.parentID = gaugeLead.id; fitter.goalID = bracket.id
        fitter.activeTurn = "bracket-turn"; fitter.activity = "Running"
        c.state.sessions += [rosesLead, gaugeLead, fitter]
        let month = Date().addingTimeInterval(-30 * 86400)
        for (id, owner) in [(roses.id, rosesLead.id), (gauge.id, gaugeLead.id), (bracket.id, gaugeLead.id)] {
            guard let i = c.state.goals?.firstIndex(where: { $0.id == id }) else { continue }
            c.state.goals![i].managerID = owner
            if id != bracket.id { c.state.goals![i].coordinatorGeneration = 1 }
            c.state.goals![i].updatedAt = month
            for j in (c.state.goals![i].ledgerEntries ?? []).indices { c.state.goals![i].ledgerEntries![j].createdAt = month }
            c.markGoalUpdatesSeen(id)
        }
    }

    /// A goal whose requests have fixed answers (#400): "Paint the shed", with a colour to pick,
    /// a yes or no and a request that takes several answers. `/choices?on=1` adds it and `on=0`
    /// removes it, so the other tests' lists stay as they were.
    static let choicesGoalTitle = "Paint the shed"
    @MainActor static func removePhoneChoicesGoal(_ c: Coordinator) {
        let ids = Set((c.state.goals ?? []).filter { $0.title == choicesGoalTitle }.map(\.id))
        c.state.sessions.removeAll { $0.title == "Shed lead" }
        c.state.goals?.removeAll { ids.contains($0.id) }
    }
    @MainActor static func addPhoneChoicesGoal(_ c: Coordinator, frontID: String, project: URL) throws {
        removePhoneChoicesGoal(c)
        let goal = try c.updateGoal(managerID: frontID, args: ["title": choicesGoalTitle, "project_ids": [project.path], "work_state": "human",
            "human_actions": ["Pick the shed's colour", "Paint the door the same colour?", "Which tools should I buy?"],
            "action_choices": [["action": 0, "options": ["Sage green", "Barn red", "Slate grey"]],
                               ["action": 1, "options": ["Yes", "No, keep it white"]],
                               ["action": 2, "options": ["Roller", "Brushes", "Drop cloth"], "multiple": true]],
            "ledger_message": "The primer is dry. Three colours are in stock: sage green, barn red and slate grey."])
        var lead = Session(projectID: project.path, title: "Shed lead", workspace: project.path, manager: true)
        lead.threadID = "fixture-shed-lead"; lead.parentID = frontID; lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1; lead.activity = "Idle"
        c.state.sessions.append(lead)
        if let i = c.state.goals?.firstIndex(where: { $0.id == goal.id }) { c.state.goals![i].managerID = lead.id; c.state.goals![i].coordinatorGeneration = 1 }
        c.markGoalUpdatesSeen(goal.id)
    }
    @MainActor static func phoneFixtureLastReply(_ c: Coordinator, goalTitle: String) -> String {
        guard let goal = c.state.goals?.first(where: { $0.title == goalTitle }) else { return "no goal" }
        guard let reply = goal.ledgerEntries?.last(where: { $0.authorID == "human" && $0.kind == "reply" }) else { return "none" }
        return (reply.quotedAction ?? "") + " => " + reply.body
    }

    /// The fixture's `/stopping?title=…`: how many of the goal's agents Stop Them Too is stopping.
    @MainActor static func phoneFixtureStopping(_ c: Coordinator, title: String) -> String {
        guard let goal = c.state.goals?.first(where: { $0.title == title }) else { return "none" }
        let ids = Set(c.goalCanvasSessions(goal.id).map(\.id))
        return String(c.agentsBeingStopped.intersection(ids).count)
    }

    /// Scheduled goals for the phone's Scheduled tab (#266): a weekly one in a project, a
    /// daily one that's paused, and one that runs once, next week.
    @MainActor static func addPhoneScheduledGoals(_ c: Coordinator, project: URL) throws {
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: Date()))!
        var weekly = ScheduledGoal(schedule: GoalRepeat(kind: .weekly, start: calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)!, weekdays: [1, 4]))
        weekly.title = "Weekly garden check {{timestamp}}"; weekly.detail = "Walk the beds and note what needs doing."; weekly.projectIDs = [project.path]
        try c.saveScheduledGoal(weekly, expectedRevision: nil)
        var daily = ScheduledGoal(schedule: GoalRepeat(kind: .daily, start: calendar.date(bySettingHour: 7, minute: 30, second: 0, of: tomorrow)!))
        daily.title = "Water the seedlings"; daily.enabled = false
        try c.saveScheduledGoal(daily, expectedRevision: nil)
        var once = ScheduledGoal(schedule: GoalRepeat(kind: .once, start: calendar.date(bySettingHour: 18, minute: 0, second: 0, of: calendar.date(byAdding: .day, value: 7, to: tomorrow)!)!))
        once.title = "Plan the autumn bulbs"
        try c.saveScheduledGoal(once, expectedRevision: nil)
    }

    /// The fixture's `/runs?title=…`: how many times the scheduled goal whose title starts with
    /// that text has run, and how many goals have the title its runs give, as "runs/goals".
    @MainActor static func phoneFixtureRuns(_ c: Coordinator, title: String) -> String {
        guard let item = c.scheduledGoals.first(where: { $0.title.hasPrefix(title) }) else { return "none" }
        let prefix = item.title.components(separatedBy: ScheduledGoal.timestampToken)[0]
        let goals = (c.state.goals ?? []).filter { item.title.contains(ScheduledGoal.timestampToken) ? $0.title.hasPrefix(prefix) : $0.title == item.title }
        return "\(item.runCount ?? 0)/\(goals.count)"
    }

    /// A picture of a bookshelf in PNG: coloured spines on a pale wall.
    static func phoneFixturePNG(width: Int, height: Int) throws -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.93, green: 0.91, blue: 0.86, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let colors: [(CGFloat, CGFloat, CGFloat)] = [(0.75, 0.2, 0.2), (0.2, 0.45, 0.7), (0.25, 0.6, 0.35), (0.85, 0.65, 0.2), (0.45, 0.3, 0.6)]
        var x = 60
        for shelf in 0..<2 {
            let y = 100 + shelf * 340
            context.setFillColor(CGColor(red: 0.45, green: 0.3, blue: 0.2, alpha: 1)); context.fill(CGRect(x: 40, y: y - 20, width: width - 80, height: 20))
            x = 60
            for n in 0..<18 {
                let c = colors[(n + shelf) % colors.count], w = 40 + (n * 7) % 25, h = 200 + (n * 37) % 80
                context.setFillColor(CGColor(red: c.0, green: c.1, blue: c.2, alpha: 1)); context.fill(CGRect(x: x, y: y, width: w, height: h))
                x += w + 6
            }
        }
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        guard CGImageDestinationFinalize(destination) else { throw YmuxError.message("Couldn't make the fixture's picture") }
        return data as Data
    }

    /// The fixture's `/status?title=…`: the goal's status, or "none".
    @MainActor static func phoneFixtureStatus(_ c: Coordinator, title: String) -> String {
        c.state.goals?.first { $0.title == title }?.status ?? "none"
    }

    /// The fixture's `/images?title=…`: how many images the goal's discussion links,
    /// and how many of those files exist in its attachment folder, as "links/files".
    @MainActor static func phoneFixtureImages(_ c: Coordinator, title: String) -> String {
        guard let goal = c.state.goals?.first(where: { $0.title == title }) else { return "none" }
        let targets = (goal.ledgerEntries ?? []).flatMap { LedgerMarkdown.attachmentTargets(in: $0.body) }.filter { $0.hasSuffix(".png") }
        let directory = try? c.goalLedgerAttachmentDirectory(goal.id)
        let files = targets.filter { target in directory.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent(target).path) } ?? false }
        return "\(targets.count)/\(files.count)"
    }

    /// The goal manager's images (#325): "<linked>/<stored in its folder>", and whether the
    /// manager's last message gave it their paths ("paths" or "no paths").
    @MainActor static func phoneFixtureManagerImages(_ c: Coordinator) -> String {
        let targets = c.managerDiscussion.flatMap { LedgerMarkdown.attachmentTargets(in: $0.body) }.filter { $0.hasSuffix(".png") }
        let directory = c.discussionAttachmentDirectory(.goalManager)
        let files = targets.filter { target in directory.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent(target).path) } ?? false }
        let delivered = c.topManager.map { $0.intent.contains("Files the user attached, which you can read at these paths:") } ?? false
        return "\(targets.count)/\(files.count) " + (delivered ? "paths" : "no paths")
    }

    /// The goal manager's discussion for the phone's Manager tab (#280). A stand-in Codex
    /// host answers the fixture's goal manager ("Garden lead"), so messages from the phone
    /// get an answer after three seconds; one earlier answer is an update.
    @MainActor static func addPhoneManagerDiscussion(_ c: Coordinator, managerID: String) async throws {
        let appPost = (try? phoneFixtureAppPost(c)) ?? "The app isn't available."
        try await c.connectFixtureCodex(delay: 3) { text in
            if text.contains("archive app") { return appPost }
            if text.contains("Kyoto") { return "Created **Plan the Kyoto trip** in *Reading list* with a GPT-6 lead. It starts with flights and a shortlist of ryokans; I'll tell you here when it needs you." }
            if text.contains("reconciliation") { return "**Plan the spring beds** is waiting for you: bed 2's crop and the watering schedule. Nothing else changed." }
            return "Got it: “\(text.prefix(80))”. (The fixture answers every message like this.)"
        }
        func settled() async throws { for _ in 0..<100 where c.topManager?.activeTurn != nil { try await Task.sleep(nanoseconds: 50_000_000) } }
        _ = try await c.messageGoalManager("Plan a weekend trip to Kyoto in April and track it as a goal.")
        try await settled()
        try await c.send(managerID, text: "ymux goal reconciliation for the fixture's goals.", caller: "goal-review")
        try await settled()
        c.markManagerDiscussionSeen()
    }

    /// The archive-review example (#356) at a real path in the fixture's data folder, and a lead's
    /// post that shows it.
    /// `answers`: the block's `action` (#484), the index of the request the app answers.
    @MainActor static func phoneFixtureAppPost(_ c: Coordinator, answers: Int? = nil) throws -> String {
        let real = URL(fileURLWithPath: InlineAppFiles.realPath(c.directory.path) ?? c.directory.path).appendingPathComponent("inline-apps")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let file = real.appendingPathComponent("archive-review.html")
        if !FileManager.default.fileExists(atPath: file.path) {
            let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("docs/examples/inline-app-archive-review.html")
            try FileManager.default.copyItem(at: example, to: file)
        }
        return "Choose what to archive:\n\n```ymux-app\n{\"path\":\"\(file.path)\",\"title\":\"Archive candidates\",\"height\":460\(answers.map { ",\"action\":\($0)" } ?? "")}\n```"
    }
    /// With `request`, the lead asks it in the same call and the app answers it (#484).
    @MainActor static func phoneFixturePostApp(_ c: Coordinator, goal: Goal, request: String? = nil, artifacts: Bool = false) throws -> String {
        var args: [String: Any] = ["goal_id": goal.id, "expected_revision": goal.revision, "ledger_message": try phoneFixtureAppPost(c, answers: request.map { _ in goal.humanActions.count })]
        if artifacts, let body = args["ledger_message"] as? String, let path = InlineApp.fences(in: body).first?.block?.path {
            args["add_artifacts"] = [
                ["title": "Archive candidates", "app": path, "description": "Choose which projects to keep."],
                ["title": "Reading list", "url": "obsidian://open?vault=Notes&file=Books%2FReading%20list"],
                ["title": "Reference library", "url": "https://example.com/library", "description": "Sources for the next review."],
                ["title": "Review folder", "path": c.directory.path],
                ["title": "Previous list", "url": "https://example.com/archive"]
            ]
            var worker = Session(projectID: c.directory.path, title: "Catalog reviewer", workspace: c.directory.path)
            worker.threadID = "fixture-catalog-reviewer"; worker.parentID = goal.managerID
            worker.goalID = goal.id; worker.activity = "Idle"
            c.state.sessions.append(worker)
            args["pin_artifacts"] = [path]
            args["finish_artifacts"] = ["https://example.com/archive"]
        }
        if let request { args["human_actions"] = goal.humanActions + [request]; args["work_state"] = "human" }
        _ = try c.updateGoal(managerID: goal.managerID, args: args)
        guard let entry = c.goalLedger(goal.id).last else { return "failed" }
        if InlineApp.snapshots(in: entry.body).isEmpty { return "no snapshot" }
        return request == nil || InlineApp.fences(in: entry.body).first?.block?.request == request ? "posted" : "not linked"
    }
    /// The fixture's `/requests?goal=…`: the goal's open requests, one per line.
    @MainActor static func phoneFixtureRequests(_ c: Coordinator, goalTitle: String) -> String {
        c.state.goals?.first { $0.title == goalTitle }.map { $0.humanActions.joined(separator: "\n") } ?? "no goal"
    }
    @MainActor static func phoneFixtureAppState(_ c: Coordinator, goalTitle: String?, manager: Bool) -> String {
        let entries = manager ? c.managerDiscussion : (c.state.goals?.first { goal in goalTitle.map { goal.title == $0 } ?? true }.map { c.goalLedger($0.id) } ?? [])
        guard let app = entries.last(where: { $0.authorID != "human" && !InlineApp.snapshots(in: $0.body).isEmpty }) else { return "no app" }
        let surface: InlineApp.Surface = manager ? .manager : .goal(c.state.goals?.first { goal in goalTitle.map { goal.title == $0 } ?? true }?.id ?? "")
        let state = (try? c.inlineAppStateNowForProbe(InlineApp.Ref(surface: surface, entryID: app.id, index: 0))) ?? nil
        let results = entries.filter { $0.authorID == "human" && $0.body.contains("```ymux-app-result") }.count
        return "state=\(state ?? "nil") results=\(results)"
    }
}
