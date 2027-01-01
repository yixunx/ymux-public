import XCTest
import YmuxProtocol
@testable import YmuxCore

/// #479: the goal manager's and quick chat's conversations are kept when another one takes their
/// place, and can be found, read, continued and deleted.
final class PastSessionTests: XCTestCase {
    /// A workspace with both agents on `provider`. Terminal agents "start" through their real
    /// launch plan, and answer with the conversation the plan names, as their plugins do.
    @MainActor private final class Stage {
        let root: URL
        var c: Coordinator
        var peer: WebSocketFixture?
        /// What the last launch of each agent was given.
        var launched: [String: [String]] = [:]
        var launchFails = false
        var methods: URL { root.appendingPathComponent("methods.log") }
        static let models: [AgentProvider: ModelChoice] = [
            .claude: ModelChoice(provider: .claude, model: "haiku", effort: "low"), .codex: ModelChoice(provider: .codex, model: "luna", effort: "low"),
            .pi: ModelChoice(provider: .pi, model: "lab/small", effort: "off")]

        init(_ provider: AgentProvider) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-past-" + UUID().uuidString).resolvingSymlinksInPath()
            for name in ["meta", "misc", "other"] { try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/" + name), withIntermediateDirectories: true) }
            let cli = root.appendingPathComponent("cli"); try Data("#!/bin/sh\necho 1.5.2\n".utf8).write(to: cli)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            c = try Coordinator(directory: root.appendingPathComponent("data"))
            c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
            c.state.settings.modelCatalog = [
                ModelCapability(provider: .claude, model: "haiku", name: "Haiku", efforts: ["low", "high"], defaultEffort: "high", isDefault: true),
                ModelCapability(provider: .claude, model: "opus", name: "Opus", efforts: ["high"], defaultEffort: "high", isDefault: false),
                ModelCapability(provider: .codex, model: "luna", name: "Luna", efforts: ["low"], defaultEffort: "low", isDefault: true),
                ModelCapability(provider: .pi, model: "lab/small", name: "Small", efforts: ["off"], defaultEffort: "off", isDefault: true)]
            c.state.settings.allowedModels = c.state.settings.modelCatalog!.flatMap(\.choices)
            c.state.settings.claudeExecutable = cli.path; c.state.settings.piExecutable = cli.path
            let meta = try XCTUnwrap(c.projects.first { $0.name == "meta" }), misc = try XCTUnwrap(c.projects.first { $0.name == "misc" })
            c.state.settings.quickChatProjectID = misc.id
            var manager = Session(projectID: meta.id, title: "Goal manager", workspace: meta.path, manager: true), chat = Session(projectID: misc.id, title: "Quick chat", workspace: misc.path)
            chat.standalone = true; chat.quickChat = true
            manager.threadID = Stage.thread(1); chat.threadID = Stage.thread(101)
            manager.modelChoice = Stage.models[provider]; chat.modelChoice = Stage.models[provider]
            c.state.sessions = [manager, chat]
            prepare()
        }
        static func thread(_ n: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", n) }
        private func prepare() {
            c.claudeProjectsDirectory = root.appendingPathComponent("claude-projects")
            c.terminalEnvironment = ["PATH": "/usr/bin:/bin", "PI_CODING_AGENT_DIR": root.appendingPathComponent("pi").path]
            for i in c.state.sessions.indices { c.state.sessions[i].activity = "Idle" }
            let terminals = c.fakeTerminals
            terminals.buildsPlans = true
            terminals.onLaunch = { [weak self] session in
                guard let self else { return }
                let arguments = terminals.plans[session.id] ?? []
                self.launched[session.id] = arguments
                if self.launchFails { throw YmuxError.message("The terminal didn't open") }
                let flag = arguments.firstIndex { ["--resume", "--session-id"].contains($0) }
                let thread = try XCTUnwrap(flag.map { arguments[$0 + 1] })
                Task { @MainActor in _ = try? await self.request(session.id, "ready", ["threadId": thread]) }
            }
        }
        func connect(restoreOutcomes: [String: String] = [:], resumedThread: Object? = nil) async throws {
            let peer = try WebSocketFixture(threadLifecycle: resumedThread == nil, resumedThread: resumedThread, restoreOutcomes: restoreOutcomes, methodLog: methods, pagedTurns: resumedThread != nil)
            self.peer = peer
            try await c.client.connect(endpoint: peer.endpoint, token: "test")
        }
        func close() { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        /// Quits and opens the app again.
        func restart() throws {
            try c.persist(); c.flushSaves(); c.client.disconnect()
            let spare = try Coordinator(directory: root.appendingPathComponent("spare")); c = spare
            c = try Coordinator(directory: root.appendingPathComponent("data")); c.discoverProjects()
            prepare()
        }

        var manager: Session { c.state.sessions.first { $0.manager && !$0.archived }! }
        var chat: Session { c.quickChat! }
        func project(_ name: String) -> Project { c.projects.first { $0.name == name }! }
        @discardableResult func request(_ id: String, _ operation: String, _ fields: Object = [:]) async throws -> Object {
            var body = fields; body["binding"] = c.claudePlugins[id]?.lastPathComponent ?? ""
            if body["threadId"] == nil { body["threadId"] = c.state.sessions.first { $0.id == id }?.threadID ?? "" }
            return try await c.terminalCLIRequest(id, operation: operation, body: body)
        }
        /// The agent's process runs, as it does for an agent the user has been talking to.
        func start(_ id: String) async throws { try await c.ensureTerminalCLI(id) }
        /// One exchange: in the discussion, in ymux's record of the session, and in the provider's transcript.
        func say(_ id: String, _ text: String, _ answer: String, turn: String = UUID().uuidString) throws {
            c.recordDiscussionUserMessage(id, text: text)
            let i = c.state.sessions.firstIndex { $0.id == id }!
            c.state.sessions[i].intent = text; c.state.sessions[i].latestOutput = answer; c.state.sessions[i].reportedTurnID = turn; c.state.sessions[i].reportedTurnStatus = "completed"; c.state.sessions[i].lastOutcome = "completed"
            c.recordDiscussionReply(id, turn: ["id": turn, "items": [["type": "agentMessage", "text": answer]]])
            try transcript(c.state.sessions[i], text, answer)
        }
        func transcriptURL(_ s: Session) -> URL {
            s.provider == .pi ? PiNativeSession.location(environment: c.terminalEnvironment!).folder(cwd: s.workspace).appendingPathComponent("2026-12-01_\(s.threadID).jsonl")
                : c.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(s.workspace)).appendingPathComponent(s.threadID + ".jsonl")
        }
        func transcript(_ s: Session, _ text: String, _ answer: String) throws {
            let url = transcriptURL(s), known = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            var rows: [Object] = []
            switch s.provider {
            case .codex, .agy: return
            case .claude:
                rows = [["type": "user", "uuid": UUID().uuidString, "timestamp": "2026-12-01T10:00:00.000Z", "origin": ["kind": "plugin", "name": "ymux"], "message": ["role": "user", "content": "The ymux plugin sent a message:\nThe user submitted through ymux:\n" + text + "\n\n<ymux-application-context>\nYou are…\n</ymux-application-context>"]],
                        ["type": "assistant", "uuid": UUID().uuidString, "timestamp": "2026-12-01T10:00:05.000Z", "message": ["role": "assistant", "model": "haiku-20261001", "content": [["type": "text", "text": answer]]]]]
            case .pi:
                if known.isEmpty { rows.append(["type": "session", "id": s.threadID, "cwd": s.workspace, "timestamp": "2026-12-01T10:00:00.000Z"]) }
                let first = UUID().uuidString, second = UUID().uuidString
                let parent = known.split(separator: "\n").last.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? Object }.map { string($0["id"]) }
                rows += [["type": "message", "id": first, "parentId": parent == s.threadID ? "" : parent ?? "", "timestamp": "2026-12-01T10:00:00.000Z", "message": ["role": "user", "content": [["type": "text", "text": "The user submitted through ymux:\n" + text]]]],
                         ["type": "message", "id": second, "parentId": first, "timestamp": "2026-12-01T10:00:05.000Z", "message": ["role": "assistant", "model": "lab/small", "content": [["type": "text", "text": answer]]]]]
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (known + rows.map { jsonText($0) + "\n" }.joined()).write(to: url, atomically: true, encoding: .utf8)
        }
        /// `/clear` in the agent's terminal (`/new` in Pi's), which the Clear button also runs.
        func clearInTerminal(_ id: String, next: String) async throws {
            let s = c.state.sessions.first { $0.id == id }!
            if s.provider == .pi { try await request(id, "ready", ["threadId": next, "reason": "new"]) }
            else { try await request(id, "event", ["kind": "ended", "reason": "clear", "nextThreadId": next]) }
        }
        func titles(_ kind: SessionDiscussionKind = .goalManager) async throws -> [String] { try await c.pastSessions(kind).map(\.title) }
        func restore(_ title: String, _ kind: SessionDiscussionKind = .goalManager) async throws {
            let saved = try await c.pastSessions(kind)
            try await c.restorePastSession(try XCTUnwrap(saved.first { $0.title == title }, "no “\(title)” in \(saved.map(\.title))").id)
        }
    }
    private func assertThrows(_ message: String, _ work: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await work(); XCTFail("Expected: \(message)", file: file, line: line) } catch { XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription, file: file, line: line) }
    }

    // MARK: Claude Code and Pi

    @MainActor func testClaudeAndPiContinueTheRestoredConversationInTheirOwnTranscript() async throws {
        for provider in [AgentProvider.claude, .pi] {
            let s = try Stage(provider); defer { s.close() }
            let id = s.manager.id, a = s.manager.threadID, b = Stage.thread(2), resume = provider == .pi ? "--session-id" : "--resume"
            try await s.start(id)
            try s.say(id, "The word is juniper", "Noted", turn: "a1")
            try await s.clearInTerminal(id, next: b)
            XCTAssertTrue(s.c.managerDiscussion.isEmpty, "\(provider)"); XCTAssertEqual(s.manager.threadID, b)
            var saved = try await s.c.pastSessions(.goalManager)
            XCTAssertEqual(saved.map(\.title), ["The word is juniper"])
            XCTAssertEqual(saved[0].threadID, a); XCTAssertEqual(saved[0].messages, 2); XCTAssertEqual(saved[0].model, Stage.models[provider]); XCTAssertEqual(saved[0].projectName, "meta")
            try s.say(id, "Something else", "Sure", turn: "b1")
            let oldConnection = s.c.claudePlugins[id]?.lastPathComponent
            try await s.restore("The word is juniper")
            let restored = try XCTUnwrap(s.c.view.recentManager), restoredID = restored.id
            XCTAssertNotEqual(restoredID, id)
            XCTAssertEqual(restored.threadID, a)
            let arguments = try XCTUnwrap(s.launched[restoredID]); XCTAssertEqual(arguments[try XCTUnwrap(arguments.firstIndex(of: resume)) + 1], a)
            XCTAssertEqual(s.c.view.discussionForManager(restoredID)?.entries.map(\.body), ["The word is juniper", "Noted"])
            XCTAssertEqual(restored.reportedTurnID, "a1"); XCTAssertEqual(restored.activity, "Idle")
            XCTAssertEqual(s.c.claudePlugins[id]?.lastPathComponent, oldConnection)
            XCTAssertEqual(s.manager.threadID, b); XCTAssertEqual(s.c.managerDiscussion.map(\.body), ["Something else", "Sure"])
            var titles = try await s.titles()
            XCTAssertTrue(titles.isEmpty, "both are open")
            if provider == .claude {
                try await s.request(restoredID, "event", ["kind": "started", "turnId": "a2", "threadId": a])
                XCTAssertEqual(s.c.view.goalManager(restoredID)?.activeTurn, "a2")
                XCTAssertNil(s.c.restoreBlocker(.goalManager))
                try await s.request(restoredID, "event", ["kind": "completed", "turnId": "a2", "threadId": a, "status": "completed", "output": "It was juniper"])
            }
            try s.say(restoredID, "What was it?", "Juniper", turn: "a3")
            try await s.clearInTerminal(restoredID, next: Stage.thread(3))
            titles = try await s.titles()
            XCTAssertEqual(titles, ["The word is juniper"])
            saved = try await s.c.pastSessions(.goalManager)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(saved.first).messages, 4)
            // Restore adds a row even when one of several rows is empty.
            for _ in 0..<2 {
                try await s.restore("The word is juniper")
                XCTAssertEqual(s.c.view.goalManagers.count, 3)
                try await s.c.closeManagerConversation(try XCTUnwrap(s.c.view.recentManager?.id))
                XCTAssertEqual(s.c.view.goalManagers.count, 2)
            }
            titles = try await s.titles()
            XCTAssertEqual(titles, ["The word is juniper"])
            XCTAssertEqual(s.c.managerDiscussion.first?.body, "Something else")
        }
    }

    @MainActor func testARestoreWhoseAgentDoesNotStartLeavesEverythingAsItWas() async throws {
        let s = try Stage(.claude); defer { s.close() }
        let id = s.manager.id
        try await s.start(id)
        try s.say(id, "First", "One"); try await s.clearInTerminal(id, next: Stage.thread(2)); try s.say(id, "Second", "Two")
        let before = s.manager, discussion = s.c.state.managerDiscussion
        s.launchFails = true
        await assertThrows("The terminal didn't open") { try await s.restore("First") }
        XCTAssertEqual(s.manager, before); XCTAssertEqual(s.c.state.managerDiscussion, discussion)
        let titles = try await s.titles(); XCTAssertEqual(titles, ["First"])
        try s.restart()
        XCTAssertEqual(s.manager.threadID, Stage.thread(2), "and on disk"); XCTAssertEqual(s.c.managerDiscussion.map(\.body), ["Second", "Two"])
        // Nothing is stuck: the current one goes on, and the other can be restored once it works.
        XCTAssertNil(s.c.goalManagerClearBlocker())
        s.launchFails = false
        try await s.restore("First")
        XCTAssertEqual(s.c.view.discussionForManager(try XCTUnwrap(s.c.view.recentManager?.id))?.entries.map(\.body), ["First", "One"])
        XCTAssertEqual(s.c.managerDiscussion.map(\.body), ["Second", "Two"])
    }

    @MainActor func testAConversationTheProviderNoLongerHasCanOnlyBeRead() async throws {
        let s = try Stage(.claude); defer { s.close() }
        let id = s.manager.id, first = s.transcriptURL(s.manager)
        try await s.start(id)
        try s.say(id, "First", "One"); try await s.clearInTerminal(id, next: Stage.thread(2)); try s.say(id, "Second", "Two")
        let past = try await s.c.pastSessions(.goalManager)[0]
        var problem = await s.c.restoreProblem(past); XCTAssertNil(problem)
        try FileManager.default.removeItem(at: first)
        problem = await s.c.restoreProblem(past); XCTAssertEqual(problem, "Claude Code no longer has this conversation.")
        await assertThrows("no longer has this conversation") { try await s.c.restorePastSession(past.id) }
        let entries = try await s.c.pastSessionEntries(past.id)
        XCTAssertEqual(entries.map(\.body), ["First", "One"])
        XCTAssertEqual(s.c.managerDiscussion.map(\.body), ["Second", "Two"]); XCTAssertEqual(s.manager.threadID, Stage.thread(2))
    }

    @MainActor func testTheModelItRanOnComesBackOrAnotherOfItsProvider() async throws {
        let s = try Stage(.claude); defer { s.close() }
        let id = s.manager.id, haiku = Stage.models[.claude]!, opus = ModelChoice(provider: .claude, model: "opus", effort: "high")
        try await s.start(id)
        try s.say(id, "On Haiku", "One"); try await s.clearInTerminal(id, next: Stage.thread(2))
        s.c.state.sessions[0].modelChoice = opus; try s.say(id, "On Opus", "Two")
        try await s.clearInTerminal(id, next: Stage.thread(3))
        try await s.restore("On Haiku")
        XCTAssertEqual(s.manager.modelChoice, haiku); XCTAssertEqual(s.launched[id]?.contains("haiku"), true)
        XCTAssertEqual(s.c.managerDiscussion.count, 2, "nothing to say about a model that's the same")
        // Opus was turned off since.
        s.c.state.settings.allowedModels = s.c.availableModelChoices.filter { $0.model != "opus" }
        try await s.clearInTerminal(id, next: Stage.thread(4))
        try await s.restore("On Opus")
        XCTAssertEqual(s.manager.modelChoice, haiku)
        XCTAssertEqual(s.c.managerDiscussion.last?.kind, "status"); XCTAssertEqual(s.c.managerDiscussion.last?.body, "Restored on haiku · low")
        // All of Claude Code was.
        s.c.state.settings.allowedModels = [Stage.models[.codex]!]
        let past = try await s.c.pastSessions(.goalManager)[0], problem = await s.c.restoreProblem(past)
        XCTAssertEqual(problem, "Claude Code has no enabled model. Turn one on in Settings → Models.")
    }

    @MainActor func testAConversationFromAnotherProviderSwitchesTheAgentBack() async throws {
        let s = try Stage(.codex); defer { s.close() }
        try await s.connect()
        let id = s.manager.id, codex = s.manager.threadID
        try s.say(id, "On Codex", "One")
        // Cleared, then moved to Claude Code.
        try await s.c.clearGoalManager()
        XCTAssertEqual(s.manager.threadID, "replacement-thread")
        s.c.state.sessions[0].modelChoice = Stage.models[.claude]; s.c.state.sessions[0].threadID = Stage.thread(2)
        try await s.start(id); try s.say(id, "On Claude", "Two")
        try await s.clearInTerminal(id, next: Stage.thread(3))
        try await s.restore("On Codex")
        XCTAssertEqual(s.manager.provider, .codex); XCTAssertEqual(s.manager.threadID, codex); XCTAssertFalse(s.c.claudeReady.contains(id))
        try await s.c.clearGoalManager()
        try await s.restore("On Claude")
        XCTAssertEqual(s.manager.provider, .claude); XCTAssertEqual(s.launched[id]?.contains("--resume"), true); XCTAssertTrue(s.c.claudeReady.contains(id))
        let log = try String(contentsOf: s.methods, encoding: .utf8)
        XCTAssertTrue(log.contains("thread/resume " + codex), log)
    }

    // MARK: Codex

    @MainActor func testCodexResumesTheThreadAlongsideTheOther() async throws {
        let s = try Stage(.codex); defer { s.close() }
        try await s.connect()
        let id = s.chat.id, thread = s.chat.threadID
        try s.say(id, "The word is juniper", "Noted", turn: "a1")
        try await s.c.clearQuickChat()
        XCTAssertTrue(s.c.quickChatDiscussion.isEmpty)
        try s.say(id, "Something else", "Sure")
        try await s.restore("The word is juniper", .quickChat)
        let restored = try XCTUnwrap(s.c.view.quickChats.last)
        XCTAssertEqual(restored.threadID, thread); XCTAssertNotEqual(restored.id, id)
        XCTAssertEqual(s.c.view.discussionForQuickChat(restored.id)?.entries.map(\.body), ["The word is juniper", "Noted"])
        XCTAssertEqual(s.c.quickChatDiscussion.map(\.body), ["Something else", "Sure"])
        let titles = try await s.titles(.quickChat); XCTAssertTrue(titles.isEmpty)
        // A turn on the restored thread reaches the discussion.
        s.c.client.onNotification?("turn/started", ["threadId": thread, "turn": ["id": "a2"]])
        s.c.client.onNotification?("turn/completed", ["threadId": thread, "turn": ["id": "a2", "status": "completed", "items": [["type": "agentMessage", "text": "Juniper"]]]])
        XCTAssertEqual(s.c.view.discussionForQuickChat(restored.id)?.entries.last?.body, "Juniper")
        let log = try String(contentsOf: s.methods, encoding: .utf8)
        XCTAssertTrue(log.contains("thread/resume " + thread), log)
        XCTAssertFalse(log.contains("thread/unsubscribe replacement-thread"), log)
    }

    @MainActor func testCodexRefusingTheThreadChangesNothing() async throws {
        let s = try Stage(.codex); defer { s.close() }
        try await s.connect()
        let id = s.chat.id
        s.c.state.sessions[1].threadID = "blank-before-restart"  // the stand-in reads it but doesn't resume it
        try s.say(id, "First", "One")
        // `/new` in its terminal.
        s.c.clearSessionDiscussion(s.chat); s.c.state.sessions[1].threadID = "second"; s.c.state.sessions[1].previousThreadIDs = ["blank-before-restart"]
        try s.say(id, "Second", "Two")
        let before = s.chat, discussion = s.c.state.quickChatDiscussion
        await assertThrows("no rollout found") { try await s.restore("First", .quickChat) }
        XCTAssertEqual(s.chat, before); XCTAssertEqual(s.c.state.quickChatDiscussion, discussion)
        XCTAssertNil(s.c.quickChatClearBlocker(), "nothing stays locked")
    }

    @MainActor func testAThreadCodexDeletedCanOnlyBeRead() async throws {
        let s = try Stage(.codex); defer { s.close() }
        try await s.connect(restoreOutcomes: [Stage.thread(101): "error"])
        let id = s.chat.id
        try s.say(id, "First", "One"); s.c.clearSessionDiscussion(s.chat); s.c.state.sessions[1].threadID = "second"
        let past = try await s.c.pastSessions(.quickChat)[0], problem = await s.c.restoreProblem(past)
        XCTAssertEqual(problem, "Codex no longer has this conversation.")
    }

    // MARK: Saving

    @MainActor func testOnlyConversationsWithMessagesAreKept() async throws {
        let s = try Stage(.claude); defer { s.close() }
        try await s.start(s.chat.id)
        s.c.noteQuickChatModelChange(s.chat.id)
        XCTAssertEqual(s.c.quickChatDiscussion.map(\.kind), ["status"])
        try await s.clearInTerminal(s.chat.id, next: Stage.thread(102))
        try await s.clearInTerminal(s.chat.id, next: Stage.thread(103))
        let titles = try await s.titles(.quickChat); XCTAssertEqual(titles, [])
    }

    /// Nothing is cleared when it can't be kept.
    @MainActor func testAConversationThatCannotBeSavedIsNotCleared() async throws {
        let s = try Stage(.codex); defer { s.close() }
        try await s.connect()
        try s.say(s.manager.id, "Precious", "Indeed")
        // A folder in the file's place: it can't be opened.
        try FileManager.default.createDirectory(at: s.root.appendingPathComponent("data/" + PastSessionStore.fileName), withIntermediateDirectories: true)
        await assertThrows("couldn't be saved to Past Sessions") { try await s.c.clearGoalManager() }
        XCTAssertEqual(s.c.managerDiscussion.count, 2); XCTAssertEqual(s.manager.threadID, Stage.thread(1))
        XCTAssertFalse((try? String(contentsOf: s.methods, encoding: .utf8))?.contains("thread/start") ?? false, "the provider wasn't asked for another conversation")
        // Cleared in a terminal, ymux only hears of it: the messages stay on the page.
        s.c.clearSessionDiscussion(s.manager)
        XCTAssertEqual(s.c.managerDiscussion.count, 2); XCTAssertNotNil(s.c.errorMessage)
    }

    @MainActor func testTheWorkspaceDoesNotGrowWithTheConversationsKept() async throws {
        let s = try Stage(.claude); defer { s.close() }
        let id = s.manager.id
        try await s.start(id)
        for n in 2..<8 { try s.say(id, "Question \(n) UNIQUE-QUESTION", "Answer"); try await s.clearInTerminal(id, next: Stage.thread(n)) }
        s.c.state.sessions[0].intent = ""
        let saved = String(decoding: try JSONEncoder().encode(s.c.state.managerDiscussion), as: UTF8.self)
        XCTAssertFalse(saved.contains("UNIQUE-QUESTION"))
        let titles = try await s.titles(); XCTAssertEqual(titles.count, 6)
    }

    /// Data from before conversations had IDs, and a stop between saving one and clearing it.
    @MainActor func testOldDiscussionsLoadAndAnInterruptedClearIsNotListedTwice() async throws {
        let s = try Stage(.claude); defer { s.close() }
        let id = s.manager.id
        try s.say(id, "From before", "Yes")
        s.c.state.managerDiscussion?.conversationID = nil
        let old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s.c.state.managerDiscussion)) as? Object
        XCTAssertNil(old?["conversationID"], "what an older version wrote")
        try s.c.keepCurrentConversation(id)
        try s.restart()
        XCTAssertEqual(s.c.managerDiscussion.map(\.body), ["From before", "Yes"])
        var titles = try await s.titles(); XCTAssertEqual(titles, [], "it's still the current one")
        try await s.start(id); try s.say(id, "And more", "OK"); try await s.clearInTerminal(id, next: Stage.thread(2))
        titles = try await s.titles(); XCTAssertEqual(titles, ["From before"])
        let messages = try await s.c.pastSessions(.goalManager)[0].messages; XCTAssertEqual(messages, 4)
        // And after another restart it can still be continued.
        try s.restart()
        try await s.restore("From before")
        XCTAssertEqual(s.manager.threadID, Stage.thread(1)); XCTAssertEqual(s.c.managerDiscussion.count, 4)
        try s.restart()
        XCTAssertEqual(s.c.managerDiscussion.count, 4)
        titles = try await s.titles(); XCTAssertEqual(titles, [])
    }

    @MainActor func testAReplacedGoalManagersConversationIsKeptAndComesBackWithIt() async throws {
        let s = try Stage(.claude); defer { s.close() }
        let old = s.manager.id
        try s.say(old, "To the first manager", "Yes")
        s.c.state.sessions[0].archived = true
        var titles = try await s.titles(); XCTAssertEqual(titles, ["To the first manager"], "also while there's no goal manager")
        var next = Session(projectID: s.project("meta").id, title: "Goal manager", workspace: s.project("meta").path, manager: true)
        next.threadID = Stage.thread(2); next.modelChoice = Stage.models[.claude]; next.activity = "Idle"
        s.c.state.sessions.append(next)
        try s.say(next.id, "To the second", "Yes")
        titles = try await s.titles(); XCTAssertEqual(titles, ["To the first manager"])
        // With just one empty row, the restored conversation belongs to that row.
        try await s.start(next.id)
        try await s.clearInTerminal(next.id, next: Stage.thread(3))
        try await s.restore("To the first manager")
        XCTAssertEqual(s.manager.id, next.id); XCTAssertEqual(s.manager.threadID, Stage.thread(1))
        XCTAssertEqual(s.c.state.sessions[0].threadID, "", "and no longer to the first")
        // The first manager without its conversation starts with an empty page.
        try await s.clearInTerminal(next.id, next: Stage.thread(4))
        try await s.restore("To the second")
        s.c.state.sessions[0].archived = false; s.c.state.sessions[0].threadID = "new"; s.c.state.sessions[2].archived = true
        s.c.recordDiscussionUserMessage(old, text: "Hello again")
        XCTAssertEqual(s.c.managerDiscussion.map(\.body), ["Hello again"])
        // Back in charge in the same conversation, the second picks its discussion up again.
        s.c.state.sessions[0].archived = true; s.c.state.sessions[2].archived = false
        s.c.recordDiscussionUserMessage(next.id, text: "Still there?")
        XCTAssertEqual(s.c.managerDiscussion.map(\.body), ["To the second", "Yes", "Still there?"])
        titles = try await s.titles(); XCTAssertEqual(Set(titles), ["To the first manager", "Hello again"])
    }

    // MARK: Quick chat's project

    @MainActor func testChangingProjectKeepsTheChatAndRestoringItChangesBack() async throws {
        let s = try Stage(.claude); defer { s.close() }
        let first = s.chat.id, misc = s.project("misc"), other = s.project("other")
        try await s.start(first); try s.say(first, "In misc", "Yes")
        try s.c.setProjectArchived(other.id, archived: true)
        try s.c.setQuickChatProject(other.id)
        XCTAssertEqual(try String(contentsOfFile: other.path + "/PROJECT.md", encoding: .utf8), "---\nstatus: active\n---\n")
        XCTAssertNil(s.c.quickChat)
        XCTAssertTrue(s.c.state.sessions.first { $0.id == first }!.archived)
        // Restored with no quick chat open: nothing to save, and no new agent.
        try await s.restore("In misc", .quickChat)
        XCTAssertEqual(s.chat.id, first); XCTAssertEqual(s.c.state.settings.quickChatProjectID, misc.id); XCTAssertEqual(s.chat.title, "Quick chat"); XCTAssertFalse(s.chat.archived)
        XCTAssertEqual(s.c.quickChatDiscussion.map(\.body), ["In misc", "Yes"])

        try s.c.setQuickChatProject(other.id)
        s.c.state.settings.quickChatModel = Stage.models[.claude]
        let second = try await s.c.quickChatSession(); try await s.start(second); try s.say(second, "In other", "Yes")
        // misc was archived meanwhile: it comes back, as when a goal uses it.
        let file = URL(fileURLWithPath: misc.path).appendingPathComponent("PROJECT.md")
        let original = "---\r\nstatus: 'completed' # preserved\r\n---\r\nBody"
        try original.write(to: file, atomically: true, encoding: .utf8)
        s.c.discoverProjects()
        // A failure puts the project and both chats back.
        s.launchFails = true
        let sessions = s.c.state.sessions
        await assertThrows("The terminal didn't open") { try await s.restore("In misc", .quickChat) }
        XCTAssertEqual(s.c.state.sessions, sessions); XCTAssertEqual(s.c.state.settings.quickChatProjectID, other.id); XCTAssertTrue(s.c.isProjectArchived(misc.id))
        XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8))
        s.launchFails = false
        try await s.restore("In misc", .quickChat)
        XCTAssertEqual(try Data(contentsOf: file), Data(original.replacingOccurrences(of: "completed", with: "active").utf8))
        XCTAssertEqual(s.c.view.quickChats.map(\.projectID), [other.id, misc.id])
        XCTAssertFalse(s.c.isProjectArchived(misc.id))
        try await s.c.closeQuickChatConversation(second)
        let titles = try await s.titles(.quickChat); XCTAssertEqual(titles, ["In other"])
        // Its project is gone: it can be read only.
        try FileManager.default.removeItem(atPath: other.path); s.c.discoverProjects()
        let past = try await s.c.pastSessions(.quickChat)[0], problem = await s.c.restoreProblem(past)
        XCTAssertEqual(problem, "Its project (other) no longer exists.")
    }

    // MARK: Finding

    @MainActor func testSearchLooksInTheMessagesAndShowsWhere() async throws {
        let s = try Stage(.claude); defer { s.close() }
        let id = s.manager.id
        try await s.start(id)
        try s.say(id, "Plan the Kyoto trip", "Day one: **Fushimi** Inari at dawn, before the crowds.\n\nDay two: 嵐山の竹林.")
        try await s.clearInTerminal(id, next: Stage.thread(2))
        try s.say(id, "Budget", "Here:\n\n```ymux-app\n{\"path\": \"/tmp/kyoto.html\"}\n```")
        try await s.clearInTerminal(id, next: Stage.thread(3))
        try s.say(id, "Current talk of Kyoto", "Yes")
        func find(_ query: String) async throws -> [PastSessionMatch] { try await s.c.searchPastSessions(.goalManager, query: query) }
        var found = try await find("kyoto")
        XCTAssertEqual(found.count, 1, "not the current one, nor an app's path")
        XCTAssertEqual(found[0].excerpt, DiscussionSearch.Excerpt(before: "Plan the ", match: "Kyoto", after: " trip"))
        found = try await find("fushimi inari")
        XCTAssertEqual(found.first?.excerpt?.text, "Day one: Fushimi Inari at dawn, before the crowds. Day two: 嵐山の竹林.")
        let entries = try await s.c.pastSessionEntries(found[0].id)
        XCTAssertEqual(found[0].entryID, entries[1].id, "the message it's in, for showing it")
        found = try await find("竹林"); XCTAssertEqual(found.first?.excerpt?.match, "竹林")
        found = try await find("meta"); XCTAssertEqual(found.map(\.excerpt), [nil, nil], "the project's name")
        found = try await find("nothing like it"); XCTAssertEqual(found, [])
    }

    func testTitlesAreTheFirstWordsTheUserWrote() {
        func title(_ bodies: String...) -> String { PastSession.title(bodies.map { GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: $0) }) }
        XCTAssertEqual(title("![Image](assets/a/b.png)\n\n## Why does **this** `fail`?\nMore"), "Why does this fail?")
        XCTAssertEqual(title("![Image](assets/a/b.png)", "Look at [notes](assets/n.txt)"), "Look at notes")
        XCTAssertEqual(title("> quoted\n\nreply"), "quoted")
        XCTAssertEqual(title(String(repeating: "long ", count: 100)).count, 161)
        XCTAssertEqual(PastSession.title([GoalLedgerEntry(author: "Goal manager", authorID: "m", kind: "update", body: "Done", quotedAction: "Goal “Ship” changed")]), "Goal “Ship” changed")
    }

    // MARK: Deleting

    @MainActor func testDeletingKeepsFilesAnotherConversationLinks() async throws {
        let s = try Stage(.claude); defer { s.close() }
        let id = s.manager.id, directory = try XCTUnwrap(s.c.discussionAttachmentDirectory(.goalManager))
        func file(_ name: String) throws -> (link: String, path: String) {
            let link = try LedgerAttachments.storeFile(Data(name.utf8), named: name, directory: directory, namespace: UUID().uuidString)
            return (link, LedgerMarkdown.attachmentPaths(in: link, directory: directory)[0].path)
        }
        let own = try file("own.txt"), shared = try file("shared.txt"), current = try file("current.txt")
        try await s.start(id)
        try s.say(id, "One " + own.link + shared.link + current.link, "Yes"); try await s.clearInTerminal(id, next: Stage.thread(2))
        try s.say(id, "Two " + shared.link, "Yes"); try await s.clearInTerminal(id, next: Stage.thread(3))
        try s.say(id, "Three " + current.link, "Yes")
        func exists(_ file: (link: String, path: String)) -> Bool { FileManager.default.fileExists(atPath: file.path) }
        var saved = try await s.c.pastSessions(.goalManager)
        try await s.c.deletePastSessions([saved[1].id], kind: .goalManager)
        XCTAssertFalse(exists(own)); XCTAssertTrue(exists(shared)); XCTAssertTrue(exists(current))
        saved = try await s.c.pastSessions(.goalManager); XCTAssertEqual(saved.count, 1)
        let entries = try await s.c.pastSessionEntries("gone"); XCTAssertEqual(entries, [])
        try await s.c.deletePastSessions(saved.map(\.id), kind: .goalManager)
        XCTAssertFalse(exists(shared)); XCTAssertTrue(exists(current))
        await assertThrows("This conversation was deleted.") { try await s.c.restorePastSession(saved[0].id) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: s.transcriptURL({ var m = s.manager; m.threadID = Stage.thread(2); return m }()).path), "the provider's own history isn't ymux's to delete")
    }

    // MARK: From before this version

    @MainActor func testClaudeAndPiTranscriptsFromBeforeAreListedOnceAndCanBeContinued() async throws {
        for provider in [AgentProvider.claude, .pi] {
            let s = try Stage(provider); defer { s.close() }
            let id = s.manager.id
            // Two earlier conversations whose discussions an older version threw away, and one whose transcript is gone.
            for (n, text) in [(11, "The word is juniper"), (12, "An older question")] {
                var earlier = s.manager; earlier.threadID = Stage.thread(n)
                try s.transcript(earlier, text, "Noted")
                if provider == .claude, n == 11 {
                    // ymux's own prompt, a command and a subagent's work aren't the user's words.
                    let url = s.transcriptURL(earlier), known = try String(contentsOf: url, encoding: .utf8)
                    let rows: [Object] = [
                        ["type": "user", "uuid": "u1", "timestamp": "2026-12-01T11:00:00.000Z", "message": ["role": "user", "content": "<command-name>/model</command-name>"]],
                        ["type": "user", "uuid": "u2", "timestamp": "2026-12-01T11:00:00.000Z", "isSidechain": true, "message": ["role": "user", "content": "Subagent prompt"]],
                        ["type": "user", "uuid": "u3", "timestamp": "2026-12-01T11:00:00.000Z", "origin": ["kind": "plugin"], "message": ["role": "user", "content": "The ymux plugin sent a message:\nymux goal reconciliation for IDs: 1."]],
                        ["type": "assistant", "uuid": "u4", "timestamp": "2026-12-01T11:00:01.000Z", "message": ["role": "assistant", "model": "haiku-20261001", "content": [["type": "text", "text": "Looking"]]]],
                        ["type": "user", "uuid": "u5", "timestamp": "2026-12-01T11:00:02.000Z", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t", "content": "SECRET OUTPUT"]]]],
                        ["type": "assistant", "uuid": "u6", "timestamp": "2026-12-01T11:00:03.000Z", "message": ["role": "assistant", "model": "haiku-20261001", "content": [["type": "text", "text": "Reviewed the goal"]]]]]
                    try (known + rows.map { jsonText($0) + "\n" }.joined()).write(to: url, atomically: true, encoding: .utf8)
                }
            }
            s.c.state.sessions[0].previousThreadIDs = [Stage.thread(11), Stage.thread(12), Stage.thread(13)]
            try s.say(id, "Current", "Yes")
            await s.c.importEarlierSessions(.goalManager)
            var saved = try await s.c.pastSessions(.goalManager)
            XCTAssertEqual(Set(saved.map(\.title)), ["The word is juniper", "An older question"], "\(provider)")
            XCTAssertTrue(saved.allSatisfy { $0.fromTranscript == true && $0.provider == provider })
            let first = try XCTUnwrap(saved.first { $0.title == "The word is juniper" })
            let entries = try await s.c.pastSessionEntries(first.id)
            if provider == .claude {
                XCTAssertEqual(entries.map(\.kind), ["reply", "message", "update"]); XCTAssertEqual(entries.map(\.body), ["The word is juniper", "Noted", "Reviewed the goal"])
                XCTAssertEqual(entries[2].quotedAction, "A goal changed"); XCTAssertEqual(first.model?.model, "haiku")
            } else { XCTAssertEqual(entries.map(\.body), ["The word is juniper", "Noted"]) }
            // A deleted one stays deleted, also when they're looked up again because Codex was away.
            try await s.c.deletePastSessions([try XCTUnwrap(saved.first { $0.title == "An older question" }).id], kind: .goalManager)
            await s.c.importEarlierSessions(.goalManager)
            saved = try await s.c.pastSessions(.goalManager); XCTAssertEqual(saved.map(\.title), ["The word is juniper"])
            try await s.restore("The word is juniper")
            let restored = try XCTUnwrap(s.c.view.recentManager)
            XCTAssertEqual(restored.threadID, Stage.thread(11)); XCTAssertEqual(restored.modelChoice, Stage.models[provider])
            let arguments = try XCTUnwrap(s.launched[restored.id]); XCTAssertTrue(arguments.contains(Stage.thread(11)), "\(arguments)")
            XCTAssertEqual(s.c.view.discussionForManager(restored.id)?.entries.first?.body, "The word is juniper")
            XCTAssertEqual(s.c.managerDiscussion.first?.body, "Current")
        }
    }

    @MainActor func testCodexThreadsFromBeforeAreReadFromItsTurns() async throws {
        let s = try Stage(.codex); defer { s.close() }
        func turn(_ id: String, _ text: String, _ answer: String, at: Double) -> Object {
            ["id": id, "status": "completed", "startedAt": at, "completedAt": at + 5, "items": [["type": "userMessage", "id": "i", "content": [["type": "text", "text": text]]], ["type": "agentMessage", "text": answer]]]
        }
        // Not connected yet: nothing is known about them, so they're looked up the next time.
        s.c.state.sessions[0].previousThreadIDs = ["old"]
        await s.c.importEarlierSessions(.goalManager)
        var titles = try await s.titles(); XCTAssertEqual(titles, [])
        try await s.connect(resumedThread: ["id": "old", "status": ["type": "idle"], "turns": [
            turn("t1", "Plan the week", "Here it is", at: 1_790_000_000), turn("t2", "ymux inbox delivery: you ended your turn with unread messages", "Read them", at: 1_790_000_100)]])
        await s.c.importEarlierSessions(.goalManager)
        titles = try await s.titles(); XCTAssertEqual(titles, ["Plan the week"])
        let past = try await s.c.pastSessions(.goalManager)[0], entries = try await s.c.pastSessionEntries(past.id)
        XCTAssertEqual(entries.map(\.kind), ["reply", "message", "update"]); XCTAssertEqual(past.lastUsedAt, Date(timeIntervalSince1970: 1_790_000_105))
        XCTAssertEqual(past.provider, .codex); XCTAssertNil(past.model)
    }

    // MARK: The phone

    @MainActor func testThePhonesClearKeepsTheConversation() async throws {
        let s = try Stage(.codex); defer { s.close() }
        try await s.connect()
        try s.say(s.manager.id, "From the phone", "Yes")
        _ = try await HostService(model: s.c, ymuxVersion: "test").clearManager(HostAPI.ManagerClear(requestID: UUID().uuidString))
        let titles = try await s.titles(); XCTAssertEqual(titles, ["From the phone"])
    }
}
