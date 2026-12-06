import XCTest
import YmuxProtocol
@testable import YmuxCore

/// A request's fixed answers (#400): what a lead saves with `action_choices`, what's dropped,
/// what the host API carries, and that a tap answers exactly as a typed action reply does.
@MainActor final class ActionChoicesTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = [] }

    private let layout = "Pick the card's layout"
    private let tests = "Run the slow e2e now?"
    private let options = ["A list in the card", "B a block of its own", "C the page's panel"]

    private func lead(_ provider: AgentProvider = .claude, revision: Int? = Coordinator.reviewToolRevision) -> Session {
        var s = Session(projectID: "/p", title: "Lead", workspace: "/p", manager: true)
        s.threadID = UUID().uuidString; s.activity = "Idle"; s.coordinatorGoalID = "G1"; s.coordinatorGeneration = 1; s.parentID = "front"
        s.modelChoice = ModelChoice(provider: provider, model: provider == .claude ? "claude-haiku-5-5" : "m", effort: "low"); s.reviewToolRevision = revision
        return s
    }
    private func world() throws -> (c: Coordinator, lead: Session) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-choices-" + UUID().uuidString)
        roots.append(root)
        let c = try Coordinator(directory: root)
        let lead = lead()
        var goal = Goal(managerID: lead.id, title: "Inbox layout"); goal.id = "G1"; goal.projectIDs = ["/p"]; goal.coordinatorGeneration = 1
        c.state.sessions = [lead]; c.state.goals = [goal]
        return (c, lead)
    }
    private func goal(_ c: Coordinator) -> Goal { c.state.goals!.first { $0.id == "G1" }! }
    private func call(_ c: Coordinator, _ s: Session, _ tool: String, _ args: Object) async -> (ok: Bool, result: Object, text: String) {
        let response = await c.executeTool(id: 1, params: ["threadId": s.threadID, "callId": UUID().uuidString, "tool": tool, "arguments": args])
        let text = string(((response["contentItems"] as? [Object]) ?? []).first?["text"])
        return (response["success"] as? Bool == true, (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Object ?? [:], text)
    }
    private func update(_ c: Coordinator, _ s: Session, _ args: Object) async -> (ok: Bool, result: Object, text: String) {
        var args = args; args["goal_id"] = "G1"; args["expected_revision"] = goal(c).revision
        return await call(c, s, "ymux_update_goal", args)
    }

    // MARK: Saving

    func testALeadsChoicesAreSavedShownToItAndRecordedWithTheRequest() async throws {
        let (c, lead) = try world()
        let r = await update(c, lead, ["work_state": "human", "human_actions": [layout, tests], "ledger_message": "Two questions.",
                                       "action_choices": [["action": 0, "options": options], ["action": 1, "options": ["Run it", "Not now"], "multiple": true]]])
        XCTAssertTrue(r.ok, r.text)
        XCTAssertEqual(goal(c).humanActionChoices?[layout], ActionChoices(options: options))
        XCTAssertEqual(goal(c).humanActionChoices?[tests], ActionChoices(options: ["Run it", "Not now"], multiple: true))
        XCTAssertNil(r.result["action_choices_dropped"])
        let shown = r.result["action_choices"] as? [Object]
        XCTAssertEqual(shown?.count, 2, r.text)
        XCTAssertEqual(shown?.first?["action"] as? Int, 0)
        XCTAssertEqual(shown?.last?["multiple"] as? Bool, true)
        let read = await call(c, lead, "ymux_read_goal", ["goal_id": "G1"])
        XCTAssertEqual((read.result["action_choices"] as? [Object])?.first?["options"] as? [String], options, read.text)
        let entry = try XCTUnwrap(goal(c).ledgerEntries?.last)
        XCTAssertEqual(entry.actions, [layout, tests])
        XCTAssertEqual(entry.actionChoices?[layout]?.options, options)
    }

    func testANewGoalAsksWithItsChoices() async throws {
        let (c, _) = try world()
        var manager = Session(projectID: "/p", title: "Manager", workspace: "/p", manager: true); manager.threadID = UUID().uuidString
        c.state.sessions.append(manager)
        let created = try c.updateGoal(managerID: manager.id, args: ["title": "Paint the shed", "work_state": "human", "human_actions": [layout],
                                                                     "action_choices": [["action": 0, "options": options]]])
        XCTAssertEqual(created.humanActionChoices?[layout]?.options, options)
        let asking = try XCTUnwrap(created.ledgerEntries?.first { $0.actions == [layout] })
        XCTAssertEqual(asking.actionChoices?[layout]?.options, options, "the entry that asks has them, for the phone and the history")
    }

    func testChoicesThatDontFitAreDroppedAndTheRestIsSaved() async throws {
        let (c, lead) = try world()
        let long = String(repeating: "x", count: ActionChoices.optionLength + 1)
        let bad: [Object] = [["action": 0, "options": ["Only one"]],
                             ["action": 1, "options": (1...7).map { "Option \($0)" }],
                             ["action": 2, "options": ["fine", long]],
                             ["action": 9, "options": ["a", "b"]],
                             ["action": 3, "options": ["Same", "Same"]],
                             ["action": 4, "options": ["Keep", "Archive"]]]
        let actions = ["One", "Two", "Three", "Four", "Five"]
        let r = await update(c, lead, ["work_state": "human", "human_actions": actions, "action_choices": bad])
        XCTAssertTrue(r.ok, "limits on choices never reject the update: " + r.text)
        XCTAssertEqual(goal(c).humanActions, actions)
        XCTAssertEqual(goal(c).humanActionChoices, ["Five": ActionChoices(options: ["Keep", "Archive"])])
        let dropped = try XCTUnwrap(r.result["action_choices_dropped"] as? [String], r.text)
        XCTAssertEqual(dropped.count, 5, dropped.joined(separator: "\n"))
        let wrongType = await update(c, lead, ["human_actions": actions, "action_choices": "A or B"])
        XCTAssertTrue(wrongType.ok, wrongType.text)
        XCTAssertNotNil(wrongType.result["action_choices_dropped"])
        XCTAssertEqual(goal(c).humanActionChoices, ["Five": ActionChoices(options: ["Keep", "Archive"])], "a malformed argument changes nothing")
    }

    func testChoicesGoWithTheirActionsText() async throws {
        let (c, lead) = try world()
        _ = await update(c, lead, ["work_state": "human", "human_actions": [layout, tests],
                                   "action_choices": [["action": 0, "options": options], ["action": 1, "options": ["Run it", "Not now"]]]])
        // The list again without choices: unchanged actions keep theirs; a reworded one has none.
        let r = await update(c, lead, ["human_actions": [layout, "Run the slow e2e tonight?"]])
        XCTAssertTrue(r.ok, r.text)
        XCTAssertEqual(goal(c).humanActionChoices?.keys.sorted(), [layout])
        // The user's own edit of the request keeps its choices.
        try c.editHumanAction("G1", action: layout, to: "Pick the Inbox card's layout")
        XCTAssertEqual(goal(c).humanActionChoices?["Pick the Inbox card's layout"]?.options, options)
        XCTAssertNil(goal(c).humanActionChoices?[layout])
        // [] clears them all.
        _ = await update(c, lead, ["action_choices": [] as [Any], "human_actions": goal(c).humanActions])
        XCTAssertNil(goal(c).humanActionChoices)
    }

    func testAnsweredOrCompletedActionsTakeTheirChoicesWithThem() async throws {
        let (c, lead) = try world()
        _ = await update(c, lead, ["work_state": "human", "human_actions": [layout, tests],
                                   "action_choices": [["action": 0, "options": options], ["action": 1, "options": ["Run it", "Not now"]]]])
        try c.answerHumanAction("G1", action: layout, text: "B a block of its own", requestID: UUID().uuidString)
        try c.completeHumanAction("G1", action: tests)
        XCTAssertNil(goal(c).humanActionChoices)
    }

    // MARK: Answering

    /// A tap is the user's own action reply: the same entry in the discussion and the same
    /// message to the lead as typing the option's text in the reply box, and the draft stays.
    func testATapRepliesExactlyAsTypingTheOptionDoes() async throws {
        func answered(typed: Bool) async throws -> (entry: GoalLedgerEntry, kind: String, payload: Object, draft: GoalLedgerDraft, actions: [String]) {
            let (c, lead) = try world()
            _ = await update(c, lead, ["work_state": "human", "human_actions": [layout, tests], "action_choices": [["action": 0, "options": options]]])
            let text = try XCTUnwrap(goal(c).humanActionChoices?[layout]?.options[1])
            if typed {
                c.stageGoalLedgerDraft("G1", draft: GoalLedgerDraft(text: text, action: layout))
                try c.postGoalLedgerReply("G1", text: text, action: layout)
            } else {
                c.stageGoalLedgerDraft("G1", draft: GoalLedgerDraft(text: "Something else I'm writing", action: tests))
                try c.answerHumanAction("G1", action: layout, text: text, requestID: UUID().uuidString)
            }
            let message = try XCTUnwrap(c.state.supervisorUpdates?.last { $0.goalID == "G1" && $0.sourceID == "human" })
            let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(message.detail.utf8)) as? Object)
            return (try XCTUnwrap(goal(c).ledgerEntries?.last), message.kind, payload, c.goalLedgerDraft("G1"), goal(c).humanActions)
        }
        let typed = try await answered(typed: true), tapped = try await answered(typed: false)
        XCTAssertEqual(tapped.entry.body, "B a block of its own")
        XCTAssertEqual(tapped.entry.body, typed.entry.body)
        XCTAssertEqual(tapped.entry.kind, typed.entry.kind)
        XCTAssertEqual(tapped.entry.authorID, typed.entry.authorID)
        XCTAssertEqual(tapped.entry.quotedAction, typed.entry.quotedAction)
        XCTAssertEqual(tapped.kind, typed.kind)
        XCTAssertEqual(tapped.payload as NSDictionary, typed.payload as NSDictionary)
        XCTAssertEqual(tapped.actions, typed.actions)
        XCTAssertEqual(tapped.actions, [tests])
        XCTAssertEqual(tapped.draft, GoalLedgerDraft(text: "Something else I'm writing", action: tests), "a tap leaves the reply box alone")
    }

    func testInboxImmediatelySavesAReplyToTheDiscussionAndLeadInbox() async throws {
        let (c, lead) = try world()
        _ = await update(c, lead, ["work_state": "human", "human_actions": [layout, tests], "action_choices": [["action": 0, "options": options]]])
        let session = InboxSession(host: .init(
            items: {
                self.goal(c).humanActions.enumerated().map { index, action in
                    InboxItem(kind: .action(goalID: "G1", action: action), date: Date(timeIntervalSince1970: Double(index)))
                }
            },
            isOpen: { _, action in self.goal(c).humanActions.contains(action) },
            outcome: { _, _ in .closed }, humanEntry: { _ in nil }, userEnded: { _, _ in false }, held: { _, _ in nil },
            reviewMark: { _, _ in nil }, edited: { _ in nil }, complete: { _ in XCTFail("A fixed answer isn't a completion") },
            answer: { item, text, requestID in
                try c.answerHumanAction(try XCTUnwrap(item.goalID), action: try XCTUnwrap(item.doneAction), text: text, requestID: requestID)
            },
            schedule: { _, _ in XCTFail("A fixed answer doesn't wait"); return {} }))

        XCTAssertTrue(session.answer(options[1]))
        let entry = try XCTUnwrap(goal(c).ledgerEntries?.last)
        XCTAssertEqual(entry.kind, "reply")
        XCTAssertEqual(entry.body, options[1])
        XCTAssertEqual(entry.quotedAction, layout)
        XCTAssertEqual(c.state.supervisorUpdates?.last { $0.goalID == "G1" && $0.sourceID == "human" }?.kind, "Human action reply")
        XCTAssertEqual(goal(c).humanActions, [tests])
        XCTAssertEqual(session.current?.doneAction, tests)
        XCTAssertNil(session.pending)
    }

    // MARK: The host API

    func testTheHostAPICarriesChoicesForOpenRequestsOnly() async throws {
        let (c, lead) = try world()
        _ = await update(c, lead, ["work_state": "human", "human_actions": [layout, tests], "action_choices": [["action": 0, "options": options]]])
        var g = goal(c)
        g.humanActionChoices?["A request that was answered"] = ActionChoices(options: ["x", "y"])
        let wire = HostWorkspaceMapping.goal(g)
        XCTAssertEqual(wire.actionChoices, [layout: ActionChoices(options: options)])
        XCTAssertEqual(wire.recentEntries.last?.actionChoices?[layout]?.options, options)
        let back = HostWorkspaceMapping.goal(wire, entries: wire.recentEntries)
        XCTAssertEqual(back.humanActionChoices, [layout: ActionChoices(options: options)])
        XCTAssertEqual(back.ledgerEntries?.last?.actionChoices?[layout]?.options, options)
        // From an older host: none.
        var old = try JSONSerialization.jsonObject(with: HostJSON.encoder().encode(wire)) as! [String: Any]
        old.removeValue(forKey: "actionChoices")
        let decoded = try HostJSON.decoder().decode(HostAPI.WorkspaceGoal.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(HostWorkspaceMapping.goal(decoded, entries: []).humanActionChoices)
        // Protocol 1's summaries, which the phone's Needs you lists.
        let summary = try XCTUnwrap(HostService(model: c, ymuxVersion: "test").summaries()["G1"])
        XCTAssertEqual(summary.actionChoices, [layout: ActionChoices(options: options)])
    }

    // MARK: Every lead sees the parameter, and the instructions stay short

    func testClaudeCodexAndPiLeadsGetTheParameter() throws {
        for provider in [AgentProvider.claude, .codex, .pi] {
            let tools = Coordinator.dynamicTools(for: lead(provider))
            let update = tools.first { string($0["name"]) == "ymux_update_goal" }
            let properties = (update?["inputSchema"] as? Object)?["properties"] as? Object
            let choices = properties?["action_choices"] as? Object
            XCTAssertEqual(choices?["type"] as? String, "array", "\(provider)")
            let entry = (choices?["items"] as? Object)?["properties"] as? Object
            XCTAssertNotNil(entry?["options"], "\(provider)")
            XCTAssertNotNil(entry?["multiple"], "\(provider)")
        }
        let codex = Coordinator.startParameters(lead(.codex))
        let names = (codex["dynamicTools"] as? [Object] ?? []).filter { string($0["name"]) == "ymux_update_goal" }
        XCTAssertNotNil(((names.first?["inputSchema"] as? Object)?["properties"] as? Object)?["action_choices"], "a new Codex thread gets it")
        let (c, _) = try world()
        let catalog = c.piToolCatalog(lead(.pi), reported: nil)["tools"] as? [Object] ?? []
        let piUpdate = catalog.first { string($0["name"]) == "ymux_update_goal" }
        XCTAssertNotNil(((piUpdate?["inputSchema"] as? Object)?["properties"] as? Object)?["action_choices"], "pi's tool catalog has it")
    }

    func testTheLeadsInstructionsAddOneShortSentence() {
        for provider in [AgentProvider.claude, .codex, .pi] {
            let text = Coordinator.instructions(for: lead(provider))
            let sentences = text.components(separatedBy: "\n").flatMap { $0.components(separatedBy: ". ") }.filter { $0.contains("action_choices") }
            XCTAssertEqual(sentences.count, 1, "\(provider): \(sentences)")
            XCTAssertLessThanOrEqual(sentences.first?.count ?? 0, 320, sentences.first ?? "")
            XCTAssertEqual(text.components(separatedBy: "action_choices").count - 1, 1, "named once")
            // The details are in the parameter's description, not in every turn.
            for detail in ["2–6", "multiple", "Markdown"] { XCTAssertFalse(sentences.first?.contains(detail) ?? true, detail) }
        }
        let old = Coordinator.instructions(for: lead(.codex, revision: Coordinator.actionChoicesToolRevision - 1))
        XCTAssertFalse(old.contains("action_choices"), "a Codex thread from before keeps the tools it started with")
        let manager = { var s = Session(projectID: "/p", title: "M", workspace: "/p", manager: true); s.reviewToolRevision = Coordinator.reviewToolRevision; return s }()
        XCTAssertFalse(Coordinator.instructions(for: manager).contains("action_choices"), "only the lead's instructions")
    }
}
