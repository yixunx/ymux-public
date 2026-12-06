import Foundation

/// The UI stress workspace (#121) that `ymux-probe --perf-fixture` and the host API
/// benchmark use: one large goal with a long discussion and many workers, plus
/// padding goals with idle sessions.
public enum PerfFixture {
    /// Fills `c` (whose projects folder holds `project`) and returns the large goal.
    @MainActor @discardableResult
    public static func populate(_ c: Coordinator, project: URL, entries entryCount: Int = 10000, agents agentCount: Int = 50, goals goalCount: Int = 100) throws -> Goal {
        let manager = Session(projectID: project.path, title: "Perf lead", workspace: project.path, manager: true)
        c.state.sessions = [manager]
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Perf: large goal", "detail": "# Stress fixture\n\nA long discussion with many active agents.", "human_actions": ["Review the stress result"]])
        var workers: [Session] = []
        for k in 0..<agentCount {
            var s = Session(projectID: project.path, title: "Worker \(k)", workspace: project.path)
            s.threadID = "perf-thread-\(k)"; s.goalID = goal.id; s.parentID = manager.id
            s.latestOutput = String(repeating: "Earlier output line for padding.\n", count: 300)
            s.x = Double(200 + (k % 10) * 260); s.y = Double(400 + (k / 10) * 200)
            workers.append(s)
        }
        // History of varied posts: Markdown messages, status lines, and requests.
        let start = Date().addingTimeInterval(-Double(entryCount) * 60)
        var entries: [GoalLedgerEntry] = []
        entries.reserveCapacity(entryCount)
        for n in 0..<entryCount {
            let author = workers.isEmpty || n % 7 == 0 ? manager : workers[n % workers.count]
            let at = start.addingTimeInterval(Double(n) * 60)
            switch n % 10 {
            case 0: entries.append(GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "Reply \(n): please check **item \(n)** and report back.", createdAt: at))
            case 1, 2: entries.append(GoalLedgerEntry(author: author.title, authorID: author.id, kind: "status", body: "Status \(n): working on part \(n).", createdAt: at))
            default:
                let body = "### Update \(n)\n\nProgress on `module-\(n % 40)`:\n\n- Finished step \(n)\n- Tests: **passing**\n\n```swift\nlet value = \(n)\n```\n\nSee [the notes](https://example.com/\(n)) · 中文 text."
                entries.append(GoalLedgerEntry(author: author.title, authorID: author.id, kind: "message", body: body, actions: n % 97 == 0 ? ["Decide on item \(n)"] : [], createdAt: at))
            }
        }
        guard let i = c.state.goals?.firstIndex(where: { $0.id == goal.id }) else { throw YmuxError.message("Missing goal") }
        c.state.goals?[i].ledgerEntries = (c.state.goals?[i].ledgerEntries ?? []) + entries
        c.state.sessions += workers
        // Padding: many other goals, each with a short discussion and idle sessions.
        var goals: [Goal] = []
        var idle: [Session] = []
        for k in 0..<goalCount {
            var g = c.state.goals![i]; g.id = UUID().uuidString; g.title = "Padding goal \(k)"
            g.ledgerDirectory = c.state.goals![i].ledgerDirectory.map { URL(fileURLWithPath: $0).deletingLastPathComponent().appendingPathComponent("padding-\(k)").path }
            g.ledgerEntries = (0..<20).map { GoalLedgerEntry(author: manager.title, authorID: manager.id, kind: "message", body: "Padding post \($0) for goal \(k).", createdAt: start.addingTimeInterval(Double($0))) }
            g.humanActions = k % 5 == 0 ? ["Look at padding goal \(k)"] : []
            goals.append(g)
            for w in 0..<3 {
                var s = Session(projectID: project.path, title: "Idle \(k).\(w)", workspace: project.path)
                s.threadID = UUID().uuidString; s.goalID = g.id; s.lastOutcome = "completed"
                s.latestOutput = String(repeating: "Finished output line for padding.\n", count: 200)
                idle.append(s)
            }
        }
        c.state.goals! += goals
        c.state.sessions += idle
        return c.state.goals!.first { $0.id == goal.id }!
    }

    /// Goals like the ones a busy workspace switches between (#268): long discussions of
    /// long Markdown posts (headings, lists, a table, a code block, links, sometimes an
    /// image at `assets/<goal>/shot.png`), a dozen artifacts, a review guide, two actions
    /// and a few workers each. Returns the folders the images go in; the caller writes them.
    @MainActor public static func addSwitchGoals(_ c: Coordinator, project: URL, count: Int, entries entryCount: Int) throws -> [URL] {
        guard count > 0, let template = c.state.goals?.first, let manager = c.state.sessions.first(where: \.manager) else { return [] }
        var folders: [URL] = []
        let start = Date().addingTimeInterval(-Double(entryCount) * 120)
        for k in 0..<count {
            var g = template; g.id = UUID().uuidString; g.title = "Switch goal \(k): a realistic long discussion"
            g.ledgerDirectory = template.ledgerDirectory.map { URL(fileURLWithPath: $0).deletingLastPathComponent().appendingPathComponent("switch-\(k)").path }
            // Each goal has its own lead, so the inspector changes agent on a switch, as it does for real.
            var lead = Session(projectID: project.path, title: "Switch \(k) lead", workspace: project.path, manager: true)
            lead.threadID = UUID().uuidString; lead.coordinatorGoalID = g.id; lead.coordinatorGeneration = g.coordinatorGeneration; lead.lastOutcome = "completed"
            lead.latestOutput = String(repeating: "Lead output line for the switch fixture.\n", count: 200)
            g.managerID = lead.id
            let workers = (0..<4).map { w -> Session in
                var s = Session(projectID: project.path, title: "Switch \(k) worker \(w)", workspace: project.path)
                s.threadID = UUID().uuidString; s.goalID = g.id; s.parentID = g.managerID; s.lastOutcome = "completed"
                s.latestOutput = String(repeating: "Finished output line for the switch fixture.\n", count: 200)
                return s
            }
            var entries: [GoalLedgerEntry] = [GoalLedgerEntry(author: manager.title, authorID: manager.id, kind: "description", body: "# Goal \(k)\n\nMake the thing work, with a long brief.\n\n" + String(repeating: "Background paragraph with **detail** and `code`. ", count: 20), createdAt: start)]
            for n in 1..<entryCount {
                let author = n % 6 == 0 ? lead : workers[n % workers.count]
                let at = start.addingTimeInterval(Double(n) * 120)
                if n % 9 == 0 { entries.append(GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "Thanks. Could you also look at **case \(n)**? It failed on my machine with `exit 1`.", createdAt: at)); continue }
                if n % 9 == 1 { entries.append(GoalLedgerEntry(author: author.title, authorID: author.id, kind: "status", body: "Status \(n): running the tests.", createdAt: at)); continue }
                var body = "## Report \(n)\n\nI looked at `Sources/Module\(n % 30)/File\(n % 17).swift` and found the cause. " + String(repeating: "The change keeps the old behavior for existing data, and the new path is covered by a test that fails without it. ", count: 6)
                body += "\n\n### What changed\n\n- Moved the parsing off the main thread\n- Cached the result per revision\n  - bounded to 64 entries\n  - invalidated on edit\n- Added [the design note](https://example.com/notes/\(n)) and [PR #\(n)](https://github.com/example/repo/pull/\(n))\n\n"
                body += "| Run | Before | After | Notes |\n|---|---:|---:|---|\n" + (0..<6).map { "| \($0 + 1) | \(120 + $0 * 7) ms | \(40 + $0) ms | warm cache, 中文说明 \($0) |" }.joined(separator: "\n") + "\n\n"
                body += "```swift\n" + (0..<24).map { "    let value\($0) = try parse(entry.body, revision: \(n + $0)) // line \($0)" }.joined(separator: "\n") + "\n```\n\n"
                if n % 5 == 0 { body += "![screenshot](assets/\(g.id)/shot.png)\n\n" }
                body += "> Note: the numbers above are from a debug build.\n\nNext I'll run the full suite and report back."
                // The newest post differs per goal, so a recording can tell goals' last screens apart.
                if n == entryCount - 1 { body += "\n\n## Goal \(k) in short\n\n" + (0...(2 + 3 * k)).map { "- Point \($0 + 1) of goal \(k)" }.joined(separator: "\n") }
                // Every other goal's newest post ends with a screenshot, as many real ones do.
                if n == entryCount - 1, k % 2 == 0 { body += "\n\n![screenshot](assets/\(g.id)/shot.png)" }
                entries.append(GoalLedgerEntry(author: author.title, authorID: author.id, kind: "message", body: body, actions: n == entryCount - 2 ? ["Review the change in [the guide](ymux://review?guide=x)"] : [], createdAt: at))
            }
            g.ledgerEntries = entries
            g.humanActions = ["Decide whether to ship goal \(k)", "Review the change"]
            g.artifacts = try GoalArtifact.parse((0..<12).map { ["url": "https://github.com/example/repo/pull/\(k * 100 + $0)", "title": "PR \(k * 100 + $0)", "description": "A pull request for part \($0) of goal \(k)."] })
            var guide = ReviewGuide(goalID: g.id, worktree: project.path)
            guide.versions = [ReviewGuideVersion(number: 1, base: "base", head: "head", summary: "Summary of the change for goal \(k).", leastCertain: "The cache bound.", notVerified: "Nothing.", steps: [], authorID: manager.id)]
            g.reviewGuides = [guide]
            c.state.goals?.append(g)
            c.state.sessions += [lead] + workers
            if let base = g.ledgerDirectory { folders.append(URL(fileURLWithPath: base).appendingPathComponent("assets/" + g.id)) }
        }
        return folders
    }
}
