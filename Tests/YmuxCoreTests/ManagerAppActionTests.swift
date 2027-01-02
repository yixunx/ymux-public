import XCTest
import YmuxProtocol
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
                               "snooze_goal", "unsnooze_goal", "set_goal_background", "refresh_usage_limits", "set_usage_toolbar_limit",
                               "set_appearance", "list_shortcuts", "set_shortcut", "list_goal_groups", "create_goal_group",
                               "rename_goal_group", "move_goal_group", "delete_goal_group", "set_goal_group",
                               "mark_session_read", "refresh_session", "reload_session_feed", "list_conversations",
                               "new_manager_conversation", "new_quick_chat", "rename_conversation", "list_past_sessions",
                               "reset_project_icon", "rename_goal", "request_goal_update", "mark_goal_read", "poll_watch",
                               "set_review", "reorder_reviews", "set_goal_projects", "set_artifact",
                               "set_goal_group_expanded", "list_project_settings", "set_manager_home"])
        for item in actions {
            XCTAssertEqual(Set(item.keys), ["name", "category", "summary"])
            let name = string(item["name"])
            let detail = try await call(["operation": "describe", "action": name])
            if name == "set_artifact" { XCTAssertTrue(string(detail["preconditions"]).contains("app ID")) }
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
        XCTAssertEqual((goals["actions"] as? [Object])?.count, 11)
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
                                             "fresh_lead_threshold", "notify_agent_posts", "notify_only_requests",
                                             "show_usage_limits", "remote_hosts"])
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

    func testUsageSwitchRefreshBackoffAndHeadlessGuards() async throws {
        c.state.sessions[f.index(f.manager)].modelChoice = nil
        c.state.sessions[f.index(f.manager)].reviewToolRevision = 18
        XCTAssertTrue(Coordinator.instructions(for: f.session(f.manager)).contains(tool))
        let visible = try await call(["operation": "list", "query": "usage limits"])
        let names = (visible["actions"] as? [Object])?.map { string($0["name"]) } ?? []
        XCTAssertTrue(names.contains("set_app_preference") && names.contains("refresh_usage_limits"))
        let before = try await runAction("get_app_settings")
        XCTAssertEqual(before["show_usage_limits"] as? Bool, false)
        XCTAssertEqual((before["remote_hosts"] as? [Object])?.count, 0)
        XCTAssertNil(before["usage_limits"])
        try await runAction("refresh_usage_limits", success: false)
        try await runAction("refresh_usage_limits", ["host_id": "missing"], success: false)
        for args: Object in [["show_usage_limits": 1], ["host_id": "missing"], ["show_usage_limits": true, "host_id": "missing"],
                             ["notify_agent_posts": true, "host_id": "missing"], ["show_usage_limits": true, "notify_only_requests": true]] {
            try await runAction("set_app_preference", args, success: false)
        }
        XCTAssertNil(c.usageLimits)
        c.usageProbeOverride = { provider in
            if provider == .claude { throw YmuxError.message("secret-cli-output") }
            return [.init(label: "5h", remainingPercent: 48)]
        }
        try await runAction("set_app_preference", ["show_usage_limits": true])
        await f.until("automatic probe") { self.c.usageLimits?.minimum == 48 && self.c.usageLimits?.refreshing == false }
        let initial = try await runAction("get_app_settings")
        XCTAssertEqual(initial["show_usage_limits"] as? Bool, true)
        XCTAssertNotNil(object(initial["usage_limits"])["codex"])
        XCTAssertFalse(jsonText(initial).contains("secret-cli-output"))
        let cooldown = c.usageCache.schedules[.claude]?.manual
        c.usageProbeOverride = { _ in [.init(label: "5h", remainingPercent: 15)] }
        try await runAction("set_app_preference", ["show_usage_limits": true])
        XCTAssertEqual(c.usageLimits?.minimum, 48)
        let refresh = try await runAction("refresh_usage_limits")
        XCTAssertEqual(refresh["status"] as? String, "refresh_requested")
        await f.until("manual probe") { self.c.usageLimits?.minimum == 15 && self.c.usageLimits?.refreshing == false }
        XCTAssertEqual(c.usageCache.schedules[.claude]?.manual, cooldown)
        XCTAssertTrue(c.usageLimits?.hasError == true)
        try await runAction("set_app_preference", ["show_usage_limits": false])
        XCTAssertNil(c.usageLimits)
        let off = try await runAction("get_app_settings")
        XCTAssertNil(off["usage_limits"])
        try await runAction("refresh_usage_limits", success: false)
    }

    func testUsageToolbarActionRequiresMacAndExactReportedWindow() async throws {
        let action = "set_usage_toolbar_limit"
        let listing = try await call(["operation": "list", "category": "settings", "query": "usage limits"])
        XCTAssertTrue((listing["actions"] as? [Object])?.contains { string($0["name"]) == action } == true)
        let local: Object = ["provider": "codex", "label": "5h"]
        try await runAction(action, local, success: false)
        try await runAction(action, ["lowest": true], success: false)
        let suite = "ymux-toolbar-\(UUID())", store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        c.macAppearance = MacAppearance(defaults: store, theme: { _, _ in }, icon: { _, _ in }, shortcut: { _, _, _ in })
        func readPin() async throws -> Any? {
            let settings = try await runAction("get_app_settings")
            return object(settings["appearance"])["usage_toolbar_limit"]
        }
        try await runAction(action, local, success: false)
        c.state.settings.showUsageLimits = true
        c.usageCache.finish(.codex, result: .success([.init(label: "5h", remainingPercent: 50)]), now: Date())
        c.usageCache.finish(.agy, result: .success([.init(group: "Gemini Models", label: "Weekly", remainingPercent: 99)]), now: Date())
        try await runAction(action, local)
        let initial = try await readPin()
        XCTAssertEqual(initial as? [String: String], ["provider": "codex", "label": "5h", "host_id": "local"])
        XCTAssertEqual(UsageToolbarSelection.read(store.string(forKey: MacAppearance.usageToolbar)), .init(provider: "codex", label: "5h"))
        let grouped = ["provider": "agy", "label": "Weekly", "group": "Gemini Models", "host_id": "local"]
        try await runAction(action, grouped)
        let pinned = try await readPin()
        XCTAssertEqual(pinned as? [String: String], grouped)
        for bad: Object in [[:], ["lowest": false], ["lowest": 1], ["lowest": true, "host_id": "local"],
                            ["lowest": true, "provider": "codex", "label": "5h"], ["provider": "codex"], ["label": "5h"],
                            ["provider": "pi", "label": "5h"], ["provider": "codex", "label": "Weekly"],
                            ["provider": "agy", "label": "Weekly"], ["provider": "agy", "label": "Weekly", "group": "Other"],
                            ["provider": "agy", "label": "Weekly", "group": ""], ["provider": "codex", "label": "5h", "extra": true],
                            ["provider": "codex", "label": "5h", "host_id": "missing"]] {
            try await runAction(action, bad, success: false)
        }
        let unchanged = try await readPin()
        XCTAssertEqual(unchanged as? [String: String], grouped)
        try await runAction(action, ["lowest": true])
        let reset = try await readPin()
        XCTAssertTrue(reset is NSNull)
        XCTAssertEqual(store.string(forKey: MacAppearance.usageToolbar), "")
    }

    func testUsageToolbarActionChecksConnectedRemoteCapabilityAndOptIn() async throws {
        let action = "set_usage_toolbar_limit"
        let args = ["provider": "claude", "group": "Fable", "label": "Weekly", "host_id": "build"]
        let suite = "ymux-toolbar-\(UUID())", store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        c.macAppearance = MacAppearance(defaults: store, theme: { _, _ in }, icon: { _, _ in }, shortcut: { _, _, _ in })
        let server = try Coordinator(directory: f.root.appendingPathComponent("remote"))
        let service = HostService(model: server, hostName: "Build", ymuxVersion: "test")
        func remote() -> RemoteHost {
            RemoteHost(config: .init(id: "build", name: "Build", command: "unused"), cacheDirectory: nil,
                       baseSettings: { Settings() }, connector: { _ in
                MainActor.assumeIsolated {
                    let pipe = MemoryPipe()
                    service.serve(pipe.host, caller: .human(via: "test"))
                    return RemoteLink(connection: pipe.client, stop: { pipe.client.close() })
                }
            })
        }
        service.withheldFeatures = [HostAPI.Feature.usageLimits.rawValue]
        let old = remote()
        c.remoteHosts = { [old] }
        old.start()
        await f.until("old host") { old.link == .connected }
        let unsupported = try await runAction(action, args, success: false)
        XCTAssertTrue(string(unsupported["error"]).contains("Update the remote host"))
        old.stop()
        service.withheldFeatures = []
        let host = remote()
        c.remoteHosts = { [host] }
        try await runAction(action, args, success: false)
        host.start()
        defer { host.stop() }
        await f.until("connected") { host.link == .connected }
        try await runAction(action, args, success: false)
        server.usageProbeOverride = { _ in [.init(group: "Fable", label: "Weekly", remainingPercent: 78)] }
        server.setUsageLimits(true)
        await f.until("remote sample") { host.status.value.usageLimits?.refreshing == false }
        try await runAction(action, ["provider": "claude", "label": "Weekly", "host_id": "build"], success: false)
        try await runAction(action, args)
        let settings = try await runAction("get_app_settings")
        XCTAssertEqual(object(settings["appearance"])["usage_toolbar_limit"] as? [String: String], args)
        XCTAssertNil(c.usageLimits)
    }

    func testAppearanceAndShortcutUseMacHooksAndValidateBeforeWriting() async throws {
        try await runAction("set_appearance", ["discussion_font_size": 15], success: false)
        try await runAction("list_shortcuts", success: false)
        try await runAction("set_shortcut", ["action": "rename", "clear": true], success: false)
        let suite = "ymux-appearance-\(UUID())", store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        c.macAppearance = MacAppearance(defaults: store, theme: { $1.state.settings.theme = $0 },
                                        icon: { $1.state.settings.appIcon = $0.rawValue }) { action, combo, model in
            model.state.settings.setShortcut(combo, for: action)
        }
        let group = try c.createGoalGroup(named: "Focus")
        try await runAction("set_goal_group_expanded", ["group_id": group.id, "expanded": false])
        let list = try await runAction("list_goal_groups")
        XCTAssertEqual((list["groups"] as? [Object])?.first?["expanded"] as? Bool, false)
        XCTAssertEqual(store.string(forKey: "nextCollapsedSections"), "group:" + group.id)
        try await runAction("set_goal_group_expanded", ["group_id": group.id, "expanded": true])
        XCTAssertEqual(store.string(forKey: "nextCollapsedSections"), "")
        let changes: Object = ["theme": WorkspaceTheme.githubLight.id, "app_icon": "monogram", "discussion_font_size": 16,
                               "terminal_font_size": 24, "discussion_max_width": 840, "sidebar_grouping": "project",
                               "show_done": true, "show_snoozed": true, "show_closed_runs": true, "show_background": true, "review_side_by_side": true]
        for (key, value) in changes { try await runAction("set_appearance", [key: value]) }
        for bad: Object in [["theme": "missing"], ["app_icon": "bad"], ["discussion_font_size": 29], ["terminal_font_size": 9],
                            ["discussion_max_width": 841], ["discussion_max_width": 1800], ["sidebar_grouping": "none"],
                            ["show_done": 1], ["nextShowDone": false], ["show_done": false, "show_background": false]] {
            try await runAction("set_appearance", bad, success: false)
        }
        let settings = try await runAction("get_app_settings")
        var appearance = object(settings["appearance"])
        XCTAssertNotNil(appearance.removeValue(forKey: "themes"))
        XCTAssertTrue(appearance.removeValue(forKey: "usage_toolbar_limit") is NSNull)
        XCTAssertEqual(changes as NSDictionary, appearance as NSDictionary)
        XCTAssertTrue(store.bool(forKey: "nextShowDone"))
        let shortcuts = try await runAction("list_shortcuts", ["query": "rename"])
        XCTAssertTrue((shortcuts["shortcuts"] as? [Object])?.contains { string($0["action"]) == "rename" } == true)
        for args: Object in [["action": "globalHotkey", "clear": true], ["action": "rename", "keys": "cmd+1"],
                             ["action": "rename", "keys": "a"], ["action": "rename", "clear": true, "reset": true]] {
            try await runAction("set_shortcut", args, success: false)
        }
        try await runAction("set_shortcut", ["action": "rename", "keys": "ctrl+opt+cmd+9"])
        XCTAssertEqual(c.state.settings.shortcuts.combo(.rename)?.text, "ctrl+opt+cmd+9")
        try await runAction("set_shortcut", ["action": "rename", "reset": true])
        XCTAssertEqual(c.state.settings.shortcuts.combo(.rename), ShortcutAction.rename.defaultCombo)
        try await runAction("set_shortcut", ["action": "focusSidebar", "clear": true])
        XCTAssertNil(c.state.settings.shortcuts.combo(.focusSidebar))
    }

    func testPhonePowerPreferenceAndProjectSettingsUseOnlyAvailableChoices() async throws {
        try await runAction("set_app_preference", ["phone_keep_awake": true], success: false)
        var enabled = false, awake = false
        c.phoneKeepAwake = { value in
            guard enabled else { return nil }
            if let value { awake = value }
            return awake
        }
        try await runAction("set_app_preference", ["phone_keep_awake": true], success: false)
        XCTAssertFalse(awake)
        enabled = true
        try await runAction("set_app_preference", ["phone_keep_awake": true])
        let settings = try await runAction("get_app_settings")
        XCTAssertEqual(settings["phone_keep_awake"] as? Bool, true)
        try await runAction("set_app_preference", ["phone_enabled": true], success: false)
        try await runAction("set_manager_home", ["project_id": "/arbitrary"], success: false)
        try await runAction("set_manager_home", ["project_id": f.project])
        let projects = try await runAction("list_project_settings")
        XCTAssertEqual(projects["manager_home"] as? String, f.project)
        XCTAssertEqual(projects["tidy_up_candidates"] as? [String], c.view.tidyUpCandidates().map(\.project.id))
        try await runAction("set_manager_home", ["clear": true])
        XCTAssertEqual(c.state.settings.metaProject, "")
    }

    func testGroupOperationsUseSidebarMembershipAndPreserveGoals() async throws {
        let a = try await runAction("create_goal_group", ["name": "Starred"])
        let b = try await runAction("create_goal_group", ["name": "Later"])
        let first = string(a["group_id"]), second = string(b["group_id"])
        try await runAction("create_goal_group", ["name": " starred "], success: false)
        try await runAction("rename_goal_group", ["group_id": first, "name": " Today "])
        try await runAction("move_goal_group", ["group_id": second, "relative_to": first, "after": false])
        try await runAction("set_goal_group", ["goal_id": f.goal, "group_id": first])
        let list = try await runAction("list_goal_groups")
        let groups = try XCTUnwrap(list["groups"] as? [Object])
        XCTAssertEqual(groups.map { string($0["name"]) }, ["Later", "Today"])
        XCTAssertEqual((groups.last?["members"] as? [Object])?.first?["goal_id"] as? String, f.goal)
        try await runAction("set_goal_group", ["goal_id": f.goal, "group_id": second, "clear": true], success: false)
        try await runAction("set_goal_group", ["goal_id": f.goal, "group_id": "unknown"], success: false)
        try await runAction("set_goal_group", ["goal_id": "unknown", "group_id": first], success: false)
        XCTAssertEqual(c.goalGroupID(ofKey: f.goal), first)
        try await runAction("set_goal_group", ["goal_id": f.goal, "clear": true])
        XCTAssertNil(c.goalGroupID(ofKey: f.goal))
        try await runAction("set_goal_group", ["goal_id": f.goal, "group_id": second])
        try await runAction("delete_goal_group", ["group_id": second])
        XCTAssertNil(c.goalGroupID(ofKey: f.goal))
        XCTAssertEqual(c.view.goal(f.goal)?.status, "active")
    }

    func testConversationsAndPastSessionMetadata() async throws {
        c.state.sessions[f.index(f.manager)].activeTurn = "executing"
        let added = try await runAction("new_manager_conversation")
        let managerID = string(added["session_id"])
        XCTAssertNotEqual(managerID, f.manager)
        try await runAction("rename_conversation", ["session_id": managerID, "name": "Plans"])
        XCTAssertEqual(c.view.managerDescription(managerID), "Plans")
        try await runAction("new_quick_chat", ["project_id": "unknown"], success: false)
        let quick = try await runAction("new_quick_chat", ["project_id": f.project])
        let chatID = string(quick["session_id"])
        XCTAssertNotNil(c.view.quickChat(chatID))
        try await runAction("rename_conversation", ["session_id": chatID, "name": "Ideas"])
        try await runAction("rename_conversation", ["session_id": f.worker, "name": "No"], success: false)
        let list = try await runAction("list_conversations")
        let chats = try XCTUnwrap(list["conversations"] as? [Object])
        XCTAssertEqual(chats.first { string($0["session_id"]) == chatID }?["name"] as? String, "Ideas")
        XCTAssertEqual(chats.count, 3)
        let past = PastSession(id: "past", kind: .quickChat, sessionID: "past-agent", threadID: "hidden-thread",
                               provider: .claude, model: nil, title: "Earlier ideas", projectID: f.project, projectName: "Alpha",
                               startedAt: Date(), lastUsedAt: Date(), messages: 1)
        try c.pastSessions.save(past, of: nil, entries: [GoalLedgerEntry(author: "You", authorID: "human", kind: "message", body: "private transcript")])
        let saved = try await runAction("list_past_sessions", ["kind": "quick-chat", "query": "IDEAS"])
        XCTAssertEqual((saved["sessions"] as? [Object])?.first?["id"] as? String, "past")
        XCTAssertFalse(jsonText(saved).contains("hidden-thread"))
        XCTAssertFalse(jsonText(saved).contains("private transcript"))
        try await runAction("list_past_sessions", ["kind": "quick-chat", "after_id": "missing"], success: false)
    }

    func testReviewSidebarDelegatedGoalAndProjectIconActions() async throws {
        var guide = ReviewGuide(goalID: f.goal, worktree: f.project)
        guide.unseenAt = Date()
        let other = ReviewGuide(goalID: f.goal, worktree: f.project + "/two")
        c.state.goals?[0].reviewGuides = [guide, other]
        c.state.goals?[0].unseenUpdateAt = Date()
        try await runAction("mark_goal_read", ["goal_id": f.goal])
        XCTAssertNil(c.view.goal(f.goal)?.unseenUpdateAt)
        XCTAssertNotNil(c.reviewGuide(guide.id)?.unseenAt)
        try await runAction("set_review", ["guide_id": guide.id, "mark_read": true])
        XCTAssertNil(c.reviewGuide(guide.id)?.unseenAt)
        try await runAction("set_review", ["guide_id": guide.id, "name": "First"])
        XCTAssertEqual(c.reviewGuide(guide.id)?.userTitle, "First")
        try await runAction("set_review", ["guide_id": guide.id, "reset_name": true])
        XCTAssertNil(c.reviewGuide(guide.id)?.userTitle)
        try await runAction("set_review", ["guide_id": guide.id, "hidden": true])
        XCTAssertNotNil(c.reviewGuide(guide.id)?.hiddenAt)
        try await runAction("set_review", ["guide_id": guide.id, "done": true])
        XCTAssertNotNil(c.reviewGuide(guide.id)?.removedAt)
        try await runAction("set_review", ["guide_id": guide.id, "done": false, "hidden": false], success: false)
        let expected = try XCTUnwrap(c.view.goal(f.goal)?.orderedReviewGuides.map(\.id))
        let order: Object = ["goal_id": f.goal, "guide_ids": Array(expected.reversed()), "expected_order": expected]
        try await runAction("reorder_reviews", order)
        XCTAssertEqual(c.view.goal(f.goal)?.orderedReviewGuides.map(\.id), Array(expected.reversed()))
        try await runAction("reorder_reviews", order, success: false)
        let rename: Object = ["goal_id": f.goal, "expected_revision": try XCTUnwrap(c.view.goal(f.goal)?.revision), "title": "Updated"]
        try await runAction("rename_goal", rename)
        XCTAssertEqual(c.view.goal(f.goal)?.title, "Updated")
        try await runAction("rename_goal", rename, success: false)
        try c.setProjectIcon(f.project, iconID: "music")
        try await runAction("reset_project_icon", ["project_id": f.project])
        XCTAssertFalse(c.projectIconIsChosen(f.project))
    }

    func testAppArtifactActionsKeepSnapshotAndRejectRetargeting() async throws {
        let path = "/var/example/training.html"
        let snapshot = "assets/\(f.goal)/\(UUID().uuidString)/app.html"
        var app = GoalArtifact(title: "Training", url: "ymux-app:" + UUID().uuidString)
        app.appSource = path; app.appSnapshot = snapshot
        c.state.goals?[0].artifacts = [app]
        func target(_ name: String, _ changes: Object) -> Object {
            let current: Object = ["goal_id": f.goal, "artifact": name, "expected_revision": c.view.goal(f.goal)?.revision ?? -1]
            return current.merging(changes) { $1 }
        }
        try await runAction("set_artifact", target(path, ["pinned": true]))
        try await runAction("set_artifact", target(snapshot, ["finished": true]))
        try await runAction("set_artifact", target(app.id, ["title": "Practice", "link": path, "description": "Daily"]))
        let edited = try XCTUnwrap(c.view.goal(f.goal)?.artifacts?.first)
        XCTAssertTrue(edited.isPinned && edited.isFinished)
        XCTAssertEqual(edited.title, "Practice"); XCTAssertEqual(edited.detail, "Daily")
        XCTAssertEqual(edited.appSnapshot, snapshot); XCTAssertEqual(edited.id, app.id)
        try await runAction("set_artifact", target(path, ["title": "Oops", "link": "https://example.com", "description": "Bad"]), success: false)
        try await runAction("set_artifact", target("wrong", ["finished": false]), success: false)
        XCTAssertEqual(c.view.goal(f.goal)?.artifacts?.first, edited)
        try await runAction("set_artifact", target(path, ["pinned": false]))
        try await runAction("set_artifact", target(path, ["finished": false]))
        let current = try XCTUnwrap(c.view.goal(f.goal)?.artifacts?.first)
        XCTAssertFalse(current.isPinned || current.isFinished)
    }

    func testDelegatedGoalProjectAndArtifactActionsAreRevisionChecked() async throws {
        let url = "https://example.com/guide"
        c.state.goals?[0].artifacts = [GoalArtifact(title: "Guide", url: url)]
        func target(_ changes: Object) -> Object {
            let current: Object = ["goal_id": f.goal, "expected_revision": c.view.goal(f.goal)?.revision ?? -1]
            return current.merging(changes) { $1 }
        }
        let pin = target(["artifact": url, "pinned": true])
        try await runAction("set_artifact", pin)
        XCTAssertTrue(c.view.goal(f.goal)?.artifacts?.first?.isPinned == true)
        try await runAction("set_artifact", pin, success: false)
        try await runAction("set_artifact", target(["artifact": url, "finished": true]))
        try await runAction("set_artifact", target(["artifact": url, "title": "Read", "link": url, "description": "More"]))
        let item = try XCTUnwrap(c.view.goal(f.goal)?.artifacts?.first)
        XCTAssertEqual(item.title, "Read")
        XCTAssertTrue(item.isFinished && item.isPinned)
        try await runAction("set_goal_projects", target(["project_ids": ["missing"]]), success: false)
        let second = f.root.appendingPathComponent("projects/second")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        c.discoverProjects()
        let change = target(["project_ids": [f.project, second.path]])
        try await runAction("set_goal_projects", change)
        XCTAssertEqual(c.view.goal(f.goal)?.projectIDs, [f.project, second.path])
        try await runAction("set_goal_projects", change, success: false)
    }

    func testAgentStatusAndBuiltinWatchActionsUseHostMethods() async throws {
        try await f.start([f.worker])
        c.state.sessions[f.index(f.worker)].unread = true
        try await runAction("mark_session_read", ["session_id": f.worker])
        XCTAssertFalse(f.session(f.worker).unread)
        try await runAction("reload_session_feed", ["session_id": f.worker], success: false)
        c.state.sessions[f.index(f.worker)].headless = true
        try await runAction("reload_session_feed", ["session_id": f.worker])
        XCTAssertNotNil(c.sessionFeeds[f.worker])
        let status = try await runAction("refresh_session", ["session_id": f.worker])
        XCTAssertEqual(Set(status.keys), ["session_id", "status"])
        let watch = try PullRequestWatch.parse(["url": "https://github.com/o/r/pull/7"], now: Date())
        let check = try XCTUnwrap(c.view.goal(f.goal)?.checks.first)
        let target: Object = ["goal_id": f.goal, "check_id": check.id]
        try await runAction("poll_watch", target, success: false)
        c.state.goals?[0].checks[0].prWatch = watch
        c.ghExecutable = "/nonexistent/gh"
        c.pullRequestPollsRunning.insert(watch.key)
        try await runAction("poll_watch", target)
        XCTAssertTrue(c.pullRequestPollsForced[watch.key]?.contains(check.id) == true)
        try await runAction("request_goal_update", ["goal_id": f.goal])
        XCTAssertTrue(c.view.goal(f.goal)?.reviewReason.contains("User requested") == true)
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
