import XCTest
@testable import YmuxCore
import YmuxProtocol

/// #314: a goal whose lead goes idle with a large context gets a fresh lead, through the
/// same handover as `replaceGoalOwner` (#152).
final class FreshLeadTests: XCTestCase {
    let low = ModelChoice(provider: .codex, model: "c1", effort: "low")
    let repo = GitRepository(host: "github.com", owner: "o", name: "r")
    let watch: Object = ["condition": "New ymux issues", "check_method": "gh issue list", "issue_watch": ["repo": "o/r"]]
    /// Read when the test runs so the fixture's lead has had a full idle period.
    var later: Date { Date().addingTimeInterval(Coordinator.freshLeadQuietPeriod) }

    @MainActor private func fixture() throws -> (Coordinator, URL, Project) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-fresh-lead-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/alpha"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        c.state.settings.modelCatalog = ModelCapability.codex([["model": "c1", "supportedReasoningEfforts": [["reasoningEffort": "low"]]]])
        c.state.settings.allowedModels = [low]
        return (c, root, c.projects.first { $0.name == "alpha" }!)
    }
    func usage(_ thread: String, _ tokens: Int, turn: String = "turn-1") -> Object {
        ["threadId": thread, "turnId": turn, "tokenUsage": ["total": ["inputTokens": tokens * 3, "cachedInputTokens": tokens * 2, "outputTokens": 900, "reasoningOutputTokens": 300, "totalTokens": tokens * 3 + 900],
                                                         "last": ["inputTokens": tokens, "cachedInputTokens": tokens - 2000, "outputTokens": 300, "reasoningOutputTokens": 100, "totalTokens": tokens + 300],
                                                         "modelContextWindow": 1_000_000]]
    }
    func issues(_ numbers: [Int]) -> IssueSnapshot { IssueSnapshot(issues: numbers.map { .init(number: $0, author: "me", labels: [], comments: []) }) }

    /// A goal like the issue runner: its lead set up an issue watch, ended its turn with
    /// `tokens` of context, and is idle. The leads run on the Codex fixture `peer`.
    @MainActor private func idleLead(background: Bool = true, tokens: Int = 640_000) async throws -> (c: Coordinator, root: URL, peer: WebSocketFixture, goalID: String, lead: Session) {
        let (c, root, alpha) = try fixture()
        let goal = try c.createGoal(title: "Address ymux issues", detail: "Work through the issues", projectIDs: [alpha.id], modelChoice: low, background: background)
        for _ in 0..<10 { await Task.yield() }
        let peer = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture"); try await c.ensureGoalOwner(goal.id)
        let lead = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        c.state.goals?[0].reviewState = "none"
        var check = watch; check["next_check_at"] = ISO8601DateFormatter().string(from: Date().addingTimeInterval(7 * 86400))
        _ = try c.updateGoal(managerID: lead.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "work_state": "external", "external_checks": [check]], automaticOwner: true)
        await c.goalWorkTasks[goal.id]?.value
        // Its turn: Codex reports the context after each model call, then the turn ends.
        c.observe("turn/started", ["threadId": lead.threadID, "turn": ["id": "turn-1"]])
        c.observe("thread/tokenUsage/updated", usage(lead.threadID, tokens))
        c.observe("turn/completed", ["threadId": lead.threadID, "turn": ["id": "turn-1", "status": "completed", "items": [["type": "agentMessage", "text": "Waiting for new issues."]]]])
        return (c, root, peer, goal.id, c.state.sessions.first { $0.id == lead.id }!)
    }

    // MARK: Replacing

    @MainActor func testFreshLeadWaitsTenMinutesForHumanAndExternalWaits() async throws {
        for workState in [GoalWorkState.human, .external] {
            let (c, root, peer, id, lead) = try await idleLead(); defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
            if workState == .human {
                c.state.goals?[0].workState = workState.rawValue
                c.state.goals?[0].checks = []; c.state.goals?[0].humanActions = ["Review the change"]
            }
            XCTAssertEqual(c.startFreshLeadsWhenIdle(now: lead.updatedAt + 10), [])
            // A late usage reading and a saved preference leave the idle clock alone.
            c.observe("thread/tokenUsage/updated", usage(lead.threadID, 650_000))
            try c.setGoalFreshLead(id, true)
            XCTAssertEqual(c.startFreshLeadsWhenIdle(now: lead.updatedAt + 599), [])
            XCTAssertEqual(c.goalOwner(c.state.goals![0])?.id, lead.id)
            XCTAssertEqual(c.startFreshLeadsWhenIdle(now: lead.updatedAt + 600), [id])
            await c.goalWorkTasks[id]?.value
            XCTAssertNotEqual(try XCTUnwrap(c.goalOwner(c.state.goals![0])).id, lead.id)
        }
    }

    @MainActor func testReplyRestartsFreshLeadWaitAfterTheNextTurn() async throws {
        let (c, root, peer, id, lead) = try await idleLead(); defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let index = try XCTUnwrap(c.state.sessions.firstIndex { $0.id == lead.id })
        let previousEnd = Date() - 590
        c.state.sessions[index].updatedAt = previousEnd
        try c.sendGoalMessage(id, text: "Check again.")
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: previousEnd + 600), [], "the reply is queued")
        await c.goalWorkTasks[id]?.value
        let turn = try XCTUnwrap(c.state.sessions[index].activeTurn)
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: previousEnd + 600), [], "the reply is in progress")
        c.observe("turn/completed", ["threadId": lead.threadID, "turn": ["id": turn, "status": "completed", "items": []]])
        let newEnd = c.state.sessions[index].updatedAt
        XCTAssertGreaterThan(newEnd, previousEnd)
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: previousEnd + 600), [])
        XCTAssertNil(c.freshLeadReason(c.state.goals![0], now: newEnd + 599))
        XCTAssertNotNil(c.freshLeadReason(c.state.goals![0], now: newEnd + 600))
    }

    @MainActor func testRecoveredTurnStartsFreshLeadWaitOnlyOnce() async throws {
        let (c, root, peer, _, lead) = try await idleLead(); defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let index = try XCTUnwrap(c.state.sessions.firstIndex { $0.id == lead.id })
        c.observe("turn/started", ["threadId": lead.threadID, "turn": ["id": "turn-2"]])
        c.state.sessions[index].updatedAt = Date() - 900
        let thread: Object = ["status": ["type": "idle"], "turns": [["id": "turn-2", "status": "completed", "items": []] as Object]]
        c.reconcileObservedThread(thread, sessionID: lead.id)
        XCTAssertNil(c.freshLeadReason(c.state.goals![0]), "the start of a long turn is not its idle time")
        let end = c.state.sessions[index].updatedAt
        c.reconcileObservedThread(thread, sessionID: lead.id)
        XCTAssertEqual(c.state.sessions[index].updatedAt, end)
        XCTAssertNotNil(c.freshLeadReason(c.state.goals![0], now: end + 600))
    }

    @MainActor func testReopenUsesIdleTimeSinceTheLeadsLastTurn() async throws {
        for elapsed: TimeInterval in [599, 600] {
            let (c, root, peer, id, lead) = try await idleLead(); defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
            try c.setGoalStatus(id, status: "done", now: lead.updatedAt + 300)
            try c.setGoalStatus(id, status: "active", now: lead.updatedAt + elapsed)
            await c.goalWorkTasks[id]?.value
            let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
            XCTAssertEqual(owner.id == lead.id, elapsed < 600)
            XCTAssertEqual(c.state.receipts.last(where: { $0.operation == "turn/start" })?.sessionID, owner.id)
        }
    }

    @MainActor func testIdleLeadAboveTheThresholdGetsAFreshLeadAndTheNextIssueWakesIt() async throws {
        let (c, root, peer, id, lead) = try await idleLead(); defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(lead.contextTokens, 640_000)
        let key = try XCTUnwrap(c.state.goals![0].checks.first?.issueWatch?.key), t = Date()
        c.applyIssuePoll(key, repo: repo, result: .success(issues([1])), login: "me", startedAt: t, now: t)
        let checks = c.state.goals![0].checks, ledger = c.goalLedger(id).count, receipts = c.state.receipts.count
        XCTAssertEqual(checks[0].issueWatch?.watch.baseline?.count, 2, "the first poll took the baseline")

        XCTAssertNil(c.freshLeadReason(c.state.goals![0]), "the lead's turn only just ended")
        XCTAssertEqual(c.freshLeadReason(c.state.goals![0], now: later), "context 640k at idle")
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [id])
        XCTAssertNil(c.goalOwner(c.state.goals![0]), "the old lead stops being the lead at once")
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [], "never twice for one idle period")
        let scheduled = try XCTUnwrap(c.goalWorkTasks[id])
        await scheduled.value

        let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertNotEqual(owner.id, lead.id); XCTAssertEqual(owner.modelChoice, low)
        let old = try XCTUnwrap(c.state.sessions.first { $0.id == lead.id })
        XCTAssertTrue(old.archived); XCTAssertEqual(old.replacedReason, "context 640k at idle")
        XCTAssertEqual(c.view.formerLeads(id).map(\.id), [lead.id], "the goal's canvas lists it with archived agents")
        XCTAssertNil(c.state.goals![0].ownerReplacementGeneration); XCTAssertNil(c.state.goals![0].ownerReplacementReason)
        XCTAssertEqual(c.state.goals![0].checks, checks, "the watch keeps its baseline")
        XCTAssertEqual(c.goalLedger(id).count, ledger, "nothing is posted to the discussion")
        XCTAssertEqual(c.state.receipts.count, receipts, "a waiting goal's new lead starts with the next event")
        XCTAssertEqual(c.state.goals![0].coordinatorResult, "Waiting for new issues.", "the previous lead's final reply stays for the new one")
        XCTAssertNil(owner.contextTokens)
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later.addingTimeInterval(600)), [], "a new lead isn't measured before its first turn")

        // The next issue wakes the new lead, not the old one.
        c.applyIssuePoll(key, repo: repo, result: .success(issues([1, 2])), login: "me", startedAt: t + 600, now: t + 600)
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        try await c.deliverGoalReviews()
        let turns = c.state.receipts.dropFirst(receipts).filter { $0.operation == "turn/start" }
        XCTAssertEqual(turns.map(\.sessionID), [owner.id])
    }

    /// #503: the lead's model left the catalog (its alias moved, say). The fresh lead starts on the
    /// default instead of leaving the goal without one, and the discussion says so.
    @MainActor func testAFreshLeadWhoseModelLeftTheCatalogStartsOnTheDefault() async throws {
        let (c, root, peer, id, lead) = try await idleLead(); defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let next = ModelChoice(provider: .codex, model: "c2", effort: "low")
        c.state.settings.modelCatalog = ModelCapability.codex([["model": "c2", "supportedReasoningEfforts": [["reasoningEffort": "low"]]]])
        c.state.settings.allowedModels = [next]; c.state.settings.defaultModel = next
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [id])
        await c.goalWorkTasks[id]?.value
        let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertNotEqual(owner.id, lead.id); XCTAssertEqual(owner.modelChoice, next)
        XCTAssertNil(c.state.goals![0].ownerSetupError); XCTAssertNil(c.state.goals![0].ownerReplacementGeneration)
        let note = try XCTUnwrap(c.goalLedger(id).last)
        XCTAssertEqual(note.author, "ymux")
        XCTAssertEqual(note.body, "The new lead runs on Codex · c2 · low, the default model, because the lead's model, Codex · c1 · low, is no longer offered by Codex.")
    }

    /// #503: a goal stuck mid-replacement because neither the lead's model nor a default can start
    /// work says why; Ask for an update says it too instead of doing nothing, and once a default
    /// can start, the same request (or the next reconciliation) gives the goal its lead.
    @MainActor func testAGoalStuckWithoutALeadRecoversOnceADefaultCanStart() async throws {
        let (c, root, peer, id, lead) = try await idleLead(); defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let next = ModelChoice(provider: .codex, model: "c2", effort: "low")
        c.state.settings.modelCatalog = ModelCapability.codex([["model": "c2", "supportedReasoningEfforts": [["reasoningEffort": "low"]]]])
        c.state.settings.allowedModels = []
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [id])
        await c.goalWorkTasks[id]?.value
        let stuck = "The lead's model, Codex · c1 · low, is no longer offered by Codex, and no default model can start a new lead. Choose an enabled default model in Settings → Models."
        XCTAssertNil(c.goalOwner(c.state.goals![0])); XCTAssertNotNil(c.state.goals![0].ownerReplacementGeneration)
        XCTAssertEqual(c.state.goals![0].ownerSetupError, stuck)
        XCTAssertThrowsError(try c.requestGoalReview(id)) { XCTAssertEqual($0.localizedDescription, stuck) }

        c.state.settings.allowedModels = [next]
        try c.requestGoalReview(id)
        await c.goalWorkTasks[id]?.value
        let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertNotEqual(owner.id, lead.id); XCTAssertEqual(owner.modelChoice, next)
        XCTAssertNil(c.state.goals![0].ownerSetupError)
        XCTAssertTrue(c.goalLedger(id).contains { $0.author == "ymux" && $0.body.hasPrefix("The new lead runs on Codex · c2 · low") }, "\(c.goalLedger(id).map { $0.author + ": " + $0.body })")
    }

    /// The periodic reconciliation recovers it by itself, with nothing for the user to do.
    @MainActor func testReconciliationRecoversAStuckReplacement() async throws {
        let (c, root, peer, id, _) = try await idleLead(); defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        c.state.settings.modelCatalog = ModelCapability.codex([["model": "c2", "supportedReasoningEfforts": [["reasoningEffort": "low"]]]])
        c.state.settings.allowedModels = []
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [id]); await c.goalWorkTasks[id]?.value
        XCTAssertNil(c.goalOwner(c.state.goals![0]))
        c.state.settings.allowedModels = [ModelChoice(provider: .codex, model: "c2", effort: "low")]
        await c.reconcileGoalOwners()
        XCTAssertEqual(c.goalOwner(c.state.goals![0])?.modelChoice?.model, "c2")
    }

    /// A background goal whose lead ended its turn with nothing left to do (work state agent):
    /// the new lead gets its first turn at once to pick the goal up.
    @MainActor func testBackgroundGoalWithNothingToDoStartsTheNewLead() async throws {
        let (c, root, peer, id, lead) = try await idleLead(); defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        c.state.goals?[0].workState = "agent"; c.state.goals?[0].checks = []
        let receipts = c.state.receipts.count
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [id])
        await c.goalWorkTasks[id]?.value
        let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertNotEqual(owner.id, lead.id)
        XCTAssertEqual(c.state.receipts.dropFirst(receipts).filter { $0.operation == "turn/start" }.map(\.sessionID), [owner.id])
    }

    @MainActor func testSettingOffOrAnOrdinaryGoalAtWorkIsNeverReplaced() async throws {
        let (c, root, peer, id, lead) = try await idleLead(); defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        // The user turned it off for this background goal.
        try c.setGoalFreshLead(id, false)
        XCTAssertFalse(c.view.startsFreshLead(c.state.goals![0]))
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later.addingTimeInterval(86400)), [])
        XCTAssertEqual(c.goalOwner(c.state.goals![0])?.id, lead.id)
        // Out of the background it's off by default.
        try c.setGoalBackground(id, false); c.state.goals?[0].freshLead = nil
        XCTAssertFalse(c.view.startsFreshLead(c.state.goals![0]))
        XCTAssertNil(c.freshLeadReason(c.state.goals![0], now: later))
        // Turned on, an ordinary goal waiting on its check gets one; one the lead still owns doesn't.
        try c.setGoalFreshLead(id, true)
        XCTAssertEqual(c.freshLeadReason(c.state.goals![0], now: later), "context 640k at idle")
        c.state.goals?[0].workState = "agent"
        XCTAssertNil(c.freshLeadReason(c.state.goals![0], now: later), "an ordinary goal in agent state may still be the lead's to continue")
        c.state.goals?[0].workState = "human"; c.state.goals?[0].humanActions = ["Pick a date"]
        XCTAssertEqual(c.freshLeadReason(c.state.goals![0], now: later), "context 640k at idle", "waiting on the user")
    }

    /// Nothing replaces a lead that is in a turn, or whose idle isn't quiet yet.
    @MainActor func testOnlyAQuietIdleLeadIsReplaced() async throws {
        let (c, root, peer, id, lead) = try await idleLead(); defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        func reason() -> String? { c.freshLeadReason(c.state.goals!.first { $0.id == id }!, now: later) }
        let li = try XCTUnwrap(c.state.sessions.firstIndex { $0.id == lead.id }), gi = 0
        XCTAssertEqual(reason(), "context 640k at idle")
        // During a turn (a merge or a release runs in one).
        c.state.sessions[li].activeTurn = "turn-2"; c.state.sessions[li].activity = "Running"
        XCTAssertNil(reason()); XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [])
        c.state.sessions[li].activeTurn = nil; c.state.sessions[li].activity = "Idle"; XCTAssertNotNil(reason())
        // A tool call, an inbox wait, Claude background work or a queued message.
        c.executingTools[lead.id] = 1; XCTAssertNil(reason()); c.executingTools[lead.id] = 0
        c.waitingSessionIDs.insert(lead.id); XCTAssertNil(reason()); c.waitingSessionIDs.remove(lead.id)
        c.claudeBackgroundTasks[lead.id] = ["release.sh"]; XCTAssertNil(reason()); c.claudeBackgroundTasks[lead.id] = nil
        c.claudeQueued[lead.id] = "queued"; XCTAssertNil(reason()); c.claudeQueued[lead.id] = nil
        // Its last turn failed or was interrupted: that's for the user to see first.
        c.state.sessions[li].reportedTurnStatus = "failed"; XCTAssertNil(reason())
        c.state.sessions[li].reportedTurnStatus = "interrupted"; XCTAssertNil(reason()); c.state.sessions[li].reportedTurnStatus = "completed"
        // A report of the lead at work, then its report waiting for the lead.
        var worker = Session(projectID: lead.projectID, title: "Worker", workspace: lead.workspace)
        worker.threadID = "worker"; worker.parentID = lead.id; worker.goalID = id; worker.activeTurn = "w1"; worker.activity = "Running"
        c.state.sessions.append(worker)
        XCTAssertNil(reason(), "the lead waits on a running worker")
        let wi = c.state.sessions.count - 1
        c.state.sessions[wi].activeTurn = nil; c.state.sessions[wi].activity = "Idle"; XCTAssertNotNil(reason())
        c.state.supervisorUpdates = [SupervisorUpdate(sourceID: worker.id, managerID: lead.id, kind: "Turn ended", detail: "Done")]
        XCTAssertNil(reason()); c.state.supervisorUpdates = []
        // An update for the goal on its way (a watch's wake-up), or one not confirmed.
        c.state.goals?[gi].reviewState = "pending"; XCTAssertNil(reason())
        c.state.goals?[gi].reviewState = "unknown"; XCTAssertNil(reason()); c.state.goals?[gi].reviewState = "none"
        // At or below the threshold, and a measurement of an earlier conversation.
        c.state.goals?[gi].freshLeadThreshold = 640_000; XCTAssertNil(reason())
        c.state.goals?[gi].freshLeadThreshold = 600_000; XCTAssertEqual(reason(), "context 640k at idle"); c.state.goals?[gi].freshLeadThreshold = nil
        c.state.sessions[li].context?.threadID = "earlier"; XCTAssertNil(reason())
        c.state.sessions[li].context?.threadID = lead.threadID; XCTAssertNotNil(reason())
        // Codex isn't connected, so no new lead could start.
        c.client.disconnect(); XCTAssertNil(reason())
    }

    // MARK: Setting

    /// A question that Codex didn't wait for belongs to the old conversation, also while the finished goal shows no card.
    @MainActor func testALeadWithAnOpenQuestionStaysWhenItsGoalIsReopened() async throws {
        let (c, root, peer, id, lead) = try await idleLead(); defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        _ = c.noteAskedQuestions(lead.id, item: ["type": "agentMessage", "id": "ask", "delivery": "async", "questions": [["title": "Which?"]] as [Object]])
        XCTAssertNil(c.freshLeadReason(c.state.goals![0], now: later))
        try c.setGoalStatus(id, status: "done"); XCTAssertTrue(c.attention.isEmpty)
        try c.setGoalStatus(id, status: "active", now: later)
        XCTAssertEqual(c.goalOwner(c.state.goals![0])?.id, lead.id); XCTAssertEqual(c.attention.map(\.sessionID), [lead.id])
    }
    @MainActor func testNewThresholdAppliesAtNextIdleWithoutRestart() async throws {
        let (c, root, peer, id, lead) = try await idleLead(tokens: 150_000)
        defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [])
        let revision = c.state.goals![0].revision
        try c.setGoalFreshLead(id, nil, threshold: 150_000)
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [], "context must strictly exceed the threshold")
        try c.setGoalFreshLead(id, nil, threshold: 100_000)
        let saved = try XCTUnwrap(Store.readOnlySnapshot(c.directory.appendingPathComponent("ymux.sqlite")).goals?.first)
        XCTAssertNil(saved.freshLead, "editing the threshold leaves the inherited toggle alone")
        XCTAssertEqual(saved.freshLeadThreshold, 100_000)
        XCTAssertEqual(saved.revision, revision)
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: lead.updatedAt), [], "the quiet period still applies")
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [id])
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [])
        await c.goalWorkTasks[id]?.value
        XCTAssertNotEqual(try XCTUnwrap(c.goalOwner(c.state.goals![0])).id, lead.id)
    }

    @MainActor func testLeadCanEnableItsNewThresholdForTheNextIdleCheck() async throws {
        let (c, root, peer, id, lead) = try await idleLead(tokens: 150_001)
        defer { withExtendedLifetime(peer) {}; c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let disabled = try c.updateGoal(managerID: lead.id, args: ["goal_id": id, "expected_revision": c.state.goals![0].revision,
                                                                  "fresh_lead": false, "fresh_lead_threshold": 150_000])
        await c.goalWorkTasks[id]?.value
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [])
        let enabled = try c.updateGoal(managerID: lead.id, args: ["goal_id": id, "expected_revision": disabled.revision, "fresh_lead": true])
        XCTAssertEqual(enabled.freshLeadThreshold, 150_000)
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [], "a pending goal update is still work")
        await c.goalWorkTasks[id]?.value
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: later), [id])
        await c.goalWorkTasks[id]?.value
    }

    @MainActor func testBackgroundDefaultIsCapturedAtCreationIncludingScheduledRuns() throws {
        let (c, root, project) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let manager = Session(projectID: project.id, title: "Manager", workspace: project.path, manager: true)
        c.state.sessions.append(manager)
        let old = try c.updateGoal(managerID: manager.id, args: ["title": "Old", "background": true], automaticOwner: true)
        XCTAssertEqual(c.view.freshLeadThreshold(old), 200_000)
        c.state.goals?[0].freshLeadThreshold = nil // A snapshot from before the setting existed.
        var item = ScheduledGoal(schedule: GoalRepeat(kind: .daily, start: Date().addingTimeInterval(3600)))
        item.title = "Nightly"; item.projectIDs = [project.id]; item.background = true
        let schedule = try c.saveScheduledGoal(item, expectedRevision: nil)
        try c.setBackgroundFreshLeadThreshold(100_000)
        let run = try c.runScheduledGoalNow(schedule.id)
        let monitor = try c.updateGoal(managerID: manager.id, args: ["title": "Monitor", "background": true], automaticOwner: true)
        let child = try c.updateGoal(managerID: manager.id, args: ["title": "Child", "parent_goal_id": monitor.id], automaticOwner: true)
        let custom = try c.updateGoal(managerID: manager.id, args: ["title": "Custom", "background": true, "fresh_lead_threshold": 225_321], automaticOwner: true)
        let plain = try c.createGoal(title: "Foreground", detail: "", projectIDs: [project.id])
        try c.setBackgroundFreshLeadThreshold(300_000)
        let next = try c.runScheduledGoalNow(schedule.id)
        let snapshot = try Store.readOnlySnapshot(c.directory.appendingPathComponent("ymux.sqlite"))
        let view = WorkspaceView(state: .init(snapshot))
        XCTAssertEqual(snapshot.settings.newBackgroundGoalThreshold, 300_000)
        for (goal, expected) in [(old, 200_000), (run, 100_000), (monitor, 100_000), (child, 100_000), (custom, 225_321), (plain, 200_000), (next, 300_000)] {
            XCTAssertEqual(view.freshLeadThreshold(try XCTUnwrap(view.goal(goal.id))), expected, goal.title)
        }
    }

    @MainActor func testInvalidThresholdRejectsEntireChangeFromAnyEntryPoint() throws {
        let (c, root, project) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let manager = Session(projectID: project.id, title: "Manager", workspace: project.path, manager: true)
        c.state.sessions.append(manager)
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Monitor", "background": true], automaticOwner: true)
        let service = HostService(model: c, hostName: "test", ymuxVersion: "1")
        for bad in [99_999, 2_000_001] {
            XCTAssertThrowsError(try c.setBackgroundFreshLeadThreshold(bad))
            XCTAssertThrowsError(try c.updateGoal(managerID: manager.id, args: ["title": "Bad", "fresh_lead_threshold": bad], automaticOwner: true))
            XCTAssertThrowsError(try c.updateGoal(managerID: manager.id, args: ["goal_id": goal.id, "expected_revision": goal.revision, "fresh_lead": false, "fresh_lead_threshold": bad]))
            XCTAssertThrowsError(try c.setGoalFreshLead(goal.id, false, threshold: bad))
            XCTAssertThrowsError(try service.setFreshLead(.init(goalID: goal.id, on: false, threshold: bad, requestID: UUID().uuidString)))
        }
        XCTAssertThrowsError(try service.setFreshLead(.init(goalID: goal.id, requestID: UUID().uuidString)))
        XCTAssertEqual(c.state.goals, [goal])
        XCTAssertEqual(c.state.settings.newBackgroundGoalThreshold, 200_000)
    }

    @MainActor func testTheGoalManagerSetsItAtCreationAndTheUserLater() throws {
        let (c, root, alpha) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var manager = Session(projectID: alpha.id, title: "Goal manager", workspace: alpha.path, manager: true); manager.threadID = "front"
        c.state.sessions.append(manager)
        let update = try XCTUnwrap(Coordinator.goalTools.first { string($0["name"]) == "ymux_update_goal" })
        let properties = object(object(update["inputSchema"])["properties"])
        XCTAssertEqual(string(object(properties["fresh_lead"])["type"]), "boolean")
        XCTAssertEqual(object(properties["fresh_lead_threshold"])["minimum"] as? Int, 100_000)

        let quiet = try c.updateGoal(managerID: manager.id, args: ["title": "Nightly runs", "background": true, "fresh_lead": false, "fresh_lead_threshold": 300_000], automaticOwner: true)
        XCTAssertEqual(quiet.freshLead, false); XCTAssertEqual(quiet.freshLeadThreshold, 300_000); XCTAssertFalse(c.view.startsFreshLead(quiet))
        let background = try c.updateGoal(managerID: manager.id, args: ["title": "Issues", "background": true], automaticOwner: true)
        XCTAssertNil(background.freshLead); XCTAssertTrue(c.view.startsFreshLead(background)); XCTAssertEqual(c.view.freshLeadThreshold(background), 200_000)
        let plain = try c.updateGoal(managerID: manager.id, args: ["title": "Fix a bug"], automaticOwner: true)
        XCTAssertFalse(c.view.startsFreshLead(plain))
        XCTAssertThrowsError(try c.updateGoal(managerID: manager.id, args: ["title": "Low", "fresh_lead_threshold": 5_000], automaticOwner: true))
        XCTAssertThrowsError(try c.updateGoal(managerID: manager.id, args: ["title": "Bad", "fresh_lead": "yes"], automaticOwner: true))
        let changed = try c.updateGoal(managerID: manager.id, args: ["goal_id": plain.id, "expected_revision": plain.revision, "fresh_lead": false, "fresh_lead_threshold": 2_000_000])
        XCTAssertEqual(changed.freshLead, false)
        XCTAssertEqual(changed.freshLeadThreshold, 2_000_000)
        // The user's menu: no new revision, nothing for the lead.
        let revision = c.state.goals!.first { $0.id == plain.id }!.revision
        try c.setGoalFreshLead(plain.id, true)
        let saved = c.state.goals!.first { $0.id == plain.id }!
        XCTAssertEqual(saved.freshLead, true); XCTAssertEqual(saved.revision, revision); XCTAssertTrue(c.view.startsFreshLead(saved))
        XCTAssertEqual(saved.freshLeadThreshold, 2_000_000)
        XCTAssertThrowsError(try c.setGoalFreshLead("missing", true))
        var manual = Goal(managerID: manager.id, title: "No lead"); manual.automaticOwner = false
        c.state.goals?.append(manual)
        XCTAssertThrowsError(try c.setGoalFreshLead(manual.id, true))
    }

    /// #335: the menu can turn the same goal on, off and on without a revision or a lead turn.
    @MainActor func testFreshLeadCanBeToggledRepeatedlyAndSurvivesReload() throws {
        let (c, root, alpha) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var manager = Session(projectID: alpha.id, title: "Goal manager", workspace: alpha.path, manager: true); manager.threadID = "front"
        c.state.sessions.append(manager)
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Fix a bug"], automaticOwner: true)
        XCTAssertNil(goal.freshLead); XCTAssertFalse(c.view.startsFreshLead(goal))
        for on in [true, false, true, false] {
            try c.setGoalFreshLead(goal.id, on)
            let current = try XCTUnwrap(c.state.goals?.first { $0.id == goal.id })
            XCTAssertEqual(current.freshLead, on); XCTAssertEqual(c.view.startsFreshLead(current), on)
            XCTAssertEqual(current.revision, goal.revision)
            let snapshot = try Store.readOnlySnapshot(c.directory.appendingPathComponent("ymux.sqlite"))
            let reloaded = try XCTUnwrap(snapshot.goals?.first { $0.id == goal.id })
            XCTAssertEqual(reloaded.freshLead, on)
            XCTAssertEqual(WorkspaceView(state: .init(snapshot)).startsFreshLead(reloaded), on)
        }
    }

    /// A background default is not an explicit choice: false must override it, even after restart.
    @MainActor func testBackgroundDefaultCanBeDisabledAndEnabled() throws {
        let (c, root, alpha) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var manager = Session(projectID: alpha.id, title: "Goal manager", workspace: alpha.path, manager: true); manager.threadID = "front"
        c.state.sessions.append(manager)
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Watch issues", "background": true], automaticOwner: true)
        XCTAssertNil(goal.freshLead); XCTAssertTrue(c.view.startsFreshLead(goal))
        for on in [false, true, false] {
            try c.setGoalFreshLead(goal.id, on)
            let snapshot = try Store.readOnlySnapshot(c.directory.appendingPathComponent("ymux.sqlite"))
            let reloaded = try XCTUnwrap(snapshot.goals?.first { $0.id == goal.id })
            XCTAssertEqual(reloaded.freshLead, on)
            XCTAssertEqual(WorkspaceView(state: .init(snapshot)).startsFreshLead(reloaded), on)
        }
    }

    /// The host API carries the setting and the measurements, and `goal.setFreshLead` changes it.
    @MainActor func testHostAPI() async throws {
        let (c, root, alpha) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var manager = Session(projectID: alpha.id, title: "Goal manager", workspace: alpha.path, manager: true); manager.threadID = "front"
        c.state.sessions.append(manager)
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Issues", "background": true, "fresh_lead_threshold": 250_000], automaticOwner: true)
        let service = HostService(model: c, hostName: "test-host", ymuxVersion: "9.9.9")
        XCTAssertTrue(service.features.contains("goal.freshLead"))
        XCTAssertEqual(HostAPI.Method.goalSetFreshLead.version, 1)
        // Decode the original wire shape without a threshold, and send that exact shape to a legacy host.
        let original = ["goalID": goal.id, "on": false, "requestID": UUID().uuidString] as Object
        let toggle = try JSONDecoder().decode(HostAPI.GoalFreshLead.self, from: JSONSerialization.data(withJSONObject: original))
        XCTAssertNil(toggle.threshold)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(toggle)) as? Object)
        XCTAssertEqual(Set(encoded.keys), Set(original.keys))
        let off = try service.setFreshLead(toggle)
        XCTAssertFalse(off.duplicate); XCTAssertEqual(c.state.goals!.first { $0.id == goal.id }?.freshLead, false)
        XCTAssertTrue(try service.setFreshLead(HostAPI.GoalFreshLead(goalID: goal.id, on: false, requestID: UUID().uuidString)).duplicate)
        XCTAssertThrowsError(try service.setFreshLead(HostAPI.GoalFreshLead(goalID: "missing", on: true, requestID: UUID().uuidString)))

        let wire = HostWorkspaceMapping.goal(c.state.goals!.first { $0.id == goal.id }!)
        XCTAssertEqual(wire.freshLead, false); XCTAssertEqual(wire.freshLeadThreshold, 250_000)
        let back = HostWorkspaceMapping.goal(wire, entries: [])
        XCTAssertEqual(back.freshLead, false); XCTAssertEqual(back.freshLeadThreshold, 250_000)
        var lead = Session(projectID: alpha.id, title: "Lead", workspace: alpha.path, manager: true)
        lead.threadID = "thread"; lead.context = ContextUsage(threadID: "thread", tokens: 214_000); lead.replacedReason = "context 640k at idle"
        let session = HostWorkspaceMapping.session(lead)
        XCTAssertEqual(session.contextTokens, 214_000); XCTAssertEqual(session.replacedReason, "context 640k at idle")
        let mapped = HostWorkspaceMapping.session(session)
        XCTAssertEqual(mapped.contextTokens, 214_000); XCTAssertEqual(mapped.replacedReason, "context 640k at idle")
        // An older host sends neither.
        let json = try JSONEncoder().encode(session)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        object["contextTokens"] = nil; object["replacedReason"] = nil
        let old = try JSONDecoder().decode(HostAPI.WorkspaceSession.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(HostWorkspaceMapping.session(old).contextTokens)
    }

    // MARK: Measuring

    func testLabels() {
        XCTAssertEqual(ContextUsage.label(850), "850")
        XCTAssertEqual(ContextUsage.label(214_499), "214k")
        XCTAssertEqual(ContextUsage.label(640_000), "640k")
        XCTAssertEqual(ContextUsage.label(999_700), "1M")
        XCTAssertEqual(ContextUsage.label(1_234_567), "1.2M")
    }

    /// Codex: `last.inputTokens` of `thread/tokenUsage/updated`, kept aside while the turn runs.
    @MainActor func testCodexUsageIsSavedWhenTheTurnEnds() throws {
        let (c, root, alpha) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(Coordinator.codexContextTokens(usage("t", 123_456)), 123_456)
        XCTAssertNil(Coordinator.codexContextTokens(["threadId": "t"]))
        var s = Session(projectID: alpha.id, title: "Worker", workspace: alpha.path); s.threadID = "t"
        c.state.sessions = [s]
        c.observe("turn/started", ["threadId": "t", "turn": ["id": "turn-1"]])
        c.observe("thread/tokenUsage/updated", usage("t", 50_000))
        c.observe("thread/tokenUsage/updated", usage("t", 61_000))
        XCTAssertNil(c.state.sessions[0].contextTokens, "not saved during the turn")
        c.observe("turn/completed", ["threadId": "t", "turn": ["id": "turn-1", "status": "completed", "items": []]])
        XCTAssertEqual(c.state.sessions[0].contextTokens, 61_000)
        // A report after the turn is saved at once.
        c.observe("thread/tokenUsage/updated", usage("t", 62_000))
        XCTAssertEqual(c.state.sessions[0].contextTokens, 62_000)
        // Compaction makes it unknown until the next call.
        c.observe("thread/compacted", ["threadId": "t", "turnId": "turn-2"])
        XCTAssertNil(c.state.sessions[0].contextTokens)
        c.observe("thread/tokenUsage/updated", usage("t", 20_000))
        XCTAssertEqual(c.state.sessions[0].contextTokens, 20_000)
        c.observe("item/started", ["threadId": "t", "turnId": "turn-3", "item": ["type": "contextCompaction", "id": "x"]])
        XCTAssertNil(c.state.sessions[0].contextTokens)
        // Another conversation starts unmeasured.
        c.observe("thread/tokenUsage/updated", usage("t", 30_000))
        c.state.sessions[0].threadID = "t2"
        XCTAssertNil(c.state.sessions[0].contextTokens)
    }

    func line(_ object: Object) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self) }
    func assistant(_ input: Int, _ read: Int, _ created: Int, sidechain: Bool = false, model: String = "claude-haiku-4-5") throws -> String {
        try line(["type": "assistant", "isSidechain": sidechain, "message": ["model": model, "role": "assistant", "content": [["type": "text", "text": "ok"]],
                  "usage": ["input_tokens": input, "cache_read_input_tokens": read, "cache_creation_input_tokens": created, "output_tokens": 40]]])
    }

    /// Claude: the latest main-conversation assistant message's usage in the transcript.
    func testClaudeTranscriptReading() throws {
        let user = try line(["type": "user", "message": ["role": "user", "content": "the usage of \"usage\" in a tool result"]])
        let lines = [user, try assistant(2, 120_000, 3000), user, try assistant(4, 150_000, 5000), try assistant(9, 900_000, 0, sidechain: true),
                     try assistant(0, 0, 0, model: "<synthetic>"), user]
        XCTAssertEqual(Coordinator.claudeContextReading(Data(lines.joined(separator: "\n").utf8), complete: true), .tokens(155_004))
        let boundary = try line(["type": "system", "subtype": "compact_boundary", "compactMetadata": ["trigger": "auto", "preTokens": 155_004]])
        XCTAssertEqual(Coordinator.claudeContextReading(Data((lines + [boundary]).joined(separator: "\n").utf8), complete: true), .compacted)
        XCTAssertEqual(Coordinator.claudeContextReading(Data((lines + [boundary, user, try assistant(3, 18_000, 2000)]).joined(separator: "\n").utf8), complete: true), .tokens(20_003))
        XCTAssertNil(Coordinator.claudeContextReading(Data(user.utf8), complete: true))
        // A tail that starts mid-line drops that line.
        XCTAssertNil(Coordinator.claudeContextReading(Data(try assistant(1, 2, 3).utf8), complete: false))

        // A long transcript: the latest message is found past the first window.
        let projects = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-fresh-lead-claude-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: projects) }
        let workspace = "/private/tmp/some project"
        let folder = projects.appendingPathComponent(GoalMovePackage.claudeFolderName(workspace))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let filler = try line(["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "content": String(repeating: "x", count: 600_000)]]]])
        let text = [try assistant(1, 400_000, 1000), filler, filler, filler].joined(separator: "\n") + "\n"
        try text.write(to: folder.appendingPathComponent("thread-1.jsonl"), atomically: true, encoding: .utf8)
        let url = try XCTUnwrap(Coordinator.claudeTranscriptURL(threadID: "thread-1", workspace: workspace, projects: projects))
        XCTAssertEqual(Coordinator.claudeContext(transcript: url), .tokens(401_001))
        XCTAssertNil(Coordinator.claudeTranscriptURL(threadID: "thread-2", workspace: workspace, projects: projects))
    }

    @MainActor func testClaudeSessionIsMeasuredFromItsTranscript() async throws {
        let (c, root, alpha) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        c.claudeProjectsDirectory = root.appendingPathComponent("claude-projects")
        var s = Session(projectID: alpha.id, title: "Lead", workspace: alpha.path, manager: true)
        s.threadID = "claude-thread"; s.modelChoice = ModelChoice(provider: .claude, model: "haiku", effort: "low")
        c.state.sessions = [s]
        let folder = c.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(alpha.path))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try ([try assistant(5, 210_000, 4000)].joined(separator: "\n") + "\n").write(to: folder.appendingPathComponent("claude-thread.jsonl"), atomically: true, encoding: .utf8)
        await c.measureClaudeContext(s.id)?.value
        XCTAssertEqual(c.state.sessions[0].contextTokens, 214_005)
        // After compaction it's unknown until the next message.
        let boundary = try line(["type": "system", "subtype": "compact_boundary"])
        try ([try assistant(5, 210_000, 4000), boundary].joined(separator: "\n") + "\n").write(to: folder.appendingPathComponent("claude-thread.jsonl"), atomically: true, encoding: .utf8)
        await c.measureClaudeContext(s.id)?.value
        XCTAssertNil(c.state.sessions[0].contextTokens)
    }
}
