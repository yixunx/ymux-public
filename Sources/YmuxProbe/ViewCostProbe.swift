import Foundation
import YmuxCore
import YmuxProtocol

extension Probe {
    /// `--view-cost`: main-thread time per change, at the perf fixture's size and at a
    /// workspace like the owner's (141 goals, ~3,100 discussion entries, 130 sessions).
    /// Each change is a live-status change (waiting sessions) or a state change (an
    /// agent's activity), alternating; after each, the probe times producing the
    /// workspace view (`VIEW_COST` builds only) and the sidebar projection's rebuild.
    ///
    /// Then, with a remote host attached (step 6b): a second coordinator of the same size
    /// served over a MemoryPipe to a `RemoteHost`, changed the same way. For each remote
    /// change it times the main thread's part (the view swap and that host's sidebar
    /// projection), the off-main build, and the change's latency to the view; and it runs the
    /// local loop again while the remote host streams, so the local costs can be compared.
    @MainActor static func viewCostProbe() async throws {
        func ms(_ seconds: Double) -> String { String(format: "%.3f", seconds * 1000) }
        func stats(_ xs: [Double]) -> String {
            let s = xs.sorted(); guard !s.isEmpty else { return "-" }
            return "p50=\(ms(s[s.count / 2])) p95=\(ms(s[min(s.count - 1, s.count * 95 / 100)])) max=\(ms(s.last!)) ms"
        }
        for (name, entries, agents, goals, sessionLimit) in [("fixture", 10000, 50, 100, Int.max), ("owner-size", 300, 20, 140, 130)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-view-cost-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let project = root.appendingPathComponent("projects/perf")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let c = try Coordinator(directory: root.appendingPathComponent("data"))
            c.state.settings.projectRoot = project.deletingLastPathComponent().path
            c.state.settings.executable = root.appendingPathComponent("offline").path
            c.discoverProjects()
            try PerfFixture.populate(c, project: project, entries: entries, agents: agents, goals: goals)
            if c.state.sessions.count > sessionLimit { c.state.sessions = Array(c.state.sessions.prefix(sessionLimit)) }
            // `--review-guides N` (#309): N reviews on every open goal, each with a replied thread
            // and one unread, so the sidebar projection lists them all.
            if let flag = CommandLine.arguments.firstIndex(of: "--review-guides"), flag + 1 < CommandLine.arguments.count, let count = Int(CommandLine.arguments[flag + 1]) {
                for g in (c.state.goals ?? []).indices where c.state.goals![g].status != "done" {
                    let goalID = c.state.goals![g].id
                    c.state.goals![g].reviewGuides = (0..<count).map { n in
                        ProbeReviewGuides.sample(goalID: goalID, worktree: project.path + "/checkout-\(n)", branch: "branch-\(n)", unseen: n == 0 ? Date() : nil)
                    }
                }
                print("REVIEWS \(name): \(count) per open goal")
            }
            let entryTotal = (c.state.goals ?? []).reduce(0) { $0 + ($1.ledgerEntries?.count ?? 0) }
            print("SIZE \(name): \(c.state.goals?.count ?? 0) goals, \(entryTotal) entries, \(c.state.sessions.count) sessions")
            c.projection.applyIfStale()
            var live: [Double] = [], liveProjection: [Double] = [], stateChange: [Double] = [], stateProjection: [Double] = []
            var liveTotal: [Double] = [], stateTotal: [Double] = []
            let worker = c.state.sessions.indices.last!
            for n in 0..<600 {
                let began = DispatchTime.now().uptimeNanoseconds
                if n % 2 == 0 { c.waitingSessionIDs = n % 4 == 0 ? [c.state.sessions[worker].id] : [] }
                else { c.state.sessions[worker].activity = n % 4 == 1 ? "Running" : "Idle" }
                var t = DispatchTime.now().uptimeNanoseconds
                // VIEW_COST_BEGIN
                _ = c.view
                let viewTime = Double(DispatchTime.now().uptimeNanoseconds - t) / 1e9
                (n % 2 == 0 ? { live.append(viewTime) } : { stateChange.append(viewTime) })()
                t = DispatchTime.now().uptimeNanoseconds
                // VIEW_COST_END
                c.projection.applyIfStale()
                let end = DispatchTime.now().uptimeNanoseconds
                let projectionTime = Double(end - t) / 1e9, total = Double(end - began) / 1e9
                if n % 2 == 0 { liveProjection.append(projectionTime); liveTotal.append(total) } else { stateProjection.append(projectionTime); stateTotal.append(total) }
            }
            if !live.isEmpty {
                print("VIEW \(name) live-status change: \(stats(live))")
                print("VIEW \(name) state change:       \(stats(stateChange))")
            }
            print("PROJECTION \(name) live-status change: \(stats(liveProjection))")
            print("PROJECTION \(name) state change:       \(stats(stateProjection))")
            print("TOTAL \(name) live-status change: \(stats(liveTotal))")
            print("TOTAL \(name) state change:       \(stats(stateTotal))")
            print("CONSISTENT \(name): \(c.projection.matchesModel)")
            // #295: the pass that keeps background goals' problems current runs after each change.
            // With every top-level goal in the background (the worst case), time it per change, after
            // the sidebar's projection is up to date (it is before each frame; reconcile reads it).
            for i in (c.state.goals ?? []).indices where c.state.goals![i].parentGoalID == nil { c.state.goals![i].background = true }
            c.reconcileBackgroundGoals()
            var reconcile: [Double] = []
            for n in 0..<200 {
                if n % 2 == 0 { c.waitingSessionIDs = n % 4 == 0 ? [c.state.sessions[worker].id] : [] }
                else { c.state.sessions[worker].activity = n % 4 == 1 ? "Running" : "Idle" }
                c.projection.applyIfStale()
                let t = DispatchTime.now().uptimeNanoseconds
                c.reconcileBackgroundGoals()
                reconcile.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e9)
            }
            print("RECONCILE \(name) every top-level goal in the background, per change: \(stats(reconcile))")
            for i in (c.state.goals ?? []).indices { c.state.goals![i].background = nil; c.state.goals![i].backgroundProblems = nil }
            // The queries the pages run, through the coordinator's functions (which v0.181.0 has too).
            var pages: [Double] = []
            for _ in 0..<40 {
                let t0 = DispatchTime.now().uptimeNanoseconds
                for s in c.state.sessions { _ = c.agentName(s); _ = c.phase(of: s); _ = c.isOnFinishedGoal(s) }
                for g in c.state.goals ?? [] { _ = c.goalCanvasSessions(g.id); _ = c.goalActionSources(g); _ = c.goalInputSessions(g); _ = c.phase(of: g); _ = c.goalOwner(g) }
                _ = c.needsYouItems(); _ = c.navigationTargets()
                pages.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9)
            }
            print("PAGES \(name) one pass of page queries: \(stats(pages))")
            var groups: [String: [Double]] = [:]
            func time(_ group: String, _ work: () -> Void) {
                let t0 = DispatchTime.now().uptimeNanoseconds; work(); groups[group, default: []].append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9)
            }
            for _ in 0..<40 {
                time("sessions: agentName, phase, isOnFinishedGoal") { for s in c.state.sessions { _ = c.agentName(s); _ = c.phase(of: s); _ = c.isOnFinishedGoal(s) } }
                time("goals: canvas sessions, action sources, input sessions") { for g in c.state.goals ?? [] { _ = c.goalCanvasSessions(g.id); _ = c.goalActionSources(g); _ = c.goalInputSessions(g) } }
                time("goals: goalOwner") { for g in c.state.goals ?? [] { _ = c.goalOwner(g) } }
                time("navigation: needsYouItems, navigationTargets") { _ = c.needsYouItems(); _ = c.navigationTargets() }
            }
            for (group, xs) in groups.sorted(by: { $0.key < $1.key }) { print("GROUP \(name) \(group): \(stats(xs))") }

            // The goal page's Needs-you panel (NeedsYouPanel.body: action sources, input
            // sessions, the attention note, which runs goalAttentionKind and goalWork), for
            // each goal, right after Needs-you changed (a worker's activity, a goal's
            // actions) and again with nothing changed.
            var panelFirst: [Double] = [], panelAgain: [Double] = [], worstGoal: (ms: Double, title: String, sessions: Int) = (0, "", 0)
            for n in 0..<120 {
                if n % 2 == 0 { c.state.sessions[worker].activity = n % 4 == 0 ? "Running" : "Idle" }
                else if let g = c.state.goals?.indices.randomElement() { c.state.goals![g].humanActions = n % 4 == 1 ? ["Check the build"] : [] }
                _ = c.view
                let goal = c.state.goals![n % c.state.goals!.count]
                func panel() { _ = c.goalActionSources(goal); _ = c.goalInputSessions(goal); _ = c.attentionNote(goal) }
                var t0 = DispatchTime.now().uptimeNanoseconds; panel(); panelFirst.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9)
                t0 = DispatchTime.now().uptimeNanoseconds; panel(); panelAgain.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9)
            }
            for goal in c.state.goals ?? [] {
                let t0 = DispatchTime.now().uptimeNanoseconds
                _ = c.goalActionSources(goal); _ = c.goalInputSessions(goal); _ = c.attentionNote(goal)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
                if ms > worstGoal.ms { worstGoal = (ms, goal.title, c.goalFamily(goal).flatMap { c.goalAssociatedSessions($0) }.count) }
            }
            print("NEEDSYOU \(name) panel queries right after a change: \(stats(panelFirst))")
            print("NEEDSYOU \(name) panel queries, nothing changed: \(stats(panelAgain))")
            print(String(format: "NEEDSYOU \(name) slowest goal: %.3f ms (%@, %d associated sessions)", worstGoal.ms, worstGoal.title, worstGoal.sessions))

            // A remote host of the same size.
            let remoteRoot = root.appendingPathComponent("remote")
            let remoteProject = remoteRoot.appendingPathComponent("projects/perf")
            try FileManager.default.createDirectory(at: remoteProject, withIntermediateDirectories: true)
            let r = try Coordinator(directory: remoteRoot.appendingPathComponent("data"))
            r.state.settings.projectRoot = remoteProject.deletingLastPathComponent().path
            r.state.settings.executable = remoteRoot.appendingPathComponent("offline").path
            r.discoverProjects()
            try PerfFixture.populate(r, project: remoteProject, entries: entries, agents: agents, goals: goals)
            if r.state.sessions.count > sessionLimit { r.state.sessions = Array(r.state.sessions.prefix(sessionLimit)) }
            let service = HostService(model: r, hostName: "view-cost-remote", ymuxVersion: "probe")
            service.workspaceBatchInterval = 0
            let host = RemoteHost(config: RemoteHostConfig(name: "remote", command: "pipe"), cacheDirectory: nil, baseSettings: { Settings() }, connector: { _ in
                MainActor.assumeIsolated {
                    let pipe = MemoryPipe(); service.serve(pipe.host, caller: .human(via: "probe"))
                    return RemoteLink(connection: pipe.client, stop: { pipe.client.close() })
                }
            })
            host.start(); defer { host.stop() }
            let connectStart = Date()
            while host.link != .connected || host.view.state.sessions.count != r.state.sessions.count { try await Task.sleep(nanoseconds: 5_000_000); if Date().timeIntervalSince(connectStart) > 60 { print("FAIL remote host didn't connect"); return } }
            print(String(format: "REMOTE \(name) connected and loaded in %.0f ms", Date().timeIntervalSince(connectStart) * 1000))
            host.projection.applyIfStale()
            let remoteWorker = r.state.sessions.indices.last!, remoteWorkerID = r.state.sessions[remoteWorker].id
            var swap: [Double] = [], latency: [Double] = []
            let builds = host.buildDurations.count, swaps = host.applyDurations.count, projections = host.projection.rebuildDurations.count
            for n in 0..<200 {
                let activity = n % 2 == 0 ? "Running" : "Idle"
                let began = DispatchTime.now().uptimeNanoseconds
                r.state.sessions[remoteWorker].activity = activity
                while host.view.session(remoteWorkerID)?.activity != activity { try await Task.sleep(nanoseconds: 200_000) }
                latency.append(Double(DispatchTime.now().uptimeNanoseconds - began) / 1e9)
                swap.append(host.applyDurations.last ?? 0)
                host.projection.applyIfStale()
            }
            // Every rebuild of the remote host's projection, whoever ran it (the run-loop observer or the probe).
            let remoteProjection = Array(host.projection.rebuildDurations.dropFirst(projections))
            print("REMOTE \(name) view swap (main): \(stats(swap))")
            print("REMOTE \(name) projection rebuild (main): \(stats(remoteProjection))")
            print("REMOTE \(name) projection rebuilds \(remoteProjection.count) for 200 changes")
            print("REMOTE \(name) view build (off main): \(stats(Array(host.buildDurations.dropFirst(builds))))")
            print("REMOTE \(name) change to view latency: \(stats(latency))")
            print("REMOTE \(name) rebuilds \(host.buildDurations.count - builds) for 200 changes; swaps \(host.applyDurations.count - swaps)")
            print("CONSISTENT \(name) remote: \(host.projection.matchesModel)")

            // The local loop again while the remote host streams.
            var liveR: [Double] = [], stateR: [Double] = [], projR: [Double] = []
            for n in 0..<300 {
                r.state.sessions[remoteWorker].activity = n % 2 == 0 ? "Running" : "Idle"
                if n % 2 == 0 { c.waitingSessionIDs = n % 4 == 0 ? [c.state.sessions[worker].id] : [] }
                else { c.state.sessions[worker].activity = n % 4 == 1 ? "Running" : "Idle" }
                var t = DispatchTime.now().uptimeNanoseconds
                _ = c.view
                let viewTime = Double(DispatchTime.now().uptimeNanoseconds - t) / 1e9
                (n % 2 == 0 ? { liveR.append(viewTime) } : { stateR.append(viewTime) })()
                t = DispatchTime.now().uptimeNanoseconds
                c.projection.applyIfStale()
                projR.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e9)
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            print("VIEW \(name)+remote live-status change: \(stats(liveR))")
            print("VIEW \(name)+remote state change:       \(stats(stateR))")
            print("PROJECTION \(name)+remote local change: \(stats(projR))")
        }
    }
}
