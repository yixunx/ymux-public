import XCTest
@testable import YmuxCore
import YmuxProtocol

/// The goal manager over the host API (#280): the phone's Manager tab reads the goal
/// manager and its discussion, keeps it current from events, sends messages and clears it.
@MainActor final class HostManagerTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    nonisolated(unsafe) private var peers: [WebSocketFixture] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = []; peers = [] }

    private func fixture(manager: Bool = true) async throws -> (Coordinator, HostService, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-manager-" + UUID().uuidString)
        roots.append(root)
        let c = try Coordinator(directory: root)
        var session = Session(projectID: "meta", title: "Goal manager", workspace: root.path, manager: true); session.threadID = "manager-thread"; session.activity = "Idle"
        if manager { c.state.sessions = [session] }
        let peer = try WebSocketFixture(threadLifecycle: true); peers.append(peer)
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        return (c, HostService(model: c, hostName: "test-host", ymuxVersion: "9.9.9"), session.id)
    }
    private func connected(_ service: HostService) async throws -> HostClient {
        let pipe = MemoryPipe(); pipes.append(pipe)
        service.serve(pipe.host, caller: .human(via: "test"))
        let client = HostClient(timeout: 5)
        try await client.connect(pipe.client)
        return client
    }
    private func until(_ what: String, _ done: () async -> Bool) async throws {
        for _ in 0..<750 { if await done() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("Timed out: \(what)")
    }
    private func outcome(_ client: HostClient, _ requestID: String) async throws -> HostClient.Outcome? {
        for _ in 0..<250 { if let outcome = await client.outcomes[requestID] { return outcome }; try await Task.sleep(nanoseconds: 20_000_000) }
        return nil
    }

    func testManagerRequestsBroadcastWhilePhaseStaysTheSame() async throws {
        let (c, service, id) = try await fixture()
        defer { c.client.disconnect() }
        let client = try await connected(service)
        let patterns = ["command(git log)", "command(tail)"]
        let suggestion: Object = ["id": "missing_segments", "pattern": "command(=git log | tail)", "patterns": patterns]
        c.attention.append(Attention(id: "a", wireID: 1, method: Attention.agyApproval,
                                     params: ["suggestions": [suggestion], "command": "git log | tail"], sessionID: id, generation: 0))
        try await until("first request") { await client.manager?.pendingRequests?.first?.suggestions?.first?.patterns == patterns }
        let q: Object = ["id": "q", "question": "Use this?", "options": [["label": "OK", "preview": "sample"]]]
        c.attention.append(Attention(id: "b", wireID: 2, method: "claude/requestUserInput",
                                     params: ["toolTitle": "Question", "questions": [q]], sessionID: id, generation: 0))
        try await until("second request") { await client.managers.first?.pendingRequests?.last?.questions?.first?.choices.first?.preview == "sample" }
        let state = await client.manager
        XCTAssertEqual(state?.pendingRequests?.map(\.id), ["a", "b"])
        service.withheldFeatures = [HostAPI.Feature.nativeApprovals.rawValue]
        XCTAssertNil(service.managerState()?.pendingRequests)
        service.withheldFeatures = []
        c.attention.removeFirst()
        try await until("first removed") { await client.manager?.pendingRequests?.map(\.id) == ["b"] }
        c.attention.removeAll()
        try await until("last removed") { await client.manager?.pendingRequests == nil }
    }

    func testTheClientReadsSendsAndClearsAndFollowsEvents() async throws {
        let (c, service, id) = try await fixture()
        defer { c.client.disconnect() }
        XCTAssertTrue(service.features.contains("managerDiscussion"))
        c.recordDiscussionUserMessage(id, text: "Earlier question")
        let client = try await connected(service)
        let manager = await client.manager, thread = await client.managerThread
        XCTAssertEqual(manager?.sessionID, id); XCTAssertEqual(manager?.running, false); XCTAssertNil(manager?.clearBlocker)
        XCTAssertEqual(thread?.entries.map(\.markdown), ["Earlier question"])

        // A message: its request ID is the entry's, and the discussion event brings it.
        let request = UUID().uuidString
        await client.send(.messageManager(HostAPI.ManagerMessage(text: "Plan my week", requestID: request)))
        guard case .done(let sent)? = try await outcome(client, request) else { return XCTFail("No outcome") }
        XCTAssertEqual(sent.outcome, "sent"); XCTAssertEqual(sent.entryID, request); XCTAssertFalse(sent.duplicate)
        XCTAssertEqual(c.managerDiscussion.last?.id, request)
        c.client.onNotification?("turn/completed", ["threadId": "manager-thread", "turn": ["id": "fixture-turn", "status": "completed", "items": [["type": "agentMessage", "text": "Here's the plan"]]]])
        try await until("the answer reaches the client") { await client.managerThread?.entries.first?.markdown == "Here's the plan" }
        let entries = await client.managerThread?.entries.map(\.kind)
        XCTAssertEqual(entries, ["message", "reply", "reply"], "newest first")
        // Resending the same request (a lost response) does nothing.
        let again = try await service.messageManager(HostAPI.ManagerMessage(text: "Plan my week", requestID: request))
        XCTAssertTrue(again.duplicate); XCTAssertEqual(c.managerDiscussion.count, 3)

        // Working: the state says so, and Clear is refused with the reason.
        c.state.sessions[0].activeTurn = "busy"; c.state.sessions[0].activity = "Running"
        try await until("manager.changed") { await client.manager?.running == true }
        let blocker = await client.manager?.clearBlocker
        XCTAssertNotNil(blocker)
        let refused = UUID().uuidString
        await client.send(.clearManager(HostAPI.ManagerClear(requestID: refused)))
        guard case .failed(let failure)? = try await outcome(client, refused) else { return XCTFail("Clear while working") }
        XCTAssertEqual(failure.code, "rejected"); XCTAssertTrue(failure.message.contains("working"), failure.message)
        XCTAssertEqual(c.managerDiscussion.count, 3)

        // Idle again: Clear starts over, here and in the client's cache; a repeat does nothing.
        c.state.sessions[0].activeTurn = nil; c.state.sessions[0].activity = "Idle"
        let clear = UUID().uuidString
        await client.send(.clearManager(HostAPI.ManagerClear(requestID: clear)))
        guard case .done(let cleared)? = try await outcome(client, clear) else { return XCTFail("No outcome") }
        XCTAssertEqual(cleared.outcome, "cleared"); XCTAssertFalse(cleared.duplicate)
        XCTAssertEqual(c.state.sessions[0].threadID, "replacement-thread")
        try await until("the client's discussion empties") { let thread = await client.managerThread; return thread?.entries.isEmpty == true && thread?.clears == 1 }
        let repeated = try await service.clearManager(HostAPI.ManagerClear(requestID: clear))
        XCTAssertTrue(repeated.duplicate)
        // New entries after the clear arrive in the new discussion.
        c.recordDiscussionUserMessage(id, text: "Fresh start"); c.objectWillChange.send()
        try await until("the new discussion") { await client.managerThread?.entries.map(\.markdown) == ["Fresh start"] }

        // The cache survives a relaunch.
        let restored = HostClient(restoring: await client.snapshot())
        let kept = await restored.managerThread
        XCTAssertEqual(kept?.entries.map(\.markdown), ["Fresh start"]); XCTAssertEqual(kept?.clears, 1)
    }

    func testConversationListSelectionDiscussionEventsAndClose() async throws {
        let (c, service, oldest) = try await fixture()
        defer { c.client.disconnect() }
        c.state.settings.modelCatalog = ModelCapability.codex([
            ["model": "fixture", "displayName": "Fixture", "supportedReasoningEfforts": [["reasoningEffort": "high"]], "defaultReasoningEffort": "high", "isDefault": true]
        ])
        c.recordDiscussionUserMessage(oldest, text: "First manager")
        let phone = try await connected(service), otherPhone = try await connected(service)
        try await phone.newManagerConversation()
        let created = await phone.manager
        let second = try XCTUnwrap(created?.sessionID)
        XCTAssertNotEqual(second, oldest)
        c.attention.append(Attention(id: "other", wireID: 1, method: Attention.agyApproval, params: ["command": "ls"], sessionID: second, generation: 0))
        try await until("inactive manager request") { await otherPhone.managers.last?.pendingRequests?.first?.id == "other" }
        let original = await otherPhone.manager
        XCTAssertNil(original?.pendingRequests)
        c.attention.removeAll()
        try await until("inactive manager request removed") { await otherPhone.managers.last?.pendingRequests == nil }
        XCTAssertEqual(created?.description, "New conversation")
        XCTAssertEqual(service.managerStates().map(\.sessionID), [oldest, second])
        try await phone.newManagerConversation()
        XCTAssertEqual(c.view.goalManagers.count, 2)
        let request = UUID().uuidString
        let png = Self.png()
        let message = HostAPI.ManagerMessage(text: "Second manager", requestID: request, attachments: [.init(data: png)], conversationID: second)
        await phone.send(.messageManager(message))
        let result = try await outcome(phone, request)
        guard case .done? = result else { return XCTFail("First message to a new conversation failed: " + String(describing: result)) }
        try await until("targeted entry") { await phone.managerThread?.entries.first?.id == request }
        try await until("updated list") { await otherPhone.managers.last?.total == 1 }
        let entry = try XCTUnwrap(c.view.discussionForManager(second)?.entries.last)
        let file = try XCTUnwrap(LedgerMarkdown.attachmentTargets(in: entry.body).first)
        let bytes = try await phone.managerAttachment(path: file, conversationID: second)
        XCTAssertEqual(bytes, png)
        XCTAssertThrowsError(try service.managerAttachment(.init(path: file)))
        XCTAssertEqual(try service.managerDiscussion(.init()).entries.map(\.markdown), ["First manager"])
        XCTAssertEqual(try service.managerDiscussion(.init(conversationID: second)).entries.map(\.id), [request])
        XCTAssertEqual(try service.managerResult(nil).manager?.sessionID, oldest)
        let other = await otherPhone.managerThread
        XCTAssertEqual(other?.entries.map(\.markdown), ["First manager"])
        c.recordDiscussionUserMessage(oldest, text: "Only on first")
        c.objectWillChange.send()
        try await until("default changed") { await otherPhone.managerThread?.entries.count == 2 }
        let selected = await phone.managerThread
        XCTAssertEqual(selected?.entries.map(\.id), [request])
        c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"
        try await otherPhone.loadManager(conversationID: second)
        try await phone.closeManagerConversation(second)
        try await until("other phone closes") { await otherPhone.managerThread?.sessionID == oldest }
        XCTAssertThrowsError(try service.managerDiscussion(.init(conversationID: second)))
        XCTAssertEqual(service.managerStates().map(\.sessionID), [oldest])
        let back = await phone.managerThread
        XCTAssertEqual(back?.entries.map(\.markdown), ["Only on first", "First manager"])
    }

    func testOldPhoneRetryDoesNotReachAnotherOpenManagerOrTheNextDefault() async throws {
        let (c, service, first) = try await fixture()
        defer { c.client.disconnect() }
        let message = HostAPI.ManagerMessage(text: "Only once", requestID: UUID().uuidString)
        let sent = try await service.messageManager(message)
        XCTAssertFalse(sent.duplicate)
        c.client.onNotification?("turn/completed", ["threadId": "manager-thread", "turn": ["id": "fixture-turn", "status": "completed", "items": []]])
        let second = try c.newManagerConversation()
        let addressed = try await service.messageManager(.init(text: message.text, requestID: message.requestID, conversationID: second))
        XCTAssertTrue(addressed.duplicate)
        XCTAssertTrue(c.view.discussionForManager(second)?.entries.isEmpty == true)
        try await c.closeManagerConversation(first)
        let retry = try await service.messageManager(message)
        XCTAssertTrue(retry.duplicate)
        XCTAssertEqual(retry.entryID, sent.entryID)
        XCTAssertEqual(c.topManager?.id, second)
        XCTAssertTrue(c.managerDiscussion.isEmpty)
        let database = c.directory.appendingPathComponent("retry.sqlite")
        try Store(url: database).save(c.state)
        c.state = try Store(url: database).load()
        let afterRestart = try await service.messageManager(message)
        XCTAssertTrue(afterRestart.duplicate)
        XCTAssertTrue(c.managerDiscussion.isEmpty)
        XCTAssertEqual(c.state.receipts.filter { $0.operation == "turn/start" }.count, 1)
    }

    func testRepeatedTargetlessCloseDoesNotCloseTheSuccessor() async throws {
        let (c, service, first) = try await fixture()
        defer { c.client.disconnect() }
        c.recordDiscussionUserMessage(first, text: "First")
        let second = try c.newManagerConversation()
        c.recordDiscussionUserMessage(second, text: "Second")
        let third = try c.newManagerConversation()
        let p = HostAPI.ManagerMutation(requestID: UUID().uuidString)
        let once = try await service.managerMutation(p, close: true)
        let again = try await service.managerMutation(p, close: true)
        XCTAssertEqual(once, again)
        XCTAssertEqual(service.managerStates().map(\.sessionID), [second, third])
        XCTAssertEqual(try service.managerDiscussion(.init()).entries.first?.markdown, "Second")
    }

    /// A PNG header with the given size; the host checks only the header.
    private static func png(width: UInt32 = 2, height: UInt32 = 3, tail: String = "rest of a picture") -> Data {
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13]) + Data("IHDR".utf8)
        for value in [width, height] { data += withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        return data + Data([8, 6, 0, 0, 0, 0, 0, 0, 0]) + Data(tail.utf8)
    }

    /// #325: the phone's photos for the goal manager (`attachments` on `manager.message`) are
    /// stored in its folder and linked under the text; the manager gets their paths, and the
    /// phone reads them back with `manager.attachment`.
    func testManagerMessagesCarryImagesTheClientReadsBack() async throws {
        let (c, service, id) = try await fixture()
        defer { c.client.disconnect() }
        XCTAssertTrue(service.features.contains("manager.attachments"))
        let client = try await connected(service)
        let supported = await client.supports(.managerAttachments)
        XCTAssertTrue(supported)
        let first = Self.png(tail: "first"), second = Self.png(tail: "second")
        let request = UUID().uuidString
        await client.send(.messageManager(HostAPI.ManagerMessage(text: " What's in these? ", requestID: request, attachments: [HostAPI.Attachment(data: first), HostAPI.Attachment(data: second)])))
        guard case .done(let sent)? = try await outcome(client, request) else { return XCTFail("No outcome") }
        XCTAssertEqual(sent.outcome, "sent"); XCTAssertEqual(sent.entryID, request)
        let body = try XCTUnwrap(c.managerDiscussion.first { $0.id == request }?.body)
        let targets = LedgerMarkdown.attachmentTargets(in: body)
        XCTAssertEqual(targets.count, 2)
        XCTAssertEqual(body, "What's in these?\n\n" + targets.map { "![Image](\($0))" }.joined(separator: "\n\n"))
        let directory = try XCTUnwrap(c.discussionAttachmentDirectory(.goalManager))
        XCTAssertEqual(try targets.map { try Data(contentsOf: directory.appendingPathComponent($0)) }, [first, second])
        // The manager reads them by their absolute paths.
        let intent = c.state.sessions[0].intent
        XCTAssertTrue(intent.hasSuffix("Files the user attached, which you can read at these paths:\n" + targets.map { "- \($0) is \(directory.appendingPathComponent($0).path)" }.joined(separator: "\n")), intent)
        // The phone shows them: read whole, and only what the discussion links.
        let read = try await client.managerAttachment(path: targets[1])
        XCTAssertEqual(read, second)
        try await until("the entry reaches the client") { await client.managerThread?.entries.first?.id == request }
        for path in ["assets/../ymux.sqlite", targets[0] + "x", "assets/" + UUID().uuidString + ".png"] {
            XCTAssertThrowsError(try service.managerAttachment(HostAPI.ManagerAttachmentQuery(path: path)), path) { XCTAssertEqual(($0 as? HostAPI.Failure)?.code, "not_found") }
        }
        // Images alone are a message too; a repeat stores nothing more.
        c.state.sessions[0].activeTurn = nil; c.state.sessions[0].activity = "Idle"
        let alone = UUID().uuidString
        let result = try await service.messageManager(HostAPI.ManagerMessage(text: "", requestID: alone, attachments: [HostAPI.Attachment(data: first)]))
        XCTAssertEqual(result.outcome, "sent")
        let stored = { (try? FileManager.default.subpathsOfDirectory(atPath: directory.appendingPathComponent("assets").path))?.filter { $0.hasSuffix(".png") }.count ?? 0 }
        XCTAssertEqual(stored(), 3)
        let again = try await service.messageManager(HostAPI.ManagerMessage(text: "", requestID: alone, attachments: [HostAPI.Attachment(data: first)]))
        XCTAssertTrue(again.duplicate); XCTAssertEqual(stored(), 3)
        XCTAssertTrue(c.managerDiscussion.last?.body.hasPrefix("![Image](assets/") == true)

        // Refused images or a refused message store nothing.
        c.state.sessions[0].activeTurn = nil; c.state.sessions[0].activity = "Idle"
        do { _ = try await service.messageManager(HostAPI.ManagerMessage(text: "Huge", requestID: UUID().uuidString, attachments: [HostAPI.Attachment(data: Self.png(width: 20000))])); XCTFail("Too wide") }
        catch { XCTAssertEqual(stored(), 3) }
        do { _ = try await service.messageManager(HostAPI.ManagerMessage(text: "Gif", requestID: UUID().uuidString, attachments: [HostAPI.Attachment(type: "image/gif", data: first)])); XCTFail("Not a PNG") }
        catch { XCTAssertEqual((error as? HostAPI.Failure)?.code, "bad_request") }
        c.client.disconnect()  // the manager can't take messages: refused before a turn
        do { _ = try await service.messageManager(HostAPI.ManagerMessage(text: "Offline", requestID: UUID().uuidString, attachments: [HostAPI.Attachment(data: second)])); XCTFail("Refused") }
        catch { XCTAssertEqual(stored(), 3, "taken back with the message: \(error)"); XCTAssertEqual(c.managerDiscussion.count, 2) }

        // Clear keeps the discussion's files with the conversation, in Past Sessions (#479).
        c.clearSessionDiscussion(try XCTUnwrap(c.topManager))
        XCTAssertEqual(stored(), 3)
        try await c.deletePastSessions(try await c.pastSessions(.goalManager).map(\.id), kind: .goalManager)
        XCTAssertEqual(stored(), 0)
    }

    /// A host from before #325 doesn't list `manager.attachments`: the phone sees that and
    /// offers no photos; images it sent anyway would be ignored, not misplaced.
    func testAnOlderHostIsDetectedThroughTheFeature() async throws {
        let (c, service, _) = try await fixture()
        defer { c.client.disconnect() }
        service.withheldFeatures = [HostAPI.Feature.managerAttachments.rawValue]
        let client = try await connected(service)
        let supported = await client.supports(.managerAttachments), discussion = await client.supports(.managerDiscussion)
        XCTAssertFalse(supported); XCTAssertTrue(discussion)
    }

    func testOlderPagesAndNoManager() async throws {
        let (c, service, id) = try await fixture()
        defer { c.client.disconnect() }
        for n in 0..<45 { c.recordDiscussionUserMessage(id, text: "m\(n)") }
        let client = try await connected(service)
        var thread = await client.managerThread
        XCTAssertEqual(thread?.entries.count, 30); XCTAssertEqual(thread?.total, 45); XCTAssertEqual(thread?.entries.first?.markdown, "m44")
        let loaded = try await client.loadOlderManagerEntries()
        XCTAssertTrue(loaded)
        thread = await client.managerThread
        XCTAssertEqual(thread?.entries.count, 45); XCTAssertNil(thread?.before); XCTAssertEqual(thread?.entries.last?.markdown, "m0")
        let more = try await client.loadOlderManagerEntries()
        XCTAssertFalse(more)
        do { _ = try service.managerDiscussion(HostAPI.ManagerDiscussionQuery(before: "nope")); XCTFail("Unknown cursor") } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "bad_cursor") }

        // Without a goal manager there's nothing to read, and a message is refused.
        let (bare, bareService, _) = try await fixture(manager: false)
        defer { bare.client.disconnect() }
        let bareClient = try await connected(bareService)
        let none = await bareClient.manager
        XCTAssertNil(none)
        let request = UUID().uuidString
        await bareClient.send(.messageManager(HostAPI.ManagerMessage(text: "Hello", requestID: request)))
        guard case .failed(let failure)? = try await outcome(bareClient, request) else { return XCTFail("No manager") }
        XCTAssertEqual(failure.code, "not_found")
    }
}
