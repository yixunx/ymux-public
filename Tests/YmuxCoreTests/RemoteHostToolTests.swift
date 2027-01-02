import XCTest
@testable import YmuxCore
import YmuxProtocol

/// #282: the goal manager lists the remote hosts this Mac shows, creates a goal on one
/// the way New goal does with that host chosen, and reads that host's goals. The host is
/// a real `HostService` over `MemoryPipe`s; the Mac's goal manager calls the tools.
@MainActor final class RemoteHostToolTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = [] }

    private final class Link {
        var up = true
        var pipes: [MemoryPipe] = []
        func connector(_ service: HostService) -> @Sendable (String) throws -> RemoteLink {
            { [self] _ in
                try MainActor.assumeIsolated {
                    guard up else { throw YmuxError.message("ssh: connect to host ws: Connection refused") }
                    let pipe = MemoryPipe(); pipes.append(pipe)
                    service.serve(pipe.host, caller: .human(via: "test"))
                    return RemoteLink(connection: pipe.client, stop: { pipe.client.close() }, diagnostics: { "" })
                }
            }
        }
        func cut() { for pipe in pipes { pipe.client.close(); pipe.host.close() }; pipes = [] }
    }
    private struct Setup { let mac: Coordinator; let manager: Session; let remote: Coordinator; let service: HostService; let host: RemoteHost; let link: Link; let projects: [String] }

    /// The Mac with its goal manager, and a remote host with `projectCount` projects and two models.
    private func fixture(projectCount: Int = 2) throws -> Setup {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-tools-" + UUID().uuidString)
        roots.append(root)
        let projectRoot = root.appendingPathComponent("remote-projects")
        for n in 0..<projectCount { try FileManager.default.createDirectory(at: projectRoot.appendingPathComponent(String(format: "P%02d", n)), withIntermediateDirectories: true) }
        let remote = try Coordinator(directory: root.appendingPathComponent("remote-data"))
        remote.state.settings.projectRoot = projectRoot.path; remote.discoverProjects()
        remote.state.settings.modelCatalog = ModelCapability.codex([["model": "c1", "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]], "defaultReasoningEffort": "low", "isDefault": true]])
            + ModelCapability.claude([["value": "claude-haiku-5-5", "supportedEffortLevels": ["low"]]])
        try remote.persist()
        let service = HostService(model: remote, hostName: "coder-ws", ymuxVersion: "9.9.9")

        let mac = try Coordinator(directory: root.appendingPathComponent("mac-data"))
        var manager = Session(projectID: "/meta", title: "Goal manager", workspace: "/meta", manager: true); manager.threadID = "front"; manager.activity = "Idle"
        mac.state.sessions = [manager]
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "coder", name: "Coder", command: "coder ssh ws -- ymuxd connect"), cacheDirectory: nil,
                              baseSettings: { Settings() }, connector: link.connector(service))
        mac.remoteHosts = { [host] }
        return Setup(mac: mac, manager: manager, remote: remote, service: service, host: host, link: link, projects: remote.projects.map(\.id).sorted())
    }
    private func eventually(_ what: String, seconds: Double = 15, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if await condition() { return }; try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("Timed out waiting: " + what)
    }
    private func call(_ s: Setup, _ tool: String, _ args: Object = [:], as session: Session? = nil) async -> (ok: Bool, text: String, result: Object) {
        let response = await s.mac.executeTool(id: tool, params: ["threadId": (session ?? s.manager).threadID, "callId": tool + UUID().uuidString, "tool": tool, "arguments": args])
        let text = string(((response["contentItems"] as? [Object]) ?? []).first?["text"])
        let result = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Object ?? [:]
        return (response["success"] as? Bool == true, text, result)
    }
    private func connect(_ s: Setup) async {
        s.host.start()
        await eventually("connected") { s.host.link == .connected && s.host.view.projects.count == s.projects.count && !s.host.view.availableModelChoices.isEmpty }
    }

    func testManagerAppActionForwardsUsageRequestsAndGroupsRemoteGoalsLocally() async throws {
        let s = try fixture()
        defer { s.host.stop() }
        s.mac.state.settings.remoteHosts = [s.host.config]
        s.remote.usageProbeOverride = { p in
            if p == .claude { throw YmuxError.message("private diagnostic") }
            return [.init(label: "5h", remainingPercent: 33)]
        }
        s.remote.state.settings.claudeExecutable = "/nonexistent/claude"
        s.remote.state.settings.piExecutable = "/nonexistent/pi"
        s.remote.state.settings.agyExecutable = "/nonexistent/agy"
        let goal = Goal(managerID: "owner", title: "Remote")
        s.remote.state.goals = [goal]
        func run(_ action: String, _ args: Object, success: Bool = true, line: UInt = #line) async -> Object {
            let response = await call(s, "ymux_app_action", ["operation": "run", "action": action, "args": args])
            XCTAssertEqual(response.ok, success, response.text, line: line)
            XCTAssertFalse(response.text.contains(s.host.config.command), line: line)
            return response.result
        }
        let enable: Object = ["host_id": "coder", "show_usage_limits": true]
        _ = await run("set_app_preference", enable, success: false)
        _ = await run("refresh_usage_limits", ["host_id": "coder"], success: false)
        XCTAssertEqual(s.host.status.value.queue.count, 0)
        await connect(s)
        let before = await run("get_app_settings", [:])
        XCTAssertEqual((before["remote_hosts"] as? [Object])?.first?["show_usage_limits"] as? Bool, false)
        _ = await run("refresh_usage_limits", ["host_id": "coder"], success: false)
        _ = await run("set_app_preference", enable)
        await eventually("remote automatic usage sample") { s.host.status.value.usageLimits?.minimum == 33 }
        XCTAssertNil(s.mac.usageLimits)
        let after = await run("get_app_settings", [:])
        let row = try XCTUnwrap((after["remote_hosts"] as? [Object])?.first)
        XCTAssertEqual(row["host_id"] as? String, "coder")
        XCTAssertEqual(row["show_usage_limits"] as? Bool, true)
        XCTAssertNotNil(object(row["usage_limits"])["claude"])
        XCTAssertFalse(jsonText(row).contains("private diagnostic"))
        s.remote.usageProbeOverride = { _ in [.init(label: "5h", remainingPercent: 10)] }
        _ = await run("refresh_usage_limits", ["host_id": "coder"])
        await eventually("remote manual refresh") { s.host.status.value.usageLimits?.minimum == 10 }
        _ = await run("set_app_preference", ["host_id": "coder", "show_usage_limits": false])
        await eventually("remote clears usage") { s.host.status.value.usageLimits == nil }
        XCTAssertNil(s.remote.usageLimits)
        let group = try s.mac.createGoalGroup(named: "Work")
        _ = await run("set_goal_group", ["host_id": "coder", "goal_id": goal.id, "group_id": group.id])
        XCTAssertEqual(s.mac.goalGroups.first?.goals, [SidebarOrder.key(host: "coder", goal: goal.id)])
        XCTAssertTrue(s.remote.goalGroups.isEmpty)
        let refresh = await run("refresh_model_capabilities", ["host_id": "coder"])
        XCTAssertEqual((refresh["results"] as? [Object])?.map { string($0["host_id"]) }, ["coder"])
        XCTAssertTrue(s.host.status.value.queue.isEmpty)
    }

    func testManagerAppActionRejectsOldHostUsageCommands() async throws {
        let s = try fixture()
        s.service.withheldFeatures = [HostAPI.Feature.usageLimits.rawValue]
        await connect(s)
        defer { s.host.stop() }
        let setting = await call(s, "ymux_app_action", ["operation": "run", "action": "get_app_settings", "args": Object()])
        let remote = try XCTUnwrap((setting.result["remote_hosts"] as? [Object])?.first)
        XCTAssertEqual(remote["supports_usage_limits"] as? Bool, false)
        XCTAssertNil(remote["show_usage_limits"])
        let result = await call(s, "ymux_app_action", ["operation": "run", "action": "set_app_preference",
                                                      "args": ["host_id": "coder", "show_usage_limits": true] as Object])
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.text.contains("Update the remote host"))
        XCTAssertNil(s.remote.usageLimits)
    }

    func testTheManagerListsHostsAndCreatesAGoalOnOne() async throws {
        let s = try fixture(); await connect(s); defer { s.host.stop() }
        let listed = await call(s, "ymux_list_hosts")
        XCTAssertTrue(listed.ok, listed.text)
        let host = try XCTUnwrap((listed.result["hosts"] as? [Object])?.first)
        XCTAssertEqual(host["host_id"] as? String, "coder"); XCTAssertEqual(host["name"] as? String, "Coder")
        XCTAssertEqual(host["link"] as? String, "connected"); XCTAssertEqual(host["ymux_version"] as? String, "9.9.9")
        XCTAssertEqual((host["projects"] as? [Object])?.map { string($0["id"]) }.sorted(), s.projects)
        let models = try XCTUnwrap(host["models"] as? [Object])
        XCTAssertEqual(models.map { string($0["model"]) }, ["c1", "claude-haiku-5-5"])
        XCTAssertEqual(models.map { $0["efforts"] as? [String] }, [["low", "high"], ["low"]])
        XCTAssertEqual(host["default_model"] as? [String: String], ["provider": "codex", "model": "c1", "effort": "low"])

        let created = await call(s, "ymux_create_host_goal", ["host_id": "coder", "title": "Fix the flaky test", "description": "Make CI green.",
                                                              "project_ids": [s.projects[1], s.projects[0]], "provider": "claude", "model": "claude-haiku-5-5", "effort": "low"])
        XCTAssertTrue(created.ok, created.text)
        XCTAssertEqual(created.result["status"] as? String, "created", created.text)
        let goalID = string(created.result["goal_id"])
        let made = try XCTUnwrap(s.remote.state.goals?.first { $0.id == goalID }, "created on the remote host")
        XCTAssertEqual(created.result["goal_link"] as? String, "[Fix the flaky test](ymux://goal?id=\(goalID))")
        XCTAssertEqual(made.title, "Fix the flaky test"); XCTAssertEqual(made.detail, "Make CI green.")
        XCTAssertEqual(made.projectIDs, [s.projects[1], s.projects[0]], "primary project first")
        XCTAssertEqual(made.ownerModelChoice, ModelChoice(provider: .claude, model: "claude-haiku-5-5", effort: "low"))
        XCTAssertTrue(s.mac.state.goals?.isEmpty ?? true, "nothing was created on this Mac")

        // The manager can follow it: in the host's list, and read in full.
        let list = await call(s, "ymux_read_host_goals", ["host_id": "coder"])
        XCTAssertTrue(list.ok, list.text)
        XCTAssertTrue((list.result["goals"] as? [Object] ?? []).contains { string($0["goal_id"]) == goalID && string($0["status"]) == "active" && $0["goal_link"] as? String == made.discussionLink }, list.text)
        let read = await call(s, "ymux_read_host_goals", ["host_id": "coder", "goal_id": goalID])
        let goal = try XCTUnwrap(read.result["goal"] as? Object, read.text)
        XCTAssertEqual(goal["goal_link"] as? String, made.discussionLink)
        XCTAssertEqual(goal["title"] as? String, "Fix the flaky test"); XCTAssertEqual(goal["description"] as? String, "Make CI green.")
        XCTAssertNotNil(goal["recent_discussion"] as? [Object])
        let none = await call(s, "ymux_read_host_goals", ["host_id": "coder", "status": "done"])
        XCTAssertEqual((none.result["goals"] as? [Object])?.count, 0)
    }

    func testAGoalWithoutProjectOrModelUsesTheHostsDefaults() async throws {
        let s = try fixture(); await connect(s); defer { s.host.stop() }
        let created = await call(s, "ymux_create_host_goal", ["host_id": "coder", "title": "Set up a scratch repo", "description": "", "new_project": true])
        XCTAssertTrue(created.ok, created.text)
        let made = try XCTUnwrap(s.remote.state.goals?.first { $0.id == string(created.result["goal_id"]) })
        XCTAssertEqual(made.projectIDs ?? [], []); XCTAssertEqual(made.newProjectRequested, true)
        XCTAssertNil(made.ownerModelChoice, "the host's default")
    }

    func testMistakesAreRefusedBeforeAnythingIsSent() async throws {
        let s = try fixture(); await connect(s); defer { s.host.stop() }
        let cases: [(Object, String)] = [
            (["host_id": "nope", "title": "T", "description": ""], "Unknown host_id"),
            (["host_id": "coder", "title": "T", "description": "", "project_ids": ["/Users/me/local-only"]], "has no project"),
            (["host_id": "coder", "title": "T", "description": "", "provider": "codex", "model": "c1", "effort": "max"], "doesn't offer that"),
            (["host_id": "coder", "title": "T", "description": "", "project_ids": [s.projects[0]], "new_project": true], "new_project only"),
            (["host_id": "coder", "title": " ", "description": ""], "title"),
        ]
        for (args, message) in cases {
            let r = await call(s, "ymux_create_host_goal", args)
            XCTAssertFalse(r.ok, "\(args)"); XCTAssertTrue(r.text.contains(message), r.text)
        }
        XCTAssertTrue(s.host.queue.isEmpty); XCTAssertTrue(s.remote.state.goals?.isEmpty ?? true)
    }

    /// Offline, the goal waits in the queue as New goal's does (#282), and the host creates it on reconnect.
    func testAnOfflineHostQueuesTheGoalUntilItReconnects() async throws {
        let s = try fixture(); await connect(s); defer { s.host.stop() }
        s.link.up = false; s.link.cut()
        await eventually("offline") { if case .offline = s.host.link { return true }; return false }
        let listed = await call(s, "ymux_list_hosts")
        let before = try XCTUnwrap((listed.result["hosts"] as? [Object])?.first)
        XCTAssertEqual(before["link"] as? String, "offline")
        XCTAssertEqual((before["projects"] as? [Object])?.count, s.projects.count, "the last snapshot's projects")
        // Validation still uses the last snapshot.
        let wrong = await call(s, "ymux_create_host_goal", ["host_id": "coder", "title": "Later", "description": "", "project_ids": ["/nope"]])
        XCTAssertFalse(wrong.ok); XCTAssertTrue(s.host.queue.isEmpty)

        let r = await call(s, "ymux_create_host_goal", ["host_id": "coder", "title": "Later", "description": "When it's back", "project_ids": [s.projects[0]]])
        XCTAssertTrue(r.ok, r.text); XCTAssertEqual(r.result["status"] as? String, "queued", r.text)
        XCTAssertEqual(r.result["goal_link"] as? String, "[Later](ymux://goal?id=\(string(r.result["goal_id"])))")
        XCTAssertTrue(string(r.result["note"]).contains("Don't create it again"), r.text)
        let goalID = string(r.result["goal_id"])
        XCTAssertEqual(s.host.queue.count, 1, "waiting to send, like New goal's")
        let hosts = await call(s, "ymux_list_hosts")
        let queued = (hosts.result["hosts"] as? [Object])?.first?["queued_goals"] as? [Object]
        XCTAssertEqual(queued?.map { string($0["goal_id"]) }, [goalID])
        let read = await call(s, "ymux_read_host_goals", ["host_id": "coder"])
        XCTAssertEqual(read.result["link"] as? String, "offline (cached)")
        let summary = try XCTUnwrap((read.result["goals"] as? [Object])?.first { string($0["goal_id"]) == goalID }, read.text)
        XCTAssertNotNil(summary["queued"])
        XCTAssertTrue(s.remote.state.goals?.isEmpty ?? true)

        s.link.up = true; s.host.reconnectNow()
        await eventually("created on reconnect", seconds: 10) { s.remote.state.goals?.contains { $0.id == goalID && $0.title == "Later" } == true }
        await eventually("no longer queued") {
            let read = await self.call(s, "ymux_read_host_goals", ["host_id": "coder", "goal_id": goalID])
            return (read.result["goal"] as? Object).map { $0["queued"] == nil } == true
        }
    }

    func testAHostNeverReachedCreatesNothing() async throws {
        let s = try fixture()  // never started
        let r = await call(s, "ymux_create_host_goal", ["host_id": "coder", "title": "T", "description": ""])
        XCTAssertFalse(r.ok); XCTAssertTrue(r.text.contains("hasn't been reached yet"), r.text)
        XCTAssertTrue(s.host.queue.isEmpty)
    }

    /// New goal's "You go first" reaches the host (#282), from the tool and from the UI's draft.
    func testTheUserCanGoFirstOnAHostGoal() async throws {
        let s = try fixture(); await connect(s); defer { s.host.stop() }
        XCTAssertTrue(s.host.canStartGoalWithUserAction)
        let r = await call(s, "ymux_create_host_goal", ["host_id": "coder", "title": "Review first", "description": "", "project_ids": [s.projects[0]],
                                                        "work_state": "human", "human_action": "Pick the branch"])
        XCTAssertTrue(r.ok, r.text)
        let made = try XCTUnwrap(s.remote.state.goals?.first { $0.id == string(r.result["goal_id"]) })
        XCTAssertEqual(made.workState, "human"); XCTAssertEqual(made.humanActions, ["Pick the branch"])
        let missing = await call(s, "ymux_create_host_goal", ["host_id": "coder", "title": "T", "description": "", "work_state": "human"])
        XCTAssertFalse(missing.ok); XCTAssertTrue(missing.text.contains("human_action"), missing.text)

        var draft = NewGoalDraft(); draft.title = "From the sheet"; draft.project = s.projects[1]; draft.workState = "human"; draft.humanAction = "Sign the form"
        let goal = try s.host.createGoal(from: draft)
        XCTAssertEqual(s.host.view.state.goals?.first { $0.id == goal.id }?.humanActions, ["Sign the form"], "the placeholder shows it too")
        await eventually("created as human-first") { s.remote.state.goals?.first { $0.id == goal.id }.map { $0.workState == "human" && $0.humanActions == ["Sign the form"] } == true }
    }

    /// An older host would ignore the fields and start the lead, so the Mac refuses instead.
    func testAnOlderHostRefusesUserGoesFirst() async throws {
        let s = try fixture()
        s.service.withheldFeatures = [HostAPI.Feature.goalCreateWorkState.rawValue]
        await connect(s); defer { s.host.stop() }
        XCTAssertFalse(s.host.canStartGoalWithUserAction)
        let r = await call(s, "ymux_create_host_goal", ["host_id": "coder", "title": "T", "description": "", "work_state": "human", "human_action": "Do it"])
        XCTAssertFalse(r.ok); XCTAssertTrue(r.text.contains("Update ymux on Coder"), r.text)
        var draft = NewGoalDraft(); draft.title = "T"; draft.workState = "human"; draft.humanAction = "Do it"
        XCTAssertThrowsError(try s.host.createGoal(from: draft))
        XCTAssertTrue(s.host.queue.isEmpty); XCTAssertTrue(s.remote.state.goals?.isEmpty ?? true)
        let listed = await call(s, "ymux_list_hosts")
        XCTAssertEqual((listed.result["hosts"] as? [Object])?.first?["supports_user_goes_first"] as? Bool, false)
        // The lead-starts default still works there.
        let ok = await call(s, "ymux_create_host_goal", ["host_id": "coder", "title": "Lead starts", "description": ""])
        XCTAssertTrue(ok.ok, ok.text)
    }

    func testTheHostsRefusalReachesTheManager() async throws {
        // The host takes at most 20 projects per goal; this Mac doesn't check that itself.
        let s = try fixture(projectCount: 21); await connect(s); defer { s.host.stop() }
        let r = await call(s, "ymux_create_host_goal", ["host_id": "coder", "title": "Everything", "description": "", "project_ids": s.projects])
        XCTAssertFalse(r.ok); XCTAssertTrue(r.text.hasPrefix("Coder didn't create the goal:"), r.text)
        XCTAssertTrue(s.remote.state.goals?.isEmpty ?? true)
    }

    func testOnlyTheGoalManagerHasTheHostTools() async throws {
        let s = try fixture()
        XCTAssertTrue(Coordinator.tools.contains { string($0["name"]) == "ymux_create_host_goal" })
        XCTAssertFalse(Coordinator.leadTools.contains { Coordinator.remoteHostToolNames.contains(string($0["name"])) }, "a goal's lead doesn't list them")
        var goal = Goal(managerID: "", title: "Local"); goal.status = "active"
        var lead = Session(projectID: "/meta", title: "Lead", workspace: "/meta", manager: true); lead.threadID = "lead"; lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1
        goal.managerID = lead.id; goal.coordinatorGeneration = 1; goal.projectIDs = ["/meta"]
        s.mac.state.sessions.append(lead); s.mac.state.goals = [goal]
        let r = await call(s, "ymux_list_hosts", as: lead)
        XCTAssertFalse(r.ok, r.text)

        s.mac.remoteHosts = nil
        let none = await call(s, "ymux_list_hosts")
        XCTAssertTrue(none.ok, none.text); XCTAssertEqual((none.result["hosts"] as? [Object])?.count, 0)
        XCTAssertTrue(string(none.result["note"]).contains("Settings → Remote Hosts"))
    }

    /// A Codex conversation keeps the tools it started with, so an older goal manager is
    /// told how to get these instead of creating the goal on this Mac.
    func testAnOlderCodexGoalManagerIsToldHowToGetTheHostTools() {
        var manager = Session(projectID: "/meta", title: "Goal manager", workspace: "/meta", manager: true)
        manager.reviewToolRevision = Coordinator.scheduledGoalToolRevision
        XCTAssertTrue(Coordinator.instructions(for: manager).contains("aren't available to you"))
        manager.reviewToolRevision = Coordinator.reviewToolRevision
        XCTAssertFalse(Coordinator.instructions(for: manager).contains("aren't available to you"))
        XCTAssertTrue(Coordinator.instructions(for: manager).contains("ymux_create_host_goal"), "the manager instructions describe the tools")
    }
}
