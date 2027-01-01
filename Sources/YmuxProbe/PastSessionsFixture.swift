import Foundation
import YmuxCore

extension Probe {
    /// `--past-sessions-fixture DIR [--theme ID] [--no-past] [--many N]` (#479): offline Dev data
    /// with a goal manager and a quick chat that have a discussion and past conversations, or none
    /// with `--no-past`. `--many` adds N generated ones, for timing the search. Nothing can start
    /// an agent, so only the conversations that share the current one's thread can be restored.
    @MainActor static func pastSessionsFixture() throws {
        let arguments = CommandLine.arguments
        guard let i = arguments.firstIndex(of: "--past-sessions-fixture"), arguments.indices.contains(i + 1) else { throw YmuxError.message("Pass a new directory") }
        let root = URL(fileURLWithPath: arguments[i + 1])
        let projects = root.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path
        c.state.settings.executable = root.appendingPathComponent("agents-off/codex").path
        c.state.settings.claudeExecutable = root.appendingPathComponent("agents-off/claude").path
        c.state.settings.piExecutable = root.appendingPathComponent("agents-off/pi").path
        if let t = arguments.firstIndex(of: "--theme"), arguments.indices.contains(t + 1) { c.state.settings.theme = arguments[t + 1] }
        let meta = try c.createProject(name: "0_meta", goal: "Route requests across projects")
        let misc = try c.createProject(name: "misc", goal: "Quick questions")
        let trip = try c.createProject(name: "33_kyoto_trip", goal: "Plan a spring trip to Kyoto")
        c.discoverProjects()
        c.state.settings.metaProject = meta.id; c.state.settings.quickChatProjectID = misc.id
        let opus = ModelChoice(provider: .claude, model: "claude-opus-5-5", effort: "high")
        let haiku = ModelChoice(provider: .claude, model: "claude-haiku-5-5", effort: "low")
        c.state.settings.modelCatalog = ModelCapability.claude([
            ["value": "opus", "resolvedModel": opus.model, "displayName": "Opus", "supportedEffortLevels": ["medium", "high"]],
            ["value": "haiku", "resolvedModel": haiku.model, "displayName": "Haiku", "supportedEffortLevels": ["low"]]])
        var manager = Session(projectID: meta.id, title: "Goal manager", workspace: meta.path, manager: true)
        manager.threadID = "fixture-manager"; manager.modelChoice = opus; manager.lastOutcome = "completed"
        var chat = Session(projectID: misc.id, title: "Quick chat", workspace: misc.path)
        chat.standalone = true; chat.quickChat = true; chat.threadID = "fixture-chat"; chat.modelChoice = haiku; chat.lastOutcome = "completed"
        c.state.sessions = [manager, chat]
        let now = Date()
        func talk(_ session: Session, _ turns: [(String, String)], ended: Date) -> [GoalLedgerEntry] {
            turns.enumerated().flatMap { n, turn -> [GoalLedgerEntry] in
                let at = ended.addingTimeInterval(Double(n - turns.count) * 240)
                var answer = GoalLedgerEntry(author: session.title, authorID: session.id, kind: "message", body: turn.1, createdAt: at.addingTimeInterval(60))
                answer.model = session.modelChoice?.model
                return [GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: turn.0, createdAt: at), answer]
            }
        }
        c.state.managerDiscussion = ManagerDiscussion(sessionID: manager.id)
        c.state.managerDiscussion?.entries = talk(manager, [
            ("Which goals are waiting for me today?", "Two:\n\n- **Pick the reading set**: five of nine articles\n- **Approve the Kyoto hotel**: the hold ends on Friday"),
            ("Snooze the reading set until Monday.", "Done. It comes back Monday at 9:00.")], ended: now.addingTimeInterval(-300))
        c.state.quickChatDiscussion = ManagerDiscussion(sessionID: chat.id)
        c.state.quickChatDiscussion?.entries = talk(chat, [
            ("How do I list the five largest files under a folder?", "```sh\nfind . -type f -exec du -h {} + | sort -rh | head -5\n```\n\n`du -h` prints each file's size and `sort -rh` puts the largest first.")], ended: now.addingTimeInterval(-900))
        if arguments.contains("--multiple-chats") {
            var second = Session(projectID: trip.id, title: "Quick chat", workspace: trip.path)
            second.standalone = true; second.quickChat = true; second.threadID = "fixture-chat-trip"; second.modelChoice = opus
            c.state.sessions.append(second)
            var record = ManagerDiscussion(sessionID: second.id)
            record.name = "Kyoto transit"
            record.entries = talk(second, [("How do I get from Kyoto Station to Arashiyama?", "Take the **JR Sagano Line** to Saga-Arashiyama. The ride takes about 15 minutes. From the station it’s a short walk to the bamboo grove.")], ended: now)
            record.unseenAt = now
            c.state.additionalQuickChatDiscussions = [second.id: record]
        }
        if !arguments.contains("--no-past") { try addPastSessions(c, manager: manager, chat: chat, projects: [misc, meta, trip], talk: talk, now: now) }
        if let m = arguments.firstIndex(of: "--many"), arguments.indices.contains(m + 1), let count = Int(arguments[m + 1]) { try addGenerated(c, chat: chat, project: misc, count: count, now: now) }
        let ui = WorkspaceUIState(model: c); ui.selectedID = manager.id
        try c.persist("probe.past_sessions_fixture"); c.flushSaves()
        print("NATIVE_DATA " + c.directory.path)
    }
    @MainActor private static func addPastSessions(_ c: Coordinator, manager: Session, chat: Session, projects: [Project],
                                                   talk: (Session, [(String, String)], Date) -> [GoalLedgerEntry], now: Date) throws {
        let hour: TimeInterval = 3600, day = 24 * hour
        let opus = manager.modelChoice!, haiku = chat.modelChoice!
        let astra = ModelChoice(provider: .codex, model: "gpt-6-astra", effort: "medium")
        func add(_ kind: SessionDiscussionKind, _ project: Project, _ model: ModelChoice, _ title: String, ago: TimeInterval, current: Bool = false, transcript: Bool = false, gone: Bool = false,
                 _ turns: [(String, String)]) throws {
            var session = kind == .goalManager ? manager : chat
            session.modelChoice = model; session.projectID = project.id; session.workspace = project.path
            if !current { session.threadID = UUID().uuidString.lowercased() }
            let entries = talk(session, turns, now.addingTimeInterval(-ago))
            let past = PastSession(id: entries[0].id, kind: kind, sessionID: session.id, threadID: session.threadID, provider: model.provider, model: transcript ? nil : model, title: title,
                                   projectID: gone ? "gone" : project.id, projectName: gone ? "21_balcony_garden" : project.name, startedAt: entries[0].createdAt, lastUsedAt: entries.last!.createdAt,
                                   messages: entries.count, fromTranscript: transcript ? true : nil)
            try c.pastSessions.save(past, of: session, entries: entries)
        }
        let misc = projects[0], meta = projects[1], trip = projects[2]
        let more = (1...4).map { ("And the next one, number \($0)?", "Goal \($0) is on track. Its lead finished the tests and is waiting for a review.") }
        try add(.goalManager, meta, opus, "Make a goal to compare three e-readers for the trip", ago: 3 * hour, current: true, [
            ("Make a goal to compare three e-readers for the trip. Budget 200 dollars.", "Created **Compare e-readers** in 33_kyoto_trip, led by claude-opus-5-5 on high effort.\n\n| Candidate | Price | Weight |\n|---|---|---|\n| Paper S | $149 | 158 g |\n| Paper M | $189 | 205 g |\n| Slate 7 | $199 | 230 g |\n\nThe lead will check battery life and Japanese dictionaries next."),
            ("Only ones that can show Japanese vertically.", "Told the lead. That rules out **Slate 7**; it will look for a third candidate."),
            ("Good. Remind me on Friday.", "The goal checks in on Friday at 9:00.")] + more)
        try add(.goalManager, meta, opus, "What did the leads finish this week?", ago: 1.2 * day, [
            ("What did the leads finish this week?", "Four goals closed:\n\n1. Fix the calendar sync\n2. Draft the Kyoto budget\n3. Summarize the raft papers\n4. Replace the router firmware"), ("Which one took longest?", "The router firmware, three days. The vendor's update page was down for two of them.")])
        try add(.goalManager, meta, opus, "Move the hotel question into the Kyoto goal", ago: 2.1 * day, [("Move the hotel question into the Kyoto goal", "Moved. The lead in 33_kyoto_trip now has the two hotels and your price limit.")])
        try add(.goalManager, meta, astra, "Start a review of the sidebar pull request", ago: 6 * day, [("Start a review of the sidebar pull request", "Started **Review the sidebar change** with a lead on gpt-6-astra."), ("Use xhigh effort", "Its lead is on xhigh now.")])
        try add(.goalManager, meta, opus, "每周五下午总结一下还没完成的目标", ago: 9 * day, [("每周五下午总结一下还没完成的目标", "好的。我建了一个每周五 16:00 的定时目标，会列出未完成的目标和卡住的原因。"), ("把已暂停的也算进去", "已加上。暂停的目标会单独列一组。")])
        try add(.goalManager, meta, opus, "Archive the projects I haven't touched since spring", ago: 24 * day, [("Archive the projects I haven't touched since spring", "Six projects had no activity since April. I archived them; their folders are unchanged.")])
        try add(.goalManager, meta, opus, "Which goals use the most tokens?", ago: 71 * day, transcript: true, [("Which goals use the most tokens?", "**Summarize the raft papers** does, with about a third of this week's use.")])
        try add(.goalManager, meta, opus, "Set up the reading project", ago: 400 * day, transcript: true, [("Set up the reading project", "Created **12_reading** with a reading list and a weekly goal.")])

        let image = c.discussionAttachmentDirectory(.quickChat)?.appendingPathComponent("assets")
        if let image { try FileManager.default.createDirectory(at: image, withIntermediateDirectories: true); try Data(base64Encoded: fixtureImage)!.write(to: image.appendingPathComponent("leaf.png")) }
        try add(.quickChat, misc, haiku, "Which plant is this?", ago: 2 * hour, current: true, [
            ("Which plant is this?\n\n![leaf](assets/leaf.png)", "It looks like **Pilea peperomioides**: round, flat leaves on thin stalks that meet near the leaf's middle."), ("How often should I water it?", "Once a week, when the top 2 cm of soil are dry. Turn it now and then, because it leans toward the window.")])
        try add(.quickChat, misc, haiku, "What's the difference between rebase and merge?", ago: 1.1 * day, [("What's the difference between rebase and merge?", "`git merge` joins two histories with a merge commit. `git rebase` replays your commits on top of the other branch, so the history stays a line but your commits get new IDs.\n\nRebase before you push; merge after others have your commits.")])
        try add(.quickChat, trip, haiku, "Is the JR pass worth it for Osaka, Kyoto and Nara?", ago: 4 * day, [("Is the JR pass worth it for Osaka, Kyoto and Nara?", "No. Those trips cost about ¥2,000 a day on local trains. The national pass only pays off with a long Shinkansen trip."), ("And with a day in Hiroshima?", "A return ticket from Osaka is about ¥21,000, so a regional Kansai–Hiroshima pass at ¥17,000 is cheaper.")])
        try add(.quickChat, misc, astra, "Convert this list of temperatures to Celsius", ago: 8 * day, [("Convert this list of temperatures to Celsius: 68, 72, 95", "20 °C, 22.2 °C and 35 °C.")])
        try add(.quickChat, misc, haiku, "When should I repot tomatoes?", ago: 33 * day, gone: true, [("When should I repot tomatoes?", "When they have their second pair of true leaves.")])
        try add(.quickChat, misc, haiku, "Regex for an ISO date", ago: 64 * day, transcript: true, [("Regex for an ISO date", "`\\d{4}-\\d{2}-\\d{2}` matches the shape. It also matches 2026-13-40, so parse the date to check it.")])
    }
    /// Conversations of forty messages, one of them with a rare word.
    @MainActor private static func addGenerated(_ c: Coordinator, chat: Session, project: Project, count: Int, now: Date) throws {
        let filler = String(repeating: "The store keeps each message in a row, and the list shows the newest conversation first. ", count: 12)
        for n in 0..<count {
            let at = now.addingTimeInterval(-Double(n + 100) * 43_200)
            var entries: [GoalLedgerEntry] = []
            for i in 0..<40 {
                let asks = i % 2 == 0, rare = n == count / 2 && i == 37
                let body = "Question \(i) of conversation \(n). " + filler + (rare ? "Here is the word quokka." : "")
                entries.append(GoalLedgerEntry(author: asks ? "You" : "Quick chat", authorID: asks ? "human" : chat.id, kind: asks ? "reply" : "message", body: body, createdAt: at.addingTimeInterval(Double(i) * 60)))
            }
            try c.pastSessions.save(PastSession(id: entries[0].id, kind: .quickChat, sessionID: chat.id, threadID: UUID().uuidString.lowercased(), provider: .claude, model: chat.modelChoice, title: "Generated conversation \(n)",
                                                projectID: project.id, projectName: project.name, startedAt: entries[0].createdAt, lastUsedAt: entries.last!.createdAt, messages: entries.count), of: chat, entries: entries)
        }
        for word in ["quokka", "conversation", "no such words"] {
            let start = Date(), found = try c.pastSessions.search(.quickChat, query: word)
            print("SEARCH \(word): \(found.count) found in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        }
    }
    private static let fixtureImage = "iVBORw0KGgoAAAANSUhEUgAAAKAAAAB4CAIAAAD6wG44AAAB0UlEQVR42u3dUU0DURRF0aMMAShCABpQhAwE8IEIBECa0KS8e8+sZBvoWT/tTGdevj4/VFxMAFiABViABViABRiwAAuwAAuwAN/q6fX5doBLIP8a4DbRSu9A7cYO127pcO2WDtpu5qDtZg7abuag7WYO2m7moO1mDt1u46DtZg7dbuPQ7TYO3W7j0O02Dt1u49DtNg7dbuPQ7TYO3W7j0O02Dt1uY8CA6W42Dt1uY8CA6W42BgyY7mZjwIDpbjYGDBjwZYFNP98YMGDAgFUIvGugt/eXn13BuB/4V9qNzIDv0V1kDPhO3S3GgO/XXWEMGDBgwIABAwbsWzRgv4MBu5IF2LVod5PcTQIMGDBgFQIz9rdZAdZkYMYePtNyYMYeANdyYMYzdQEDZrxZ15vuynUBA2a8Wdf7ost1vfG9XNeZDeW6Tl0p13VuUrmuk8/KdZ1dWK7r9NFyXecHl+s6Abxc9wDwxZn/f+ozwNc0PrLzMeBLMR9c+DBwPfPxbUcAVzIPWXUQcA3zqD3HAa9mHrjkUOB1zGM3HA08X3r+dDuAp0kvWmwZ8EHspSstBn60d8csPcB3w3d//H7giwcYsAALsAALsAALMGABFmAB1qP7BuPy63vljAtVAAAAAElFTkSuQmCC"
}
