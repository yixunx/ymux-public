#if os(macOS)
import AppKit
import YmuxMac
#endif
import XCTest
import YmuxProtocol
@testable import YmuxCore

/// #325: files pasted or attached to the goal manager, quick chat, an agent messaged directly
/// and a goal's lead reach the agent as absolute paths it can read; the goal manager's and quick
/// chat's are kept in their own folders, until their conversation is deleted from Past Sessions (#479).
final class DiscussionAttachmentTests: XCTestCase {
    private struct Setup {
        let c: Coordinator, root: URL, manager: Session, chat: Session
        @MainActor func cleanup() { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
    }
    @MainActor private func fixture() throws -> Setup {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-discussion-attach-空 格-\"-\\-\n-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("misc"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects()
        let misc = try XCTUnwrap(c.projects.first { $0.name == "misc" })
        c.state.settings.quickChatProjectID = misc.id
        var manager = Session(projectID: "meta", title: "Goal manager", workspace: root.path, manager: true); manager.threadID = "manager-thread"; manager.activity = "Idle"
        var chat = Session(projectID: misc.id, title: "Quick chat", workspace: misc.path)
        chat.standalone = true; chat.quickChat = true; chat.threadID = "chat-thread"; chat.activity = "Idle"
        c.state.sessions = [manager, chat]
        return Setup(c: c, root: root, manager: manager, chat: chat)
    }
    #if os(macOS)
    @MainActor func testLongTextPasteUsesEachDiscussionsOwnFolder() throws {
        let s = try fixture(); defer { s.cleanup() }
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        for kind in SessionDiscussionKind.allCases {
            board.clearContents()
            board.setString(String(repeating: "文", count: 7999), forType: .string)
            XCTAssertNil(try s.c.importDiscussionPasteboard(kind, pasteboard: board))
            let text = String(repeating: "文", count: 8000)
            board.clearContents(); board.setString(text, forType: .string)
            let link = try XCTUnwrap(s.c.importDiscussionPasteboard(kind, pasteboard: board))
            let folder = try XCTUnwrap(s.c.discussionAttachmentDirectory(kind))
            let file = folder.appendingPathComponent(target(link))
            XCTAssertEqual(file.lastPathComponent, "Pasted.txt")
            XCTAssertEqual(try Data(contentsOf: file), Data(text.utf8))
            XCTAssertTrue(s.c.discussionDelivery(kind == .quickChat ? s.chat.id : s.manager.id, text: link).contains(file.path))
        }
    }
    #endif
    private func png() throws -> Data {
        #if os(macOS)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32)!
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        #else
        return LinuxTestAttachments.png
        #endif
    }
    /// The path inside `markdown`'s `(assets/…)` link.
    private func target(_ markdown: String) -> String { String(markdown.split(separator: "(").last!.dropLast()) }
    /// What a paste of `png` and a pick of `file` insert in `kind`'s box (the Mac's importers).
    @MainActor private func attach(_ c: Coordinator, _ kind: SessionDiscussionKind, file: URL) throws -> (picture: String, file: String) {
        let directory = try XCTUnwrap(c.discussionAttachmentDirectory(kind))
        let picture = try LedgerAttachments.image(png(), directory: directory, namespace: UUID().uuidString)
        #if os(macOS)
        let link = try c.importDiscussionFile(kind, url: file)
        #else
        let link = try LedgerAttachments.file(file, directory: directory, namespace: UUID().uuidString)
        #endif
        return (picture, link)
    }
    @MainActor private func intent(_ c: Coordinator, _ id: String) -> String { c.state.sessions.first { $0.id == id }?.intent ?? "" }

    @MainActor func testQuickChatAttachmentAndRequestsAreScopedToTheirSession() async throws {
        let s = try fixture(); defer { s.cleanup() }
        let c = s.c
        var other = Session(projectID: s.chat.projectID, title: "Quick chat", workspace: s.chat.workspace)
        other.quickChat = true; other.standalone = true; other.threadID = "other-thread"; other.activity = "Idle"
        c.state.sessions.append(other)
        let directory = try XCTUnwrap(c.discussionAttachmentDirectory(.quickChat))
        let link = try LedgerAttachments.image(png(), directory: directory, namespace: UUID().uuidString)
        let file = target(link)
        c.recordDiscussionUserMessage(s.chat.id, text: link)
        for index in 0..<60 { c.recordDiscussionUserMessage(other.id, text: "Message \(index)") }
        let service = HostService(model: c, hostName: "fixture", ymuxVersion: "1")
        let client = HostClient(timeout: 5), pipe = MemoryPipe()
        service.serve(pipe.host, caller: .human(via: "test"))
        try await client.connect(pipe.client)
        try await client.loadManager(conversationID: other.id, quick: true)
        let page = try await client.quickChatDiscussion(other.id)
        let previous = try await client.quickChatDiscussion(other.id, before: XCTUnwrap(page.before))
        XCTAssertEqual(previous.entries.last?.markdown, "Message 0")
        let data = try await client.managerAttachment(path: file, conversationID: s.chat.id, quick: true)
        XCTAssertEqual(data, try Data(contentsOf: directory.appendingPathComponent(file)))
        do {
            _ = try await client.managerAttachment(path: file, conversationID: other.id, quick: true)
            XCTFail("a sibling chat read an unlinked file")
        } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "not_found") }
        let question: Object = ["id": "q", "question": "Use this?", "options": [["label": "OK"]]]
        c.attention.append(Attention(id: "a", wireID: 1, method: "claude/requestUserInput",
                                     params: ["toolTitle": "Question", "questions": [question]], sessionID: other.id, generation: 0))
        for _ in 0..<100 {
            if await client.snapshot().quickChats?.last?.pendingRequests?.first?.id == "a" { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.quickChats?.last?.pendingRequests?.first?.id, "a")
        XCTAssertNil(snapshot.quickChats?.first?.pendingRequests)
        XCTAssertNil(snapshot.manager?.pendingRequests)
        XCTAssertEqual(snapshot.quickChatThread?.sessionID, other.id)
        try c.archive(s.chat.id)
        XCTAssertEqual(c.quickChat?.id, other.id)
        XCTAssertEqual(c.quickChatDiscussion.count, 60)
        let saved = try await c.pastSessions(.quickChat)
        XCTAssertEqual(saved.first?.sessionID, s.chat.id)
        await client.disconnect()
    }

    @MainActor func testTheGoalManagerGetsItsFilesPathsAndDeletingItsConversationRemovesThem() async throws {
        let s = try fixture(); defer { s.cleanup() }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await s.c.client.connect(endpoint: peer.endpoint, token: "test")
        let source = s.root.appendingPathComponent("notes.txt"); try Data("the notes".utf8).write(to: source)
        let (picture, file) = try attach(s.c, .goalManager, file: source)
        XCTAssertTrue(picture.hasPrefix("![Image](assets/") && file.hasPrefix("[notes.txt](assets/"), picture + file)
        let directory = try XCTUnwrap(s.c.discussionAttachmentDirectory(.goalManager))
        XCTAssertEqual(directory.path, s.root.resolvingSymlinksInPath().appendingPathComponent("data/discussion-attachments/goal-manager").path)
        let picturePath = directory.appendingPathComponent(target(picture)).path, filePath = directory.appendingPathComponent(target(file)).path
        XCTAssertEqual(try String(contentsOfFile: filePath, encoding: .utf8), "the notes")

        let text = "Look at these\n\n" + picture + "\n\n" + file
        _ = try await s.c.messageGoalManager(text)
        // The discussion keeps what the user wrote, links relative to its folder, for the page to show.
        XCTAssertEqual(s.c.managerDiscussion.last?.body, text)
        // The manager gets the text and where each file is, as the lead does for review comments.
        XCTAssertEqual(intent(s.c, s.manager.id), text + "\n\nFiles the user attached, which you can read at these paths:\n- \(target(picture)) is \(picturePath)\n- \(target(file)) is \(filePath)")
        // A message without files goes as written.
        s.c.state.sessions[0].activeTurn = nil; s.c.state.sessions[0].activity = "Idle"
        _ = try await s.c.messageGoalManager("Thanks")
        XCTAssertEqual(intent(s.c, s.manager.id), "Thanks")

        // Clear keeps them with the conversation; deleting that removes them, but not a file
        // pasted into the box and not sent yet.
        let pending = try LedgerAttachments.storeFile(Data("draft".utf8), named: "draft.txt", directory: directory, namespace: UUID().uuidString)
        s.c.clearSessionDiscussion(s.c.state.sessions[0])
        XCTAssertTrue(s.c.managerDiscussion.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: picturePath) && FileManager.default.fileExists(atPath: filePath))
        let saved = try await s.c.pastSessions(.goalManager)
        XCTAssertGreaterThan(try XCTUnwrap(saved.first).bytes, try png().count, "what it takes on disk counts its files")
        try await s.c.deletePastSessions(saved.map(\.id), kind: .goalManager)
        XCTAssertFalse(FileManager.default.fileExists(atPath: picturePath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: filePath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().path), "and the folders left empty")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(target(pending)).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "the original is the user's")
    }

    @MainActor func testQuickChatHasItsOwnFolderAndDeletingRemovesOnlyItsFiles() async throws {
        let s = try fixture(); defer { s.cleanup() }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await s.c.client.connect(endpoint: peer.endpoint, token: "test")
        let source = s.root.appendingPathComponent("trace.log"); try Data("trace".utf8).write(to: source)
        let chatFiles = try attach(s.c, .quickChat, file: source)
        let managerFiles = try attach(s.c, .goalManager, file: source)
        let chatDirectory = try XCTUnwrap(s.c.discussionAttachmentDirectory(.quickChat)), managerDirectory = try XCTUnwrap(s.c.discussionAttachmentDirectory(.goalManager))
        XCTAssertNotEqual(chatDirectory, managerDirectory)

        _ = try await s.c.messageQuickChat("Why does this fail? " + chatFiles.file + "\n\n" + chatFiles.picture)
        let delivered = intent(s.c, s.chat.id)
        XCTAssertTrue(delivered.hasSuffix("Files the user attached, which you can read at these paths:\n- \(target(chatFiles.file)) is \(chatDirectory.appendingPathComponent(target(chatFiles.file)).path)\n- \(target(chatFiles.picture)) is \(chatDirectory.appendingPathComponent(target(chatFiles.picture)).path)"), delivered)
        XCTAssertFalse(s.c.quickChatDiscussion.last!.body.contains("Files the user attached"))
        // Each discussion resolves only its own folder: the manager's link means nothing to quick chat.
        s.c.state.sessions[1].activeTurn = nil; s.c.state.sessions[1].activity = "Idle"
        _ = try await s.c.messageQuickChat("And this? " + managerFiles.file)
        XCTAssertEqual(intent(s.c, s.chat.id), "And this? " + managerFiles.file)
        _ = try await s.c.messageGoalManager("Mine " + managerFiles.picture)

        s.c.clearSessionDiscussion(s.c.state.sessions[1])
        try await s.c.deletePastSessions(try await s.c.pastSessions(.quickChat).map(\.id), kind: .quickChat)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chatDirectory.appendingPathComponent(target(chatFiles.file)).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: chatDirectory.appendingPathComponent(target(chatFiles.picture)).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: managerDirectory.appendingPathComponent(target(managerFiles.file)).path), "deleting quick chat's conversation leaves the manager's files")
        XCTAssertTrue(FileManager.default.fileExists(atPath: managerDirectory.appendingPathComponent(target(managerFiles.picture)).path))
    }

    /// Claude Code asks before reading outside the project; the goal manager and quick chat
    /// may read their own attachment folder, and nothing else is added.
    @MainActor func testClaudeManagerAndQuickChatUseSettingsForTheirAttachmentFolderWithoutAddDir() throws {
        let s = try fixture(); defer { s.cleanup() }
        s.c.state.settings.claudeExecutable = "/usr/bin/true"
        var worker = Session(projectID: "meta", title: "Worker", workspace: s.root.path); worker.threadID = "worker-thread"
        s.c.state.sessions.append(worker)
        for i in s.c.state.sessions.indices { s.c.state.sessions[i].modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low"); s.c.claudePlugins[s.c.state.sessions[i].id] = s.root.appendingPathComponent("plugin") }
        func added(_ id: String) throws -> [String] {
            let args = try s.c.claudeArguments(try XCTUnwrap(s.c.state.sessions.first { $0.id == id }))
            XCTAssertFalse(args.contains("--add-dir"))
            let settingsIndices = args.indices.filter { args[$0] == "--settings" }
            XCTAssertEqual(settingsIndices.count, id == worker.id ? 0 : 1)
            guard let index = settingsIndices.first else { return [] }
            let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(args[index + 1].utf8)) as? Object)
            return try XCTUnwrap(object(settings["permissions"])["additionalDirectories"] as? [String])
        }
        XCTAssertEqual(try added(s.manager.id), [s.c.discussionAttachmentDirectory(.goalManager)!.path])
        XCTAssertEqual(try added(s.chat.id), [s.c.discussionAttachmentDirectory(.quickChat)!.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: s.c.discussionAttachmentDirectory(.quickChat)!.path), "created, so Claude Code accepts it")
        XCTAssertEqual(try added(worker.id), [])
    }

    @MainActor func testClaudeSettingsPreservesOtherSettingsAndMergesAdditionalDirectories() throws {
        let path = "/tmp/空 格/\"quoted\"/back\\slash/line\nbreak"
        let existing: Object = ["theme": "dark", "env": ["EXAMPLE": "retained"],
                                "permissions": ["defaultMode": "auto", "allow": ["Read"],
                                                "additionalDirectories": ["/existing", path]]]
        let text = try Coordinator.claudeSettings(existing, additionalDirectories: [path, "/new"])
        let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
        XCTAssertEqual(settings["theme"] as? String, "dark")
        XCTAssertEqual(object(settings["env"])["EXAMPLE"] as? String, "retained")
        let permissions = object(settings["permissions"])
        XCTAssertEqual(permissions["defaultMode"] as? String, "auto")
        XCTAssertEqual(permissions["allow"] as? [String], ["Read"])
        XCTAssertEqual(permissions["additionalDirectories"] as? [String], ["/existing", path, "/new"])
    }

    /// The goal page's "Message the agent directly": the paste goes to the goal's folder, and
    /// the agent gets the absolute paths with the text (`withAttachmentPaths`).
    @MainActor func testADirectMessageResolvesTheGoalsFiles() throws {
        let s = try fixture(); defer { s.cleanup() }
        let project = s.root.appendingPathComponent("projects/misc").path
        var goal = Goal(managerID: s.manager.id, title: "Direct")
        goal.automaticOwner = true; goal.projectIDs = [project]
        s.c.state.goals = [goal]
        try s.c.ensureGoalLedger(goal.id)
        let picture = try s.c.importGoalLedgerImage(goal.id, data: png())
        let folder = try XCTUnwrap(s.c.goalLedgerURL(goal.id)?.deletingLastPathComponent())
        let text = "Is this right? " + picture + " and [x](assets/../escape.txt)"
        XCTAssertEqual(Coordinator.withAttachmentPaths(text, directory: folder),
                       text + "\n\nFiles the user attached, which you can read at these paths:\n- \(target(picture)) is \(folder.appendingPathComponent(target(picture)).path)")
        XCTAssertEqual(Coordinator.withAttachmentPaths("No files", directory: folder), "No files")
        XCTAssertEqual(Coordinator.withAttachmentPaths(text, directory: nil), text, "a remote goal has no local folder")
    }

    /// A goal discussion reply reaches the lead in `<user_reply>` with the same note, and the
    /// ledger read tool lists each entry's files (as `ymux_read_review_comment` does).
    @MainActor func testTheLeadGetsAReplysFilesAsPaths() throws {
        let s = try fixture(); defer { s.cleanup() }
        let project = s.root.appendingPathComponent("projects/misc").path
        var owner = Session(projectID: project, title: "Owner", workspace: project, manager: true)
        owner.threadID = "owner-thread"; owner.activity = "Idle"; owner.coordinatorGeneration = 1
        var goal = Goal(managerID: owner.id, title: "Feedback")
        goal.automaticOwner = true; goal.projectIDs = [project]; goal.coordinatorGeneration = 1; goal.workState = "agent"
        owner.coordinatorGoalID = goal.id
        s.c.state.sessions.append(owner); s.c.state.goals = [goal]
        try s.c.ensureGoalLedger(goal.id)
        let folder = try XCTUnwrap(s.c.goalLedgerURL(goal.id)?.deletingLastPathComponent())
        let picture = try s.c.importGoalLedgerImage(goal.id, data: png())
        let source = s.root.appendingPathComponent("crash.log"); try Data("boom".utf8).write(to: source)
        let file = try s.c.importGoalLedgerFile(goal.id, url: source)
        try s.c.sendGoalMessage(goal.id, text: "It crashes:\n\n" + picture + "\n\n" + file)
        let entry = try XCTUnwrap(s.c.goalLedger(goal.id).last)

        let current = try XCTUnwrap(s.c.state.goals?.first)
        let messages = try XCTUnwrap(s.c.directReplyMessages(current, owner: owner))
        let prompt = try XCTUnwrap(s.c.directReplyPrompt(current, owner: owner, messages: messages, running: false)).text
        let note = "Files the user attached, which you can read at these paths:\n- \(target(picture)) is \(folder.appendingPathComponent(target(picture)).path)\n- \(target(file)) is \(folder.appendingPathComponent(target(file)).path)"
        XCTAssertTrue(prompt.contains("\n</user_reply>\n\n" + note), prompt)
        XCTAssertEqual(try String(contentsOfFile: folder.appendingPathComponent(target(file)).path, encoding: .utf8), "boom", "the path is readable")

        let page = try s.c.goalLedgerPage(goal.id, managerID: owner.id, afterID: "", limit: 20)
        let listed = try XCTUnwrap((page["entries"] as? [Object])?.first { $0["id"] as? String == entry.id })
        XCTAssertEqual((listed["attachments"] as? [Object])?.map { $0["path"] as? String }, [folder.appendingPathComponent(target(picture)).path, folder.appendingPathComponent(target(file)).path])
        XCTAssertEqual((listed["attachments"] as? [Object])?.map { $0["target"] as? String }, [target(picture), target(file)])
        XCTAssertTrue((page["entries"] as? [Object])?.filter { $0["id"] as? String != entry.id }.allSatisfy { $0["attachments"] == nil } == true, "entries without files have none")
    }

    #if os(macOS)
    /// The goal manager's box imports a pasted file and image into its own folder.
    @MainActor func testPastingIntoTheManagersBoxStoresInItsFolder() throws {
        let s = try fixture(); defer { s.cleanup() }
        let source = s.root.appendingPathComponent("plan.md"); try Data("# Plan".utf8).write(to: source)
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        board.clearContents(); board.writeObjects([source as NSURL])
        let link = try XCTUnwrap(s.c.importDiscussionPasteboard(.goalManager, pasteboard: board))
        XCTAssertTrue(link.hasPrefix("[plan.md](assets/"), link)
        let directory = try XCTUnwrap(s.c.discussionAttachmentDirectory(.goalManager))
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent(target(link)), encoding: .utf8), "# Plan")
        board.clearContents(); board.setData(try png(), forType: .png)
        let image = try XCTUnwrap(s.c.importDiscussionPasteboard(.quickChat, pasteboard: board))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(s.c.discussionAttachmentDirectory(.quickChat)).appendingPathComponent(target(image)).path))
        board.clearContents(); board.setString("words", forType: .string)
        XCTAssertNil(try s.c.importDiscussionPasteboard(.goalManager, pasteboard: board), "text pastes as text")
        // The limits are the goal reply's: 20 files at a time.
        board.clearContents(); board.writeObjects(Array(repeating: source as NSURL, count: 21))
        XCTAssertThrowsError(try s.c.importDiscussionPasteboard(.goalManager, pasteboard: board))
    }
    #endif
}
