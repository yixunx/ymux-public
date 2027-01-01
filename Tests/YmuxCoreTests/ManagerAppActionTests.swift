import XCTest
@testable import YmuxCore

@MainActor final class ManagerAppActionTests: XCTestCase {
    private var f: HibernationFixture!
    private var c: Coordinator { f.c }
    private let tool = "ymux_app_action"

    override func setUp() async throws { f = try HibernationFixture() }
    override func tearDown() async throws { f?.tearDown(); f = nil }

    private func call(_ arguments: Object, thread: String = "manager-thread", id: String = UUID().uuidString,
                      success: Bool = true, file: StaticString = #filePath, line: UInt = #line) async throws -> Object {
        let reply = await c.executeTool(id: id, params: ["threadId": thread, "callId": id, "tool": tool, "arguments": arguments])
        let text = string((reply["contentItems"] as? [Object])?.first?["text"])
        XCTAssertEqual(reply["success"] as? Bool, success, text, file: file, line: line)
        if !success { XCTAssertFalse(text.isEmpty, file: file, line: line); return ["error": text] }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object, file: file, line: line)
    }

    @discardableResult private func runAction(_ name: String, _ args: Object = [:], success: Bool = true,
                                              file: StaticString = #filePath, line: UInt = #line) async throws -> Object {
        try await call(["operation": "run", "action": name, "args": args], success: success, file: file, line: line)
    }

    private func switchViews(_ args: Object, to view: String = "chat_ui") async throws -> [Object] {
        let result = try await runAction("switch_session_view", args.merging(["view": view]) { $1 })
        return try XCTUnwrap(result["results"] as? [Object])
    }

    func testOnlyGoalManagerCanDiscoverOrExecuteEvenWithCachedCallID() async throws {
        var quick = Session(projectID: f.project, title: "Quick", workspace: f.project)
        quick.threadID = "quick"; quick.standalone = true; quick.quickChat = true
        var side = quick
        side.id = "side"; side.threadID = "side"; side.quickChat = false; side.sideChatGoalID = f.goal
        var subordinate = f.session(f.manager)
        subordinate.id = "sub"; subordinate.threadID = "sub"; subordinate.parentID = f.manager
        c.state.sessions += [quick, side, subordinate]
        c.state.goals?[0].background = nil
        let manager = f.session(f.manager)
        let offered = Coordinator.dynamicTools(for: manager).filter { string($0["name"]) == tool }
        XCTAssertEqual(offered.count, 1)
        XCTAssertFalse(jsonText(offered).contains("switch_session_view"))
        XCTAssertTrue(Coordinator.instructions(for: manager).contains(tool))
        var older = manager
        older.modelChoice = nil; older.reviewToolRevision = 17
        XCTAssertFalse(Coordinator.instructions(for: older).contains(tool))
        let close: Object = ["operation": "run", "action": "close_goal", "args": ["goal_id": f.goal]]
        _ = try await call(["operation": "list"], id: "cached")
        for s in [f.session(f.lead), f.session(f.worker), subordinate, quick, side] {
            XCTAssertFalse(Coordinator.dynamicTools(for: s, localTasks: true).contains { string($0["name"]) == tool })
            XCTAssertFalse(Coordinator.instructions(for: s).contains(tool))
            XCTAssertThrowsError(try c.validateCoordinatorTool(s, name: tool, args: close))
            _ = try await call(close, thread: s.threadID, success: false)
            _ = try await call(["operation": "list"], thread: s.threadID, id: "cached", success: false)
        }
        XCTAssertThrowsError(try c.updateGoal(managerID: f.lead, args: ["goal_id": f.goal, "expected_revision": 0, "status": "done", "completion_evidence": "ready"]))
        XCTAssertEqual(c.view.goal(f.goal)?.status, "active")
    }

    func testListAndDescribeCompleteCatalog() async throws {
        let listing = try await call(["operation": "list"])
        let actions = try XCTUnwrap(listing["actions"] as? [Object])
        let names = Set(actions.map { string($0["name"]) })
        XCTAssertEqual(names.count, actions.count)
        XCTAssertEqual(names, ["switch_session_view", "change_session_model", "hibernate_session", "resume_session",
                               "archive_session", "unarchive_session", "restart_goal_lead", "set_session_pinned",
                               "get_app_settings", "set_provider_default_view", "set_default_model", "set_model_allowed",
                               "refresh_model_capabilities", "set_app_preference", "close_goal", "reopen_goal",
                               "snooze_goal", "unsnooze_goal", "set_goal_background"])
        for item in actions {
            XCTAssertEqual(Set(item.keys), ["name", "category", "summary"])
            let name = string(item["name"])
            let detail = try await call(["operation": "describe", "action": name])
            for key in ["summary", "preconditions", "safety"] { XCTAssertFalse(string(detail[key]).isEmpty, name) }
            XCTAssertNotNil(detail["defaults"] as? Object)
            let schema = object(detail["schema"])
            XCTAssertEqual(string(schema["type"]), "object")
            XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
            XCTAssertNotNil(schema["properties"] as? Object)
            XCTAssertNotNil(schema["required"] as? [String])
            if item["category"] as? String == "settings", name != "get_app_settings" {
                XCTAssertTrue(string(detail["safety"]).contains("explicit request"))
            }
        }
        let goals = try await call(["operation": "list", "category": "goal"])
        XCTAssertEqual((goals["actions"] as? [Object])?.count, 5)
        let query = try await call(["operation": "list", "category": "session", "query": "CHAT UI"])
        XCTAssertEqual((query["actions"] as? [Object])?.map { string($0["name"]) }, ["switch_session_view"])
        for invalid: Object in [["operation": "describe", "action": "missing"], ["operation": "run", "action": "missing", "args": Object()],
                                ["operation": "run", "action": "close_goal"], ["operation": "list", "query": 1], ["operation": "invalid"]] {
            _ = try await call(invalid, success: false)
        }
    }

    func testSwitchAllOpenGoalsPreservesEachConversationInBothDirections() async throws {
        var extra = Goal(managerID: f.manager, title: "Later"); extra.status = "snoozed"
        var closed = Goal(managerID: f.manager, title: "Closed"); closed.status = "done"
        c.state.goals?.append(contentsOf: [extra, closed])
        c.state.sessions[f.index(f.worker)].modelChoice = nil
        for provider in [AgentProvider.pi, .agy, .codex] {
            var s = Session(projectID: f.project, title: provider.title, workspace: f.project)
            s.id = provider.rawValue; s.threadID = provider.rawValue + "-thread"
            s.modelChoice = ModelChoice(provider: provider, model: "m", effort: "")
            s.goalID = provider == .codex ? closed.id : extra.id
            c.state.sessions.append(s)
        }
        var hangUps: [String] = []
        c.fakeTerminals.onHangUp = { [weak c] id in
            hangUps.append(id)
            // The fake CLI immediately reports ready on the original binding.
            c?.claudeReady.insert(id); c?.claudeHeartbeats[id] = Date()
        }
        let agents = [f.lead, f.worker, "pi"]
        for id in agents {
            c.state.sessions[f.index(id)].previousThreadIDs = ["prior"]
            c.state.sessions[f.index(id)].latestOutput = "saved answer"
        }
        let threads = agents.map { f.session($0).threadID }
        let batch = try await switchViews(["all_open_goals": true])
        XCTAssertEqual(Set(batch.map { string($0["session_id"]) }), Set(agents + ["agy"]))
        XCTAssertEqual(batch.filter { string($0["status"]) == "switched" }.count, 3)
        XCTAssertEqual(batch.first { string($0["session_id"]) == "agy" }?["status"] as? String, "already_in_mode")
        XCTAssertFalse(f.session("codex").usesNativeFeed)
        XCTAssertTrue(agents.allSatisfy { f.session($0).usesNativeFeed })
        XCTAssertEqual(Set(hangUps), Set(agents))
        let again = try await switchViews(["goal_id": f.goal, "providers": ["claude"]])
        XCTAssertEqual(again.map { string($0["status"]) }, ["already_in_mode"])
        let back = try await switchViews(["goal_ids": [f.goal, f.goal, extra.id]], to: "terminal")
        XCTAssertEqual(back.count, 4)
        XCTAssertEqual(back.filter { string($0["status"]) == "switched" }.count, 3)
        XCTAssertTrue(string(back.first { string($0["session_id"]) == "agy" }?["reason"]).contains("Antigravity"))
        XCTAssertEqual(agents.map { f.session($0).threadID }, threads)
        for id in agents {
            XCTAssertFalse(f.session(id).usesNativeFeed)
            XCTAssertEqual(f.session(id).latestOutput, "saved answer")
            XCTAssertEqual(f.session(id).previousThreadIDs, ["prior"])
        }
    }

    func testSwitchReportsInvalidTargetsAndRejectsUnsafeOptionsBeforeChanges() async throws {
        c.state.sessions[f.index(f.worker)].threadID = ""
        c.state.sessions[f.index(f.lead)].archived = true
        var history = Session(projectID: f.project, title: "History", workspace: f.project)
        history.threadID = "old"; history.retiredAt = Date()
        c.state.sessions.append(history)
        let batch = try await switchViews(["session_ids": [f.worker, f.lead, history.id, "missing"]])
        XCTAssertEqual(batch.map { string($0["status"]) }, ["skipped", "skipped", "skipped", "failed"])
        XCTAssertEqual(Set(batch.map { string($0["reason"]) }).count, 4)
        for selector: Object in [[:], ["goal_id": f.goal, "all_open_goals": true], ["all_open_goals": false],
                                 ["all_open_goals": 1], ["session_ids": []], ["session_id": f.worker, "on_running": "force"],
                                 ["session_id": f.worker, "providers": ["other"]], ["goal_id": f.goal, "typo": true]] {
            try await runAction("switch_session_view", selector.merging(["view": "chat_ui"]) { $1 }, success: false)
        }
        XCTAssertFalse(f.session(f.worker).usesNativeFeed)
    }

    func testBusyCodexDefaultsToSkipAndExplicitInterruptRequiresConfirmation() async throws {
        let peer = try WebSocketFixture(interruptThreadStatus: "idle")
        defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        c.state.sessions[f.index(f.worker)].modelChoice = nil
        c.client.onNotification?("turn/started", ["threadId": "worker-thread", "turn": ["id": "refused-turn", "status": "inProgress"]])
        let skipped = try await switchViews(["session_id": f.worker])
        XCTAssertEqual(string(skipped.first?["status"]), "skipped")
        XCTAssertTrue(string(skipped.first?["reason"]).contains("running"))
        XCTAssertEqual(f.session(f.worker).activeTurn, "refused-turn")
        let changed = try await switchViews(["session_id": f.worker, "on_running": "interrupt"])
        XCTAssertEqual(string(changed.first?["status"]), "switched")
        XCTAssertEqual(changed.first?["interrupted"] as? Bool, true)
        XCTAssertNil(f.session(f.worker).activeTurn)
        XCTAssertTrue(f.session(f.worker).usesNativeFeed)
    }

    func testRejectedInterruptLeavesRunningConversationAlone() async throws {
        let peer = try WebSocketFixture(interruptThreadStatus: "active")
        defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        c.state.sessions[f.index(f.worker)].modelChoice = nil
        c.client.onNotification?("turn/started", ["threadId": "worker-thread", "turn": ["id": "refused-turn", "status": "inProgress"]])
        let results = try await switchViews(["session_id": f.worker, "on_running": "interrupt"])
        XCTAssertEqual(string(results.first?["status"]), "failed")
        XCTAssertTrue(string(results.first?["reason"]).contains("rejected the interrupt"))
        XCTAssertFalse(f.session(f.worker).usesNativeFeed)
        XCTAssertEqual(f.session(f.worker).activeTurn, "refused-turn")
    }

    func testRefreshReportsEachHostWithoutReturningCommands() async throws {
        c.state.settings.claudeExecutable = f.root.appendingPathComponent("no-claude").path
        c.state.settings.piExecutable = f.root.appendingPathComponent("no-pi").path
        c.state.settings.agyExecutable = f.root.appendingPathComponent("no-agy").path
        let config = RemoteHostConfig(id: "offline", name: "Offline", command: "private-command")
        let offline = RemoteHost(config: config, cacheDirectory: nil, baseSettings: { Settings() }, connector: { _ in throw CancellationError() })
        c.remoteHosts = { [offline] }
        let refreshed = try await runAction("refresh_model_capabilities")
        let results = try XCTUnwrap(refreshed["results"] as? [Object])
        XCTAssertEqual(results.map { string($0["host_id"]) }, ["local", "offline"])
        XCTAssertEqual(results.map { string($0["status"]) }, ["refreshed", "skipped"])
        XCTAssertFalse(jsonText(refreshed).contains(config.command))
    }

    func testHibernateBlockerWakeModelChangeAndRestartLead() async throws {
        try await f.settle([f.lead])
        let target: Object = ["session_id": f.lead]
        let thread = f.session(f.lead).threadID
        c.state.settings.hibernateIdleAgents = false
        let reason = try XCTUnwrap(c.hibernateNowBlocker(f.lead))
        let refusal = try await runAction("hibernate_session", target, success: false)
        XCTAssertTrue(string(refusal["error"]).contains(reason))
        c.state.settings.hibernateIdleAgents = true
        try await runAction("hibernate_session", target)
        XCTAssertTrue(f.session(f.lead).isHibernated)
        try await runAction("resume_session", target)
        XCTAssertFalse(f.session(f.lead).isHibernated)
        c.state.settings.modelCatalog?[0].efforts.append("high")
        try await runAction("change_session_model", ["session_id": f.lead, "provider": "claude", "model": "m", "effort": "high"])
        XCTAssertEqual(f.session(f.lead).modelChoice?.effort, "high")
        let count = f.launches.count
        try await runAction("restart_goal_lead", ["goal_id": f.goal])
        XCTAssertGreaterThan(f.launches.count, count)
        XCTAssertEqual(f.session(f.lead).threadID, thread)
    }

    func testArchiveToggleIsSafeForStandaloneAndFinishedLeadAndPinUsesCanvas() async throws {
        var other = Session(projectID: f.project, title: "Standalone", workspace: f.project)
        other.threadID = "solo"; other.standalone = true
        c.state.sessions.append(other)
        try await runAction("archive_session", ["session_id": f.lead], success: false)
        let target: Object = ["session_id": other.id]
        try await runAction("archive_session", target)
        let again = try await runAction("archive_session", target)
        XCTAssertTrue(f.session(other.id).archived)
        XCTAssertEqual(again["changed"] as? Bool, false)
        try await runAction("unarchive_session", target)
        XCTAssertFalse(f.session(other.id).archived)
        XCTAssertEqual(f.session(other.id).threadID, "solo")
        try await runAction("set_session_pinned", ["goal_id": f.goal, "session_id": f.worker, "pinned": true])
        XCTAssertEqual(c.pinnedSessionID(for: f.goal), f.worker)
        try await runAction("set_session_pinned", ["goal_id": f.goal, "session_id": f.lead, "pinned": false])
        XCTAssertEqual(c.pinnedSessionID(for: f.goal), f.worker)
        try await runAction("set_session_pinned", ["goal_id": f.goal, "session_id": f.worker, "pinned": false])
        XCTAssertNil(c.state.goalPinnedSessionIDs?[f.goal])
        try await runAction("close_goal", ["goal_id": f.goal])
        try await runAction("unarchive_session", ["session_id": f.lead])
        XCTAssertFalse(f.session(f.lead).archived)
        try await runAction("archive_session", ["session_id": f.lead])
        XCTAssertTrue(f.session(f.lead).archived)
        XCTAssertEqual(c.view.goal(f.goal)?.status, "done")
    }

    func testSettingsReadUsesOnlySafeFieldsAndModelChangesFollowCatalog() async throws {
        c.state.settings.modelCatalog?[0].efforts.append("high")
        let choice: Object = ["provider": "claude", "model": "m", "effort": "high"]
        for provider in ["codex", "claude", "pi"] {
            try await runAction("set_provider_default_view", ["provider": provider, "view": "chat_ui"])
        }
        try await runAction("set_provider_default_view", ["provider": "agy", "view": "terminal"], success: false)
        try await runAction("set_default_model", choice)
        let settings = try await runAction("get_app_settings")
        XCTAssertEqual(Set(settings.keys), ["provider_default_views", "model_catalog", "enabled_models", "default_model",
                                             "hibernate_idle_agents", "focused_pane_style", "fresh_lead_default",
                                             "fresh_lead_threshold", "notify_agent_posts", "notify_only_requests"])
        XCTAssertFalse(jsonText(settings).contains(f.project))
        XCTAssertEqual(object(settings["default_model"])["effort"] as? String, "high")
        XCTAssertEqual(object(settings["provider_default_views"])["pi"] as? String, "chat_ui")
        XCTAssertFalse(f.session(f.worker).usesNativeFeed)
        var change = choice
        change["allowed"] = false
        try await runAction("set_model_allowed", change)
        XCTAssertNil(c.state.settings.defaultModel)
        XCTAssertEqual(c.availableModelChoices.map(\.effort), ["low"])
        try await runAction("set_default_model", choice, success: false)
        change["allowed"] = true
        try await runAction("set_model_allowed", change)
        try await runAction("set_default_model", choice)
        try await runAction("set_default_model", ["clear": true, "model": "m"], success: false)
        XCTAssertEqual(c.state.settings.defaultModel?.effort, "high")
        try await runAction("set_default_model", ["clear": true])
        XCTAssertNil(c.state.settings.defaultModel)
        try await runAction("set_model_allowed", ["provider": "claude", "model": "m", "allowed": false])
        XCTAssertTrue(c.availableModelChoices.isEmpty)
        try await runAction("set_model_allowed", ["provider": "claude", "model": "m", "allowed": true])
        XCTAssertEqual(c.availableModelChoices.count, 2)
    }

    func testPreferencesValidateTypesAndApplyOnlyToNewBackgroundGoals() async throws {
        let suite = "ymux-552-\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        store.set(true, forKey: "highlightFocusedPane")
        try await runAction("set_app_preference", ["focused_pane_style": "off"], success: false)
        c.focusedPanePreference = { FocusedPaneStyle.preference($0, in: store) }
        let initial = try await runAction("get_app_settings")
        XCTAssertEqual(initial["focused_pane_style"] as? String, "outline")
        for args: Object in [["focused_pane_style": "off"], ["hibernate_idle_agents": false], ["notify_agent_posts": false],
                             ["notify_only_requests": true], ["fresh_lead_threshold": 300000], ["fresh_lead_default": false]] {
            try await runAction("set_app_preference", args)
        }
        let changed = try await runAction("get_app_settings")
        XCTAssertEqual(changed["focused_pane_style"] as? String, "off")
        XCTAssertEqual(store.string(forKey: "focusedPaneStyle"), "off")
        XCTAssertFalse(store.bool(forKey: "highlightFocusedPane"))
        XCTAssertFalse(c.state.settings.hibernatesIdleAgents)
        XCTAssertFalse(c.state.settings.notifiesAgentPosts)
        XCTAssertTrue(c.state.settings.notifiesOnlyRequests)
        let existing = try XCTUnwrap(c.view.goal(f.goal))
        XCTAssertTrue(c.view.startsFreshLead(existing))
        XCTAssertEqual(c.view.freshLeadThreshold(existing), Goal.freshLeadDefaultThreshold)
        let new = try c.createGoal(title: "New background", detail: "", projectIDs: [f.project], workState: .human, humanAction: "Review", background: true)
        XCTAssertFalse(c.view.startsFreshLead(new))
        XCTAssertEqual(c.view.freshLeadThreshold(new), 300000)
        for invalid: Object in [[:], ["notify_only_requests": true, "notify_agent_posts": true],
                                ["fresh_lead_threshold": 100], ["hibernate_idle_agents": 1], ["agy_auto_approve": true],
                                ["focused_pane_style": "unknown"], ["executable": "unsafe"]] {
            try await runAction("set_app_preference", invalid, success: false)
        }
        XCTAssertFalse(c.state.settings.hibernatesIdleAgents)
        XCTAssertEqual(c.state.settings.newBackgroundGoalThreshold, 300000)
    }

    func testGoalStateTransitionsAndCompletionBlocker() async throws {
        let goal: Object = ["goal_id": f.goal]
        try await runAction("set_goal_background", ["goal_id": f.goal, "background": false])
        XCTAssertFalse(c.view.goal(f.goal)?.background == true)
        for stamp in ["tomorrow", "2000-01-01T00:00:00Z"] {
            try await runAction("snooze_goal", ["goal_id": f.goal, "until": stamp], success: false)
        }
        try await runAction("snooze_goal", ["goal_id": f.goal, "until": "2090-01-01T00:00:00.123Z"])
        XCTAssertEqual(c.view.goal(f.goal)?.status, "snoozed")
        XCTAssertNotNil(c.view.goal(f.goal)?.snoozedUntil)
        try await runAction("reopen_goal", goal, success: false)
        try await runAction("unsnooze_goal", goal)
        XCTAssertNil(c.view.goal(f.goal)?.snoozedUntil)
        var child = Goal(managerID: f.manager, title: "Unfinished child"); child.parentGoalID = f.goal
        c.state.goals?.append(child)
        let blocked = try await runAction("close_goal", goal, success: false)
        XCTAssertTrue(string(blocked["error"]).contains(child.title))
        try await runAction("close_goal", ["goal_id": child.id])
        try await runAction("close_goal", goal)
        XCTAssertEqual(c.view.goal(f.goal)?.status, "done")
        try await runAction("unsnooze_goal", goal, success: false)
        try await runAction("snooze_goal", ["goal_id": f.goal, "until": "2090-01-01T00:00:00Z"], success: false)
        try await runAction("reopen_goal", goal)
        XCTAssertEqual(c.view.goal(f.goal)?.status, "active")
        XCTAssertFalse(f.session(f.lead).archived)
    }

    func testClosingOnlyStopsRunningAgentsWhenExplicitlyRequested() async throws {
        let index = f.index(f.worker)
        c.state.sessions[index].activity = "Running"; c.state.sessions[index].activeTurn = "work"
        let closed = try await runAction("close_goal", ["goal_id": f.goal])
        XCTAssertEqual(closed["stopping_agents"] as? [String], [])
        XCTAssertTrue(c.agentsBeingStopped.isEmpty)
        XCTAssertEqual(f.session(f.worker).activeTurn, "work")
        try await runAction("reopen_goal", ["goal_id": f.goal])
        let stopping = try await runAction("close_goal", ["goal_id": f.goal, "stop_agents": true])
        XCTAssertEqual(stopping["stopping_agents"] as? [String], [f.worker])
        XCTAssertTrue(c.agentsBeingStopped.contains(f.worker))
    }
}
