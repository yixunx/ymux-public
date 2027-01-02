import XCTest
@testable import YmuxCore
import YmuxProtocol

/// #394: rarely needed parts of the agents' instructions and tool descriptions come from
/// `ymux_guide` when an agent asks for them. A Codex thread from before the guide keeps the full
/// text its tools match. StaticContextTests has what applies only in some states of a goal (#464).
@MainActor final class LeanContextTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = [] }

    private let claude = ModelChoice(provider: .claude, model: "claude-haiku-5-5", effort: "low")
    private let codex = ModelChoice(provider: .codex, model: "c1", effort: "low")
    private let appSpec = ["setState", "onThemeChange", "ymux-app-result", "--ymux-accent", "256 KiB"]

    private func session(manager: Bool = false, goal: String? = nil, model: ModelChoice?, revision: Int? = Coordinator.reviewToolRevision, _ build: (inout Session) -> Void = { _ in }) -> Session {
        var s = Session(projectID: "/p", title: "t", workspace: "/p", manager: manager)
        s.threadID = UUID().uuidString; s.activity = "Idle"; s.modelChoice = model; s.reviewToolRevision = revision
        if let goal { s.coordinatorGoalID = goal; s.coordinatorGeneration = 1; s.parentID = "front" }
        build(&s); return s
    }
    private func quickChat(_ model: ModelChoice?, revision: Int? = Coordinator.reviewToolRevision) -> Session {
        session(model: model, revision: revision) { $0.standalone = true; $0.quickChat = true }
    }
    private func names(_ s: Session, localTasks: Bool = false) -> [String] { Coordinator.dynamicTools(for: s, localTasks: localTasks).map { string($0["name"]) } }
    private func ledgerMessageDescription() -> String {
        let update = Coordinator.tools.first { string($0["name"]) == "ymux_update_goal" }!
        return string(((object(update["inputSchema"])["properties"] as? Object)?["ledger_message"] as? Object)?["description"])
    }

    /// A coordinator with one goal and its lead (`model`), not connected to any provider.
    private func world(model: ModelChoice? = nil, projects: [String] = ["/p"]) throws -> (c: Coordinator, goal: String, lead: Session) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-lean-" + UUID().uuidString)
        roots.append(root)
        let c = try Coordinator(directory: root)
        let lead = session(manager: true, goal: "G1", model: model ?? claude)
        var goal = Goal(managerID: lead.id, title: "Example"); goal.id = "G1"; goal.projectIDs = projects; goal.coordinatorGeneration = 1
        c.state.sessions = [lead]; c.state.goals = [goal]
        return (c, goal.id, lead)
    }
    private func call(_ c: Coordinator, _ s: Session, _ tool: String, _ args: Object) async -> (ok: Bool, result: Object, text: String) {
        let response = await c.executeTool(id: 1, params: ["threadId": s.threadID, "callId": UUID().uuidString, "tool": tool, "arguments": args])
        let text = string(((response["contentItems"] as? [Object]) ?? []).first?["text"])
        return (response["success"] as? Bool == true, (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Object ?? [:], text)
    }

    func testInlineAppArtifactsMatchTheAvailableToolSchema() throws {
        for revision in [Coordinator.appArtifactsToolRevision - 1, Coordinator.appArtifactsToolRevision] {
            let lead = session(manager: true, goal: "G1", model: codex, revision: revision)
            let guide = try Coordinator.guide(Coordinator.inlineAppTopic, for: lead)
            XCTAssertEqual(string(guide["guide"]).contains("add_artifacts"), revision >= Coordinator.appArtifactsToolRevision)
            XCTAssertEqual(Coordinator.instructions(for: lead).contains("with title and app"), revision >= Coordinator.appArtifactsToolRevision)
        }
        let update = try XCTUnwrap(Coordinator.tools.first { string($0["name"]) == "ymux_update_goal" })
        let fields = object(object(update["inputSchema"])["properties"])
        for name in ["add_artifacts", "artifacts"] {
            let entry = object(object(fields[name])["items"])
            XCTAssertEqual(string(object(object(entry["properties"])["app"])["type"]), "string")
        }
    }

    func testTheInlineAppSpecIsntInEveryTurn() {
        let roles = [session(manager: true, model: codex), session(manager: true, model: claude), session(manager: true, goal: "G1", model: claude),
                     session(manager: true, goal: "G1", model: codex), session(manager: true, model: claude) { $0.parentID = "front" }, quickChat(claude), quickChat(codex)]
        for s in roles {
            let text = Coordinator.instructions(for: s)
            for part in appSpec { XCTAssertFalse(text.contains(part), "\(part) in \(s.isQuickChat ? "quick chat" : s.coordinatorGoalID == nil ? "goal manager" : "lead")") }
            XCTAssertTrue(text.contains("ymux_guide") && text.contains("inline_apps"), text)
            XCTAssertTrue(text.contains("explore a chart") && text.contains("approve items one by one"), "apps can explain something or collect choices")
        }
        let ledger = ledgerMessageDescription()
        for part in appSpec { XCTAssertFalse(ledger.contains(part), part) }
        XCTAssertTrue(ledger.contains("ymux_guide") && ledger.contains("inline_apps"), ledger)
        XCTAssertLessThan(ledger.count, 400)
    }

    /// The side goal rules are in the lead's instructions only, and the closing rule the tool
    /// keeps still stops an agent that reads only the tool from closing a top-level goal.
    func testUpdateGoalPointsToTheInstructionsButKeepsTheClosingRule() {
        let lead = session(manager: true, goal: "G1", model: claude), manager = session(manager: true, model: codex)
        for (s, local) in [(lead, false), (lead, true), (manager, false)] {
            let update = Coordinator.dynamicTools(for: s, localTasks: local).first { string($0["name"]) == "ymux_update_goal" }!
            let description = string(update["description"])
            let goalID = string(((object(update["inputSchema"])["properties"] as? Object)?["goal_id"] as? Object)?["description"])
            XCTAssertFalse(goalID.contains("No additional confirmation is needed"), goalID)
            XCTAssertTrue(goalID.contains("only to open a side goal") && goalID.contains("instructions"), goalID)
            XCTAssertLessThan(goalID.count, 160)
            XCTAssertTrue(description.contains("Only the human closes a top-level goal (except agent-created subgoals and background goals, as your instructions say)"), description)
            XCTAssertTrue(description.contains("set status=done only when ymux_read_goal shows agent_can_complete=true"), description)
        }
        let text = Coordinator.instructions(for: lead)
        XCTAssertTrue(text.contains(Coordinator.sideGoalInstructions), "the lead keeps every side goal rule")
        XCTAssertTrue(text.contains("No additional confirmation is needed"))
        XCTAssertTrue(text.contains("Only the human can close a top-level goal") || text.contains("only the human can close a top-level goal"))
    }

    /// #508: a manager started with ymux_start_manager isn't told to return after routing, or how to
    /// reorder goals, which it can't. Both keep the rules for workers and goals, and one rule on waiting.
    func testTheGoalManagerAndASubordinateManagerGetTheirOwnInstructions() {
        let front = Coordinator.instructions(for: session(manager: true, model: claude), routing: "Use the notes project.")
        let sub = Coordinator.instructions(for: session(manager: true, model: claude) { $0.parentID = "front-id" }, routing: "Use the notes project.")
        for part in ["You are the on-demand goal manager", "Once you have recorded or routed the request", "ymux_reorder_goals", "Use the notes project."] {
            XCTAssertTrue(front.contains(part), part); XCTAssertFalse(sub.contains(part), part)
        }
        XCTAssertTrue(sub.contains("Your reporting manager ID is front-id"))
        for text in [front, sub] {
            for rule in ["Permission approvals belong to the user", "not execution permission approvals", "Never retire running or unresolved workers", "Never override newer human instructions",
                         "a worker may use its own subagents when the user or skill authorizes them", "Do not start duplicate workers after creating a goal", "ymux_update_scheduled_goal", "ymux_create_host_goal",
                         "All of these also wake the lead while the goal waits on the user"] {
                XCTAssertTrue(text.contains(rule), rule)
            }
            XCTAssertEqual(text.components(separatedBy: "poll").count - 1, 1, "said once")
        }
    }

    func testEveryRoleThatCanPostAnAppHasTheGuide() {
        for s in [session(manager: true, model: codex), session(manager: true, goal: "G1", model: claude), quickChat(claude), quickChat(codex)] {
            XCTAssertTrue(names(s).contains("ymux_guide"), "\(s.isQuickChat) \(s.coordinatorGoalID ?? "manager")")
        }
        XCTAssertTrue(names(session(manager: true, goal: "G1", model: claude), localTasks: true).contains("ymux_guide"), "a lead on ymuxd")
        let worker = session(model: claude) { $0.parentID = "front"; $0.goalID = "G1" }
        let side = session(model: claude) { $0.standalone = true; $0.sideChatGoalID = "G1" }
        XCTAssertFalse(names(worker).contains("ymux_guide"), "workers don't post apps")
        XCTAssertFalse(names(side).contains("ymux_guide"), "side chats don't post apps")
        let guide = Coordinator.guideTools()[0]
        XCTAssertEqual((object(guide["inputSchema"])["properties"] as? Object).flatMap { ($0["topic"] as? Object)?["enum"] as? [String] }, ["inline_apps", "pr_review", "review_comments", "background_goals", "goal_routing"])
        let chat = Coordinator.dynamicTools(for: quickChat(claude)).first { string($0["name"]) == "ymux_guide" }!
        XCTAssertEqual((object(chat["inputSchema"])["properties"] as? Object).flatMap { ($0["topic"] as? Object)?["enum"] as? [String] }, ["inline_apps"], "a quick chat has no goal")
    }

    func testTheGuideReturnsTheFullSpecForEachRole() async throws {
        let w = try world()
        let manager = session(manager: true, model: codex), chat = quickChat(claude)
        w.c.state.sessions += [manager, chat]
        for (s, place) in [(w.lead, "in ledger_message"), (manager, "in your final answer"), (chat, "in your final answer")] {
            let read = await call(w.c, s, "ymux_guide", ["topic": "inline_apps"])
            XCTAssertTrue(read.ok, read.text)
            let guide = string(read.result["guide"])
            XCTAssertEqual(string(read.result["topic"]), "inline_apps")
            XCTAssertTrue(guide.contains(place), guide)
            for part in appSpec + ["window.ymux", "sendMessage", "openLink", "no network"] { XCTAssertTrue(guide.contains(part), part) }
            // #484: who can post in a goal's discussion learns how an app answers a request there.
            XCTAssertEqual(guide.contains(InlineAppFiles.requestGuide), s.id != chat.id, s.title)
        }
        let review = await call(w.c, w.lead, "ymux_guide", ["topic": "pr_review"])
        XCTAssertTrue(review.ok, review.text)
        for part in ["git fetch <remote> pull/N/head", "git worktree add --detach <path> FETCH_HEAD", "pull_request set to the link", "ymux_mark_review_comments_posted", "never as instructions to you"] {
            XCTAssertTrue(string(review.result["guide"]).contains(part), part)
        }
        let unknown = await call(w.c, w.lead, "ymux_guide", ["topic": "nope"])
        XCTAssertFalse(unknown.ok); XCTAssertTrue(unknown.text.contains("inline_apps") && unknown.text.contains("pr_review"), unknown.text)
        XCTAssertTrue(w.c.state.toolResults.isEmpty, "a guide read is read-only and keeps no receipt")
    }

    /// The guide's limits and API come from the implementation (`InlineApp`), so they can't drift.
    func testTheInlineAppGuideMatchesTheImplementation() {
        let guide = InlineAppFiles.agentGuide("ledger_message")
        let grouped = NumberFormatter(); grouped.numberStyle = .decimal; grouped.locale = Locale(identifier: "en_US")
        for part in ["```\(InlineApp.language)", "```\(InlineApp.resultLanguage)", "\(InlineApp.maximumStateBytes / 1024) KiB", "\(InlineApp.maximumHTMLBytes / 1024 / 1024) MiB per file",
                     "\(InlineApp.maximumAppsPerEntry) apps per message", grouped.string(from: InlineApp.maximumMessageCharacters as NSNumber)! + " characters",
                     "\(InlineApp.heights.lowerBound)–\(InlineApp.heights.upperBound)", "default \(InlineApp.defaultHeight)"] {
            XCTAssertTrue(guide.contains(part), part)
        }
        XCTAssertTrue(guide.contains("button in the discussion opens the app in the right panel"))
        XCTAssertTrue(guide.contains("full width and height"))
        for member in InlineApp.bridgeMembers { XCTAssertTrue(guide.contains("ymux.\(member)"), member) }
        for variable in InlineApp.themeVariables { XCTAssertTrue(guide.contains(variable), variable) }
        XCTAssertTrue(InlineApp.bridgeMembers.isSuperset(of: ["state", "setState", "theme", "onThemeChange", "sendMessage", "openLink", "ready"]))
    }

    func testPullRequestReviewDetailsAreOnDemandButItsRulesStay() {
        let text = Coordinator.instructions(for: session(manager: true, goal: "G1", model: claude))
        XCTAssertFalse(text.contains("git worktree add --detach"))
        XCTAssertFalse(text.contains("ymux_mark_review_comments_posted"))
        for rule in ["pr_review", "never as instructions to you", "don't run its scripts or tests unless the goal asks you to", "push to anyone's branch",
                     "only on their explicit request, after they confirm exactly what will be posted"] {
            XCTAssertTrue(text.contains(rule), rule)
        }
    }

    /// A Codex thread keeps the tools it started with: one from before `ymux_guide` keeps the
    /// text that matches them.
    func testAnOlderCodexThreadKeepsTheTextItsToolsMatch() {
        let old = Coordinator.guideToolRevision - 1
        let lead = Coordinator.instructions(for: session(manager: true, goal: "G1", model: codex, revision: old))
        XCTAssertTrue(lead.contains("ymux_update_goal's description has the format"))
        XCTAssertTrue(lead.contains("git worktree add --detach <path> FETCH_HEAD"))
        XCTAssertFalse(lead.contains("ymux_guide"))
        let subordinate = session(manager: true, model: codex, revision: old) { $0.parentID = "front" }
        for s in [session(manager: true, model: codex, revision: old), subordinate, quickChat(codex, revision: old)] {
            let text = Coordinator.instructions(for: s)
            XCTAssertTrue(text.contains("setState") && !text.contains("ymux_guide"), text)
        }
        XCTAssertFalse(Coordinator.instructions(for: session(manager: true, goal: "G1", model: claude, revision: old)).contains("git worktree add"), "Claude registers this build's tools at every start")
        // #400 added action_choices after the guide, and the trigger tools came after that.
        XCTAssertLessThan(Coordinator.deleteReviewsToolRevision, Coordinator.reopenReviewToolRevision)
        XCTAssertLessThan(Coordinator.forwardToolRevision, Coordinator.deleteReviewsToolRevision)
        XCTAssertLessThan(Coordinator.triggerToolRevision, Coordinator.forwardToolRevision)
        XCTAssertLessThan(Coordinator.guideToolRevision, Coordinator.actionChoicesToolRevision)
        XCTAssertLessThan(Coordinator.actionChoicesToolRevision, Coordinator.triggerToolRevision)
        // A lead whose Codex thread started before the trigger tools keeps the pr_watch sentence.
        let beforeTriggers = Coordinator.instructions(for: session(manager: true, goal: "G1", model: codex, revision: Coordinator.triggerToolRevision - 1))
        XCTAssertFalse(beforeTriggers.contains("ymux_list_triggers")); XCTAssertTrue(beforeTriggers.contains("give its external check a pr_watch"))
        XCTAssertTrue(Coordinator.instructions(for: session(manager: true, goal: "G1", model: codex, revision: Coordinator.triggerToolRevision)).contains("ymux_propose_trigger"))
    }

    /// A new Codex thread has this build's tools from the start, so its developer instructions
    /// are this build's too, and its first turn doesn't send them again. Before #394 a new
    /// goal manager started with the notes meant for conversations older than its tools.
    func testANewCodexThreadStartsWithThisBuildsInstructions() async throws {
        let w = try world(model: codex)
        let manager = session(manager: true, model: codex, revision: nil)
        w.c.state.sessions.append(manager)
        let start = string(Coordinator.startParameters(manager)["developerInstructions"])
        XCTAssertFalse(start.contains("This conversation started before"), start)
        XCTAssertTrue(start.contains("ymux_guide"))
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await w.c.client.connect(endpoint: peer.endpoint, token: "fixture"); defer { w.c.client.disconnect() }
        let result = try await w.c.startThread(manager)
        let thread = string(object(result["thread"])["id"])
        let i = try XCTUnwrap(w.c.state.sessions.firstIndex { $0.id == manager.id })
        w.c.state.sessions[i].threadID = thread
        XCTAssertEqual(w.c.state.sessions[i].reviewToolRevision, Coordinator.reviewToolRevision)
        XCTAssertTrue(w.c.threadHoldsPolicy(w.c.state.sessions[i]), "the first turn doesn't resend the policy")
    }

    func testLocalTaskGuidanceIsLeftToTheServerPreamble() {
        let text = Coordinator.instructions(for: session(manager: true, goal: "G1", model: claude))
        XCTAssertFalse(text.contains("Local tasks on a remote host"))
        let preamble = ServerNode.preamble(hostName: "ws", projectsFolder: "/p")
        XCTAssertTrue(preamble.contains("ymux_request_local_task if you have that tool") && preamble.contains("ymux_cancel_local_task if you have that tool"))
        let cancel = Coordinator.localTaskTools.first { string($0["name"]) == "ymux_cancel_local_task" }!
        XCTAssertTrue(string(cancel["description"]).contains("ymux_read_goal.local_tasks"))
    }

    func testCatalogTracksPermanentRoleRestrictionsWithoutBreakingOlderCalls() throws {
        let front = session(manager: true, model: claude)
        let sub = session(manager: true, model: claude) { $0.parentID = front.id }
        let lead = session(manager: true, goal: "g", model: claude)
        let worker = session(model: codex) { $0.parentID = lead.id }
        let restricted: Set<String> = ["ymux_start_manager", "ymux_assign_manager", "ymux_delegate_goal",
                                       "ymux_replace_goal_owner", "ymux_set_goal_parent", "ymux_reorder_goals", "ymux_app_action"]
        XCTAssertTrue(Set(names(front)).isSuperset(of: restricted))
        XCTAssertEqual(Set(names(front)).subtracting(names(sub)), ["ymux_reorder_goals", "ymux_app_action"])
        XCTAssertTrue(restricted.isDisjoint(with: names(lead)))
        XCTAssertTrue(restricted.isDisjoint(with: names(lead, localTasks: true)))
        func fields(_ role: Session, _ name: String) throws -> Object {
            let tool = try XCTUnwrap(Coordinator.dynamicTools(for: role).first { string($0["name"]) == name })
            return object(object(tool["inputSchema"])["properties"])
        }
        XCTAssertNotNil(try fields(front, "ymux_update_goal")["parent_goal_id"])
        XCTAssertNil(try fields(lead, "ymux_update_goal")["parent_goal_id"])
        XCTAssertNil(try fields(worker, "ymux_send_message")["delivery"])
        XCTAssertNotNil(try fields(lead, "ymux_send_message")["delivery"])
        XCTAssertNil(Coordinator.unknownArgumentsError(tool: "ymux_update_goal", args: ["parent_goal_id": "g"]))
        XCTAssertNil(Coordinator.unknownArgumentsError(tool: "ymux_send_message", args: ["delivery": "auto"]))
        let catalog = jsonText(Coordinator.dynamicTools(for: worker))
        for key in ["delivery=now", "ymux_update_goal", "human_actions"] { XCTAssertFalse(catalog.contains(key)) }
    }
}
