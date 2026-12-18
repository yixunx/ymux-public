import XCTest
@testable import YmuxCore

/// #485: work that runs on the main thread every few seconds, or after every change, must not
/// grow with sessions × goals, and the faster versions decide exactly what the old ones did.
@MainActor final class StallPerformanceTests: XCTestCase {
    private var roots: [URL] = []
    override func tearDown() async throws {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
    }

    /// The perf fixture, small unless `large`: a goal with workers, padding goals and, for
    /// `large`, the shape of the Mac whose typing stalled.
    private func workspace(large: Bool = false) throws -> (c: Coordinator, project: URL, polled: [String]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-stall-" + UUID().uuidString); roots.append(root)
        let project = root.appendingPathComponent("projects/Perf project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        try PerfFixture.populate(c, project: project, entries: 20, agents: 6, goals: large ? 44 : 12)
        var shape = PerfFixture.LargeWorkspace()
        if !large {
            shape.doneGoals = 20; shape.activeBackground = 3; shape.doneBackground = 5; shape.guides = 4; shape.guideBytes = 40_000; shape.largestGuideBytes = 10_000
            shape.archivedSessions = 20; shape.claudeSessions = 40; shape.polled = 6; shape.managers = 8; shape.updates = 30
        }
        let polled = try PerfFixture.addLargeWorkspace(c, project: project, claudeExecutable: root.appendingPathComponent("fake-claude"), shape: shape)
        return (c, project, polled)
    }

    /// `watchdogWaits` as it was before #485, test by test, for the equivalence check.
    private func legacyWaits(_ c: Coordinator, _ s: Session) -> Bool {
        let id = s.id
        guard s.provider.terminalHosted, !s.archived, !s.isHistoryOnly, !s.threadID.isEmpty,
              !(c.claudeReady.contains(id) && Date().timeIntervalSince(c.claudeHeartbeats[id] ?? .distantPast) < 10),
              !c.restartingAgents.contains(id), c.hibernation.wakes[id] == nil, c.movingMark(ofSession: id) == nil else { return false }
        if s.isHibernated, c.hibernation.failures[id] == nil, !c.claudeNotConnected.contains(id) { return false }
        if (c.topManager?.id == id || s.isStandalone), c.terminals?.isRunning(id) != true { return false }
        if c.providerProblem(s.provider) != nil || c.lostConversationIDs.contains(id) { return false }
        if ClaudeStartDialog.seen(on: c.terminals?.screenText(id)) != nil { return false }
        func pushes(_ update: SupervisorUpdate) -> Bool {
            guard update.delivery == "pending" else { return false }
            if update.kind == "Message" { return true }
            guard update.kind.hasPrefix("Turn ") else { return false }
            guard let goalID = c.state.sessions.first(where: { $0.id == update.sourceID })?.goalID,
                  let goal = c.state.goals?.first(where: { $0.id == goalID }) else { return true }
            return c.goalOwner(goal)?.id != update.managerID
        }
        return s.activeTurn != nil
            || (c.state.goals ?? []).contains { c.goalOwner($0)?.id == id && $0.reviewState == "pending" && c.goalIsEffectivelyActive($0) }
            || (c.state.supervisorUpdates ?? []).contains { $0.managerID == id && $0.retiredAt == nil && pushes($0) }
    }
    private func legacyWaiting(_ c: Coordinator) -> Set<String> { Set(c.state.sessions.filter { legacyWaits(c, $0) }.map(\.id)) }

    /// Every reason an agent waits or doesn't, each on its own session.
    func testTheWatchdogPicksTheSameAgentsAsBefore() throws {
        let (c, project, polled) = try workspace()
        func claude(_ title: String, goal: String? = nil) -> Int {
            var s = Session(projectID: project.path, title: title, workspace: project.path)
            s.modelChoice = ModelChoice(provider: .claude, model: "m", effort: "high"); s.threadID = UUID().uuidString; s.goalID = goal
            c.state.sessions.append(s)
            return c.state.sessions.count - 1
        }
        func id(_ i: Int) -> String { c.state.sessions[i].id }
        let active = c.state.goals!.filter { $0.status == "active" && $0.parentGoalID == nil }
        var expected: Set<String> = []
        // A turn its process didn't finish.
        let turn = claude("turn", goal: active[1].id); c.state.sessions[turn].activeTurn = "t"; expected.insert(id(turn))
        // The owner of an active goal with a review pending; and of a done one, which doesn't count.
        for (n, goalIndex) in [c.state.goals!.firstIndex { $0.id == active[2].id }!, c.state.goals!.firstIndex { $0.status == "done" }!].enumerated() {
            let owner = claude("owner \(n)")
            c.state.sessions[owner].coordinatorGoalID = c.state.goals![goalIndex].id
            c.state.sessions[owner].coordinatorGeneration = c.state.goals![goalIndex].coordinatorGeneration
            c.state.goals![goalIndex].managerID = id(owner); c.state.goals![goalIndex].reviewState = "pending"
            XCTAssertEqual(c.goalOwner(c.state.goals![goalIndex])?.id, id(owner), "the fixture makes it the owner")
            if n == 0 { expected.insert(id(owner)) }
        }
        // Mail: a message, and a turn report its own goal's owner would hear through the review.
        let mailed = claude("mailed"), reported = claude("reported"), retired = claude("retired"), delivered = claude("delivered")
        var message = SupervisorUpdate(sourceID: id(turn), managerID: id(mailed), kind: "Message", detail: "hi"); message.delivery = "pending"
        var report = SupervisorUpdate(sourceID: id(turn), managerID: id(reported), kind: "Turn completed", detail: "done"); report.delivery = "pending"
        var old = SupervisorUpdate(sourceID: id(turn), managerID: id(retired), kind: "Message", detail: "old"); old.retiredAt = Date()
        var done = SupervisorUpdate(sourceID: id(turn), managerID: id(delivered), kind: "Message", detail: "read"); done.delivery = "delivered"
        c.state.supervisorUpdates! += [message, report, old, done]
        expected.formUnion([id(mailed), id(reported)])
        // Waiting, except for something that rules it out.
        func blocked(_ title: String, _ rule: (Int) -> Void) { let i = claude(title); c.state.sessions[i].activeTurn = "t"; rule(i) }
        blocked("archived") { c.state.sessions[$0].archived = true }
        blocked("history") { c.state.sessions[$0].retiredAt = Date() }
        blocked("no thread") { c.state.sessions[$0].threadID = "" }
        blocked("codex") { c.state.sessions[$0].modelChoice = nil }
        blocked("connected") { c.claudeReady.insert(id($0)); c.claudeHeartbeats[id($0)] = Date() }
        blocked("restarting") { c.restartingAgents.insert(id($0)) }
        blocked("hibernated") { c.state.sessions[$0].hibernatedAt = Date() }
        blocked("standalone") { c.state.sessions[$0].standalone = true }
        blocked("lost") { c.lostConversationIDs.insert(id($0)) }
        // Hibernated but its wake failed: waiting. Connected long ago: waiting.
        let failed = claude("wake failed"); c.state.sessions[failed].activeTurn = "t"; c.state.sessions[failed].hibernatedAt = Date()
        c.hibernation.failures[id(failed)] = (1, Date(), "x"); expected.insert(id(failed))
        let stale = claude("stale"); c.state.sessions[stale].activeTurn = "t"; c.claudeReady.insert(id(stale))
        c.claudeHeartbeats[id(stale)] = Date().addingTimeInterval(-60); expected.insert(id(stale))
        // The polled agents are connected; give one mail anyway.
        var polledMail = SupervisorUpdate(sourceID: id(turn), managerID: polled[0], kind: "Message", detail: "x"); polledMail.delivery = "pending"
        c.state.supervisorUpdates!.append(polledMail)

        XCTAssertEqual(c.watchdogWaiting(), expected)
        XCTAssertEqual(c.watchdogWaiting(), legacyWaiting(c))
        // A Claude CLI that isn't installed stops all of them, as before.
        c.state.settings.claudeExecutable = "/nonexistent/claude"
        XCTAssertEqual(c.watchdogWaiting(), [])
        XCTAssertEqual(c.watchdogWaiting(), legacyWaiting(c))
    }

    /// On the shape of the Mac that stalled (1,583 sessions, 500 goals), a watchdog pass took
    /// about 450 ms in a debug build before #485, because each session scanned every goal and
    /// update. It now looks at each once.
    func testAWatchdogPassOnALargeWorkspaceIsQuick() throws {
        let (c, _, _) = try workspace(large: true)
        XCTAssertGreaterThan(c.state.sessions.count, 1500); XCTAssertGreaterThanOrEqual(c.state.goals?.count ?? 0, 500)
        XCTAssertEqual(c.watchdogWaiting(), legacyWaiting(c))
        var best = Double.infinity
        for _ in 0..<3 {
            let began = ProcessInfo.processInfo.systemUptime
            c.watchdogTick()
            best = min(best, ProcessInfo.processInfo.systemUptime - began)
        }
        XCTAssertLessThan(best, 0.05, "a watchdog pass took \(Int(best * 1000)) ms")
    }

    /// The indexed `isDescendant` answers as the scan did, cycles and unknown parents included.
    func testIsDescendantByIndexAnswersAsTheScanDid() {
        func legacy(_ id: String, of ancestor: String, _ sessions: [Session]) -> Bool {
            var cursor = sessions.first { $0.id == id }?.parentID, seen: Set<String> = [id]
            while let current = cursor, seen.insert(current).inserted {
                if current == ancestor { return true }
                cursor = sessions.first { $0.id == current }?.parentID
            }
            return false
        }
        var sessions = (0..<30).map { Session(projectID: "/p", title: "s\($0)", workspace: "/p", manager: $0 % 3 == 0) }
        for i in 1..<sessions.count { sessions[i].parentID = sessions[(i - 1) / 2].id }
        sessions[0].parentID = sessions[20].id      // a cycle through the root
        sessions[25].parentID = "missing"           // a manager that's gone
        sessions.append(sessions[5]); sessions[sessions.count - 1].parentID = nil  // a repeated ID: the first one counts
        let parents = Hierarchy.parents(sessions)
        for a in sessions.map(\.id) + ["missing", "none"] {
            for b in sessions.map(\.id) + ["missing"] {
                XCTAssertEqual(Hierarchy.isDescendant(a, of: b, parents: parents), legacy(a, of: b, sessions), "\(a) under \(b)")
                XCTAssertEqual(Hierarchy.isDescendant(a, of: b, sessions: sessions), legacy(a, of: b, sessions))
            }
        }
    }

    /// Review delivery visits managers in the order it did before #485: the user's feedback
    /// first, then the oldest pending review, ties and the rest in `sessions` order.
    func testReviewManagersComeInTheSameOrderAsBefore() throws {
        let (c, _, _) = try workspace()
        func legacy() -> [String] {
            func priority(_ session: Session) -> (Int, Date) {
                let human = (c.state.supervisorUpdates ?? []).filter { $0.managerID == session.id && $0.isUserOrigin }.map(\.createdAt).min()
                let dates = c.goals(for: session.id).filter { $0.reviewState == "pending" }.flatMap { goal in
                    (goal.reviewEvents ?? []).filter { $0.delivery == "pending" }.map(\.createdAt) + [goal.updatedAt]
                }
                return (human == nil ? 1 : 0, human ?? dates.min() ?? .distantFuture)
            }
            return c.state.sessions.filter { $0.manager && !$0.archived }.sorted { priority($0) < priority($1) }.map(\.id)
        }
        let managers = c.state.sessions.filter { $0.manager && !$0.archived }.map(\.id)
        XCTAssertGreaterThan(managers.count, 6)
        let base = Date(timeIntervalSince1970: 1_000_000)
        var generator = SystemRandomNumberGenerator()
        let goals = c.state.goals
        for round in 0..<20 {
            c.state.goals = goals
            // Pending reviews on some goals, active or not, with and without pending events; the same
            // dates on several so ties fall back to `sessions` order.
            for i in (c.state.goals ?? []).indices {
                c.state.goals?[i].managerID = managers.randomElement(using: &generator)!
                c.state.goals?[i].reviewState = ["pending", "none", "pending", "unknown"].randomElement(using: &generator)!
                c.state.goals?[i].status = ["active", "done", "active", "snoozed"].randomElement(using: &generator)!
                c.state.goals?[i].updatedAt = base.addingTimeInterval(Double(Int.random(in: 0..<6, using: &generator)) * 60)
                c.state.goals?[i].reviewEvents = (0..<Int.random(in: 0..<3, using: &generator)).map { n in
                    var event = GoalReviewEvent(reason: "r\(n)", generation: n, observedRevision: 0)
                    event.createdAt = base.addingTimeInterval(Double(Int.random(in: -3..<6, using: &generator)) * 60)
                    event.delivery = ["pending", "delivered"].randomElement(using: &generator)!
                    return event
                }
            }
            // The user's feedback, an agent's message, and feedback for a manager that's gone.
            c.state.supervisorUpdates = (0..<Int.random(in: 0..<8, using: &generator)).map { n in
                var update = SupervisorUpdate(sourceID: n % 3 == 0 ? "agent" : "human", managerID: n == 5 ? "gone" : managers.randomElement(using: &generator)!,
                                              kind: ["Goal message", "Review comment", "Message"].randomElement(using: &generator)!, detail: "d", goalID: c.state.goals?.first?.id)
                update.createdAt = base.addingTimeInterval(Double(Int.random(in: 0..<4, using: &generator)) * 60)
                return update
            }
            if round % 5 == 4 { c.state.supervisorUpdates = nil; c.state.goals = nil }
            XCTAssertEqual(c.reviewManagersInOrder().map(\.id), legacy(), "round \(round)")
        }
    }
}
