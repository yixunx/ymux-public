import XCTest
import YmuxProtocol
@testable import YmuxCore

@MainActor final class SideGoalTests: XCTestCase {
    private let choice = ModelChoice(provider: .codex, model: "fixture-model", effort: "low")

    private func fixture(_ root: URL) throws -> Coordinator {
        for project in ["Alpha", "Beta", "0_meta"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/" + project), withIntermediateDirectories: true)
        }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path
        c.state.settings.executable = root.appendingPathComponent("offline").path
        c.discoverProjects()
        c.state.settings.metaProject = try XCTUnwrap(c.projects.first { $0.name == "0_meta" }).id
        c.state.settings.modelCatalog = [ModelCapability(provider: .codex, model: choice.model, name: "Fixture model", efforts: ["low"], defaultEffort: "low", isDefault: true)]
        return c
    }

    private func origin(_ c: Coordinator) throws -> (Goal, Session, Session) {
        let alpha = try XCTUnwrap(c.projects.first { $0.name == "Alpha" })
        let beta = try XCTUnwrap(c.projects.first { $0.name == "Beta" })
        var manager = Session(projectID: c.state.settings.metaProject, title: "Goal manager", workspace: c.state.settings.metaProject, manager: true)
        manager.threadID = "manager-thread"
        var lead = Session(projectID: alpha.id, title: "Original lead", workspace: alpha.path, manager: true)
        lead.parentID = manager.id
        lead.threadID = "original-thread"
        var goal = Goal(managerID: lead.id, title: "Plan [Alpha]")
        goal.projectIDs = [alpha.id, beta.id]; goal.automaticOwner = true; goal.originManagerID = manager.id
        goal.coordinatorGeneration = 1
        lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1
        c.initializeLedger(&goal)
        c.state.goals = [goal]; c.state.sessions = [manager, lead]
        return (goal, lead, manager)
    }

    private func call(_ c: Coordinator, _ s: Session, _ args: Object, name: String = "ymux_update_goal", callID: String = UUID().uuidString) async -> Object {
        await c.executeTool(id: 1, params: ["threadId": s.threadID, "callId": callID, "tool": name, "arguments": args])
    }

    private func result(_ response: Object) throws -> Object {
        let body = (response["contentItems"] as? [Object])?.first?["text"] as? String ?? ""
        XCTAssertEqual(response["success"] as? Bool, true, body)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? Object)
    }

    private func waitFor(_ label: String, timeout: TimeInterval = 10, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(predicate(), "Timed out waiting for " + label)
    }

    func testLeadCreatesTopLevelSideGoalAndProvisionsIndependentOwner() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let (source, lead, manager) = try origin(c)
        let peer = try WebSocketFixture(threadLifecycle: true)
        defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")

        let callID = UUID().uuidString
        let args: Object = ["title": "Draft [release] notes", "detail": "Prepare a separate draft.", "provider": "codex", "model": choice.model, "effort": choice.effort, "background": true]
        let response = await call(c, lead, args, callID: callID)
        let info = try result(response)
        let made = try XCTUnwrap(c.state.goals?.first { $0.id == info["id"] as? String })
        XCTAssertNil(made.parentGoalID); XCTAssertEqual(made.spunOffFrom, source.id)
        XCTAssertEqual(made.projectIDs, [lead.projectID]); XCTAssertEqual(made.ownerModelChoice, choice)
        XCTAssertEqual(made.originManagerID, manager.id); XCTAssertEqual(made.background, true)
        XCTAssertEqual(info["goal_link"] as? String, made.discussionLink)
        XCTAssertEqual(info["link_posted"] as? Bool, true)
        XCTAssertNil(info["note"])
        let sourceRow = try XCTUnwrap(c.goalLedger(source.id).last)
        XCTAssertEqual(sourceRow.authorID, "ymux")
        XCTAssertEqual(sourceRow.body, "Opened side goal \(made.discussionLink).")
        XCTAssertEqual(c.goalLedger(made.id).last?.body, "Spun off from \(source.discussionLink).")
#if canImport(Darwin)
        XCTAssertTrue(LedgerMarkdown.inline(sourceRow.body).contains(#"href="ymux://goal?id="# + made.id))
#endif
        XCTAssertEqual(LedgerMarkdown.goalID(try XCTUnwrap(URL(string: "ymux://goal?id=" + made.id))), made.id)

        let repeated = await call(c, lead, args, callID: callID)
        XCTAssertEqual(try result(repeated)["id"] as? String, made.id)
        XCTAssertEqual(c.state.goals?.count, 2)
        XCTAssertEqual(c.goalLedger(source.id).filter { $0.body == sourceRow.body }.count, 1)
        try await waitFor("the new lead's initial turn") { c.state.receipts.contains { $0.operation == "turn/start" && $0.state == "Accepted" } }
        let current = try XCTUnwrap(c.state.goals?.first { $0.id == made.id })
        let owner = try XCTUnwrap(c.goalOwner(current))
        XCTAssertNotEqual(owner.id, lead.id)
        XCTAssertEqual(owner.coordinatorGoalID, made.id); XCTAssertEqual(owner.projectID, lead.projectID)
        XCTAssertEqual(c.state.receipts.map(\.sessionID), [owner.id], "The goal manager wasn't dispatched")
        let saved = try StoreReadback.snapshot(c.directory.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(saved.goals?.first { $0.id == made.id }?.spunOffFrom, source.id)
        XCTAssertEqual(saved.goals?.first { $0.id == source.id }?.ledgerEntries?.last, sourceRow)
    }

    /// #423: a side goal takes description, as a goal the goal manager creates does; detail still works.
    func testSideGoalTakesDescription() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { try? FileManager.default.removeItem(at: root) }
        let (_, lead, _) = try origin(c)
        let info = try result(await call(c, lead, ["title": "Side", "description": "The whole side request."]))
        let made = try XCTUnwrap(c.state.goals?.first { $0.id == info["id"] as? String })
        XCTAssertEqual(made.detail, "The whole side request.")
        XCTAssertEqual(c.goalLedger(made.id).first?.body, "The whole side request.")
        let refused = await call(c, lead, ["title": "Side", "description": "x", "work_state": "human"])
        let text = string(((refused["contentItems"] as? [Object]) ?? []).first?["text"])
        XCTAssertEqual(refused["success"] as? Bool, false)
        XCTAssertTrue(text.contains("takes only title, description (or detail)") && text.contains("Not accepted here: work_state"), text)
    }

    func testExplicitEmptyProjectsUseRoutingLeadAndRoutingInstructions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let (_, lead, _) = try origin(c)
        let routing = "Route release work to Beta."
        try c.setGoalRoutingInstructions(routing)
        let log = root.appendingPathComponent("provider.jsonl")
        let peer = try WebSocketFixture(threadLifecycle: true, payloadLog: log)
        defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")

        let info = try result(await call(c, lead, ["title": "Needs routing", "detail": "Release work", "project_ids": [String]()]))
        let id = try XCTUnwrap(info["id"] as? String)
        try await waitFor("the routing lead's initial turn") { c.state.receipts.contains { $0.operation == "turn/start" && $0.state == "Accepted" } }
        let goal = try XCTUnwrap(c.state.goals?.first { $0.id == id })
        XCTAssertEqual(goal.projectIDs, [])
        let router = try XCTUnwrap(c.goalOwner(goal))
        XCTAssertEqual(router.projectID, c.state.settings.metaProject)
        // It's told to read them with its guide, from the first prompt (#464).
        let sent = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(sent.contains("topic goal_routing before you choose the goal's project"), sent)
        let guide = await c.executeTool(id: 1, params: ["threadId": router.threadID, "callId": "guide", "tool": "ymux_guide", "arguments": ["topic": "goal_routing"]])
        XCTAssertTrue(jsonText(guide).contains(routing), "and reads the user's instructions there")
        let beta = try XCTUnwrap(c.projects.first { $0.name == "Beta" })
        let routed = try result(await call(c, router, ["goal_id": id, "expected_revision": goal.revision, "project_ids": [beta.id]]))
        XCTAssertEqual(routed["project_ids"] as? [String], [beta.id])
        XCTAssertEqual(routed["owner_replacement_pending"] as? Bool, true)
    }

    func testLeadCannotCreateSubgoalOrManagerOrChangeAnotherGoal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { try? FileManager.default.removeItem(at: root) }
        let (source, lead, manager) = try origin(c)
        var other = Goal(managerID: manager.id, title: "Other goal")
        other.projectIDs = [lead.projectID]; c.state.goals?.append(other)
        var worker = Session(projectID: lead.projectID, title: "Worker", workspace: lead.workspace)
        worker.parentID = lead.id
        worker.threadID = "worker-thread"; worker.goalID = source.id; c.state.sessions.append(worker)
        let creation: Object = ["title": "New", "detail": "Requested work"]
        for args in [
            creation.merging(["parent_goal_id": other.id]) { $1 },
            creation.merging(["goal_id": other.id, "expected_revision": other.revision]) { $1 },
            creation.merging(["project_ids": ""]) { $1 },
            creation.merging(["provider": "codex", "model": choice.model, "effort": "unsupported"]) { $1 },
        ] {
            let reply = await call(c, lead, args)
            XCTAssertEqual(reply["success"] as? Bool, false, jsonText(reply))
        }
        let workerReply = await call(c, worker, creation)
        XCTAssertEqual(workerReply["success"] as? Bool, false, jsonText(workerReply))
        for name in ["ymux_start_manager", "ymux_set_goal_parent", "ymux_replace_goal_owner"] {
            let reply = await call(c, lead, ["goal_id": other.id], name: name)
            XCTAssertEqual(reply["success"] as? Bool, false, jsonText(reply))
        }
        let sent = await call(c, lead, ["session_id": manager.id, "message": "FYI"], name: "ymux_send_message")
        XCTAssertEqual(sent["success"] as? Bool, true, jsonText(sent))
        XCTAssertEqual(c.state.goals?.count, 2)
        XCTAssertEqual(c.state.sessions.count, 3)
        XCTAssertEqual(c.state.goals?.last, other)

        let normal = try result(await call(c, manager, ["title": "Manager-created goal", "detail": "Ordinary goal", "project_ids": [lead.projectID]]))
        XCTAssertNil(normal["spun_off_from"])
        XCTAssertEqual(normal["goal_link"] as? String, "[Manager-created goal](ymux://goal?id=\(string(normal["id"])))")  // #478
    }

    func testRemoteLeadCreatesOnItsHostAndWorkspaceSyncsBothLinks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mac = try fixture(root.appendingPathComponent("mac")), server = try fixture(root.appendingPathComponent("server"))
        defer { server.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let (source, lead, _) = try origin(server)
        let service = HostService(model: server, hostName: "private-fixture", ymuxVersion: "test")
        let pipe = MemoryPipe()
        service.serve(pipe.host, caller: .human(via: "test"))
        let remote = RemoteHost(config: RemoteHostConfig(id: "private-fixture", name: "Private fixture", command: "fixture"), cacheDirectory: nil, baseSettings: { Settings() }, connector: { _ in
            RemoteLink(connection: pipe.client, stop: { pipe.client.close() }, diagnostics: { "" })
        })
        try remote.shareNewGoalDraft(with: mac)
        remote.start(); defer { remote.stop() }
        try await waitFor("remote source goal and feature") { remote.view.goalLedger(source.id).map(\.id) == server.goalLedger(source.id).map(\.id) && remote.canCreateSideGoal }

        let peer = try WebSocketFixture(threadLifecycle: true)
        defer { withExtendedLifetime(peer) {} }
        try await server.client.connect(endpoint: peer.endpoint, token: "fixture")
        let info = try result(await call(server, lead, ["title": "Remote side goal", "detail": "Remains on this host"]))
        let id = try XCTUnwrap(info["id"] as? String)
        try await waitFor("the remote side goal and lead") {
            remote.view.state.goals?.contains { $0.id == id && !$0.managerID.isEmpty } == true &&
                remote.view.goalLedger(source.id).last?.body.contains("ymux://goal?id=" + id) == true
        }
        let goal = try XCTUnwrap(remote.view.state.goals?.first { $0.id == id })
        XCTAssertEqual(goal.spunOffFrom, source.id); XCTAssertNil(goal.parentGoalID)
        XCTAssertEqual(remote.view.goalLedger(id).last?.body, "Spun off from \(source.discussionLink).")
        XCTAssertEqual(server.goalOwner(try XCTUnwrap(server.state.goals?.first { $0.id == id }))?.id, goal.managerID)
        XCTAssertTrue(mac.state.goals?.isEmpty ?? true)

        // The user's menu uses the same host, with the Mac's own draft.
        try mac.ui.openNewSideGoal(from: source.id, projectIDs: server.goalProjectIDs(source))
        var draft = mac.newGoalDraft(); draft.title = "Manual remote side goal"; draft.workState = "human"; draft.humanAction = "Review"
        XCTAssertEqual(draft.project, source.projectIDs?.first)
        XCTAssertEqual(draft.additional, Set(source.projectIDs?.dropFirst() ?? []))
        mac.stageNewGoalDraft(draft)
        let manual = try remote.createGoal(from: draft)
        try await waitFor("the remote composer's result") { mac.newGoalDraft().isEmpty && remote.view.goalLedger(manual.id).count > 1 }
        XCTAssertEqual(server.state.goals?.first { $0.id == manual.id }?.spunOffFrom, source.id)
        let replay = HostAPI.NewGoal(title: manual.title, requestID: manual.id, spunOffFrom: source.id)
        XCTAssertTrue(try service.create(replay).duplicate)
        XCTAssertEqual(server.goalLedger(source.id).filter { $0.body.contains(manual.id) }.count, 1)
        XCTAssertThrowsError(try service.create(HostAPI.NewGoal(title: manual.title, requestID: manual.id)))
    }

    func testLocalSideGoalDraftPrefillsProjectsAndPreservesExistingDraft() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { try? FileManager.default.removeItem(at: root) }
        let (source, _, _) = try origin(c)
        var prior = NewGoalDraft(); prior.title = "Unfinished ordinary goal"; c.stageNewGoalDraft(prior)
        try c.ui.openNewSideGoal(from: source.id, projectIDs: c.goalProjectIDs(source))
        var draft = c.newGoalDraft()
        XCTAssertEqual(draft.spunOffFrom, source.id)
        XCTAssertEqual(draft.project, source.projectIDs?.first)
        XCTAssertEqual(draft.additional, Set(source.projectIDs?.dropFirst() ?? []))
        XCTAssertEqual(c.state.recoveredNewGoalDrafts?[prior.id]?.draft, prior)
        draft.title = "Manual side goal"; draft.workState = "human"; draft.humanAction = "Review"
        c.stageNewGoalDraft(draft)
        try c.ui.openNewSideGoal(from: source.id, projectIDs: c.goalProjectIDs(source))
        XCTAssertEqual(c.newGoalDraft(), draft)
        let made = try c.createGoal(from: draft)
        XCTAssertEqual(made.spunOffFrom, source.id); XCTAssertNil(made.parentGoalID)
        XCTAssertTrue(c.goalLedger(source.id).last?.body.contains(made.id) == true)
        XCTAssertTrue(c.goalLedger(made.id).last?.body.contains(source.id) == true)
        XCTAssertTrue(c.newGoalDraft().isEmpty)
    }

    /// #398: New goal beside an Inbox item starts a side goal draft without asking for the New Goal
    /// page, and × makes it an ordinary goal, keeping what was written and its projects.
    func testASideGoalDraftBesideAnInboxItemCanBecomeAnOrdinaryGoal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { try? FileManager.default.removeItem(at: root) }
        let (source, _, _) = try origin(c)
        let requests = c.ui.newGoalRequest
        try c.ui.startNewSideGoal(from: source.id, projectIDs: c.goalProjectIDs(source))
        XCTAssertEqual(c.ui.newGoalRequest, requests, "the page isn't asked for")
        var draft = c.newGoalDraft()
        XCTAssertEqual(draft.spunOffFrom, source.id)
        draft.title = "Fix it in the SDK"; c.stageNewGoalDraft(draft)
        try c.ui.detachNewSideGoal()
        let plain = c.newGoalDraft()
        XCTAssertNil(plain.spunOffFrom)
        XCTAssertEqual(plain.title, "Fix it in the SDK"); XCTAssertEqual(plain.id, draft.id)
        XCTAssertEqual(plain.project, draft.project); XCTAssertEqual(plain.additional, draft.additional)
        let made = try c.createGoal(from: plain)
        XCTAssertNil(made.spunOffFrom)
        XCTAssertFalse(c.goalLedger(source.id).contains { $0.body.contains(made.id) }, "an ordinary goal isn't linked from the item's goal")
        try c.ui.detachNewSideGoal()
        XCTAssertTrue(c.newGoalDraft().isEmpty, "nothing to detach is fine")
    }

    func testSideGoalDraftStructuralChangesNotifyHostObservers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { try? FileManager.default.removeItem(at: root) }
        let (source, _, _) = try origin(c)
        var notifications = 0
        let sub = c.objectWillChange.sink { _ in notifications += 1 }
        defer { sub.cancel() }

        try c.ui.startNewSideGoal(from: source.id, projectIDs: c.goalProjectIDs(source))
        XCTAssertEqual(notifications, 1, "starting a side-goal draft should notify .host observers")

        var draft = c.newGoalDraft()
        draft.title = "Draft typing"
        c.stageNewGoalDraft(draft)
        XCTAssertEqual(notifications, 1, "typing in the draft must not spam workspace observers")

        try c.ui.detachNewSideGoal()
        XCTAssertEqual(notifications, 2, "detaching a side-goal draft should notify .host observers")
        XCTAssertNil(c.newGoalDraft().spunOffFrom)

        try c.discardNewGoalDraft()
        XCTAssertEqual(notifications, 3, "discarding a draft should notify .host observers")
        XCTAssertTrue(c.newGoalDraft().isEmpty)
    }

    /// #398: an Inbox item's goal on a remote host. This Mac owns the draft; the remote host makes
    /// the side goal on its own host, next to its source, and both discussions link to each other.
    /// A host whose ymux can't make side goals gets an ordinary draft, and the user is told why.
    private func remoteFixture(_ c: Coordinator, root: URL, sideGoals: Bool) async throws -> (RemoteHost, HostService, Coordinator) {
        let mac = try Coordinator(directory: root.appendingPathComponent("mac"))
        let service = HostService(model: c, hostName: "fixture", ymuxVersion: "new")
        if !sideGoals { service.withheldFeatures = [HostAPI.Feature.goalSideGoals.rawValue] }
        let pipe = MemoryPipe()
        service.serve(pipe.host, caller: .human(via: "test"))
        let host = RemoteHost(config: RemoteHostConfig(id: "remote", name: "Work Mac", command: "fixture"), cacheDirectory: nil, baseSettings: { Settings() }, connector: { _ in
            RemoteLink(connection: pipe.client, stop: { pipe.client.close() }, diagnostics: { "" })
        })
        host.start()
        try await waitFor("hello") { host.link == .connected }
        try host.shareNewGoalDraft(with: mac)
        return (host, service, mac)
    }

    func testNewGoalBesideARemoteItemIsASideGoalOnItsHostLinkedBothWays() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { try? FileManager.default.removeItem(at: root) }
        let (source, _, _) = try origin(c)
        let (host, service, mac) = try await remoteFixture(c, root: root, sideGoals: true); defer { host.stop() }
        // `serve` holds the service weakly.
        defer { withExtendedLifetime(service) {} }
        try await waitFor("the remote goal") { host.view.state.goals?.contains { $0.id == source.id } == true }
        let remote = try XCTUnwrap(host.view.state.goals?.first { $0.id == source.id })
        XCTAssertNil(try mac.ui.startNewGoal(besideGoal: source.id, projectIDs: host.view.goalProjectIDs(remote), on: host))
        var draft = mac.newGoalDraft()
        XCTAssertEqual(draft.spunOffFrom, source.id)
        XCTAssertNil(host.newGoalCreationBlocker(draft))
        draft.title = "Fix it in the SDK"; host.stageNewGoalDraft(draft)
        var refused: [String] = []
        host.onCommandFailed = { refused.append($0) }
        _ = try host.createGoal(from: draft)
        try await waitFor("the side goal on the host") { !refused.isEmpty || c.state.goals?.contains { $0.title == "Fix it in the SDK" } == true }
        XCTAssertEqual(refused, [], "the host took it")
        let side = try XCTUnwrap(c.state.goals?.first { $0.title == "Fix it in the SDK" })
        XCTAssertEqual(side.spunOffFrom, source.id); XCTAssertNil(side.parentGoalID)
        XCTAssertTrue(c.goalLedger(source.id).contains { $0.body.contains(side.id) }, "the source's discussion links the side goal")
        XCTAssertTrue(c.goalLedger(side.id).contains { $0.body.contains(source.id) }, "the side goal's discussion links its source")
        XCTAssertTrue(mac.state.goals?.isEmpty ?? true, "nothing is made on this Mac")
        // This Mac's own goal: a side goal too, nothing to say.
        XCTAssertNil(try mac.ui.startNewGoal(besideGoal: "local-goal", projectIDs: [], on: mac))
        XCTAssertEqual(mac.newGoalDraft().spunOffFrom, "local-goal")
    }

    func testNewGoalBesideAnItemOnAnOlderHostIsAnOrdinaryGoalAndSaysWhy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { try? FileManager.default.removeItem(at: root) }
        let (source, _, _) = try origin(c)
        let (host, service, mac) = try await remoteFixture(c, root: root, sideGoals: false); defer { host.stop() }
        defer { withExtendedLifetime(service) {} }
        XCTAssertFalse(host.canCreateSideGoal)
        // A side goal draft left for this goal (from its ⋯ menu) becomes ordinary too, keeping its text.
        try mac.ui.startNewSideGoal(from: source.id, projectIDs: [])
        var left = mac.newGoalDraft(); left.title = "Keep me"; mac.stageNewGoalDraft(left)
        let note = try mac.ui.startNewGoal(besideGoal: source.id, projectIDs: [], on: host)
        XCTAssertEqual(note, "Not a side goal: update ymux on Work Mac to link it to its goal.")
        let draft = mac.newGoalDraft()
        XCTAssertNil(draft.spunOffFrom); XCTAssertEqual(draft.title, "Keep me")
        XCTAssertNil(host.newGoalCreationBlocker(draft), "nothing stops an ordinary goal")
    }

    func testOldGoalAndWirePayloadsDecodeAndOldHostRejectsSideGoalDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { try? FileManager.default.removeItem(at: root) }
        let (goal, _, _) = try origin(c)
        let legacyGoal = try JSONEncoder().encode(goal)
        XCTAssertFalse(String(decoding: legacyGoal, as: UTF8.self).contains("spunOffFrom"))
        XCTAssertNil(try JSONDecoder().decode(Goal.self, from: legacyGoal).spunOffFrom)
        let oldWire = try HostJSON.encoder().encode(HostWorkspaceMapping.goal(goal))
        XCTAssertNil(try HostJSON.decoder().decode(HostAPI.WorkspaceGoal.self, from: oldWire).spunOffFrom)
        let oldCreate = HostAPI.NewGoal(title: "Ordinary", requestID: UUID().uuidString)
        XCTAssertNil(try HostJSON.decoder().decode(HostAPI.NewGoal.self, from: HostJSON.encoder().encode(oldCreate)).spunOffFrom)
        var newWire = HostWorkspaceMapping.goal(goal); newWire.spunOffFrom = UUID().uuidString
        struct OldReader: Decodable { let id: String; let title: String }
        XCTAssertEqual(try HostJSON.decoder().decode(OldReader.self, from: HostJSON.encoder().encode(newWire)).id, goal.id)

        let service = HostService(model: c, hostName: "old-fixture", ymuxVersion: "old")
        service.withheldFeatures = [HostAPI.Feature.goalSideGoals.rawValue]
        let pipe = MemoryPipe()
        service.serve(pipe.host, caller: .human(via: "test"))
        let host = RemoteHost(config: RemoteHostConfig(id: "old", name: "Old fixture", command: "fixture"), cacheDirectory: nil, baseSettings: { Settings() }, connector: { _ in
            RemoteLink(connection: pipe.client, stop: { pipe.client.close() }, diagnostics: { "" })
        })
        host.start(); defer { host.stop() }
        try await waitFor("old host hello") { host.link == .connected }
        XCTAssertFalse(host.canCreateSideGoal)
        var draft = NewGoalDraft(); draft.title = "Keep the draft"; draft.spunOffFrom = goal.id
        host.stageNewGoalDraft(draft)
        XCTAssertThrowsError(try host.createGoal(from: draft))
        XCTAssertThrowsError(try service.create(HostAPI.NewGoal(title: draft.title, requestID: UUID().uuidString, spunOffFrom: goal.id)))
        XCTAssertEqual(host.newGoalDraft(), draft); XCTAssertTrue(host.queue.isEmpty)
        XCTAssertFalse(try service.create(oldCreate).duplicate, "Older clients can still create ordinary goals")
    }
    private func failure(_ response: Object) -> String {
        XCTAssertEqual(response["success"] as? Bool, false, jsonText(response))
        return (response["contentItems"] as? [Object])?.first?["text"] as? String ?? ""
    }

    /// #393: a lead the user asked to hand its work to a new project was refused twice. An empty or
    /// null goal_id (what a model sends for "none") was answered "Use only your assigned goal_id".
    func testEmptyOrNullGoalIDOpensASideGoal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { try? FileManager.default.removeItem(at: root) }
        let (source, lead, _) = try origin(c)
        for (n, goalID) in [("empty", "" as Any), ("null", NSNull() as Any), ("blank", "  " as Any)] {
            let info = try result(await call(c, lead, ["goal_id": goalID, "title": "Side \(n)", "detail": "Requested work"]))
            let made = try XCTUnwrap(c.state.goals?.first { $0.id == info["id"] as? String })
            XCTAssertEqual(made.spunOffFrom, source.id, n); XCTAssertNil(made.parentGoalID, n)
            XCTAssertEqual(info["goal_link"] as? String, made.discussionLink, n)
        }
        XCTAssertEqual(c.state.goals?.count, 4)
    }

    /// #393: "hand this off as a new project" had no way to say so: omitting project_ids
    /// inherits the lead's project, [] only routes, and a lead can't create projects.
    func testNewProjectSideGoalAsksItsLeadToCreateOne() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let (_, lead, _) = try origin(c)
        let peer = try WebSocketFixture(threadLifecycle: true)
        defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        let info = try result(await call(c, lead, ["title": "Dictation app", "detail": "Build it in its own project", "new_project": true]))
        let made = try XCTUnwrap(c.state.goals?.first { $0.id == info["id"] as? String })
        XCTAssertEqual(made.projectIDs, []); XCTAssertEqual(made.newProjectRequested, true)
        XCTAssertTrue(c.goalInfo(made)["new_project_requested"] as? Bool == true)
        XCTAssertEqual(info["new_project_requested"] as? Bool, true)
        XCTAssertEqual(info["project_assignment_needed"] as? Bool, true)
        XCTAssertEqual(info["project_ids"] as? [String], [])
        try await waitFor("the new lead's first turn") { c.state.receipts.contains { $0.operation == "turn/start" && $0.state == "Accepted" } }
        let router = try XCTUnwrap(c.goalOwner(try XCTUnwrap(c.state.goals?.first { $0.id == made.id })))
        XCTAssertEqual(router.projectID, c.state.settings.metaProject)
        XCTAssertNoThrow(try c.validateCoordinatorTool(router, name: "ymux_create_project", args: ["name": "Dictation"]), "Its lead may create the project")
        let both = failure(await call(c, lead, ["title": "Both", "detail": "x", "new_project": true, "project_ids": [lead.projectID]]))
        XCTAssertTrue(both.contains("new_project") && both.contains("project_ids"), both)
        let wrongType = failure(await call(c, lead, ["title": "Typed", "detail": "x", "new_project": "yes"]))
        XCTAssertTrue(wrongType.contains("new_project"), wrongType)
        XCTAssertEqual(c.state.goals?.count, 2)
        XCTAssertTrue(Coordinator.sideGoalInstructions.contains("new_project"))
        let schema = try XCTUnwrap(Coordinator.goalTools.first { $0["name"] as? String == "ymux_update_goal" })
        XCTAssertNotNil(object(object(schema["inputSchema"])["properties"])["new_project"])
    }

    /// #393: a side goal refused for an extra field must say which one and what to do instead,
    /// and a lead told it can't create projects learns how to hand work to a new one.
    func testRefusedSideGoalSaysWhatToChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { try? FileManager.default.removeItem(at: root) }
        let (source, lead, manager) = try origin(c)
        let extra = failure(await call(c, lead, ["title": "Side", "detail": "Requested work", "ledger_message": "Opening it", "expected_revision": source.revision, "work_state": "agent"]))
        for word in ["ledger_message", "expected_revision", "work_state", "goal_id"] { XCTAssertTrue(extra.contains(word), word + ": " + extra) }
        XCTAssertTrue(extra.contains("separate"), extra)
        let long = failure(await call(c, lead, ["title": "Side", "detail": String(repeating: "x", count: 8001)]))
        XCTAssertTrue(long.contains("8001") && long.contains("8000") && long.contains("file"), long)
        let project = failure(await call(c, lead, ["name": "Dictation"], name: "ymux_create_project"))
        XCTAssertTrue(project.contains("new_project") && project.contains("ymux_update_goal"), project)
        XCTAssertEqual(c.state.goals?.count, 1)
        // Acknowledging inbox messages alongside is fine.
        let message = try c.sendMessage(from: manager.id, to: lead.id, text: "Go ahead")
        let info = try result(await call(c, lead, ["title": "Side", "detail": "Requested work", "acknowledge_ids": [string(message["message_id"])]]))
        XCTAssertNotNil(info["goal_link"])
        XCTAssertFalse(c.state.supervisorUpdates?.contains { $0.managerID == lead.id } == true)
        // The rule stays "only when the user asks", and names handing work to a new project as such a request.
        XCTAssertTrue(Coordinator.sideGoalInstructions.contains("explicitly asks"))
        XCTAssertTrue(Coordinator.sideGoalInstructions.contains("separate goal or project"))
    }

    /// A Claude lead's call arrives as Claude Code's whole `tool.call` event from a plugin before
    /// #395: its own keys must not make the side goal's strict argument check refuse it.
    func testAClaudeLeadsSideGoalIsntRefusedForTheHookEventsKeys() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try fixture(root); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let (_, lead, _) = try origin(c)
        let event: Object = ["tool": "mcp__ymux__ymux_update_goal", "tool_use_id": "toolu_1", "agentId": "a1", "requestMeta": ["k": "v"],
                             "title": "Hand off", "detail": "Keep it going in a new project."]
        // What happened before: the whole event as the arguments is refused, naming Claude Code's keys.
        let raw = await call(c, lead, event)
        XCTAssertEqual(raw["success"] as? Bool, false)
        XCTAssertTrue(((raw["contentItems"] as? [Object])?.first?["text"] as? String ?? "").contains("tool_use_id"))
        XCTAssertEqual(Set(Coordinator.toolArguments(event).keys), ["title", "detail"])
        let info = try result(await call(c, lead, Coordinator.toolArguments(event)))
        XCTAssertNotNil(c.state.goals?.first { $0.id == info["id"] as? String })
    }
}
