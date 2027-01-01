import XCTest
@testable import YmuxCore
@testable import YmuxProtocol
#if canImport(Combine)
import Combine
#endif

/// Protocol 2 and `RemoteHost` (remote plan, step 6b): the workspace a Mac shows for a
/// remote `ymuxd`, its events, the offline cache and queue, and what stays the client's.
/// Over `MemoryPipe`, on macOS and Linux.
@MainActor final class RemoteHostTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    /// Pipes stay alive for the whole test: a connection's ends hold their pipe weakly (#299).
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    private struct Setup { let c: Coordinator; let service: HostService; let lead: Session; let goal: Goal; let root: URL }
    private func fixture() throws -> Setup {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-remote-" + UUID().uuidString)
        roots.append(root)
        let project = root.appendingPathComponent("projects/Alpha")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        var lead = Session(projectID: project.path, title: "Lead", workspace: project.path, manager: true); lead.threadID = "lead"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Launch", "project_ids": [project.path], "human_actions": ["Book Friday"]])
        try c.persist()
        return Setup(c: c, service: HostService(model: c, hostName: "remote-test", ymuxVersion: "9.9.9"), lead: lead, goal: goal, root: root)
    }
    private func eventually(_ what: String, seconds: Double = 15, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if await condition() { return }; try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("Timed out waiting: " + what)
    }
    private func post(_ s: Setup, _ text: String) throws {
        let goal = s.c.state.goals!.first { $0.id == s.goal.id }!
        _ = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision, "ledger_message": text])
    }

    /// A connector over `MemoryPipe`s to the fixture's service; `up` false makes it fail
    /// (the host is unreachable), and `cut` ends the current connection.
    @MainActor private final class Link {
        var up = true
        /// The command starts but the host never answers (a hung ssh), until `cut`.
        var hang = false
        var pipes: [MemoryPipe] = []
        var connects = 0
        func connector(_ service: HostService) -> @Sendable (String) throws -> RemoteLink {
            { [self] _ in
                try MainActor.assumeIsolated {
                    guard up else { throw YmuxError.message("ssh: connect to host ws: Connection refused") }
                    connects += 1
                    let pipe = MemoryPipe(); pipes.append(pipe)
                    if hang { return RemoteLink(connection: pipe.client, stop: { pipe.client.close() }, diagnostics: { "" }) }
                    service.serve(pipe.host, caller: .human(via: "test"))
                    return RemoteLink(connection: pipe.client, stop: { pipe.client.close() }, diagnostics: { "" })
                }
            }
        }
        func cut() { for pipe in pipes { pipe.client.close(); pipe.host.close() }; pipes = [] }
    }
    private func remote(_ s: Setup, _ link: Link, cache: URL? = nil, settings: @escaping () -> Settings = { Settings() }) -> RemoteHost {
        RemoteHost(config: RemoteHostConfig(id: "test-host", name: "Coder", command: "coder ssh ws -- ymuxd connect"), cacheDirectory: cache,
                   baseSettings: settings, connector: link.connector(s.service))
    }

    /// #545: the first message has no discussion to load. The session is already
    /// an addressable conversation, even after a cold start on a Pi-only host.
    func testQuickChatRemotePiBeforeFirstMessage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        roots.append(root)
        let project = root.appendingPathComponent("projects/demo_misc")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        var chat = Session(projectID: project.path, title: "Quick chat", workspace: project.path)
        chat.quickChat = true; chat.standalone = true; chat.headless = true
        chat.threadID = UUID().uuidString.lowercased(); chat.activity = "Idle"
        chat.modelChoice = ModelChoice(provider: .pi, model: "google/gemini-fixture", effort: "high")
        var state = Snapshot()
        state.sessions = [chat]
        state.settings.projectRoot = project.deletingLastPathComponent().path
        state.settings.quickChatProjectID = project.path
        state.settings.piExecutable = "/bin/echo"
        try Store(url: root.appendingPathComponent("ymux.sqlite")).save(state)
        let c = try Coordinator(directory: root)
        c.discoverProjects()
        c.claudePlugins[chat.id] = root.appendingPathComponent("binding")
        _ = try await c.terminalCLIRequest(chat.id, operation: "ready", body: ["binding": "binding", "threadId": chat.threadID])
        XCTAssertEqual(c.quickChat?.activity, "Idle")
        XCTAssertNil(c.state.quickChatDiscussion)
        XCTAssertNil(c.state.additionalQuickChatDiscussions)
        XCTAssertEqual(c.quickChat?.revision, 0)
        XCTAssertTrue(c.canStartWork(provider: .pi))
        let service = HostService(model: c, hostName: "Devbox", ymuxVersion: "test")
        let phone = HostClient(), pipe = MemoryPipe()
        pipes.append(pipe)
        service.serve(pipe.host, caller: .human(via: "phone"))
        try await phone.connect(pipe.client)
        let list = await phone.quickChats
        XCTAssertEqual(list.map(\.sessionID), [chat.id])
        XCTAssertEqual(list.first?.total, 0)

        let link = Link(), config = RemoteHostConfig(id: "test", name: "Remote Devbox", command: "fixture")
        let host = RemoteHost(config: config, cacheDirectory: root, baseSettings: { Settings() }, connector: link.connector(service))
        host.start()
        defer { host.stop() }
        await eventually("Pi chat connected") { host.link == .connected && host.view.host.piInstalled }
        let snapshot = await host.client.snapshot()
        XCTAssertEqual(snapshot.workspace?.sessions.first?.panel, true)
        XCTAssertEqual(snapshot.quickChats, list)
        let target = try XCTUnwrap(host.view.quickChat(chat.id))
        XCTAssertEqual(target.threadID, chat.threadID)
        XCTAssertEqual(host.view.quickChatProject?.id, chat.projectID)
        XCTAssertTrue(host.view.canStartWork(provider: target.provider))
        XCTAssertTrue(host.view.canStartQuickChat)
        // An already running v0.394 host has no summary or entries in its
        // workspace. Its existing session ID is still the exact send route.
        let summary = service.workspaceFeed.quickChatState
        service.workspaceFeed.quickChatState = { _ in nil }
        try await host.client.refresh()
        let legacy = await host.client.snapshot()
        XCTAssertTrue(legacy.quickChats?.isEmpty == true)
        XCTAssertNil(legacy.workspace?.sessions.first?.quickChatEntries)
        XCTAssertTrue(host.view.canStartQuickChat)
        // Stand in for the Pi extension at its prompt/ack boundary.
        let id = target.id
        let send = Task { try await host.messageQuickChat("First", conversationID: id) }
        await eventually("Pi prompt", seconds: 3) { c.claudeCommands[id]?.first != nil }
        if c.claudeCommands[id]?.first == nil { _ = try await send.value }
        let command = try XCTUnwrap(c.claudeCommands[id]?.first)
        XCTAssertEqual(string(command["operation"]), "prompt")
        XCTAssertEqual(string(command["text"]), "First")
        XCTAssertEqual(string(command["threadId"]), chat.threadID)
        _ = try await c.terminalCLIRequest(id, operation: "ack", body: [
            "binding": "binding", "id": string(command["id"]), "result": ["turn": ["id": "run"]]
        ])
        let outcome = try await send.value
        XCTAssertEqual(outcome, "sent")
        await eventually("first entry") { host.view.quickChatDiscussion.first?.body == "First" }
        XCTAssertEqual(c.view.quickChats.map(\.id), [id])
        XCTAssertEqual(c.state.quickChatDiscussion?.sessionID, id)
        service.workspaceFeed.quickChatState = summary
        service.workspaceFeed.batch()
        await eventually("live summary") { await host.client.quickChats.first?.total == 1 }
        await host.save()
        let cached = RemoteHost(config: config, cacheDirectory: root, baseSettings: { Settings() }, connector: link.connector(service))
        let saved = await cached.client.snapshot()
        XCTAssertEqual(saved.quickChats?.first?.total, 1)
        XCTAssertEqual(cached.view.quickChat?.id, id)
        XCTAssertFalse(cached.view.canStartQuickChat)
        await phone.disconnect()
    }

    func testProjectArchiveEditsPropagateThroughWorkspaceChanges() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link)
        host.start()
        defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.view.activeProjects.count == 1 }
        let project = try XCTUnwrap(s.c.projects.first)
        let file = URL(fileURLWithPath: project.path).appendingPathComponent("PROJECT.md")
        try "---\nstatus: done\n---\n".write(to: file, atomically: true, encoding: .utf8)
        await s.c.discoverProjectsAsync()
        await eventually("archived project reaches remote picker") { host.view.archivedCatalogProjects.map(\.id) == [project.id] }
        XCTAssertTrue(host.view.activeProjects.isEmpty)
        try s.c.setProjectArchived(project.id, archived: false)
        await eventually("unarchive reaches remote picker") { host.view.activeProjects.map(\.id) == [project.id] }
    }

    func testQuickChatRoundTripOnRemoteAndPhone() async throws {
        let s = try fixture(), link = Link()
        let c = s.c, host = remote(s, link, cache: s.root)
        c.state.settings.modelCatalog = [ModelCapability(provider: .codex, model: "small", name: "Small", efforts: ["low"], defaultEffort: "low", isDefault: true)]
        try await c.connectFixtureCodex(delay: 0.2) { "Reply " + $0 }
        let pipe = MemoryPipe(), phone = HostClient()
        pipes.append(pipe)
        s.service.serve(pipe.host, caller: .human(via: "phone"))
        try await phone.connect(pipe.client)
        host.start()
        defer { host.stop(); c.client.disconnect() }
        await eventually("connected") { host.link == .connected }
        let project = try XCTUnwrap(c.projects.first)
        let first = try await host.newQuickChatConversation(projectID: project.id)
        try await host.messageQuickChat("First", conversationID: first)
        await eventually("first answer") { host.view.quickChatDiscussion.last?.body == "Reply First" }
        let second = try await phone.mutateQuickChat()
        XCTAssertNotEqual(second, first)
        try await phone.loadManager(conversationID: second, quick: true)
        let message = HostAPI.ManagerMessage(text: "Second", requestID: UUID().uuidString, conversationID: second)
        let sent = try await phone.sendQuickChat(message)
        let duplicate = try await phone.sendQuickChat(message)
        XCTAssertFalse(sent.duplicate); XCTAssertTrue(duplicate.duplicate)
        await eventually("remote answer") { host.view.discussionForQuickChat(second)?.entries.last?.body == "Reply Second" }
        await eventually("phone answer") { await phone.snapshot().quickChatThread?.entries.first?.markdown == "Reply Second" }
        XCTAssertEqual(host.view.quickChatDiscussion.map(\.body), ["First", "Reply First"])
        XCTAssertTrue(c.managerDiscussion.isEmpty)
        try await host.renameQuickChatConversation(second, name: "Second chat")
        await eventually("renamed") { host.view.quickChatDescription(second) == "Second chat" }
        let clear = HostAPI.ManagerClear(requestID: UUID().uuidString, conversationID: second)
        let once = try await phone.clearQuickChat(clear)
        let twice = try await phone.clearQuickChat(clear)
        XCTAssertFalse(once.duplicate); XCTAssertTrue(twice.duplicate)
        let past = try await host.pastSessions(.quickChat)
        let saved = try XCTUnwrap(past.first)
        XCTAssertEqual(saved.title, "Second chat")
        let entries = try await host.pastSessionEntries(saved.id)
        XCTAssertEqual(entries.map(\.body), ["Second", "Reply Second"])
        try await host.closeQuickChatConversation(second)
        await eventually("closed") { host.view.quickChats.count == 1 }
        let remaining = await host.client.quickChats
        XCTAssertEqual(remaining.map(\.sessionID), [first])
        do {
            _ = try await phone.sendQuickChat(.init(text: "lost", requestID: UUID().uuidString, conversationID: second))
            XCTFail("closed target accepted")
        } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "not_found") }
        try await host.restorePastSession(saved.id)
        XCTAssertEqual(host.view.quickChats.count, 2)
        XCTAssertEqual(host.view.quickChatDiscussion.map(\.body), ["First", "Reply First"])
        await phone.disconnect()
    }

    /// #380: Inbox mode goes on by itself when the user marks a remote goal done, and not when
    /// its lead closes one, told apart by what the host recorded.
    func testInboxModeTellsWhoClosedARemoteGoal() async throws {
        for watched in [false, true] {
            let s = try fixture(), link = Link()
            let host = remote(s, link)
            host.start(); defer { host.stop() }
            let sub = try s.c.updateGoal(managerID: s.lead.id, args: ["title": "Sub", "parent_goal_id": s.goal.id, "human_actions": ["Look"]])
            await eventually("both goals") { host.view.state.goals?.count == 2 }
            if watched { host.watch(s.goal.id); host.watch(sub.id) }
            func item(_ goal: String) -> InboxItem? { host.view.inboxItems().first { $0.goalID == goal } }
            let mine = try XCTUnwrap(item(s.goal.id)), its = try XCTUnwrap(item(sub.id))
            func subNow() -> Goal { s.c.state.goals!.first { $0.id == sub.id }! }
            // The lead closes its subgoal, after the user had renamed it.
            try s.c.renameGoal(sub.id, title: "Sub 2", expectedRevision: subNow().revision)
            _ = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": sub.id, "expected_revision": subNow().revision, "human_actions": [] as [String], "ledger_message": "Not needed"])
            _ = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": sub.id, "expected_revision": subNow().revision, "completion_evidence": "Checked", "status": "done"])
            await eventually("closed by the lead") { host.view.state.goals?.first { $0.id == sub.id }?.status == "done" }
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(host.view.inboxOutcome(its, baseline: nil), .closed)
            XCTAssertFalse(host.view.inboxUserEnded(its, baseline: nil)); XCTAssertFalse(host.wasJustClosedHere(sub.id))
            // The user closes the other from this Mac.
            try host.setGoalStatus(s.goal.id, status: "done", until: nil)
            XCTAssertFalse(host.wasJustClosedHere(s.goal.id), "not closed yet")
            await eventually("closed by the user") { host.view.state.goals?.first { $0.id == s.goal.id }?.status == "done" }
            XCTAssertTrue(host.wasJustClosedHere(s.goal.id), "known at once")
            await eventually("and by the host's record") { host.view.inboxOutcome(mine, baseline: nil) == .goalDone && host.view.inboxUserEnded(mine, baseline: nil) }
            XCTAssertNil(item(s.goal.id))
            // Reopened, and closed on another device.
            try host.setGoalStatus(s.goal.id, status: "active", until: nil)
            await eventually("back") { item(s.goal.id) != nil }
            XCTAssertFalse(host.wasJustClosedHere(s.goal.id))
            try s.c.setGoalStatus(s.goal.id, status: "done")
            await eventually("closed elsewhere by the user") { host.view.inboxOutcome(mine, baseline: nil) == .goalDone }
            XCTAssertFalse(host.wasJustClosedHere(s.goal.id))
        }
    }

    /// #346: a same-version host rediscovers the updated CLI's models without restarting.
    func testRefreshCapabilitiesLoadsUpdatedCLICatalogWithoutRestart() async throws {
        let s = try fixture(), link = Link()
        let cli = s.root.appendingPathComponent("claude-fixture")
        func writeCLI(_ model: String) throws {
            let response = jsonText(["type": "control_response", "response": ["subtype": "success", "response": ["models": [["value": model, "displayName": model, "supportedEffortLevels": ["high"]]]]]])
            try ("#!/bin/sh\nread request\nprintf '%s\\n' " + CodexHost.quote(response) + "\nread more\n").write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        }
        try writeCLI("before-hook")
        s.c.state.settings.claudeExecutable = cli.path
        s.c.state.settings.piExecutable = s.root.appendingPathComponent("missing-pi").path
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected }
        let instance = host.hello?.instanceID
        try await host.refreshModelCapabilitiesAfterUpdate()
        await eventually("old CLI model") { host.view.availableModelChoices.contains { $0.model == "before-hook" } }
        try writeCLI("after-hook")
        try await host.refreshModelCapabilitiesAfterUpdate()
        await eventually("updated CLI model") { host.view.availableModelChoices.contains { $0.model == "after-hook" } && !host.view.availableModelChoices.contains { $0.model == "before-hook" } }
        XCTAssertEqual(host.hello?.instanceID, instance)
        XCTAssertEqual(link.connects, 1)
    }

    func testFreshLeadDefaultSyncsForNewRemoteGoalsOnly() async throws {
        let s = try fixture()
        var mac = Settings(); mac.backgroundFreshLeadThreshold = 100_000
        let host = remote(s, Link(), settings: { mac })
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected }
        let first = try s.c.createGoal(title: "First", detail: "", projectIDs: [s.lead.projectID], background: true)
        XCTAssertEqual(first.freshLeadThreshold, 100_000)
        mac.backgroundFreshLeadThreshold = 300_000
        await host.syncFreshLeadDefault(mac.newBackgroundGoalThreshold)
        let next = try s.c.createGoal(title: "Next", detail: "", projectIDs: [s.lead.projectID], background: true)
        XCTAssertEqual(next.freshLeadThreshold, 300_000)
        XCTAssertEqual(s.c.view.goal(first.id)?.freshLeadThreshold, 100_000)
        let legacy = try fixture()
        legacy.service.withheldFeatures = [HostAPI.Feature.goalFreshLeadThreshold.rawValue]
        let old = remote(legacy, Link(), settings: { mac })
        old.start(); defer { old.stop() }
        await eventually("old host connected") { old.link == .connected }
        XCTAssertEqual(legacy.c.state.settings.newBackgroundGoalThreshold, 200_000)
    }

    func testFreshLeadThresholdRoundTripsWithoutFreezingToggleAndNeedsNewFeature() async throws {
        let s = try fixture()
        s.c.state.goals?[0].automaticOwner = true
        s.c.state.goals?[0].background = true
        s.c.state.sessions[0].coordinatorGoalID = s.goal.id
        s.c.state.sessions[0].context = ContextUsage(threadID: s.lead.threadID, tokens: 137_250)
        try s.c.persist()
        let host = remote(s, Link())
        host.start(); defer { host.stop() }
        await eventually("supports threshold") { host.link == .connected && host.canSetGoalFreshLeadThreshold }
        let initial = try XCTUnwrap(host.view.goal(s.goal.id))
        XCTAssertEqual(host.view.goalOwner(initial)?.contextTokens, 137_250)
        XCTAssertThrowsError(try host.setGoalFreshLead(initial.id, nil, threshold: 99_999))
        try host.setGoalFreshLead(initial.id, nil, threshold: 150_000)
        await eventually("host and client show threshold") {
            s.c.view.goal(initial.id)?.freshLeadThreshold == 150_000 && host.view.goal(initial.id)?.freshLeadThreshold == 150_000
        }
        XCTAssertNil(host.view.goal(initial.id)?.freshLead)
        XCTAssertTrue(try s.service.setFreshLead(.init(goalID: initial.id, threshold: 150_000, requestID: UUID().uuidString)).duplicate)
        let legacy = try fixture()
        legacy.c.state.goals?[0].automaticOwner = true
        legacy.service.withheldFeatures = [HostAPI.Feature.goalFreshLeadThreshold.rawValue]
        let toggleOnly = remote(legacy, Link())
        toggleOnly.start(); defer { toggleOnly.stop() }
        await eventually("toggle-only host") { toggleOnly.link == .connected }
        XCTAssertTrue(toggleOnly.canSetGoalFreshLead)
        XCTAssertFalse(toggleOnly.canSetGoalFreshLeadThreshold)
        XCTAssertThrowsError(try toggleOnly.setGoalFreshLead(legacy.goal.id, true, threshold: 100_000))
        XCTAssertNil(legacy.c.view.goal(legacy.goal.id)?.freshLead)
        try toggleOnly.setGoalFreshLead(legacy.goal.id, false)
        await eventually("old host still receives toggle") { legacy.c.view.goal(legacy.goal.id)?.freshLead == false }
        XCTAssertNil(legacy.c.view.goal(legacy.goal.id)?.freshLeadThreshold)
    }

    /// #335: the same menu action round-trips through a host, including the background
    /// default and its explicit false override. A pre-#314 host must reject it before queuing.
    func testFreshLeadToggleRoundTripsAndRejectsAnOlderHost() async throws {
        let s = try fixture(), link = Link()
        s.c.state.goals?[0].automaticOwner = true
        s.c.state.goals?[0].background = true
        try s.c.persist()
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected }
        let initial = try XCTUnwrap(host.view.state.goals?.first)
        XCTAssertNil(initial.freshLead); XCTAssertTrue(host.view.startsFreshLead(initial))
        for on in [false, true, false] {
            try host.setGoalFreshLead(s.goal.id, on)
            await eventually("fresh lead choice reached the host and came back") {
                s.c.state.goals?.first?.freshLead == on && host.view.state.goals?.first?.freshLead == on
            }
            let current = try XCTUnwrap(host.view.state.goals?.first)
            XCTAssertEqual(host.view.startsFreshLead(current), on)
            let saved = try Store.readOnlySnapshot(s.c.directory.appendingPathComponent("ymux.sqlite"))
            XCTAssertEqual(saved.goals?.first?.freshLead, on)
        }
        let old = try fixture(), oldLink = Link()
        old.service.withheldFeatures = [HostAPI.Feature.goalFreshLead.rawValue]
        let oldHost = remote(old, oldLink)
        oldHost.start(); defer { oldHost.stop() }
        await eventually("older host connected") { oldHost.link == .connected }
        XCTAssertThrowsError(try oldHost.setGoalFreshLead(old.goal.id, false)) {
            XCTAssertTrue($0.localizedDescription.contains("Update ymux"))
        }
        XCTAssertNil(old.c.state.goals?.first?.freshLead)
    }

    func testBackgroundDismissalReachesRemoteMacAndExistingPhoneWithoutLeakingTheWarning() async throws {
        let s = try fixture(), link = Link(), id = s.goal.id
        s.c.state.goals?[0].background = true
        s.c.state.goals?[0].automaticOwner = true
        s.c.state.goals?[0].coordinatorGeneration = 1
        s.c.state.goals?[0].humanActions = []
        s.c.state.goals?[0].completionEvidence = "Checked."
        s.c.state.sessions[0].coordinatorGoalID = id
        s.c.state.sessions[0].coordinatorGeneration = 1
        s.c.state.sessions[0].lastOutcome = "failed: disk full"
        s.c.state.sessions[0].reportedTurnID = "stop-1"
        s.c.state.sessions[0].reportedTurnStatus = "failed"
        XCTAssertTrue(s.c.reconcileBackgroundGoals())
        let key = try XCTUnwrap(s.c.state.goals?[0].backgroundProblems?.first?.key)

        let mac = remote(s, link)
        s.service.withheldFeatures = [HostAPI.Feature.goalBackgroundDismiss.rawValue]
        mac.start()
        defer { mac.stop() }
        await eventually("legacy host connected") { mac.link == .connected && mac.view.state.goals?.first?.backgroundProblems?.first?.key == key }
        XCTAssertFalse(mac.canDismissBackgroundProblems)
        XCTAssertThrowsError(try mac.dismissBackgroundProblem(id, key: key))
        XCTAssertTrue(mac.queue.isEmpty)

        s.service.withheldFeatures = []
        link.cut()
        await eventually("new host negotiated Dismiss") { mac.link == .connected && mac.canDismissBackgroundProblems }

        let pipe = MemoryPipe(); pipes.append(pipe)
        s.service.serve(pipe.host, caller: .human(via: "test"))
        let phone = HostClient()
        try await phone.connect(pipe.client)
        let before = await phone.goals[id]
        XCTAssertNotNil(before?.backgroundProblem)
        XCTAssertEqual(before?.inBackground, false)

        let item = try XCTUnwrap(mac.view.inboxItems().first)
        XCTAssertTrue(try mac.dismissBackgroundProblem(id, key: key))
        await eventually("dismissal echoes to the Mac") { mac.view.state.goals?.first?.lastDismissedBackgroundProblemKey == key }
        await eventually("dismissal echoes to the protocol 1 phone") { await phone.goals[id]?.inBackground == true }
        XCTAssertEqual(mac.view.inboxOutcome(item, baseline: nil), .dismissed)
        let dismissed = try XCTUnwrap(mac.view.state.goals?.first)
        XCTAssertNil(dismissed.backgroundProblems)
        XCTAssertNil(mac.view.leadTurnFailure(dismissed))
        let after = await phone.goals[id]
        XCTAssertNil(after?.backgroundProblem)

        let request = HostAPI.BackgroundProblemDismissal(goalID: id, key: key, requestID: UUID().uuidString)
        let duplicate: HostAPI.CommandResult = try await phone.call(.goalDismissBackgroundProblem, request)
        XCTAssertTrue(duplicate.duplicate)
        XCTAssertEqual(duplicate.outcome, "dismissed")
    }

    // MARK: Protocol 2

    func testProtocolTwoSendsTheWorkspaceAndItsOwnEventSequence() async throws {
        let s = try fixture()
        // A phone on version 1 and a Mac on version 2, subscribed to the same host.
        let phonePipe = MemoryPipe(), macPipe = MemoryPipe(); pipes += [phonePipe, macPipe]
        s.service.serve(phonePipe.host, caller: .human(via: "test")); s.service.serve(macPipe.host, caller: .human(via: "test"))
        let phone = HostClient(), mac = HostClient()
        try await phone.connect(phonePipe.client)
        try await mac.connect(macPipe.client, protocols: [2, 1])
        let phoneVersion = await phone.protocolVersion, macVersion = await mac.protocolVersion
        XCTAssertEqual(phoneVersion, 1); XCTAssertEqual(macVersion, 2)
        let fetched = await mac.workspace
        let workspace = try XCTUnwrap(fetched)
        XCTAssertEqual(workspace.goals.map(\.title), ["Launch"])
        XCTAssertEqual(workspace.sessions.map(\.title), ["Lead"])
        XCTAssertEqual(workspace.goals.first?.humanActions, ["Book Friday"])
        XCTAssertEqual(workspace.projects.map(\.name), ["Alpha"])

        try post(s, "Halfway there")
        await eventually("the Mac's workspace has the post") { await mac.workspace?.goals.first?.recentEntries.contains { $0.markdown == "Halfway there" } == true }
        await eventually("the phone's summary list changed too") { await phone.goals[s.goal.id]?.unseen == true }
        // Each stream counts its own events: neither sees a gap, so neither refetched.
        let phoneFetches = await phone.fetches, macFetches = await mac.fetches
        XCTAssertEqual(phoneFetches, 1); XCTAssertEqual(macFetches, 1)

        // Version 2's methods need version 2.
        let raw = MemoryPipe(); s.service.serve(raw.host, caller: .human(via: "test"))
        raw.client.send(#"{"id":"1","method":"hello","params":{"protocols":[1]}}"#)
        raw.client.send(#"{"id":"2","method":"workspace.get","params":{}}"#)
        var reply: Object?
        while let line = await raw.client.receive() {
            let message = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object)
            if message["id"] as? String == "2" { reply = message; break }
        }
        XCTAssertEqual((reply?["error"] as? Object)?["code"] as? String, "unknown_method")
    }

    func testWorkspaceDTOsRoundTripIntoTheSameView() throws {
        let s = try fixture()
        try post(s, "First post")
        let feed = HostWorkspaceFeed(model: s.c)
        let wire = try HostJSON.decoder().decode(HostAPI.Workspace.self, from: HostJSON.encoder().encode(feed.workspace()))
        let view = HostWorkspaceMapping.view(wire, discussions: [:], settings: Settings(), connected: true, offline: nil)
        let local = s.c.view
        let goal = try XCTUnwrap(view.state.goals?.first), original = try XCTUnwrap(local.state.goals?.first)
        XCTAssertEqual(goal.id, original.id); XCTAssertEqual(goal.title, original.title); XCTAssertEqual(goal.humanActions, original.humanActions)
        XCTAssertEqual(goal.ledgerEntries?.map(\.body), original.ledgerEntries?.map(\.body))
        XCTAssertEqual(goal.unseenUpdateAt?.timeIntervalSince1970 ?? 0, original.unseenUpdateAt?.timeIntervalSince1970 ?? 0, accuracy: 0.001)
        // The pages' queries give the same answers.
        XCTAssertEqual(view.phase(of: goal), local.phase(of: original))
        XCTAssertEqual(view.needsYouCount(goal), local.needsYouCount(original))
        XCTAssertEqual(view.goalOwner(goal)?.id, local.goalOwner(original)?.id)
        XCTAssertTrue(view.isRemote); XCTAssertFalse(local.isRemote)
    }

    // MARK: RemoteHost

    func testMessageLinkWaitsForRemoteHistory() async throws {
        let s = try fixture(), link = Link()
        let first = try XCTUnwrap(s.c.goalLedger(s.goal.id).first)
        for n in 0..<35 { try post(s, "Check \(n)") }
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("snapshot") { host.link == .connected && host.view.goal(s.goal.id) != nil }
        XCTAssertFalse(host.view.goalLedger(s.goal.id).contains { $0.id == first.id })
        host.watch(s.goal.id)
        await host.loadEntry(first.id, in: s.goal.id)
        XCTAssertEqual(host.view.goalLedger(s.goal.id).first?.id, first.id)
    }

    func testARemoteHostShowsTheHostsGoalsAndSendsAReply() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected }
        await eventually("the remote goal shows") { host.view.state.goals?.first?.title == "Launch" }
        await eventually("the host's own connection status, while connected") { host.view.connection == s.c.view.connection }
        XCTAssertEqual(host.projection.goals[s.goal.id]?.title, "Launch", "the sidebar's projection works on a remote view")

        try host.postGoalLedgerReply(s.goal.id, text: "From the Mac", action: nil)
        XCTAssertEqual(host.goalLedgerDraft(s.goal.id).text, "", "the composer is empty")
        await eventually("the reply reached the host") { s.c.state.goals!.first!.ledgerEntries!.contains { $0.body == "From the Mac" && $0.authorID == "human" } }
        await eventually("and came back in the view") { host.view.state.goals?.first?.ledgerEntries?.contains { $0.body == "From the Mac" } == true }
        await eventually("nothing waits") { host.queue.isEmpty }

        // A goal page fetches its whole discussion.
        for n in 0..<30 { try post(s, "Post \(n)") }
        host.watch(s.goal.id)
        await eventually("the whole discussion") { (host.view.state.goals?.first?.ledgerEntries?.count ?? 0) == s.c.state.goals!.first!.ledgerEntries!.count }
    }

    /// #316: an artifact the host's lead marks finished shows as finished in this Mac's
    /// Artifacts tab, and back; marking it from the Mac is read-only like Edit and Delete.
    func testARemoteHostsFinishedArtifactsReachThisMac() async throws {
        let s = try fixture(), link = Link()
        var goal = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": s.goal.id, "expected_revision": s.c.state.goals![0].revision,
                                                                   "add_artifacts": [["title": "Issue", "url": "https://github.com/o/r/issues/1"], ["title": "Release", "url": "https://github.com/o/r/releases/tag/v1"]]])
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("the artifacts show") { host.link == .connected && host.view.state.goals?.first?.artifacts?.count == 2 }
        XCTAssertEqual(host.view.state.goals?.first?.artifacts?.map(\.isFinished), [false, false])
        goal = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision, "finish_artifacts": ["https://github.com/o/r/issues/1"]])
        await eventually("the finished flag reaches the Mac") { host.view.state.goals?.first?.artifacts?.map(\.isFinished) == [true, false] }
        XCTAssertEqual(GoalArtifact.finished(host.view.state.goals!.first!.artifacts!).map(\.url), ["https://github.com/o/r/issues/1"])
        XCTAssertThrowsError(try host.setGoalArtifactsFinished(goal.id, artifactIDs: ["https://github.com/o/r/releases/tag/v1"], finished: true, expectedRevision: goal.revision, now: Date()))
        _ = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision, "unfinish_artifacts": ["https://github.com/o/r/issues/1"]])
        await eventually("and back") { host.view.state.goals?.first?.artifacts?.map(\.isFinished) == [false, false] }
    }

    func testArtifactPinRemoveAndUndoRoundTripThroughHost() async throws {
        let s = try fixture(), link = Link()
        let url = "https://example.com/report"
        let goal = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": s.goal.id, "expected_revision": s.goal.revision,
            "add_artifacts": [["title": "Report", "url": url]], "finish_artifacts": [url]])
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("artifact initially visible") { host.link == .connected && host.view.state.goals?.first?.artifacts?.first?.url == url }
        XCTAssertNil(host.artifactEditsUnavailable)
        try await host.setGoalArtifactPinned(goal.id, artifactID: url, pinned: true, expectedRevision: goal.revision)
        let pinned = try XCTUnwrap(host.view.state.goals?.first?.artifacts?.first)
        XCTAssertTrue(pinned.isPinned && pinned.isFinished)
        XCTAssertEqual(s.c.state.goals?.first?.artifacts?.first?.pinnedAt?.timeIntervalSince1970 ?? 0, pinned.pinnedAt?.timeIntervalSince1970 ?? 0, accuracy: 0.001)

        let v1 = MemoryPipe(); pipes.append(v1)
        s.service.serve(v1.host, caller: .human(via: "test"))
        let phone = HostClient()
        try await phone.connect(v1.client)
        let detail: HostAPI.GoalResult = try await phone.call(.goalGet, HostAPI.GoalRef(goalID: goal.id))
        XCTAssertEqual(detail.goal.artifacts.first?.pinnedAt, pinned.pinnedAt)
        do {
            _ = try await phone.pinArtifact(.init(goalID: goal.id, artifactID: url, pinned: false, expectedRevision: goal.revision + 1))
            XCTFail("Version 1 cannot mutate artifacts")
        } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "unknown_method") }

        let token = try await host.removeGoalArtifact(goal.id, artifactID: url, expectedRevision: goal.revision + 1)
        XCTAssertEqual(host.view.state.goals?.first?.artifacts, [])
        XCTAssertEqual(s.c.state.goals?.first?.artifacts, [])
        try await host.undoGoalArtifactRemoval(goal.id, token: token)
        XCTAssertEqual(host.view.state.goals?.first?.artifacts?.first, pinned)
        try await host.setGoalArtifactPinned(goal.id, artifactID: url, pinned: false, expectedRevision: goal.revision + 3)
        XCTAssertFalse(try XCTUnwrap(host.view.state.goals?.first?.artifacts?.first).isPinned)
    }

    func testArtifactEditsAreUnavailableOnAnOldYmuxd() async throws {
        let s = try fixture(), link = Link(), url = "https://example.com/report"
        s.service.withheldFeatures = [HostAPI.Feature.artifactsEdit.rawValue]
        let goal = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": s.goal.id, "expected_revision": s.goal.revision,
            "add_artifacts": [["title": "Report", "url": url]]])
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("old ymuxd workspace loaded") { host.link == .connected && host.view.state.goals?.first?.artifacts?.first?.url == url }
        XCTAssertTrue(host.artifactEditsUnavailable?.contains("Update ymuxd") == true)
        do {
            try await host.setGoalArtifactPinned(goal.id, artifactID: url, pinned: true, expectedRevision: goal.revision)
            XCTFail("Old ymuxd does not accept pins")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Update ymuxd")) }
        do {
            _ = try await host.removeGoalArtifact(goal.id, artifactID: url, expectedRevision: goal.revision)
            XCTFail("Old ymuxd does not accept removals")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Update ymuxd")) }
        XCTAssertEqual(s.c.state.goals?.first?.artifacts, goal.artifacts)
    }

    /// The link line and the waiting list observe `status`, which a streaming host leaves alone.
    /// #273: the Mac's Settings → Models reach the host when it connects and when they change,
    /// so the Mac's New Goal and the host's own leads see the same models and default. An
    /// older ymuxd without the feature is left alone.
    func testTheHostFollowsTheMacsModelSettings() async throws {
        let s = try fixture(), link = Link()
        s.c.state.settings.modelCatalog = ModelCapability.codex([["model": "c1", "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]], "defaultReasoningEffort": "low", "isDefault": true]])
            + ModelCapability.claude([["value": "a1", "supportedEffortLevels": ["low", "max"]]])
        let c1low = ModelChoice(provider: .codex, model: "c1", effort: "low"), c1high = ModelChoice(provider: .codex, model: "c1", effort: "high")
        let a1low = ModelChoice(provider: .claude, model: "a1", effort: "low"), a1max = ModelChoice(provider: .claude, model: "a1", effort: "max")
        var mac = Settings()
        mac.modelCatalog = s.c.state.settings.modelCatalog
        mac.allowedModels = [c1high, a1max]; mac.defaultModel = a1max
        let host = remote(s, link, settings: { mac })
        host.start(); defer { host.stop() }
        await eventually("the host has the Mac's settings") { s.c.state.settings.clientModels == ClientModelSettings(disabled: [c1low, a1low], defaultModel: a1max, enabledPi: [], enabledAgy: []) }
        XCTAssertEqual(s.c.defaultModelChoice, a1max, "the host's own leads start workers on the Mac's default")
        await eventually("the Mac's view of the host offers only what it allows, with its default") {
            host.view.availableModelChoices == [c1high, a1max] && host.view.defaultModelChoice == a1max
        }
        let saved = try Store.readOnlySnapshot(s.c.directory.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(saved.settings.clientModels?.defaultModel, a1max, "saved, so it holds across a ymuxd restart")

        // A change in Settings goes out at once.
        mac.allowedModels = [c1low, c1high]; mac.defaultModel = c1high
        host.syncModelSettings(mac.modelsForRemoteHosts)
        await eventually("the change reached the host") { s.c.defaultModelChoice == c1high && s.c.availableModelChoices == [c1low, c1high] }
        await eventually("and came back in the view") { host.view.availableModelChoices == [c1low, c1high] && host.view.defaultModelChoice == c1high }

        // #341: a new remote catalog replaces its choices without mutating an older view
        // or reusing this Mac's cached catalog. Host-only choices remain enabled.
        let previousView = host.view
        let added = ModelCapability.codex([["model": "host-only", "supportedReasoningEfforts": [["reasoningEffort": "high"]]]])[0]
        s.c.state.settings.modelCatalog?.append(added)
        try s.c.persist("models.refreshed")
        await eventually("the refreshed remote catalog reached the Mac") { host.view.availableModelChoices == [c1low, c1high] + added.choices }
        XCTAssertEqual(previousView.availableModelChoices, [c1low, c1high])

        // An older ymuxd keeps its own settings, and nothing fails.
        let old = try fixture(), oldLink = Link()
        old.service.withheldFeatures = [HostAPI.Feature.modelSettings.rawValue]
        let oldHost = remote(old, oldLink, settings: { mac })
        oldHost.start(); defer { oldHost.stop() }
        await eventually("connected") { oldHost.link == .connected }
        oldHost.syncModelSettings(mac.modelsForRemoteHosts)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(old.c.state.settings.clientModels)
        XCTAssertEqual(oldHost.link, .connected)
    }

    func testStatusChangesOnlyWithTheLinkOrQueue() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.view.state.goals?.isEmpty == false }
        try await Task.sleep(nanoseconds: 300_000_000)
        var published = 0
        let watching = host.status.objectWillChange.sink { _ in published += 1 }
        for n in 0..<10 { try post(s, "Streaming \(n)") }
        await eventually("the posts arrived") { host.view.state.goals?.first?.ledgerEntries?.contains { $0.body == "Streaming 9" } == true }
        XCTAssertEqual(published, 0, "ten posts, no status change")
        link.up = false; link.cut()
        await eventually("offline") { if case .offline = host.link { return true }; return false }
        XCTAssertGreaterThan(published, 0, "the link change is published")
        withExtendedLifetime(watching) {}
    }

    /// The sidebar's Remote hosts button (#290): a first attempt shows Connecting, but the
    /// retries after a failure stay offline, so the button doesn't flip with each one, until
    /// the user's Retry, which shows Connecting again.
    func testRetriesAfterAFailureStayOfflineUntilTheUserRetries() async throws {
        let s = try fixture(), link = Link()
        link.hang = true
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("first attempt") { host.link == .connecting }
        XCTAssertEqual(host.reachability, .connecting)
        XCTAssertEqual(host.status.value.reachability, .connecting)
        XCTAssertEqual(host.reachabilityText, "Connecting…")

        link.up = false; link.cut()
        await eventually("offline") { if case .offline = host.link { return true }; return false }
        XCTAssertEqual(host.reachability, .offline)
        XCTAssertFalse(host.isRetrying)

        link.up = true
        await eventually("the backoff's retry", seconds: 5) { host.link == .connecting }
        XCTAssertEqual(host.reachability, .offline, "a retry after a failure is still offline")
        XCTAssertTrue(host.isRetrying)
        XCTAssertEqual(host.status.value.reachability, .offline)
        XCTAssertTrue(host.reachabilityText.hasPrefix("Offline"), host.reachabilityText)

        host.reconnectNow()
        XCTAssertEqual(host.reachability, .connecting, "the user's Retry shows Connecting")
        XCTAssertEqual(host.status.value.reachability, .connecting)

        link.hang = false; link.cut()
        await eventually("connected", seconds: 10) { host.link == .connected }
        XCTAssertEqual(host.reachability, .connected)
        XCTAssertEqual(host.status.value.reachability, .connected)
        XCTAssertFalse(host.isRetrying)
    }

    /// While the app's user types, a remote host's changes wait (up to `remoteMaxDelay`),
    /// and the first pause shows them in one swap.
    func testChangesWaitWhileTheUserTypes() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link)
        let local = ViewRefresh()
        host.viewRefresh.keySource = local
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.view.state.goals?.isEmpty == false }
        let swaps = host.applyDurations.count
        // Type every 50 ms for a second and a half while three posts arrive.
        let typing = Task { @MainActor in for _ in 0..<30 { local.keyPressed(); try? await Task.sleep(nanoseconds: 50_000_000) } }
        try await Task.sleep(nanoseconds: 100_000_000)
        for n in 0..<3 { try post(s, "While typing \(n)"); try await Task.sleep(nanoseconds: 200_000_000) }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(host.view.state.goals?.first?.ledgerEntries?.contains { $0.body.hasPrefix("While typing") } == true, "held while typing")
        await typing.value
        await eventually("shown after the pause") { host.view.state.goals?.first?.ledgerEntries?.contains { $0.body == "While typing 2" } == true }
        XCTAssertLessThanOrEqual(host.applyDurations.count - swaps, 2, "one swap for the three posts")
        XCTAssertEqual(host.viewRefresh.maxDelay, RemoteHost.remoteMaxDelay)
    }

    /// The owner writes a reply in a remote goal, in bursts as people type, and the lead
    /// posts meanwhile: the post shows at the first pause, not at the 10-second limit.
    func testALeadsPostShowsAtTheFirstPauseInAReply() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link)
        let local = ViewRefresh()
        host.viewRefresh.keySource = local
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.view.state.goals?.isEmpty == false }
        host.watch(s.goal.id)
        func burst(_ seconds: Double) async { for _ in 0..<Int(seconds / 0.05) { local.keyPressed(); try? await Task.sleep(nanoseconds: 50_000_000) } }
        let writing = Task { @MainActor in await burst(0.6) }
        try await Task.sleep(nanoseconds: 150_000_000)
        try post(s, "Lead: here's the plan")
        await writing.value
        let pauseStarted = Date()
        await eventually("shown in the pause", seconds: 2) { host.view.state.goals?.first?.ledgerEntries?.contains { $0.body == "Lead: here's the plan" } == true }
        XCTAssertLessThan(Date().timeIntervalSince(pauseStarted), 0.8, "within a pause between words, not the 10 s limit")
    }

    /// Sending a reply while still typing: "Waiting to send" shows at once, and the sent
    /// reply replaces it as soon as the host confirms, without waiting for a pause.
    func testASentReplyIsConfirmedWhileTheUserKeepsTyping() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link)
        let local = ViewRefresh()
        host.viewRefresh.keySource = local
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.view.state.goals?.isEmpty == false }
        var typing = true
        let keys = Task { @MainActor in while typing { local.keyPressed(); try? await Task.sleep(nanoseconds: 50_000_000) } }
        try await Task.sleep(nanoseconds: 200_000_000)
        try host.postGoalLedgerReply(s.goal.id, text: "Sent mid-sentence", action: nil)
        XCTAssertEqual(host.status.value.queue.count, 1, "waiting to send, at once")
        await eventually("confirmed and shown while still typing", seconds: 2) {
            host.queue.isEmpty && host.view.state.goals?.first?.ledgerEntries?.contains { $0.body == "Sent mid-sentence" } == true
        }
        XCTAssertTrue(local.typing, "the user never paused")
        typing = false; await keys.value
    }

    func testPostingStandaloneTextPreservesTheRemoteDraftThroughConfirmation() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.view.state.goals?.isEmpty == false }
        let draft = GoalLedgerDraft(text: "Typed draft", action: "Book Friday")
        host.stageGoalLedgerDraft(s.goal.id, draft: draft)
        try host.postGoalLedgerReply(s.goal.id, text: "Dictated message", action: nil, clearDraft: false)
        XCTAssertEqual(host.goalLedgerDraft(s.goal.id), draft)
        await eventually("confirmed") {
            host.queue.isEmpty && host.view.goalLedger(s.goal.id).contains { $0.body == "Dictated message" }
        }
        XCTAssertEqual(host.goalLedgerDraft(s.goal.id), draft)
    }

    func testOfflineCommandsWaitAndAreSentOnceOnReconnect() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected }
        await eventually("goals") { host.view.state.goals?.isEmpty == false }
        link.up = false; link.cut()
        await eventually("offline") { if case .offline = host.link { return true }; return false }
        XCTAssertTrue(host.view.connection.hasPrefix("Offline · updated"), host.view.connection)
        XCTAssertEqual(host.view.state.goals?.first?.title, "Launch", "the cache still shows")
        XCTAssertFalse(host.view.canStartNewWork, "nothing starts while offline")

        try host.postGoalLedgerReply(s.goal.id, text: "Written offline", action: nil)
        XCTAssertEqual(host.queue.count, 1, "waiting to send")
        host.editQueued(host.queue[0].requestID, text: "Written offline, edited")
        await eventually("edited in the queue") { if case .reply(let p) = host.queue.first { return p.text == "Written offline, edited" }; return false }

        link.up = true; host.reconnectNow()
        await eventually("sent after reconnecting", seconds: 10) { s.c.state.goals!.first!.ledgerEntries!.contains { $0.body == "Written offline, edited" } }
        await eventually("the queue empties") { host.queue.isEmpty }
        // A second reconnect sends nothing again.
        link.cut(); host.reconnectNow()
        await eventually("connected again", seconds: 10) { host.link == .connected }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(s.c.state.goals!.first!.ledgerEntries!.filter { $0.body.hasPrefix("Written offline") }.count, 1)
    }

    func testTheCacheShowsAfterARestartBeforeConnecting() async throws {
        let s = try fixture(), link = Link()
        let cache = s.root.appendingPathComponent("remote-cache")
        let first = remote(s, link, cache: cache)
        first.start()
        await eventually("goals") { first.view.state.goals?.isEmpty == false }
        first.stageGoalLedgerDraft(s.goal.id, draft: GoalLedgerDraft(text: "half a thought"))
        await first.save(); first.stop()

        link.up = false
        let second = remote(s, link, cache: cache)
        XCTAssertEqual(second.view.state.goals?.first?.title, "Launch", "shown from the cache at once")
        XCTAssertTrue(second.view.connection.hasPrefix("Offline · updated"), second.view.connection)
        XCTAssertEqual(second.goalLedgerDraft(s.goal.id).text, "half a thought", "the client's draft is kept")
        XCTAssertEqual(second.hello?.hostName, "remote-test")
    }

    /// #305: a remote goal's pages draw with the view's settings, this Mac's appearance under the
    /// host's behavior settings. A theme change (built-in or custom) or a text size reaches the
    /// view at once, connected or offline, without waiting for the host to change; anything
    /// else in Settings leaves the view alone.
    func testThisMacsThemeReachesARemoteViewAtOnce() async throws {
        let s = try fixture(), link = Link()
        let cache = s.root.appendingPathComponent("remote-cache")
        var mac = Settings(); mac.theme = WorkspaceTheme.classic.id
        let host = remote(s, link, cache: cache, settings: { mac })
        host.start()
        // The view follows the link a rebuild later; until then it still says "Connecting".
        await eventually("connected") { host.link == .connected && host.view.state.goals?.isEmpty == false && host.view.connection == s.c.view.connection }
        let connection = host.view.connection
        var fired = 0
        let watch = host.changes.sink { fired += 1 }
        defer { watch.cancel() }

        // `@Published` sends the new settings before storing them, so they come as the argument.
        var next = mac; next.theme = WorkspaceTheme.githubLight.id
        host.localSettingsChanged(next); mac = next
        XCTAssertEqual(host.view.state.settings.workspaceTheme, .githubLight, "dark → light at once")
        XCTAssertEqual(fired, 1, "the pages hear of it")
        XCTAssertEqual(host.view.state.goals?.first?.title, "Launch", "the host's goals stay")
        XCTAssertEqual(host.view.connection, connection, "and so does its status")

        next.theme = WorkspaceTheme.classic.id
        host.localSettingsChanged(next); mac = next
        XCTAssertEqual(host.view.state.settings.workspaceTheme, .classic, "light → dark")

        var custom = WorkspaceTheme.githubLight.duplicate(title: "Paper"); custom.background = "fdf6e3"
        next.customThemes = [custom]; next.theme = custom.id
        host.localSettingsChanged(next); mac = next
        XCTAssertEqual(host.view.state.settings.workspaceTheme.background, "fdf6e3", "a custom theme")
        custom.background = "eee8d5"; next.customThemes = [custom]
        host.localSettingsChanged(next); mac = next
        XCTAssertEqual(host.view.state.settings.workspaceTheme.background, "eee8d5", "an edit to the custom theme in use")

        next.discussionFontSize = 18; next.discussionMaxWidth = 1000
        host.localSettingsChanged(next); mac = next
        XCTAssertEqual(host.view.state.settings.discussionTextSize, 18)
        XCTAssertEqual(host.view.state.settings.discussionWidth, 1000)
        next.reviewSideBySide = true
        host.localSettingsChanged(next); mac = next
        XCTAssertTrue(host.view.state.settings.reviewsSideBySide, "the Review tab's diff layout (#308)")

        let before = fired
        next.notifyAgentPosts = false
        host.localSettingsChanged(next); mac = next
        XCTAssertEqual(fired, before, "a change that isn't appearance doesn't rebuild")

        // A host change later keeps the Mac's theme.
        try post(s, "After the theme change")
        await eventually("the post shows") { host.view.state.goals?.first?.ledgerEntries?.contains { $0.body == "After the theme change" } == true }
        XCTAssertEqual(host.view.state.settings.workspaceTheme.background, "eee8d5")
        await host.save(); host.stop()

        // Offline, from the cache: no host change will come, and the theme still follows.
        link.up = false
        let offline = remote(s, link, cache: cache, settings: { mac })
        let status = offline.view.connection
        XCTAssertTrue(status.hasPrefix("Offline · updated"), status)
        next.theme = WorkspaceTheme.githubLight.id
        offline.localSettingsChanged(next); mac = next
        XCTAssertEqual(offline.view.state.settings.workspaceTheme, .githubLight)
        XCTAssertEqual(offline.view.state.goals?.first?.title, "Launch")
        XCTAssertEqual(offline.view.connection, status, "still offline")
    }

    func testDiscussionChoiceAnswersOnItsRemoteHostWithoutChangingTheDraft() async throws {
        let s = try fixture(), link = Link()
        let action = "Confirm the booking"
        let option = "**Book Friday** & confirm"
        _ = try s.c.updateGoal(managerID: s.lead.id, args: [
            "goal_id": s.goal.id, "expected_revision": s.goal.revision, "human_actions": [action],
            "action_choices": [["action": 0, "options": [option, "Wait"]]],
        ])
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("remote choice") {
            host.view.state.goals?.first?.choices(for: action)?.options.first == option &&
                host.view.goalLedger(s.goal.id).contains { $0.actions.contains(action) }
        }
        let goal = try XCTUnwrap(host.view.state.goals?.first)
        let entries = host.view.goalLedger(goal.id)
        let asked = try XCTUnwrap(entries.last { $0.actions.contains(action) })
        let reply = try XCTUnwrap(DiscussionActionChoices.reply(goal: goal, entries: entries, entryID: asked.id, actionIndex: 0, selected: [option]))
        let draft = GoalLedgerDraft(text: "Another thought", action: action)
        try host.saveGoalLedgerDraft(goal.id, draft: draft)
        let requestID = UUID().uuidString
        try host.answerHumanAction(goal.id, action: reply.action, text: reply.text, requestID: requestID)

        await eventually("reply persisted and mirrored") {
            let remoteReply = s.c.goalLedger(goal.id).last
            return remoteReply?.id == requestID && remoteReply?.body == option && remoteReply?.quotedAction == action &&
                host.view.goalLedger(goal.id).last?.id == requestID
        }
        XCTAssertEqual(host.goalLedgerDraft(goal.id), draft)
        XCTAssertNil(s.c.state.goals?.first?.choices(for: action))
    }

    func testARefusedReplyGoesBackToTheDraft() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link)
        var failures: [String] = []
        host.onCommandFailed = { failures.append($0) }
        host.start(); defer { host.stop() }
        await eventually("goals") { host.view.state.goals?.isEmpty == false && host.link == .connected }
        let long = String(repeating: "x", count: 33_000)
        try host.postGoalLedgerReply(s.goal.id, text: long, action: nil)
        await eventually("refused") { !failures.isEmpty }
        XCTAssertEqual(host.goalLedgerDraft(s.goal.id).text, long, "the text is back in the reply box")
        XCTAssertTrue(failures[0].contains("Coder didn't take your reply"), failures[0])
    }

    func testAgentPostsReachListenersOnce() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link)
        var posts: [String] = []
        _ = host.addAgentPostListener { _, entry in posts.append(entry.body) }
        host.start(); defer { host.stop() }
        await eventually("goals") { host.view.state.goals?.isEmpty == false && host.link == .connected }
        XCTAssertEqual(posts, [], "what was there before isn't new")
        try post(s, "Done with step one")
        await eventually("notified") { posts == ["Done with step one"] }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(posts, ["Done with step one"])
    }

    func testANewGoalShowsAtOnceAndIsCreatedOnTheHost() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("goals") { host.view.state.goals?.isEmpty == false && host.link == .connected }
        let made = try host.createGoal(title: "From the Mac", detail: "Check it", projectIDs: [s.goal.projectIDs![0]])
        XCTAssertEqual(host.view.state.goals?.first(where: { $0.id == made.id })?.ownerSetupError, "Waiting to send", "shown at once, waiting")
        await eventually("created on the host") { s.c.state.goals!.contains { $0.id == made.id && $0.title == "From the Mac" } }
        // The host's own copy replaces the placeholder. Its lead's setup may already have
        // failed (Linux CI has no Codex), so only the placeholder's marker is checked.
        await eventually("confirmed in the view") { host.view.state.goals?.first(where: { $0.id == made.id }).map { $0.ownerSetupError != "Waiting to send" } == true }
    }

    func testInboxSnoozeCompletesOnRemoteConfirmationAndReportsRefusalOnce() async throws {
        let setup = try fixture()
        let host = remote(setup, Link())
        host.start(); defer { host.stop() }
        await eventually("initial goals") { host.link == .connected && host.view.state.goals?.first?.id == setup.goal.id }

        var errors: [String] = []
        host.onCommandFailed = { errors.append($0) }
        var outcomes: [Result<Void, Error>] = []
        host.snoozeInboxGoal(setup.goal.id, until: Date(timeIntervalSince1970: 1)) { outcomes.append($0) }
        XCTAssertEqual(outcomes.count, 0, "waiting for the host")
        await eventually("host refusal") { outcomes.count == 1 }
        let refusal = try XCTUnwrap(outcomes.first)
        XCTAssertThrowsError(try refusal.get()) { XCTAssertTrue($0.localizedDescription.contains("Choose a future snooze time")) }
        XCTAssertEqual(host.view.state.goals?.first?.status, "active")

        host.snoozeInboxGoal(setup.goal.id, until: Date().addingTimeInterval(3600)) { outcomes.append($0) }
        XCTAssertEqual(outcomes.count, 1, "waiting for the host")
        await eventually("host confirmation") { outcomes.count == 2 }
        XCTAssertNoThrow(try XCTUnwrap(outcomes.last).get())
        XCTAssertEqual(host.view.state.goals?.first?.status, "snoozed")
        XCTAssertTrue(errors.isEmpty, "Inbox delivers its own refusal feedback")
    }

    func testStatusStarAndAnAnswerToAGoneRequest() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("goals") { host.view.state.goals?.isEmpty == false && host.link == .connected }
        host.setGoalStarred(s.goal.id, true)
        try host.setGoalStatus(s.goal.id, status: "snoozed", until: Date().addingTimeInterval(3600))
        await eventually("starred and snoozed on the host") { s.c.state.goals!.first!.starred == true && s.c.state.goals!.first!.status == "snoozed" }
        var failures: [String] = []
        host.onCommandFailed = { failures.append($0) }
        let request = Attention(id: "gone", wireID: "gone", method: "item/commandExecution/requestApproval", params: [:], sessionID: s.lead.id, generation: 0)
        try await host.answer(request, response: ["decision": "accept"])
        await eventually("answered") { host.queue.isEmpty }
        XCTAssertEqual(failures, [], "a request already answered elsewhere isn't an error")
        // The card shows why the host refused an answer, so it isn't told a second time.
        s.c.attention = [Attention(id: "pi", wireID: "pi", method: "pi/requestApproval", params: [:], sessionID: s.lead.id, generation: 0)]
        do { try await host.answer(s.c.attention[0], response: ["decision": "accept"]); XCTFail("The host refused it") }
        catch { XCTAssertTrue(error.localizedDescription.hasSuffix(": Answer in the agent's terminal"), error.localizedDescription) }
        XCTAssertEqual(failures, [])
    }
    /// An answer waits for the connection; taken off the list, its card says so.
    func testAnAnswerWaitsForTheConnection() async throws {
        let s = try fixture(), host = remote(s, Link())
        let request = Attention(id: "a", wireID: "a", method: "item/commandExecution/requestApproval", params: [:], sessionID: s.lead.id, generation: 0)
        let answer = Task { try await host.answer(request, response: ["decision": "accept"]) }
        await eventually("queued") { host.queue.count == 1 }
        try await Task.sleep(nanoseconds: 50_000_000)
        host.removeQueued(try XCTUnwrap(host.queue.first).requestID)
        do { try await answer.value; XCTFail("It wasn't sent") } catch { XCTAssertEqual(error.localizedDescription, "Your answer was removed from the waiting list") }
    }

    /// #277: as on this Mac (#158), a done remote goal's lead doesn't attach its terminal
    /// when shown, because attaching starts its process (Claude Code, or Codex's TUI) on
    /// the host. Marked done from this Mac, the view says so; reopened, it attaches again.
    func testADoneRemoteGoalsLeadStaysDetachedWhenShown() async throws {
        let s = try fixture(), link = Link()
        var owner = Session(projectID: s.lead.projectID, title: "Goal lead", workspace: s.lead.workspace, manager: true)
        owner.threadID = "owner"; owner.coordinatorGoalID = s.goal.id; owner.parentID = s.lead.id
        s.c.state.sessions.append(owner)
        s.c.state.goals![0].managerID = owner.id
        try s.c.persist()
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("the goal's lead shows") { host.link == .connected && host.view.goalCanvasSessions(s.goal.id).map(\.id) == [owner.id] }
        XCTAssertTrue(host.view.attachesTerminalWhenShown(host.view.goalCanvasSessions(s.goal.id)[0]), "an open goal's lead attaches")

        try host.markGoalDone(s.goal.id, stopAgents: false, now: Date())
        await eventually("done on the host and in the view") { s.c.state.goals!.first!.status == "done" && host.view.state.goals?.first?.status == "done" }
        let shown = host.view.goalCanvasSessions(s.goal.id)
        XCTAssertEqual(shown.map(\.id), [owner.id], "the done goal still shows its lead")
        XCTAssertFalse(host.view.attachesTerminalWhenShown(shown[0]), "a done goal's lead stays detached")
        XCTAssertFalse(s.c.view.attachesTerminalWhenShown(owner), "as it does on the host itself")

        try host.setGoalStatus(s.goal.id, status: "active", until: nil)
        await eventually("reopened") { host.view.state.goals?.first?.status == "active" }
        XCTAssertTrue(host.view.attachesTerminalWhenShown(host.view.goalCanvasSessions(s.goal.id)[0]), "a reopened goal's lead attaches again")
    }

    /// #278: this Mac keeps the sidebar order of a remote host's goals. The host's projection
    /// reports goals as they appear and goals that start needing you, by their keys, and
    /// this Mac's coordinator records them, as the app's `RemoteHosts` wires it; the host's
    /// own order never gets this Mac's keys.
    func testARemoteHostsGoalsTakeTheirPlaceInThisMacsOrder() async throws {
        let s = try fixture(), link = Link()
        let mac = try Coordinator(directory: s.root.appendingPathComponent("mac"))
        var mine = Goal(managerID: "m", title: "Mine"); mine.id = "L1"; mine.workState = "human"; mine.humanActions = ["Read"]
        mac.state.goals = [mine]
        let host = remote(s, link)
        mac.state.settings.remoteHosts = [host.config]
        mac.remoteSidebarGoals = { [SidebarOrder.Remote(hostID: host.config.id, goalIDs: host.view.orderedGoals.map(\.id))] }
        host.onGoalsAdded = { mac.recordSidebarOrder() }
        host.onEnteredNeedsYou = { mac.sendToBottom($0) }
        host.start(); defer { host.stop() }
        let first = "remote/test-host/" + s.goal.id
        await eventually("the host's goal is recorded at the bottom") { host.projection.applyIfStale(); return mac.state.goalOrder == ["L1", first] }

        let project = s.c.state.goals!.first!.projectIDs
        let second = try s.c.updateGoal(managerID: s.lead.id, args: ["title": "Second", "project_ids": project])
        let key = "remote/test-host/" + second.id
        await eventually("a new remote goal goes to the bottom") { host.projection.applyIfStale(); return mac.state.goalOrder == ["L1", first, key] }
        XCTAssertTrue(try mac.placeGoal(key, relativeTo: "L1", after: false, among: ["L1", first, key]))
        XCTAssertEqual(mac.state.goalOrder, [key, "L1", first])

        // It starts needing you on the host: it goes to the bottom of this Mac's order.
        let current = s.c.state.goals!.first { $0.id == second.id }!
        _ = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": second.id, "expected_revision": current.revision, "work_state": "human", "human_actions": ["Look"]])
        await eventually("sent to the bottom") { host.projection.applyIfStale(); return mac.state.goalOrder == ["L1", first, key] }
        mac.projection.applyIfStale()
        let sidebar = [MergedSidebar.Host(mac.projection, id: nil), MergedSidebar.Host(host.projection, id: host.config.id)]
        XCTAssertEqual(MergedSidebar.statusSections(sidebar).first { $0.phase == .needsYou }?.nodes.map(\.key), ["L1", first, key])
        XCTAssertFalse((s.c.state.goalOrder ?? []).contains { SidebarOrder.isRemote($0) }, "the host's own order is untouched")
    }

    /// The connect command runs in this Mac's login shell: the server's `~` must be quoted.
    func testTheTemplateKeepsTheServersTildeFromThisMacsShell() throws {
        XCTAssertNil(RemoteHostConfig.localTildeWarning(RemoteHostConfig.commandTemplate))
        XCTAssertNotNil(RemoteHostConfig.localTildeWarning("coder ssh ws -- ~/.local/bin/ymuxd connect"))
        XCTAssertNil(RemoteHostConfig.localTildeWarning("ssh box ymuxd connect"))
        // What the shell makes of it: the quoted word reaches the command as written.
        let echo = Process(), pipe = Pipe()
        echo.executableURL = URL(fileURLWithPath: RemoteHost.defaultShell)
        echo.arguments = ["-c", "printf '%s\\n' " + RemoteHostConfig.commandTemplate.replacingOccurrences(of: "<workspace>", with: "ws")]
        echo.standardOutput = pipe
        try echo.run()
        let words = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
        echo.waitUntilExit()
        XCTAssertEqual(words, ["coder", "ssh", "ws", "--", "~/.local/bin/ymuxd", "connect"])
    }

    // MARK: Client state

    func testTheCreatedSessionIsSelectedOnlyByTheClientThatAsked() async throws {
        let s = try fixture()
        let first = WorkspaceUIState(model: s.c), second = WorkspaceUIState(model: s.c)
        ClientRequest.$client.withValue(first.clientID) { s.c.tellClients(.sessionCreated(s.lead.id, select: true)) }
        XCTAssertEqual(first.selectedID, s.lead.id)
        XCTAssertNil(second.selectedID)
        // Without a requesting client (one client, as before), it's selected.
        second.selectedID = nil
        s.c.tellClients(.sessionCreated(s.lead.id, select: true))
        XCTAssertEqual(second.selectedID, s.lead.id)
    }

    /// #275: a remote goal's agent panel shows the agent the Mac's client selected (a canvas
    /// card, a tab), falling back to the goal's lead, as this Mac's panel does.
    func testARemoteGoalsPanelShowsTheAgentSelectedOnItsCanvas() async throws {
        let s = try fixture(), link = Link()
        let project = s.root.appendingPathComponent("projects/Alpha").path
        var worker = Session(projectID: project, title: "Worker", workspace: project); worker.goalID = s.goal.id; worker.parentID = s.lead.id
        let outsider = Session(projectID: project, title: "Elsewhere", workspace: project)
        XCTAssertEqual(s.goal.managerID, s.lead.id)
        s.c.state.sessions[0].coordinatorGoalID = s.goal.id   // the goal's lead, on its canvas
        s.c.state.sessions += [worker, outsider]; try s.c.persist()
        let host = remote(s, link)
        host.start(); defer { host.stop() }
        await eventually("the remote goal's agents") { host.view.goalCanvasSessions(s.goal.id).count == 2 }
        let ui = WorkspaceUIState(model: host)

        ui.openGoalDiscussion(s.goal.id)
        XCTAssertEqual(ui.shownAgent(inGoal: s.goal.id)?.id, s.lead.id, "opening the goal shows its lead")
        ui.selectedID = worker.id                    // what a click on the worker's card does
        XCTAssertEqual(ui.shownAgent(inGoal: s.goal.id)?.id, worker.id, "the clicked worker's terminal shows")
        ui.openConversation(s.lead.id)               // an agent tab
        XCTAssertEqual(ui.shownAgent(inGoal: s.goal.id)?.id, s.lead.id)
        ui.selectedID = outsider.id
        XCTAssertEqual(ui.shownAgent(inGoal: s.goal.id)?.id, s.lead.id, "an agent outside the goal isn't shown on its panel")

        ui.selectedID = worker.id
        try s.c.archive(worker.id)
        await eventually("the archive reaches the Mac") { host.view.state.sessions.first { $0.id == worker.id }?.archived == true }
        XCTAssertEqual(ui.shownAgent(inGoal: s.goal.id)?.id, s.lead.id, "an archived worker leaves the panel to the lead")
    }

    func testAnActionsErrorStaysWithItsClient() async throws {
        let s = try fixture()
        let first = WorkspaceUIState(model: s.c), second = WorkspaceUIState(model: s.c)
        first.perform { throw YmuxError.message("nope") }
        await eventually("the error") { first.errorMessage == "nope" }
        XCTAssertNil(second.errorMessage)
        XCTAssertNil(s.c.errorMessage, "not the host's")
    }

    // MARK: Files (step 6c)

    func testARemoteGoalsImagesAndFileArtifactsComeFromItsHost() async throws {
        let s = try fixture()
        // The host has a pasted image linked from the discussion, and a file artifact.
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="))
        let markdown = try LedgerAttachments.storePNG(png, directory: try s.c.goalLedgerAttachmentDirectory(s.goal.id), namespace: s.goal.id)
        let image = try XCTUnwrap(LedgerMarkdown.attachmentTargets(in: markdown).first)
        try post(s, "Here: " + markdown)
        let report = s.root.appendingPathComponent("projects/Alpha/report.txt")
        try "the report".write(to: report, atomically: true, encoding: .utf8)
        let goal = s.c.state.goals!.first { $0.id == s.goal.id }!
        _ = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision, "add_artifacts": [["title": "Report", "path": report.path]]])
        let link = Link(), cache = s.root.appendingPathComponent("client-cache")
        let host = remote(s, link, cache: cache)
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.view.state.goals?.first { $0.id == s.goal.id }?.artifacts?.isEmpty == false }

        // The discussion's image is fetched into the mirror where the page looks for it.
        let ok = await host.fetchAttachment(goalID: s.goal.id, path: image)
        XCTAssertTrue(ok)
        let folder = try XCTUnwrap(host.goalLedgerURL(s.goal.id)).deletingLastPathComponent()
        XCTAssertNotNil(LedgerMarkdown.attachmentFile(try XCTUnwrap(LedgerMarkdown.attachmentURL(image)), directory: folder))
        let unlinked = await host.fetchAttachment(goalID: s.goal.id, path: "assets/\(s.goal.id)/nope.png")
        XCTAssertFalse(unlinked)

        // The artifact opens from a read-only copy.
        let artifact = try XCTUnwrap(host.view.state.goals?.first { $0.id == s.goal.id }?.artifacts?.first)
        let copy = try await host.fetchArtifact(goalID: s.goal.id, artifact: artifact)
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "the report")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? NSNumber)?.intValue, 0o400)
    }

    func testTheHostReadsOnlyListedRegularFileArtifacts() throws {
        let s = try fixture()
        let folder = s.root.appendingPathComponent("projects/Alpha")
        let real = folder.appendingPathComponent("real.txt"), swapped = folder.appendingPathComponent("swapped.txt")
        let gone = folder.appendingPathComponent("gone.txt"), secret = folder.appendingPathComponent("secret.txt")
        for file in [real, swapped, gone, secret] { try file.lastPathComponent.write(to: file, atomically: true, encoding: .utf8) }
        let goal = s.c.state.goals!.first { $0.id == s.goal.id }!
        _ = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision, "add_artifacts": [
            ["title": "Real", "path": real.path], ["title": "Swapped", "path": swapped.path], ["title": "Gone", "path": gone.path]]])
        let urls = Dictionary(uniqueKeysWithValues: (s.c.state.goals!.first { $0.id == s.goal.id }!.artifacts ?? []).map { ($0.title, $0.url) })
        // After they were listed, one became a symbolic link to an unlisted file and one a folder.
        try FileManager.default.removeItem(at: swapped); try FileManager.default.createSymbolicLink(at: swapped, withDestinationURL: secret)
        try FileManager.default.removeItem(at: gone); try FileManager.default.createDirectory(at: gone, withIntermediateDirectories: false)
        func read(_ artifact: String) throws -> String {
            String(decoding: try s.service.attachment(HostAPI.AttachmentQuery(goalID: s.goal.id, path: "", artifact: artifact)).data, as: UTF8.self)
        }
        XCTAssertEqual(try read(try XCTUnwrap(urls["Real"])), "real.txt")
        let unlisted = URL(fileURLWithPath: secret.resolvingSymlinksInPath().path).absoluteString
        for refused in [try XCTUnwrap(urls["Swapped"]), try XCTUnwrap(urls["Gone"]), unlisted, "file:///etc/hosts"] {
            XCTAssertThrowsError(try read(refused), refused) { XCTAssertEqual(($0 as? HostAPI.Failure)?.code, HostAPI.ErrorCode.notFound.rawValue) }
        }
    }


    /// Foundation deliberately keeps /var aliased on the Mac. Use the physical path
    /// so the fixture's successful cases have no symlink in their ancestry.
    private func linkedFileTestRoot(_ s: Setup) throws -> URL {
        let physical = try XCTUnwrap(realpath(s.root.path, nil))
        defer { free(physical) }
        return URL(fileURLWithPath: String(cString: physical), isDirectory: true)
    }

    func testLinkedFilesReadCurrentDescriptionDiscussionAndHumanActionOverTheWire() async throws {
        let s = try fixture()
        let folder = try linkedFileTestRoot(s)
        let description = folder.appendingPathComponent("description.txt")
        let report = folder.appendingPathComponent("résumé (draft) #1%20.md")
        let action = folder.appendingPathComponent("action.html")
        let payload = Data(repeating: 0xA5, count: HostAPI.AttachmentChunk.maximumLength + 11)
        try Data("from the description".utf8).write(to: description)
        try payload.write(to: report)
        try Data("from the action".utf8).write(to: action)
        let goal = try s.c.updateGoal(managerID: s.lead.id, args: [
            "goal_id": s.goal.id, "expected_revision": s.goal.revision,
            "detail": "[Description](\(description.path))",
            "ledger_message": "Open **[the report](<\(report.path)>)**.",
            "human_actions": ["Read [the action file](\(action.absoluteString))"], "work_state": "human",
        ])
        XCTAssertTrue(goal.detail.contains(description.absoluteString))
        XCTAssertEqual(goal.ledgerEntries.flatMap { $0.last }.map { LedgerMarkdown.linkedFilePaths(in: $0.body) }, [report.path])
        let link = Link()
        let host = remote(s, link, cache: folder.appendingPathComponent("client-cache"))
        host.start(); defer { host.stop() }
        await eventually("linked files feature") { host.link == .connected && host.hello?.supports(.linkedFiles) == true }

        let descriptionCopy = try await host.fetchLinkedFile(goalID: goal.id, path: description.path)
        XCTAssertEqual(try Data(contentsOf: descriptionCopy), Data("from the description".utf8))
        let actionCopy = try await host.fetchLinkedFile(goalID: goal.id, path: action.path)
        XCTAssertEqual(try Data(contentsOf: actionCopy), Data("from the action".utf8))
        let copy = try await host.fetchLinkedFile(goalID: goal.id, path: report.path + "/")
        XCTAssertTrue(copy.path.hasPrefix(try XCTUnwrap(host.filesDirectory).path + "/linked-files/"))
        XCTAssertEqual(copy.lastPathComponent, report.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: copy), payload)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? NSNumber)?.intValue, 0o400)

        let newer = Data("changed on the host".utf8)
        try newer.write(to: report)
        let sameCopy = try await host.fetchLinkedFile(goalID: goal.id, path: report.path + "/")
        XCTAssertEqual(sameCopy, copy)
        XCTAssertEqual(try Data(contentsOf: copy), newer)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? NSNumber)?.intValue, 0o400)
        try FileManager.default.removeItem(at: report)
        do {
            _ = try await host.fetchLinkedFile(goalID: goal.id, path: report.path + "/")
            XCTFail("must ask the host even when a copy is cached")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("The file is unavailable"))
        }
    }

    func testLinkedFilesRefuseUnlinkedNonregularAndUnsafePathsUniformly() async throws {
        let s = try fixture()
        let root = try linkedFileTestRoot(s)
        let fm = FileManager.default
        let directory = root.appendingPathComponent("directory", isDirectory: true)
        let real = directory.appendingPathComponent("ok.txt")
        let secret = directory.appendingPathComponent("ok.txt.other")
        let unlinked = directory.appendingPathComponent("only-mentioned.txt")
        let symlink = directory.appendingPathComponent("link.txt")
        let dirLink = root.appendingPathComponent("linked-directory", isDirectory: true)
        let viaSymlink = dirLink.appendingPathComponent(real.lastPathComponent)
        let missing = directory.appendingPathComponent("missing.txt")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        for file in [real, secret, unlinked] { try Data(file.lastPathComponent.utf8).write(to: file) }
        try fm.createSymbolicLink(at: symlink, withDestinationURL: real)
        try fm.createSymbolicLink(at: dirLink, withDestinationURL: directory)
        let traversal = directory.absoluteString + "%2e%2e/directory/ok.txt"
        let otherTraversal = directory.absoluteString + "../directory/ok.txt"
        let invalid = ["file:relative", "file://server" + real.path, real.absoluteString + "?q=x", real.absoluteString + "#fragment"]
        try post(s, """
        [Allowed](\(real.absoluteString))
        [Symbolic link](\(symlink.path))
        [Intermediate symbolic link](\(viaSymlink.path))
        [Directory](\(directory.absoluteString))
        [Traversal](\(traversal))
        [Missing](\(missing.absoluteString))
        \(secret.absoluteString) \(unlinked.path)
        """)
        XCTAssertTrue(s.c.goalLedger(s.goal.id).last?.body.contains(symlink.absoluteString) == true)
        XCTAssertTrue(s.c.goalLedger(s.goal.id).last?.body.contains(viaSymlink.absoluteString) == true)
        let link = Link()
        let client = HostClient(timeout: 5)
        let connection = try link.connector(s.service)("")
        defer { connection.stop() }
        try await client.connect(connection.connection, client: "linked-files-test", protocols: [2, 1])
        let result: HostAPI.AttachmentChunk = try await client.call(.goalAttachment, HostAPI.AttachmentQuery(goalID: s.goal.id, path: real.absoluteString))
        XCTAssertEqual(String(decoding: result.data, as: UTF8.self), real.lastPathComponent)
        let refused = [secret, unlinked, symlink, viaSymlink, directory, missing].map(\.absoluteString) + [traversal, otherTraversal] + invalid
        let requests = refused.map { HostAPI.AttachmentQuery(goalID: s.goal.id, path: $0) }
            + [HostAPI.AttachmentQuery(goalID: UUID().uuidString, path: real.absoluteString)]
        for request in requests {
            do {
                let _: HostAPI.AttachmentChunk = try await client.call(.goalAttachment, request)
                XCTFail("unexpectedly served \(request.path)")
            } catch let failure as HostAPI.Failure {
                XCTAssertEqual(failure, HostAPI.Failure(.notFound, "This goal has no accessible file at that link"), request.path)
            }
        }
        // A file linked somewhere else doesn't authorize it for this goal.
        var other = Goal(managerID: s.lead.id, title: "Other goal")
        other.detail = "[Other file](\(secret.absoluteString))"
        s.c.state.goals?.append(other)
        XCTAssertThrowsError(try s.service.attachment(HostAPI.AttachmentQuery(goalID: s.goal.id, path: secret.absoluteString)))
        XCTAssertNoThrow(try s.service.attachment(HostAPI.AttachmentQuery(goalID: other.id, path: secret.absoluteString)))
    }

    func testLinkedFilesIgnoreLiteralMarkdownAndRevokeDeletedAndClosedLinks() throws {
        let s = try fixture()
        let root = try linkedFileTestRoot(s)
        let report = root.appendingPathComponent("deleted.txt")
        let completed = root.appendingPathComponent("completed.txt")
        let withdrawn = root.appendingPathComponent("withdrawn.txt")
        let unsafe = root.appendingPathComponent("not-really-linked.txt")
        for url in [report, completed, withdrawn, unsafe] { try Data().write(to: url) }
        let link = "[Literal](\(unsafe.absoluteString))"
        let action = "Check [completed](\(completed.absoluteString))"
        let remove = "Check [withdrawn](\(withdrawn.absoluteString))"
        let goal = try s.c.updateGoal(managerID: s.lead.id, args: [
            "goal_id": s.goal.id, "expected_revision": s.goal.revision, "work_state": "human", "human_actions": [action, remove],
            "ledger_message": "[Attached](\(report.absoluteString))",
            "detail": """
            Inline code: \u{60}\(link)\u{60}
            \u{60}\u{60}\u{60}markdown
            \(link)
            \u{60}\u{60}\u{60}
            !\(link)
            \\\(link)
            [Web](https://example.com "\(link)")
            <!-- \(link) -->
            """
        ])
        func read(_ url: URL) throws -> Data {
            try s.service.attachment(HostAPI.AttachmentQuery(goalID: goal.id, path: url.absoluteString)).data
        }
        let literals = [
            "Inline code: \u{60}\(link)\u{60}",
            "\u{60}\u{60}\u{60}markdown\n\(link)\n\u{60}\u{60}\u{60}",
            "!\(link)", "\\\(link)", "[Web](https://example.com \"\(link)\")",
            "<!-- \(link) -->",
            "![outer [nested \(link)]](https://example.com/image.png)",
            "<div title=\"> \(link)\">",
            "<!--\n\u{60}\u{60}\u{60}\ncomment\n\u{60}\u{60}\u{60}\n\(link)\n-->",
        ]
        for text in literals + [goal.detail] {
            XCTAssertEqual(LedgerMarkdown.linkedFilePaths(in: text), [], text)
        }
        XCTAssertThrowsError(try read(unsafe))
        for url in [report, completed, withdrawn] { XCTAssertNoThrow(try read(url)) }
        let entry = try XCTUnwrap(goal.ledgerEntries?.last(where: { $0.body.contains(report.absoluteString) }))
        let index = try XCTUnwrap(s.c.state.goals?.firstIndex(where: { $0.id == goal.id }))
        let entryIndex = try XCTUnwrap(goal.ledgerEntries?.firstIndex(where: { $0.id == entry.id }))
        s.c.state.goals?[index].ledgerEntries?[entryIndex].deletedAt = Date() // A tombstone with its old body.
        try s.c.completeHumanAction(goal.id, action: action)
        let updated = try XCTUnwrap(s.c.state.goals?[index])
        _ = try s.c.updateGoal(managerID: s.lead.id, args: [
            "goal_id": goal.id, "expected_revision": updated.revision, "work_state": "human", "human_actions": ["A replacement action"],
        ])
        for url in [report, completed, withdrawn] {
            XCTAssertThrowsError(try read(url), url.path) {
                XCTAssertEqual(($0 as? HostAPI.Failure)?.code, HostAPI.ErrorCode.notFound.rawValue)
            }
        }
        // An older saved goal can still retain action text after being marked done.
        s.c.state.goals?[index].status = "done"
        s.c.state.goals?[index].humanActions = [action]
        XCTAssertThrowsError(try read(completed))
    }

    func testLinkedFilesMacUsesUpgradeAndOfflineMessagesForOldHosts() async throws {
        let s = try fixture(), link = Link()
        s.service.withheldFeatures = [HostAPI.Feature.linkedFiles.rawValue]
        let host = remote(s, link, cache: s.root.appendingPathComponent("client-cache"))
        func failure() async -> String {
            do {
                _ = try await host.fetchLinkedFile(goalID: s.goal.id, path: "/example.txt")
                XCTFail("unsupported")
                return ""
            } catch { return error.localizedDescription }
        }
        let offline = await failure()
        XCTAssertEqual(offline, "The host is offline.")
        host.start(); defer { host.stop() }
        await eventually("old host connected") { host.link == .connected }
        XCTAssertTrue(host.hello?.supports(.artifactFiles) == true)
        XCTAssertFalse(host.hello?.supports(.linkedFiles) == true)
        let upgrade = await failure()
        XCTAssertEqual(upgrade, "Update ymuxd to open file links from this host.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(host.filesDirectory).appendingPathComponent("linked-files").path))
    }

    func testLinkedFilesKeepVersionOneAttachmentPayloadCompatible() async throws {
        let s = try fixture()
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="))
        let markdown = try LedgerAttachments.storePNG(png, directory: try s.c.goalLedgerAttachmentDirectory(s.goal.id), namespace: s.goal.id)
        let path = try XCTUnwrap(LedgerMarkdown.attachmentTargets(in: markdown).first)
        let report = try linkedFileTestRoot(s).appendingPathComponent("file.txt")
        try Data("hello".utf8).write(to: report)
        try post(s, "\(markdown)\n\n[Report](\(report.absoluteString))")
        let link = Link()
        let connection = try link.connector(s.service)("")
        defer { connection.stop() }
        let client = HostClient(timeout: 5)
        try await client.connect(connection.connection, client: "protocol 1", protocols: [1])
        let hello = await client.hello
        XCTAssertEqual(hello?.protocol, 1)
        XCTAssertTrue(hello?.supports(.linkedFiles) == true)
        let old = try await client.attachment(goalID: s.goal.id, path: path)
        XCTAssertEqual(old, png)
        let linked = try await client.linkedFile(goalID: s.goal.id, url: report)
        XCTAssertEqual(linked, Data("hello".utf8))
    }

    func testAPastedImageInARemoteReplyIsSentAsAnAttachment() async throws {
        let s = try fixture()
        let link = Link(), cache = s.root.appendingPathComponent("client-cache")
        let host = remote(s, link, cache: cache)
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected }
        // The Mac's paste writes into the host's mirror and links it in the reply.
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="))
        let markdown = try LedgerAttachments.storePNG(png, directory: try host.goalLedgerAttachmentDirectory(s.goal.id), namespace: s.goal.id)
        let name = try XCTUnwrap(LedgerMarkdown.attachmentTargets(in: markdown).first?.split(separator: "/").last.map(String.init))
        try host.postGoalLedgerReply(s.goal.id, text: "Look\n\n" + markdown, action: nil)
        await eventually("the reply on the host") { s.c.state.goals?.first { $0.id == s.goal.id }?.ledgerEntries?.last?.authorID == "human" }
        let body = try XCTUnwrap(s.c.state.goals?.first { $0.id == s.goal.id }?.ledgerEntries?.last?.body)
        XCTAssertTrue(body.hasPrefix("Look"), body)
        XCTAssertFalse(body.contains(name), "the Mac's local name is replaced by the host's")
        let stored = try XCTUnwrap(LedgerMarkdown.attachmentTargets(in: body).first)
        let directory = try XCTUnwrap(s.c.goalLedgerURL(s.goal.id)).deletingLastPathComponent()
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(LedgerMarkdown.attachmentFile(try XCTUnwrap(LedgerMarkdown.attachmentURL(stored)), directory: directory))), png)
    }

    /// #348: file links and PNGs use the same archive and lead-delivery path as local replies.
    func testRemoteFilesAndImagesRoundTripIncludingActionRepliesAndDownloads() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link, cache: s.root.appendingPathComponent("cache"))
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected }
        host.watch(s.goal.id)
        let directory = try host.goalLedgerAttachmentDirectory(s.goal.id)
        let bytes = Data("private word: AZURE348".utf8)
        let file = try LedgerAttachments.storeFile(bytes, named: "notes.txt", directory: directory, namespace: s.goal.id)
        let pdfData = Data("%PDF-1.4\nfixture\n%%EOF".utf8)
        let pdf = try LedgerAttachments.storeFile(pdfData, named: "report.pdf", directory: directory, namespace: s.goal.id)
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
        let image = try LedgerAttachments.storePNG(png, directory: directory, namespace: s.goal.id)
        let hidden = try LedgerAttachments.storeFile(Data(), named: ".env", directory: directory, namespace: s.goal.id)
        let originalTargets = LedgerMarkdown.attachmentTargets(in: [file, pdf, image, hidden].joined(separator: "\n"))
        try host.postGoalLedgerReply(s.goal.id, text: "Read these\n\n" + [file, pdf, image, hidden].joined(separator: "\n\n"), action: "Book Friday")
        await eventually("action reply") { host.queue.isEmpty && s.c.goalLedger(s.goal.id).contains { $0.authorID == "human" } }
        let entry = try XCTUnwrap(s.c.goalLedger(s.goal.id).last { $0.authorID == "human" })
        XCTAssertFalse(s.c.state.goals!.first!.humanActions.contains("Book Friday"))
        let targets = LedgerMarkdown.attachmentTargets(in: entry.body)
        XCTAssertEqual(targets.count, 4)
        XCTAssertTrue(originalTargets.allSatisfy { !entry.body.contains($0) }, "local-only links must be replaced")
        let hostDirectory = try s.c.goalLedgerAttachmentDirectory(s.goal.id)
        let paths = LedgerMarkdown.attachmentPaths(in: entry.body, directory: hostDirectory)
        XCTAssertEqual(paths.count, 4)
        XCTAssertEqual(try paths.map { try Data(contentsOf: URL(fileURLWithPath: $0.path)) }, [bytes, pdfData, png, Data()])
        let delivered = Coordinator.withAttachmentPaths(entry.body, directory: hostDirectory)
        for path in paths { XCTAssertTrue(delivered.contains(path.path), "the lead receives the host's absolute file paths") }
        // A second Mac starts without any local copies. File paths have four components (#325).
        let reader = remote(s, Link(), cache: s.root.appendingPathComponent("reader"))
        reader.start(); defer { reader.stop() }
        await eventually("reader") { reader.link == .connected }
        for (target, expected) in zip(targets, [bytes, pdfData, png, Data()]) {
            let fetched = await reader.fetchAttachment(goalID: s.goal.id, path: target)
            XCTAssertTrue(fetched, target)
            let local = try XCTUnwrap(LedgerMarkdown.attachmentFile(try XCTUnwrap(LedgerMarkdown.attachmentURL(target)), directory: try XCTUnwrap(reader.filesDirectory)))
            XCTAssertEqual(try Data(contentsOf: local), expected)
        }
    }

    func testOldHostsRejectFilesBeforeQueueingAndStillAcceptPNGsWhenSupported() async throws {
        for supportsPNG in [false, true] {
            let s = try fixture(), link = Link()
            s.service.withheldFeatures = [HostAPI.Feature.fileAttachments.rawValue]
            if !supportsPNG { s.service.withheldFeatures.insert(HostAPI.Feature.attachments.rawValue) }
            let host = remote(s, link, cache: s.root.appendingPathComponent("cache"))
            host.start(); defer { host.stop() }
            await eventually("connected") { host.link == .connected }
            let directory = try host.goalLedgerAttachmentDirectory(s.goal.id)
            let file = try LedgerAttachments.storeFile(Data("hello".utf8), named: "hello.txt", directory: directory, namespace: s.goal.id)
            let text = "Keep my words\n\n" + file
            host.stageGoalLedgerDraft(s.goal.id, draft: GoalLedgerDraft(text: text))
            XCTAssertThrowsError(try host.postGoalLedgerReply(s.goal.id, text: text, action: nil)) {
                XCTAssertTrue($0.localizedDescription.contains(supportsPNG ? "only PNG" : "doesn't support attachments"), $0.localizedDescription)
            }
            XCTAssertEqual(host.goalLedgerDraft(s.goal.id).text, text)
            XCTAssertTrue(host.queue.isEmpty)
            let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
            let image = try LedgerAttachments.storePNG(png, directory: directory, namespace: s.goal.id)
            if supportsPNG {
                try host.postGoalLedgerReply(s.goal.id, text: image, action: nil)
                await eventually("PNG accepted") { host.queue.isEmpty && s.c.goalLedger(s.goal.id).contains { $0.authorID == "human" } }
            } else { XCTAssertThrowsError(try host.postGoalLedgerReply(s.goal.id, text: image, action: nil)) }
            try host.postGoalLedgerReply(s.goal.id, text: "Plain follow-up", action: nil)
            await eventually("plain follow-up") { host.queue.isEmpty && s.c.goalLedger(s.goal.id).contains { $0.body == "Plain follow-up" } }
        }
    }

    func testRemoteAttachmentLimitsAndMissingFilesKeepTheDraftAndQueueEmpty() async throws {
        let s = try fixture(), link = Link()
        let host = remote(s, link, cache: s.root.appendingPathComponent("cache"))
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected }
        let directory = try host.goalLedgerAttachmentDirectory(s.goal.id)
        let huge = try LedgerAttachments.storeFile(Data(repeating: 1, count: HostAPI.Attachment.maximumTotalBytes + 1), named: "huge.bin", directory: directory, namespace: s.goal.id)
        let many = try (0..<21).map { try LedgerAttachments.storeFile(Data([1]), named: "\($0).txt", directory: directory, namespace: s.goal.id) }.joined(separator: "\n")
        let missing = "[gone.txt](assets/\(s.goal.id)/missing/gone.txt)"
        for text in [huge, many, missing] {
            host.stageGoalLedgerDraft(s.goal.id, draft: GoalLedgerDraft(text: text))
            XCTAssertThrowsError(try host.postGoalLedgerReply(s.goal.id, text: text, action: nil))
            XCTAssertEqual(host.goalLedgerDraft(s.goal.id).text, text)
            XCTAssertTrue(host.queue.isEmpty)
        }
    }

    func testRefusedRemoteAttachmentRestoresAndAnnouncesDraftWithoutPoisoningFollowUps() async throws {
        let s = try fixture(), link = Link()
        let cache = s.root.appendingPathComponent("cache")
        let host = remote(s, link, cache: cache)
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected }
        var failures: [String] = [], restored: [String] = []
        host.onCommandFailed = { failures.append($0) }
        host.onReplyDraftRestored = { restored.append($0) }
        let file = try LedgerAttachments.storeFile(Data("keep me".utf8), named: "keep.txt", directory: try host.goalLedgerAttachmentDirectory(s.goal.id), namespace: s.goal.id)
        // Queue against a current host, then downgrade its advertised capabilities before reconnect.
        link.up = false; link.cut()
        await eventually("offline") { if case .offline = host.link { return true }; return false }
        let text = "Original words\n\n" + file
        try host.postGoalLedgerReply(s.goal.id, text: text, action: nil)
        host.stageGoalLedgerDraft(s.goal.id, draft: GoalLedgerDraft(text: "New unsent thought"))
        s.service.withheldFeatures = [HostAPI.Feature.fileAttachments.rawValue]
        link.up = true; host.reconnectNow()
        await eventually("failed once and queue drained") { failures.count == 1 && host.queue.isEmpty }
        XCTAssertEqual(restored, [s.goal.id])
        XCTAssertTrue(failures[0].contains("PNG"), failures[0])
        XCTAssertEqual(host.goalLedgerDraft(s.goal.id).text, text + "\n\nNew unsent thought")
        await host.save()
        let reopened = remote(s, Link(), cache: cache)
        XCTAssertEqual(reopened.goalLedgerDraft(s.goal.id).text, text + "\n\nNew unsent thought")
        try host.postGoalLedgerReply(s.goal.id, text: "Clean follow-up", action: nil)
        await eventually("clean reply reached host") { host.queue.isEmpty && s.c.goalLedger(s.goal.id).contains { $0.body == "Clean follow-up" } }
        XCTAssertEqual(failures.count, 1, "the previous attachment is never retried")
        XCTAssertFalse(s.c.goalLedger(s.goal.id).contains { $0.body.contains("Original words") })
    }
}
