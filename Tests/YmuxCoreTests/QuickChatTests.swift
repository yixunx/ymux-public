import XCTest
@testable import YmuxCore

final class QuickChatTests: XCTestCase {
    @MainActor private func coordinator(_ dir: URL, projects: [String] = ["misc", "other"]) throws -> Coordinator {
        let root = dir.appendingPathComponent("projects")
        for name in projects { try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.path; c.discoverProjects()
        c.state.settings.modelCatalog = [ModelCapability(provider: .codex, model: "gpt-small", name: "GPT small", efforts: ["low", "high"], defaultEffort: "low", isDefault: true)]
        return c
    }

    @MainActor func testOpensOneChatInConfiguredProjectWithRememberedModel() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var next = "", otherID = ""
        do {
            let c = try coordinator(dir)
            let fixture = try WebSocketFixture(threadLifecycle: true)
            try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
            defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
            do { _ = try await c.ui.openQuickChat(); XCTFail("Expected a project to be required") } catch {}
            let misc = try XCTUnwrap(c.projects.first { $0.name == "misc" })
            try c.setQuickChatProject(misc.id)
            c.state.settings.quickChatModel = ModelChoice(provider: .codex, model: "gpt-small", effort: "high")
            try c.setProjectArchived(misc.id, archived: true)
            let id = try await c.ui.openQuickChat()
            XCTAssertTrue(try String(contentsOfFile: misc.path + "/PROJECT.md", encoding: .utf8).contains("status: active"))
            let chat = try XCTUnwrap(c.quickChat)
            XCTAssertEqual(chat.id, id); XCTAssertTrue(chat.isStandalone); XCTAssertTrue(chat.isQuickChat)
            XCTAssertEqual(chat.projectID, misc.id); XCTAssertEqual(chat.modelChoice?.effort, "high")
            XCTAssertNil(chat.parentID); XCTAssertNil(chat.goalID)
            XCTAssertEqual(c.ui.selectedID, id)
            let again = try await c.ui.openQuickChat()
            XCTAssertEqual(again, id); XCTAssertEqual(c.state.sessions.filter(\.isQuickChat).count, 1)

            // A model change made in the session becomes the default for later chats.
            c.state.sessions[0].modelChoice = ModelChoice(provider: .codex, model: "gpt-small", effort: "low")
            c.rememberQuickChatModel(id)
            XCTAssertEqual(c.state.settings.quickChatModel?.effort, "low")

            // Switching projects archives the settled old chat while retaining its conversation.
            let other = try XCTUnwrap(c.projects.first { $0.name == "other" })
            try c.setQuickChatProject(other.id)
            XCTAssertNil(c.quickChat)
            XCTAssertTrue(c.state.sessions[0].isStandalone); XCTAssertFalse(c.state.sessions[0].isQuickChat); XCTAssertTrue(c.state.sessions[0].archived)
            next = try await c.ui.openQuickChat(); otherID = other.id
            XCTAssertNotEqual(next, id); XCTAssertEqual(c.quickChat?.projectID, other.id); XCTAssertEqual(c.quickChat?.modelChoice?.effort, "low")
            try c.persist()
        }
        let loaded = try Coordinator(directory: dir.appendingPathComponent("data"))
        XCTAssertEqual(loaded.state.settings.quickChatProjectID, otherID)
        XCTAssertEqual(loaded.state.settings.quickChatModel?.effort, "low")
        XCTAssertEqual(loaded.state.sessions.first { $0.isQuickChat }?.id, next)
    }

    @MainActor func testLegacyReplacedChatsArchiveDuringMaintenanceAndManualUnarchivePersists() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try coordinator(dir)
        var old = Session(projectID: "p", title: "Earlier quick chat", workspace: dir.path)
        old.standalone = true; old.threadID = "old-thread"; old.latestOutput = "Keep my history"
        var plain = old; plain.id = UUID().uuidString; plain.title = "Ordinary standalone"
        c.state.sessions = [old, plain]
        c.embeddedAttachments.insert(old.id)
        var detached: [String] = []
        c.fakeTerminals.onStop = { id in detached.append(id); c.embeddedAttachments.remove(id) }
        // Exercise the normal maintenance path while avoiding a live host connection.
        c.maintenanceEnabled = true; c.nextReconnect = .distantFuture
        await c.maintenanceTick()
        XCTAssertEqual(detached, [old.id])
        XCTAssertTrue(c.state.sessions[0].archived)
        XCTAssertFalse(c.state.sessions[1].archived)
        XCTAssertEqual(c.state.sessions[0].threadID, "old-thread")
        XCTAssertEqual(c.state.sessions[0].latestOutput, "Keep my history")
        try c.archiveSettledSession(old.id)
        XCTAssertFalse(c.state.sessions[0].archived)
        XCTAssertEqual(c.state.sessions[0].replacedQuickChat, false)
        await c.maintenanceTick()
        XCTAssertFalse(c.state.sessions[0].archived)
        let saved = try StoreReadback.snapshot(dir.appendingPathComponent("data/ymux.sqlite"))
        XCTAssertFalse(saved.sessions[0].isReplacedQuickChat)
        XCTAssertFalse(saved.sessions[0].archived)
    }

    @MainActor func testReplacedChatWaitsForRunningUnknownPendingInputAndInFlightWork() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try coordinator(dir)
        let project = try XCTUnwrap(c.projects.first)
        let other = try XCTUnwrap(c.projects.last)
        var chat = Session(projectID: project.id, title: "Quick chat", workspace: project.path)
        chat.standalone = true; chat.quickChat = true; chat.threadID = "keep-thread"
        chat.activity = "Running"; chat.activeTurn = "keep-turn"
        c.state.sessions = [chat]; c.state.settings.quickChatProjectID = project.id
        var detached = false; c.fakeTerminals.onStop = { _ in detached = true }
        try c.setQuickChatProject(other.id)
        XCTAssertTrue(c.state.sessions[0].isReplacedQuickChat)
        XCTAssertFalse(c.state.sessions[0].archived); XCTAssertFalse(detached)
        XCTAssertEqual(c.state.sessions[0].activeTurn, "keep-turn")
        c.state.sessions[0].activeTurn = nil; c.state.sessions[0].activity = "Unknown"
        c.cleanupReplacedQuickChats(); XCTAssertFalse(c.state.sessions[0].archived)
        c.state.sessions[0].activity = "Idle"
        c.attention = [Attention(id: "approval", wireID: 1, method: "item/commandExecution/requestApproval", params: [:], sessionID: chat.id, generation: 0)]
        c.cleanupReplacedQuickChats(); XCTAssertFalse(c.state.sessions[0].archived); XCTAssertFalse(detached)
        c.attention.append(Attention(id: "input", wireID: 2, method: "item/tool/requestUserInput", params: [:], sessionID: chat.id, generation: 0))
        XCTAssertThrowsError(try c.archiveSettledSession(chat.id)) { error in
            XCTAssertTrue(error.localizedDescription.contains("open it with Go → Next Thing That Needs You (⇧⌘J)."), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("open the request with Go → Next Thing That Needs You (⇧⌘J)."), error.localizedDescription)
        }
        // The keys can be changed or removed (#519).
        for (keys, hint) in [(KeyCombo("⌥⌘J"), "open it with Go → Next Thing That Needs You (⌥⌘J)."), (nil, "open it with Go → Next Thing That Needs You.")] {
            c.state.settings.setShortcut(keys, for: .nextNeedsYou)
            XCTAssertThrowsError(try c.archiveSettledSession(chat.id)) { XCTAssertTrue($0.localizedDescription.contains(hint), $0.localizedDescription) }
        }
        c.attention = []; c.inFlight.insert(chat.id)
        c.cleanupReplacedQuickChats(); XCTAssertFalse(c.state.sessions[0].archived); XCTAssertFalse(detached)
        c.inFlight.remove(chat.id)
        c.cleanupReplacedQuickChats(); XCTAssertTrue(c.state.sessions[0].archived); XCTAssertTrue(detached)
    }

    @MainActor func testHandoffToolAndInstructionsSurviveClear() async throws {
        var chat = Session(projectID: "p", title: "Quick chat", workspace: "/tmp"); chat.standalone = true; chat.quickChat = true
        chat.threadID = "current"
        let start = Coordinator.startParameters(chat)
        XCTAssertEqual((start["dynamicTools"] as? [Object])?.map { string($0["name"]) }, ["ymux_hand_off_to_manager", "ymux_guide"])
        XCTAssertTrue(string(start["developerInstructions"]).contains("ymux_hand_off_to_manager"))
        XCTAssertNotNil(Coordinator.resumeParameters(chat)["developerInstructions"])
        let reset = try Coordinator.terminalStartParameters(chat, requested: ["dynamicTools": [], "developerInstructions": "Other"], model: "", effective: ["approvalPolicy": "on-request"])
        XCTAssertEqual((reset["dynamicTools"] as? [Object])?.map { string($0["name"]) }, ["ymux_hand_off_to_manager", "ymux_guide"])
        XCTAssertEqual(string(reset["developerInstructions"]), Coordinator.quickChatInstructions)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir); let fixture = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
        chat.activity = "Idle"; c.state.sessions = [chat]
        let result = try await c.terminalRequest(chat.id, method: "thread/start", params: [:])
        let observed = object(result["observed"])
        XCTAssertEqual((observed["dynamicTools"] as? [Object])?.map { string($0["name"]) }, ["ymux_hand_off_to_manager", "ymux_guide"])
        XCTAssertEqual(string(observed["developerInstructions"]), Coordinator.quickChatInstructions)
        XCTAssertEqual(c.state.sessions[0].threadID, "replacement-thread"); XCTAssertTrue(c.state.sessions[0].isQuickChat)

        // Ordinary standalone sessions stay prompt- and tool-free.
        var plain = chat; plain.quickChat = nil
        XCTAssertNil(Coordinator.startParameters(plain)["dynamicTools"]); XCTAssertNil(Coordinator.startParameters(plain)["developerInstructions"])
    }

    @MainActor func testHandoffStartsManagerTurnOnceAndRejectsOtherSessions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir); let fixture = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
        var chat = Session(projectID: "/p/misc", title: "Quick chat", workspace: "/tmp"); chat.standalone = true; chat.quickChat = true; chat.threadID = "chat"
        var plain = Session(projectID: "/p/misc", title: "Standalone", workspace: "/tmp"); plain.standalone = true; plain.threadID = "plain"
        c.state.sessions = [chat, plain]
        let call: Object = ["threadId": "chat", "callId": "call-1", "tool": "ymux_hand_off_to_manager", "arguments": ["title": "Speed up builds", "summary": "The user wants incremental builds for ymux."]]
        var response = await c.executeTool(id: 1, params: call)
        XCTAssertEqual(response["success"] as? Bool, false) // No goal manager yet.
        XCTAssertTrue(jsonText(response).contains("goal manager"))

        var manager = Session(projectID: "meta", title: "Manager", workspace: "/tmp", manager: true); manager.threadID = "manager"; manager.activity = "Idle"
        c.state.sessions.append(manager)
        var retry = call; retry["callId"] = "call-2"
        response = await c.executeTool(id: 2, params: retry)
        XCTAssertEqual(response["success"] as? Bool, true, jsonText(response))
        let dispatched = try XCTUnwrap(c.state.sessions.first { $0.id == manager.id })
        XCTAssertEqual(dispatched.activeTurn, "fixture-turn")
        XCTAssertTrue(dispatched.intent.contains("The user wants incremental builds for ymux."))
        XCTAssertTrue(dispatched.intent.contains("Suggested title: Speed up builds"))
        XCTAssertTrue(dispatched.intent.contains(chat.id))
        let revision = dispatched.revision

        // A replayed call returns the recorded result without dispatching again.
        let replay = await c.executeTool(id: 3, params: retry)
        XCTAssertEqual(jsonText(replay), jsonText(response))
        XCTAssertEqual(c.state.sessions.first { $0.id == manager.id }?.revision, revision)

        var other = call; other["threadId"] = "plain"; other["callId"] = "call-3"
        response = await c.executeTool(id: 4, params: other)
        XCTAssertEqual(response["success"] as? Bool, false)
        var management = call; management["tool"] = "ymux_list_sessions"; management["callId"] = "call-4"
        response = await c.executeTool(id: 5, params: management)
        XCTAssertEqual(response["success"] as? Bool, false)
        var empty = call; empty["arguments"] = ["summary": "  "]; empty["callId"] = "call-5"
        response = await c.executeTool(id: 6, params: empty)
        XCTAssertEqual(response["success"] as? Bool, false)
    }
}
