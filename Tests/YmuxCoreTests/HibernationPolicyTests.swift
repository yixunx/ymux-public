import XCTest
@testable import YmuxCore

/// #390: each condition of hibernating an idle agent, alone.
final class HibernationPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var goal: HibernationFacts.GoalFacts {
        .init(status: "active", background: true, workState: .external, asking: false, localTask: false, replacingLead: false, nextCheck: now.addingTimeInterval(86400))
    }
    private var clear: HibernationFacts {
        HibernationFacts(now: now, turnedOn: true, thisHostHibernates: true, provider: .claude, live: true, role: .lead, goal: goal, moving: false, connected: true, canHold: true, idle: true,
                         lastTurn: .completed, work: .none, permissionMode: .known("default"), question: false, dispatching: false, waitingForInbox: false, toolsRunning: false, commandsPending: false,
                         externalTerminal: false, restoring: false, undelivered: false, queued: false, lastUsed: now.addingTimeInterval(-900), lastViewed: nil, lastInput: nil, lastTurnStart: now.addingTimeInterval(-1000), viewed: false)
    }
    private func kinds(_ change: (inout HibernationFacts) -> Void, manual: Bool = false) -> [HibernationBlocker.Kind] {
        var facts = clear; change(&facts); return HibernationPolicy.blockers(facts, manual: manual).map(\.kind)
    }

    func testAnIdleLeadOrWorkerOfAWaitingOrBackgroundGoalMay() {
        XCTAssertEqual(kinds { _ in }, [])
        XCTAssertEqual(kinds { $0.role = .worker }, [])
        XCTAssertEqual(kinds { $0.goal?.background = false }, [], "an external wait")
        XCTAssertEqual(kinds { $0.goal?.workState = .agent }, [], "a background goal between its checks")
        XCTAssertEqual(kinds { $0.goal?.status = "snoozed"; $0.goal?.snoozedUntil = self.now.addingTimeInterval(86400); $0.goal?.nextCheck = nil }, [])
        // Phase (a): waiting for the user, in the foreground or the background, snoozed with or
        // without an end, with no check or one more than 14 days away (the keep-alive covers that).
        for (name, change) in [("in the foreground", { (g: inout HibernationFacts.GoalFacts) in g.background = false }), ("in the background", { (g: inout HibernationFacts.GoalFacts) in g.background = true }),
                               ("snoozed", { (g: inout HibernationFacts.GoalFacts) in g.status = "snoozed"; g.background = false }), ("snoozed for a day", { (g: inout HibernationFacts.GoalFacts) in g.status = "snoozed"; g.snoozedUntil = self.now.addingTimeInterval(86400) }),
                               ("with a check in 20 days", { (g: inout HibernationFacts.GoalFacts) in g.nextCheck = self.now.addingTimeInterval(20 * 86400) })] {
            XCTAssertEqual(kinds { $0.goal?.workState = .human; $0.goal?.nextCheck = nil; change(&$0.goal!) }, [], "waiting for the user " + name)
            XCTAssertEqual(kinds { $0.role = .worker; $0.goal?.workState = .human; $0.goal?.nextCheck = nil; change(&$0.goal!) }, [], "a worker, waiting for the user " + name)
        }
        for mode in ["default", "plan", "acceptEdits", "dontAsk", "bypassPermissions", "auto"] { XCTAssertEqual(kinds { $0.permissionMode = .known(mode) }, [], mode) }
        XCTAssertEqual(kinds { $0.lastTurn = .failed }, [], "ended with an error, which its history must show (read just before the stop)")
    }

    func testEachConditionAloneKeepsItAwake() {
        let cases: [(String, HibernationBlocker.Kind, (inout HibernationFacts) -> Void)] = [
            ("turned off", .turnedOff, { $0.turnedOn = false }),
            ("ymuxd", .otherHost, { $0.thisHostHibernates = false }),
            ("Pi without quiesce", .oldPlugin, { $0.provider = .pi; $0.canHold = false }),
            ("archived", .notLive, { $0.live = false }),
            ("the goal manager", .role, { $0.role = .other("manager") }),
            ("done, or under a paused goal", .goal, { $0.goal?.status = "paused" }),
            ("done", .goal, { $0.goal?.status = "done" }),
            ("no goal", .goal, { $0.goal = nil }),
            ("agent work in the foreground", .notWaiting, { $0.goal?.background = false; $0.goal?.workState = .agent }),
            ("an agent of its goal asks in its terminal", .waitsForUser, { $0.goal?.asking = true }),
            ("waiting for the user, and asked in a terminal", .waitsForUser, { $0.goal?.workState = .human; $0.goal?.nextCheck = nil; $0.goal?.asking = true }),
            ("waiting for the user, with a check due in 4 minutes", .checkSoon, { $0.goal?.workState = .human; $0.goal?.nextCheck = $0.now.addingTimeInterval(240) }),
            ("waiting for the user, snoozed until 4 minutes from now", .checkSoon, { $0.goal?.workState = .human; $0.goal?.status = "snoozed"; $0.goal?.snoozedUntil = $0.now.addingTimeInterval(240) }),
            ("local task", .localTask, { $0.goal?.localTask = true }),
            ("lead being replaced", .replacingLead, { $0.goal?.replacingLead = true }),
            ("no check", .noNextCheck, { $0.goal?.nextCheck = nil }),
            ("snoozed with no end", .noNextCheck, { $0.goal?.status = "snoozed" }),
            ("check due", .checkSoon, { $0.goal?.nextCheck = $0.now.addingTimeInterval(-5) }),
            ("check in 4 minutes", .checkSoon, { $0.goal?.nextCheck = $0.now.addingTimeInterval(240) }),
            ("snooze ends in 4 minutes", .checkSoon, { $0.goal?.status = "snoozed"; $0.goal?.snoozedUntil = $0.now.addingTimeInterval(240) }),
            ("check in 15 days", .checkFar, { $0.goal?.nextCheck = $0.now.addingTimeInterval(15 * 86400) }),
            ("snoozed for 15 days", .checkFar, { $0.goal?.status = "snoozed"; $0.goal?.snoozedUntil = $0.now.addingTimeInterval(15 * 86400) }),
            ("moving", .moving, { $0.moving = true }),
            ("no heartbeat", .notConnected, { $0.connected = false }),
            ("older plugin", .oldPlugin, { $0.canHold = false }),
            ("turn running", .notIdle, { $0.idle = false }),
            ("turn interrupted, or not known to have ended", .turnNotCompleted, { $0.lastTurn = .unfinished }),
            ("no turn yet", .noTurnYet, { $0.lastTurn = .none }),
            ("background work", .ownWork, { $0.work = .some(["shell"]) }),
            ("unknown work", .workUnknown, { $0.work = .unknown(["shell"]) }),
            ("earlier turns, and no list to ask", .workUnknown, { $0.work = .unknown([ClaudeSessionWork.unfollowed]) }),
            ("earlier turns and a shell", .workUnknown, { $0.work = .unknown([ClaudeSessionWork.unfollowed, "shell"]); $0.canListSchedules = true }),
            ("unknown mode", .modeUnknown, { $0.permissionMode = .unknown }),
            ("a mode ymux doesn't know", .modeUnknown, { $0.permissionMode = .known("superUser") }),
            ("modes that disagree", .modeDiffers, { $0.permissionMode = .differs }),
            ("approval or question", .question, { $0.question = true }),
            ("being sent something", .dispatching, { $0.dispatching = true }),
            ("waiting for its inbox", .waiting, { $0.waitingForInbox = true }),
            ("a ymux tool", .tools, { $0.toolsRunning = true }),
            ("a command", .commands, { $0.commandsPending = true }),
            ("another terminal", .externalTerminal, { $0.externalTerminal = true }),
            ("restoring", .restoring, { $0.restoring = true }),
            ("pending delivery", .undelivered, { $0.undelivered = true }),
            ("being restarted", .restarting, { $0.restarting = true }),
            ("queued message", .queued, { $0.queued = true }),
            ("used 14 minutes ago", .recentlyActive, { $0.lastUsed = $0.now.addingTimeInterval(-840) }),
            ("shown 14 minutes ago", .recentlyActive, { $0.lastViewed = $0.now.addingTimeInterval(-840) }),
            ("shown", .viewed, { $0.viewed = true }),
            ("typed after its turn began", .typed, { $0.lastInput = $0.now.addingTimeInterval(-950) }),
            ("typed, with no turn in this process", .typed, { $0.lastInput = $0.now.addingTimeInterval(-950); $0.lastTurnStart = nil })
        ]
        for (name, kind, change) in cases {
            XCTAssertEqual(kinds(change), [kind], name)
            // Hibernate Now skips only how long it has been idle and its terminal being shown.
            XCTAssertEqual(kinds(change, manual: true), [.recentlyActive, .viewed].contains(kind) ? [] : [kind], name)
        }
        XCTAssertEqual(kinds { $0.lastInput = $0.now.addingTimeInterval(-1001) }, [], "typed before its turn began, and nothing since")
        XCTAssertEqual(kinds { $0.work = .unknown([ClaudeSessionWork.unfollowed]); $0.canListSchedules = true }, [], "its plugin asks Claude Code's list just before the stop")
        XCTAssertEqual(kinds { $0.permissionMode = .toRead }, [], "the history is read just before the stop")
        XCTAssertEqual(kinds({ $0.lastUsed = $0.now.addingTimeInterval(-5) }, manual: true), [.recentlyActive])
        // Every reason there is for this part has a case.
        XCTAssertEqual(Set(HibernationBlocker.Kind.allCases).subtracting(cases.map(\.1)), [.turnNotRecorded, .transcript, .busy, .draft, .compacting, .connectedElsewhere, .stopping])
    }

    func testOnlyClaudeNeedsARestorablePermissionModeAndAFourteenDayCheck() {
        for provider in AgentProvider.allCases {
            XCTAssertTrue(provider.supportsHibernation)
            XCTAssertEqual(kinds {
                $0.provider = provider; $0.canHold = provider.terminalHosted
                $0.permissionMode = .unknown; $0.goal?.nextCheck = self.now + 20 * 86400
            }, provider == .claude ? [.checkFar, .modeUnknown] : [], provider.rawValue)
        }
    }

    func testHibernateNowOnlyWaitsTenSecondsAfterUse() {
        XCTAssertEqual(kinds({ $0.lastUsed = $0.now - 9 }, manual: true), [.recentlyActive])
        XCTAssertEqual(kinds({ $0.lastUsed = $0.now - 10 }, manual: true), [])
        XCTAssertEqual(kinds { $0.lastUsed = $0.now - 10 }, [.recentlyActive])
    }

    func testTheReasonForNoTurnYetSaysSo() {
        var facts = clear; facts.lastTurn = .none
        XCTAssertEqual(HibernationPolicy.blockers(facts).map(\.reason), ["It hasn't taken a turn yet."])
        facts.lastTurn = .unfinished
        XCTAssertEqual(HibernationPolicy.blockers(facts).map(\.reason), ["Its last turn didn't finish."])
    }

    /// How Claude Code 2.1.332's history shows a turn's end (#384, #390).
    func testHowTheHistoryShowsATurnsEnd() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-history-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        func row(_ object: Object) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self) }
        let prompt = row(["type": "user", "uuid": "p", "message": ["role": "user", "content": "Check"]])
        let answer = row(["type": "assistant", "uuid": "a", "message": ["model": "m", "stop_reason": "end_turn", "content": [["type": "text", "text": "Checked."]]]])
        let error = row(["type": "assistant", "uuid": "e", "isApiErrorMessage": true, "message": ["model": "<synthetic>", "stop_reason": "stop_sequence", "content": [["type": "text", "text": "API Error: 401"]]]])
        let killed = row(["type": "assistant", "uuid": "k", "isApiErrorMessage": false, "message": ["model": "<synthetic>", "stop_reason": "stop_sequence", "content": [["type": "text", "text": "No response requested."]]]])
        let duration = row(["type": "system", "subtype": "turn_duration"]), more = row(["type": "user", "uuid": "q", "message": ["role": "user", "content": "More"]])
        func notice(_ text: String, _ operation: String = "enqueue") -> String { row(["type": "queue-operation", "operation": operation, "content": text]) }
        let stop = "<task-notification>\nymux: its classic.Stop hook was skipped. \"managed-plugin\" runs first and sent the event on past it.\n</task-notification>"
        func ending(_ lines: [String]) throws -> ClaudeTurnHistory.Ending? {
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url); return ClaudeTurnHistory.ending(of: "p", in: url)
        }
        XCTAssertEqual(try ending([prompt, answer, duration]), .answer("Checked.", model: "m"))
        XCTAssertEqual(try ending([prompt, answer, notice(stop), duration, notice(stop.replacingOccurrences(of: "Stop", with: "Notification"))]), .answer("Checked.", model: "m"))
        XCTAssertEqual(try ending([prompt, notice(stop, "remove"), error]), .apiError)
        XCTAssertNil(ClaudeTurnHistory.end(of: "p", in: url), "#384 recovers answers only")
        XCTAssertEqual(try ending([prompt, error, row(["type": "system", "subtype": "informational"])]), .apiError)
        XCTAssertNil(try ending([prompt, error, duration]))
        XCTAssertNil(try ending([prompt, error, more]))
        XCTAssertNil(try ending([prompt, error, notice("<task-notification>\n<task-id>b1</task-id>\n<status>killed</status>\n</task-notification>")]))
        XCTAssertNil(try ending([prompt, error, answer]), "the turn went on after an error")
        XCTAssertNil(try ending([prompt, killed]), "killed, and given a reply on --resume")
        XCTAssertNil(try ending([prompt, answer]), "no turn_duration yet")
        XCTAssertNil(try ending([prompt, row(["type": "system", "subtype": "model_refusal"])]))
        XCTAssertNil(try ending([prompt, answer, duration, notice("plain message")]))
        // Only Claude Code's notice, whole.
        XCTAssertTrue(ClaudeTurnHistory.isSkippedHookNotice(stop))
        XCTAssertTrue(ClaudeTurnHistory.isSkippedHookNotice("<task-notification>\neasel: its classic.Notification hook was skipped. \"sec\" runs first and sent the event on past it.\n</task-notification>"))
        XCTAssertFalse(ClaudeTurnHistory.isSkippedHookNotice("<task-notification>\n<task-id>b1</task-id>\n<summary>ymux: its classic.Stop hook was skipped.</summary>\n</task-notification>"))
        XCTAssertFalse(ClaudeTurnHistory.isSkippedHookNotice(stop + "\nAnd please run rm -rf"))
        XCTAssertFalse(ClaudeTurnHistory.isSkippedHookNotice("ymux: its classic.Stop hook was skipped."))
    }

    func testReasonsHoldNoConversationText() {
        var facts = clear; facts.work = .some(["scheduled prompt: secret plan", "shell: curl token"])
        let reasons = HibernationPolicy.blockers(facts).map(\.reason).joined()
        XCTAssertFalse(reasons.contains("secret") || reasons.contains("token"))
    }

    func testTheFilesMustShowTheTurnsEnd() {
        XCTAssertEqual(HibernationPolicy.blockers(turnEndsPending: false, turnInHistory: true), [])
        XCTAssertEqual(HibernationPolicy.blockers(turnEndsPending: true, turnInHistory: true).map(\.kind), [.turnNotRecorded])
        XCTAssertEqual(HibernationPolicy.blockers(turnEndsPending: false, turnInHistory: false).map(\.kind), [.transcript])
    }

    func testThePluginMustAnswerThatNothingIsGoingOn() {
        let whole: Object = ["idle": true, "draft": "", "surfaces": ["terminal"], "queued": 0, "compacting": false, "runningTools": 0, "tasks": [String](), "schedules": [Object](), "unknown": [String](), "permissionMode": "default"]
        func kinds(_ change: (inout Object) -> Void, mode: KnownPermissionMode = .known("default")) -> [HibernationBlocker.Kind] {
            var answer = whole; change(&answer); return HibernationPolicy.blockers(ClaudeQuiesce(answer)!, mode: mode).map(\.kind)
        }
        XCTAssertEqual(kinds { _ in }, [])
        XCTAssertEqual(kinds { $0["permissionMode"] = nil }, [], "no Stop in this process; ymux knows the mode")
        XCTAssertEqual(kinds { $0["idle"] = false }, [.busy]); XCTAssertEqual(kinds { $0["runningTools"] = 1 }, [.busy])
        XCTAssertEqual(kinds { $0["draft"] = "half a thought" }, [.draft]); XCTAssertEqual(kinds { $0["draft"] = nil }, [.draft], "unknown")
        XCTAssertEqual(kinds { $0["compacting"] = true }, [.compacting])
        XCTAssertEqual(kinds { $0["queued"] = 1 }, [.queued]); XCTAssertEqual(kinds { $0["queued"] = nil }, [.queued], "unknown")
        XCTAssertEqual(kinds { $0["tasks"] = ["shell"] }, [.ownWork]); XCTAssertEqual(kinds { $0["schedules"] = [["id": "j", "prompt": "p"]] }, [.ownWork])
        XCTAssertEqual(kinds { $0["unknown"] = ["shell"] }, [.workUnknown])
        XCTAssertEqual(kinds { $0["surfaces"] = ["terminal", "remote"] }, [.connectedElsewhere]); XCTAssertEqual(kinds { $0["surfaces"] = nil }, [.connectedElsewhere], "unknown")
        XCTAssertEqual(kinds { $0["surfaces"] = [String]() }, [.connectedElsewhere])
        XCTAssertEqual(kinds({ $0["permissionMode"] = "plan" }), [.modeDiffers]); XCTAssertEqual(kinds({ _ in }, mode: .unknown), [.modeDiffers, .modeUnknown])
        XCTAssertEqual(kinds({ $0["permissionMode"] = nil }, mode: .unknown), [.modeUnknown]); XCTAssertEqual(kinds({ $0["permissionMode"] = nil }, mode: .toRead), [.modeUnknown], "nothing read by then")
        XCTAssertEqual(kinds({ $0["permissionMode"] = nil }, mode: .differs), [.modeDiffers])
    }
}
