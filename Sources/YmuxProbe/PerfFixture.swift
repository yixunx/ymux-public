import Foundation
import YmuxCore
import YmuxMac

extension Probe {
    /// Offline stress workspace for the UI performance probe (#121): one large goal
    /// with a long discussion and many workers, plus padding goals and sessions.
    /// `--entries N` (default 10000), `--agents N` (50), `--goals N` (100).
    /// `--switch-goals N` (0) adds N goals for the goal-switch probe (#268), each with
    /// `--switch-entries N` (800) long Markdown posts (tables, code, an image), artifacts,
    /// a review guide, actions and workers; their image folders are printed as `ASSETS`.
    /// `--large-workspace` adds the shape of the Mac whose typing stalled (#485,
    /// `PerfFixture.LargeWorkspace`): done and background goals, review guides, archived
    /// sessions and Claude sessions; the ones a stand-in plugin polls are printed as `POLLED`.
    @MainActor static func perfFixture() throws {
        if let i = CommandLine.arguments.firstIndex(of: "--load"), CommandLine.arguments.indices.contains(i + 1) {
            let c = try Coordinator(directory: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
            print("PASS loaded \(c.state.goals?.count ?? 0) goals, \(c.state.sessions.count) sessions"); return
        }
        let (c, goal, polled, project) = try makePerfFixture()
        try c.saveGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "REPLY_DRAFT_MUST_SURVIVE"))
        for folder in try PerfFixture.addSwitchGoals(c, project: project, count: perfOption("--switch-goals", 0), entries: perfOption("--switch-entries", 800)) { print("ASSETS " + folder.path) }
        WorkspaceUIState(model: c).selectGoal(goal.id)
        try c.persist("probe.perf_fixture")
        c.flushSaves()
        print("NATIVE_DATA " + c.directory.path)
        print("GOAL " + goal.id)
        if !polled.isEmpty { print("POLLED " + polled.joined(separator: ",")) }
        print("PASS perf fixture: \(goal.ledgerEntries?.count ?? 0) entries, \(c.state.goals?.count ?? 0) goals, \(c.state.sessions.count) sessions, \((try JSONEncoder().encode(c.state)).count) bytes")
    }

    static func perfOption(_ name: String, _ fallback: Int) -> Int {
        let args = CommandLine.arguments
        return args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? Int(args[$0 + 1]) : nil } ?? fallback
    }

    /// The fixture `--perf-fixture` and `--stall-bench` share, in a new temporary folder.
    @MainActor static func makePerfFixture(large: Bool = CommandLine.arguments.contains("--large-workspace"), entries: Int = 10000, goals: Int = 100) throws -> (Coordinator, Goal, [String], URL) {
        let entryCount = perfOption("--entries", entries), agentCount = perfOption("--agents", 50), goalCount = perfOption("--goals", goals)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-perf-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/Perf project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.state.settings.executable = root.appendingPathComponent("offline-fixture-no-codex").path
        c.discoverProjects()
        let goal = try PerfFixture.populate(c, project: project, entries: entryCount, agents: agentCount, goals: goalCount)
        var polled: [String] = []
        if large {
            var shape = PerfFixture.LargeWorkspace()
            shape.polled = perfOption("--plugins", shape.polled)
            polled = try PerfFixture.addLargeWorkspace(c, project: project, claudeExecutable: root.appendingPathComponent("fake-claude"), shape: shape)
        }
        return (c, c.state.goals?.first { $0.id == goal.id } ?? goal, polled, project)
    }

    /// Headless timings of the main-thread work that grows with a large workspace (#485), on
    /// the `--large-workspace` fixture: `watchdogTick`, `reconcileBackgroundGoals` and the
    /// projection rebuild, then phases with stand-in plugins polling the real loopback
    /// listener, simulated typing, agent output and maintenance, measuring how long the main
    /// thread takes to pick up queued work. `--seconds N` per phase (10), `--plugins N` (30),
    /// `--tool-every S` (5). Defaults match the issue's recipe: `--entries 400 --goals 44`.
    @MainActor static func stallBench() async throws {
        let seconds = Double(perfOption("--seconds", 10)), toolEvery = Double(perfOption("--tool-every", 5))
        let (c, goal, polled, _) = try makePerfFixture(large: true, entries: 400, goals: 44)
        defer { try? FileManager.default.removeItem(at: c.directory.deletingLastPathComponent()) }
        let goals = c.state.goals ?? []
        print("fixture: \(goals.count) goals (\(goals.filter { $0.status == "done" }.count) done, \(goals.filter { $0.background == true }.count) background), \(c.state.sessions.count) sessions (\(c.state.sessions.filter(\.archived).count) archived), \(goals.reduce(0) { $0 + ($1.reviewGuides?.count ?? 0) }) review guides, \(c.state.supervisorUpdates?.count ?? 0) inbox updates")
        func ms(_ q: [Double]) -> String {
            let q = q.map { $0 * 1000 }.sorted()
            func pct(_ p: Double) -> Double { q.isEmpty ? 0 : q[min(q.count - 1, Int(Double(q.count) * p))] }
            return String(format: "n=%d p50=%.2f p90=%.2f max=%.2f ms", q.count, pct(0.5), pct(0.9), pct(1))
        }
        func cpu() -> Double { var t = timespec(); clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t); return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9 }
        // Settle what the first changes queue (background goals' first reconcile, the first rebuild).
        c.projection.applyIfStale(); c.reconcileBackgroundGoals()
        try? await Task.sleep(for: .milliseconds(200))
        _ = c.perfCounters.take()

        // 1. Each piece on its own.
        for _ in 0..<30 { PerfFixture.watchdogTick(c) }
        print("STAT watchdogTick " + ms(c.perfCounters.take().durations["watchdogTick"] ?? []))
        var goalPasses: [Double] = []
        for _ in 0..<30 { let began = ProcessInfo.processInfo.systemUptime; PerfFixture.reconcileGoals(c); goalPasses.append(ProcessInfo.processInfo.systemUptime - began) }
        print("STAT reconcileGoals " + ms(goalPasses))
        // A synchronous save (`persist`) waits on the main thread while the store encodes every row.
        var saves: [Double] = []
        if let i = c.state.sessions.firstIndex(where: { !$0.archived }) {
            for n in 0..<10 {
                c.state.sessions[i].lastOutcome = "stall bench \(n)"
                let began = ProcessInfo.processInfo.systemUptime; try? c.persist("stall bench"); saves.append(ProcessInfo.processInfo.systemUptime - began)
            }
        }
        print("STAT persist after one session's change " + ms(saves))
        // The agent inspector's "Report to" menu: every manager that isn't under this agent.
        if let agent = c.state.sessions.first(where: { $0.title.hasPrefix("Claude worker") }) {
            func legacy(_ id: String, of ancestor: String, _ sessions: [Session]) -> Bool {
                var cursor = sessions.first { $0.id == id }?.parentID, seen: Set<String> = [id]
                while let current = cursor, seen.insert(current).inserted { if current == ancestor { return true }; cursor = sessions.first { $0.id == current }?.parentID }
                return false
            }
            var before: [Double] = [], after: [Double] = []
            for _ in 0..<10 {
                var began = ProcessInfo.processInfo.systemUptime
                let a = c.state.sessions.filter { $0.manager && !$0.archived && $0.id != agent.id && !legacy($0.id, of: agent.id, c.state.sessions) }
                before.append(ProcessInfo.processInfo.systemUptime - began)
                began = ProcessInfo.processInfo.systemUptime
                let sessions = c.state.sessions, parents = Hierarchy.parents(sessions)
                let b = sessions.filter { $0.manager && !$0.archived && $0.id != agent.id && !Hierarchy.isDescendant($0.id, of: agent.id, parents: parents) }
                after.append(ProcessInfo.processInfo.systemUptime - began)
                if a.map(\.id) != b.map(\.id) { print("FAIL managers differ") }
            }
            print("STAT inspector managers, scanning as before #485 " + ms(before) + "; indexed " + ms(after))
        }
        let workers = c.state.sessions.indices.filter { c.state.sessions[$0].goalID == goal.id && !c.state.sessions[$0].manager }
        func toggle(_ n: Int) {
            // An agent's status changes, as a turn starting or ending does.
            let i = workers[n % workers.count]
            c.state.sessions[i].activity = c.state.sessions[i].activity == "Running" ? "Idle" : "Running"
        }
        var rebuilds: [Double] = [], reconciles: [Double] = []
        for n in 0..<30 {
            toggle(n)
            let before = c.projection.rebuildDurations.count, began = ProcessInfo.processInfo.systemUptime
            c.reconcileBackgroundGoals()
            reconciles.append(ProcessInfo.processInfo.systemUptime - began)
            rebuilds += c.projection.rebuildDurations.dropFirst(before)
            try? await Task.sleep(for: .milliseconds(5))
        }
        print("STAT reconcileBackgroundGoals after a change " + ms(reconciles))
        print("STAT projection rebuild inside it " + ms(rebuilds))
        var typed: [Double] = [], typedRebuilds = 0
        for n in 0..<30 {
            toggle(n)
            c.viewRefresh.keyPressed()
            let before = c.projection.rebuildDurations.count, began = ProcessInfo.processInfo.systemUptime
            PerfFixture.reconcileBackgroundGoalsAfterChange(c)
            typed.append(ProcessInfo.processInfo.systemUptime - began)
            typedRebuilds += c.projection.rebuildDurations.count - before
        }
        print("STAT reconcile queued by a change while typing " + ms(typed) + " projection rebuilds=\(typedRebuilds)")
        try? await Task.sleep(for: .milliseconds(400))
        c.projection.applyIfStale(); _ = c.perfCounters.take()

        // 2. Phases with load, measured by how long queued main-thread work waits.
        let endpoint = try await PerfFixture.connectFakePlugins(c, sessions: polled)
        let plugins = FakePlugins(endpoint: endpoint.endpoint, token: endpoint.token, plugins: endpoint.bindings.map { FakePlugins.Plugin(session: $0.session, binding: $0.binding, thread: $0.thread) }, toolEvery: toolEvery)
        let ping = MainThreadPing(interval: 0.005)
        let threads = workers.map { c.state.sessions[$0].threadID }
        for (n, i) in workers.enumerated() { c.state.sessions[i].activeTurn = "bench-turn-\(n)"; c.state.sessions[i].activity = "Running" }
        // The projection's run-loop observer, which this process has no run loop for: a frame's worth.
        let frames = Task { @MainActor in
            while !Task.isCancelled { c.projection.applyIfStale(deferringWhileTyping: true); try? await Task.sleep(for: .milliseconds(16)) }
        }
        defer { frames.cancel() }
        var typedRebuildCount = 0
        c.projection.addRebuildHandler { if c.viewRefresh.typing { typedRebuildCount += 1 } }
        ping.start(); plugins.start()
        defer { ping.stop(); plugins.stop() }
        func phase(_ name: String, typing: Bool, churn: Bool, maintenance: Bool) async {
            try? await Task.sleep(for: .milliseconds(500))
            _ = ping.take(); plugins.reset(); _ = c.perfCounters.take()
            let rebuildsBefore = c.projection.rebuilds, cpuBefore = cpu(), start = Date()
            typedRebuildCount = 0
            var lastTick = Date.distantPast, token = 0
            while Date().timeIntervalSince(start) < seconds {
                if typing { c.viewRefresh.keyPressed() }
                if churn { for thread in threads.prefix(10) { c.client.onNotification?("item/agentMessage/delta", ["threadId": thread, "delta": "token\(token) "]); token += 1 } }
                if maintenance, Date().timeIntervalSince(lastTick) >= 2 { lastTick = Date(); PerfFixture.watchdogTick(c) }
                try? await Task.sleep(for: .milliseconds(50))
            }
            let elapsed = Date().timeIntervalSince(start), main = cpu() - cpuBefore
            let waits = ping.take().map(\.wait), traffic = plugins.stats, counters = c.perfCounters.take()
            print("PHASE \(name) \(Int(elapsed)) s")
            print("  main-thread wait " + MainThreadPing.summary(waits))
            print(String(format: "  main-thread CPU %.0f ms/s", main / elapsed * 1000))
            print(String(format: "  plugin requests %.1f/s (%d failed), round trip ", Double(traffic.requests) / elapsed, traffic.failures) + ms(traffic.latencies))
            print(String(format: "  projection rebuilds %.1f/s (%d while typing), reconcileBackgroundGoals %.1f/s ", Double(c.projection.rebuilds - rebuildsBefore) / elapsed, typedRebuildCount, Double(counters.durations["reconcileBackgroundGoals"]?.count ?? 0) / elapsed) + ms(counters.durations["reconcileBackgroundGoals"] ?? []))
            print("  watchdogTick " + ms(counters.durations["watchdogTick"] ?? []))
        }
        await phase("plugins", typing: false, churn: false, maintenance: false)
        await phase("plugins+maintenance", typing: false, churn: false, maintenance: true)
        await phase("typing+output+plugins+maintenance", typing: true, churn: true, maintenance: true)
        print("PASS stall bench")
    }
}
