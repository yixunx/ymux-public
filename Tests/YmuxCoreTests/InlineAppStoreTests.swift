import XCTest
@testable import YmuxCore
import YmuxProtocol

/// #356: the owning host copies an agent's app into the discussion when it saves the entry,
/// keeps the app's state beside the copy, and follows the entry's edits, deletion and Clear.
@MainActor final class InlineAppStoreTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    private struct Setup { let c: Coordinator; let root: URL; let goalID: String; let owner: String }
    /// A goal whose discussion folder is under `root`, with `root` resolved (`/private/var/…`), so
    /// the apps' paths have no symbolic link in them.
    private func fixture() throws -> Setup {
        let base = URL(fileURLWithPath: InlineAppFiles.realPath(FileManager.default.temporaryDirectory.path)!)
        let root = base.appendingPathComponent("ymux-inline-apps-" + UUID().uuidString)
        roots.append(root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        let owner = Session(projectID: root.path, title: "Owner", workspace: root.path, manager: true)
        c.state.sessions = [owner]
        let goal = try c.updateGoal(managerID: owner.id, args: ["title": "Archive candidates"])
        return Setup(c: c, root: root, goalID: goal.id, owner: owner.id)
    }
    private func app(_ s: Setup, _ name: String = "app.html", html: String = "<!doctype html><p>Pick</p>") throws -> URL {
        let url = s.root.appendingPathComponent(name)
        try Data(html.utf8).write(to: url)
        return url
    }
    private func block(_ path: String, title: String = "Pick", extra: String = "") -> String {
        "```ymux-app\n{\"path\":\"\(path)\",\"title\":\"\(title)\",\"height\":300\(extra)}\n```"
    }
    @discardableResult private func post(_ s: Setup, _ message: String) throws -> GoalLedgerEntry {
        _ = try s.c.updateGoal(managerID: s.owner, args: ["goal_id": s.goalID, "expected_revision": s.c.state.goals!.first { $0.id == s.goalID }!.revision, "ledger_message": message])
        return s.c.goalLedger(s.goalID).last!
    }
    private func assets(_ s: Setup) -> URL { s.c.goalLedgerURL(s.goalID)!.deletingLastPathComponent() }
    private func blocks(_ entry: GoalLedgerEntry) -> [InlineApp.Block] { InlineApp.fences(in: entry.body).compactMap(\.block) }

    func testSavingAnAgentEntryCopiesItsApp() async throws {
        let s = try fixture()
        let source = try app(s)
        let entry = try post(s, "Choose what to archive.\n\n" + block(source.path, extra: ",\"snapshot\":\"assets/x\",\"error\":\"agent wrote this\""))
        let saved = try XCTUnwrap(blocks(entry).first)
        let snapshot = try XCTUnwrap(saved.snapshot)
        XCTAssertTrue(InlineApp.isSnapshotPath(snapshot), snapshot)
        XCTAssertTrue(snapshot.hasPrefix("assets/" + s.goalID + "/"))
        XCTAssertNil(saved.error)
        XCTAssertEqual(saved.path, source.path)
        XCTAssertTrue(entry.body.hasPrefix("Choose what to archive.\n\n```ymux-app\n"))
        // The copy is what later opens show, also after the file moved.
        try FileManager.default.removeItem(at: source)
        let ref = InlineApp.Ref(surface: .goal(s.goalID), entryID: entry.id, index: 0)
        let html = try await s.c.inlineAppSnapshot(ref, snapshot: snapshot)
        XCTAssertEqual(String(decoding: html, as: UTF8.self), "<!doctype html><p>Pick</p>")
        let noState = try await s.c.inlineAppState(ref)
        XCTAssertNil(noState)
        // The archive keeps the block, so the Markdown record names the app.
        s.c.flushLedgerExports()
        XCTAssertTrue(try String(contentsOf: s.c.goalLedgerURL(s.goalID)!, encoding: .utf8).contains(snapshot))
    }

    func testFilesThatArentAllowedGetAnErrorInsteadOfACopy() throws {
        let s = try fixture()
        let real = try app(s)
        let folder = s.root.appendingPathComponent("folder.html")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = s.root.appendingPathComponent("link.html")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let linkedFolder = s.root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linkedFolder, withDestinationURL: s.root)
        let big = s.root.appendingPathComponent("big.html")
        try Data(count: InlineApp.maximumHTMLBytes + 1).write(to: big)
        let text = try app(s, "notes.txt")
        let cases: [(String, String)] = [
            ("app.html", "absolute"), (s.root.path + "/../" + s.root.lastPathComponent + "/app.html", "`..`"), (folder.path, "regular file"),
            (link.path, "symbolic link"), (linkedFolder.path + "/app.html", "symbolic link"), (big.path, "10 MiB"),
            (text.path, ".html"), (s.root.appendingPathComponent("missing.html").path, "doesn't exist"),
        ]
        for (path, reason) in cases {
            let entry = try post(s, block(path))
            let saved = try XCTUnwrap(blocks(entry).first, path)
            XCTAssertNil(saved.snapshot, path)
            XCTAssertTrue(saved.error?.contains(reason) == true, "\(path): \(saved.error ?? "no error")")
        }
        // Only the first four apps of an entry are copied.
        let many = try post(s, (0..<5).map { _ in block(real.path) }.joined(separator: "\n\n"))
        XCTAssertEqual(blocks(many).map { $0.snapshot != nil }, [true, true, true, true, false])
        XCTAssertTrue(blocks(many)[4].error?.contains("at most 4") == true)
        // A user's reply is never prepared: its block stays text.
        try s.c.postGoalLedgerReply(s.goalID, text: block(real.path))
        XCTAssertNil(blocks(s.c.goalLedger(s.goalID).last!).first?.snapshot)
    }

    func testStateIsKeptBesideTheCopyAndFollowsEditsAndDeletion() async throws {
        let s = try fixture()
        let entry = try post(s, "Intro\n\n" + block(try app(s).path))
        let ref = InlineApp.Ref(surface: .goal(s.goalID), entryID: entry.id, index: 0)
        try await s.c.setInlineAppState(ref, snapshot: try XCTUnwrap(blocks(entry).first?.snapshot), state: #"{"keep":[1]}"#)
        let restored = try await s.c.inlineAppState(ref)
        XCTAssertEqual(restored, #"{"keep":[1]}"#)
        for bad in ["{oops", "\"" + String(repeating: "x", count: InlineApp.maximumStateBytes) + "\""] {
            do { try await s.c.setInlineAppState(ref, snapshot: blocks(entry).first?.snapshot ?? "", state: bad); XCTFail("saved \(bad.prefix(10))") } catch {}
        }
        let snapshot = try XCTUnwrap(blocks(entry).first?.snapshot)
        let folder = assets(s).appendingPathComponent(InlineApp.snapshotFolder(snapshot)!)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("state.json").path))

        // Editing the text around the app keeps its state; changing the block starts it over.
        try s.c.editGoalLedgerComment(s.goalID, entryID: entry.id, text: entry.body.replacingOccurrences(of: "Intro", with: "Changed intro"), expectedRevision: 0)
        let kept = try await s.c.inlineAppState(ref)
        XCTAssertEqual(kept, #"{"keep":[1]}"#)
        var edited = s.c.goalLedger(s.goalID).last!
        try s.c.editGoalLedgerComment(s.goalID, entryID: entry.id, text: edited.body.replacingOccurrences(of: "\"title\":\"Pick\"", with: "\"title\":\"Pick again\""), expectedRevision: 1)
        let reset = try await s.c.inlineAppState(ref)
        XCTAssertNil(reset)
        edited = s.c.goalLedger(s.goalID).last!
        XCTAssertEqual(blocks(edited).first?.snapshot, snapshot, "The copy stays")
        // A snapshot typed into an edit isn't taken: only ymux makes copies.
        let other = try post(s, block(try app(s, "other.html").path))
        let otherSnapshot = try XCTUnwrap(blocks(other).first?.snapshot)
        try s.c.editGoalLedgerComment(s.goalID, entryID: entry.id, text: edited.body + "\n\n" + block("/x.html", extra: ",\"snapshot\":\"\(otherSnapshot)\""), expectedRevision: 2)
        let stolen = blocks(s.c.goalLedger(s.goalID).first { $0.id == entry.id }!)
        XCTAssertEqual(stolen.count, 2)
        XCTAssertNil(stolen[1].snapshot)
        XCTAssertNotNil(stolen[1].error)

        // Deleting the entry removes the copy and the state; the app is gone.
        try s.c.deleteGoalLedgerComment(s.goalID, entryID: entry.id, expectedRevision: 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        do { _ = try await s.c.inlineAppState(ref); XCTFail("The deleted entry's app answered") } catch {}
        // The other entry's copy is untouched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: assets(s).appendingPathComponent(otherSnapshot).path))
    }

    /// A save for a copy the app no longer runs (it was reloaded, or an edit moved its block) is refused.
    func testAStaleAppCantSaveIntoItsSuccessor() async throws {
        let s = try fixture()
        let entry = try post(s, block(try app(s).path))
        let ref = InlineApp.Ref(surface: .goal(s.goalID), entryID: entry.id, index: 0)
        let old = try XCTUnwrap(blocks(entry).first?.snapshot)
        try await s.c.reloadInlineApp(ref)
        do { try await s.c.setInlineAppState(ref, snapshot: old, state: "[1]"); XCTFail("saved into the reloaded app") } catch {}
        let state = try await s.c.inlineAppState(ref)
        XCTAssertNil(state)
    }

    /// Agent text ymux doesn't prepare can't name a copy, nor can an entry name another goal's.
    func testForgedSnapshotsNameNoApp() async throws {
        let s = try fixture()
        let victim = try post(s, block(try app(s).path))
        let snapshot = try XCTUnwrap(blocks(victim).first?.snapshot)
        // The lead's new description, shown as an "Updated goal description" entry, isn't prepared.
        _ = try s.c.updateGoal(managerID: s.owner, args: ["goal_id": s.goalID, "expected_revision": s.c.state.goals!.first { $0.id == s.goalID }!.revision,
                                                     "detail": "New plan\n\n" + block("/x.html", extra: ",\"snapshot\":\"\(snapshot)\"")])
        let described = try XCTUnwrap(s.c.goalLedger(s.goalID).last { $0.body.hasPrefix("Updated goal description") })
        XCTAssertNil(blocks(described).first?.snapshot)
        do { _ = try s.c.inlineAppEntry(InlineApp.Ref(surface: .goal(s.goalID), entryID: described.id, index: 0)); XCTFail() } catch {}
        // Another goal in the same project, sharing the discussion folder.
        let other = try s.c.updateGoal(managerID: s.owner, args: ["title": "Other goal"])
        XCTAssertFalse(InlineApp.snapshot(snapshot, belongsTo: .goal(other.id)))
        XCTAssertTrue(InlineApp.snapshot(snapshot, belongsTo: .goal(s.goalID)))
        XCTAssertFalse(LedgerMarkdown.readableTargets(victim, surface: .goal(other.id)).contains(snapshot))
    }

    #if !os(Linux)
    /// A FIFO in the app's place is refused at once instead of blocking the host.
    func testAFIFOIsRefusedWithoutWaiting() throws {
        let s = try fixture()
        let fifo = s.root.appendingPathComponent("pipe.html")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let start = Date()
        let entry = try post(s, block(fifo.path))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        XCTAssertTrue(blocks(entry).first?.error?.contains("regular file") == true, blocks(entry).first?.error ?? "")
    }
    #endif

    func testRemovingTheBlockInAnEditRemovesItsCopy() throws {
        let s = try fixture()
        let entry = try post(s, "Intro\n\n" + block(try app(s).path))
        let snapshot = try XCTUnwrap(blocks(entry).first?.snapshot)
        try s.c.editGoalLedgerComment(s.goalID, entryID: entry.id, text: "Intro only", expectedRevision: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: assets(s).appendingPathComponent(snapshot).path))
    }

    func testReloadCopiesTheSourceAgainAndStartsTheStateOver() async throws {
        let s = try fixture()
        let source = try app(s)
        let entry = try post(s, block(source.path))
        let ref = InlineApp.Ref(surface: .goal(s.goalID), entryID: entry.id, index: 0)
        let first = try XCTUnwrap(blocks(entry).first?.snapshot)
        try await s.c.setInlineAppState(ref, snapshot: first, state: "[1]")
        try Data("<p>Version 2</p>".utf8).write(to: source)
        let revision = s.c.state.goals!.first { $0.id == s.goalID }!.revision
        try await s.c.reloadInlineApp(ref)
        let reloaded = s.c.goalLedger(s.goalID).last!
        let second = try XCTUnwrap(blocks(reloaded).first?.snapshot)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(reloaded.revision, 1, "Clients redraw the entry")
        XCTAssertNil(reloaded.editedAt)
        XCTAssertGreaterThan(s.c.state.goals!.first { $0.id == s.goalID }!.revision, revision)
        let html = try await s.c.inlineAppSnapshot(ref, snapshot: second)
        XCTAssertEqual(String(decoding: html, as: UTF8.self), "<p>Version 2</p>")
        let state = try await s.c.inlineAppState(ref)
        XCTAssertNil(state)
        XCTAssertFalse(FileManager.default.fileExists(atPath: assets(s).appendingPathComponent(first).path))
        // A source that's gone: Reload refuses and the app keeps its copy.
        try FileManager.default.removeItem(at: source)
        do { try await s.c.reloadInlineApp(ref); XCTFail("Reloaded a missing file") } catch { XCTAssertTrue(error.localizedDescription.contains("doesn't exist")) }
        XCTAssertEqual(blocks(s.c.goalLedger(s.goalID).last!).first?.snapshot, second)
    }

    func testOfflineManagerReplyCopiesItsAppOnceAcrossRepeatedReads() throws {
        let s = try fixture()
        let reply = block(try app(s).path)
        let turn: Object = ["id": "offline", "status": "completed", "items": [["type": "agentMessage", "text": reply]]]
        s.c.reconcileObservedThread(["turns": [turn]], sessionID: s.owner)
        let entry = try XCTUnwrap(s.c.managerDiscussion.first)
        let snapshot = try XCTUnwrap(blocks(entry).first?.snapshot)
        let directory = try XCTUnwrap(s.c.discussionAttachmentDirectory(.goalManager))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(snapshot).path))
        let parent = directory.appendingPathComponent("assets")
        let copies = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        s.c.reconcileObservedThread(["turns": [turn]], sessionID: s.owner)
        s.c.recordDiscussionReply(s.owner, turn: turn)
        XCTAssertEqual(s.c.managerDiscussion, [entry])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted(), copies.sorted())
    }

    func testTheGoalManagersAnswerCopiesItsAppWhichStaysUntilItsConversationIsDeleted() async throws {
        let s = try fixture()
        var manager = Session(projectID: "meta", title: "Goal manager", workspace: s.root.path, manager: true); manager.threadID = "manager-thread"; manager.activity = "Idle"
        s.c.state.sessions.append(manager)
        let top = try XCTUnwrap(s.c.topManager)
        s.c.recordDiscussionReply(top.id, turn: ["id": "t1", "items": [["type": "agentMessage", "text": "Here:\n\n" + block(try app(s).path)]]])
        let entry = try XCTUnwrap(s.c.managerDiscussion.last)
        let snapshot = try XCTUnwrap(blocks(entry).first?.snapshot)
        let directory = try XCTUnwrap(s.c.discussionAttachmentDirectory(.goalManager))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(snapshot).path))
        let ref = InlineApp.Ref(surface: .manager, entryID: entry.id, index: 0)
        try await s.c.setInlineAppState(ref, snapshot: snapshot, state: #"{"a":1}"#)
        try await s.c.reloadInlineApp(ref)
        let reloaded = try XCTUnwrap(blocks(s.c.managerDiscussion.last!).first?.snapshot)
        XCTAssertNotEqual(reloaded, snapshot)
        s.c.clearSessionDiscussion(top)
        // Read in Past Sessions (#479), it still runs, with its state; it can't be reloaded there.
        let saved = try await s.c.pastSessions(.goalManager)
        do { _ = try await s.c.inlineAppSnapshot(ref, snapshot: reloaded); XCTFail("Not open yet") } catch {}
        _ = try await s.c.pastSessionEntries(try XCTUnwrap(saved.first).id)
        let html = try await s.c.inlineAppSnapshot(ref, snapshot: reloaded)
        XCTAssertFalse(html.isEmpty)
        do { try await s.c.reloadInlineApp(ref); XCTFail("Reloaded a past app") } catch { XCTAssertTrue(error.localizedDescription.contains("Restore this conversation"), error.localizedDescription) }
        try await s.c.deletePastSessions(saved.map(\.id), kind: .goalManager)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(InlineApp.snapshotFolder(reloaded)!).path))
    }

    /// What a confirmed Send posts: a normal reply from the user, which reaches the owner's inbox.
    func testTheAppsResultIsAUserReplyThatReachesTheInbox() throws {
        let s = try fixture()
        try post(s, block(try app(s).path))
        let message = try InlineApp.resultMessage(text: "My choices", dataJSON: #"{"archive":["old"],"keep":["new"]}"#)
        try s.c.postGoalLedgerReply(s.goalID, text: message)
        let reply = s.c.goalLedger(s.goalID).last!
        XCTAssertEqual(reply.authorID, "human"); XCTAssertEqual(reply.kind, "reply")
        XCTAssertEqual(reply.body, message)
        let update = try XCTUnwrap(s.c.state.supervisorUpdates?.last { $0.goalID == s.goalID })
        XCTAssertTrue(update.isUserOrigin)
        XCTAssertTrue(update.detail.contains("```ymux-app-result") && update.detail.contains("\"archive\""), update.detail)
    }

    // MARK: Answering a request (#484)

    /// The lead's `ymux_update_goal` with `args`, as the tool runs it: the saved goal's last entry and the tool's result.
    @discardableResult private func update(_ s: Setup, _ args: Object) throws -> (entry: GoalLedgerEntry, info: Object) {
        var call = args
        call["goal_id"] = s.goalID; call["expected_revision"] = s.c.state.goals!.first { $0.id == s.goalID }!.revision
        let info = try XCTUnwrap(s.c.goalTool("ymux_update_goal", managerID: s.owner, args: call) as? Object)
        return (s.c.goalLedger(s.goalID).last!, info)
    }
    private func requests(_ s: Setup) -> [String] { s.c.state.goals!.first { $0.id == s.goalID }!.humanActions }
    private let pick = "Choose what to archive in the app above"

    /// The app and its request in one call: Send answers the request, as a typed reply to it does,
    /// also after the lead reordered its list. The lead's inbox says which request it answers.
    func testAnAppsSendAnswersTheRequestPostedWithIt() throws {
        let s = try fixture()
        let (entry, info) = try update(s, ["ledger_message": "Choose:\n\n" + block(try app(s).path, extra: ",\"action\":1,\"request\":\"Review the PR\""),
                                          "human_actions": ["Review the PR", pick], "work_state": "human"])
        XCTAssertNil(info["app_actions_dropped"])
        let saved = try XCTUnwrap(blocks(entry).first)
        XCTAssertEqual(saved.request, pick, "the host writes the request the index names; an agent's own is replaced")
        XCTAssertNotNil(saved.snapshot)
        try update(s, ["human_actions": [pick, "Review the PR"]])
        XCTAssertEqual(s.c.inlineAppRequest(s.goalID, block: saved), pick)

        let message = try InlineApp.resultMessage(text: "My choices", dataJSON: #"{"archive":["old"]}"#)
        try s.c.answerHumanAction(s.goalID, action: pick, text: message, requestID: UUID().uuidString)
        XCTAssertEqual(requests(s), ["Review the PR"], "only the app's request closes")
        let reply = s.c.goalLedger(s.goalID).last!
        XCTAssertEqual(reply.kind, "reply"); XCTAssertEqual(reply.quotedAction, pick); XCTAssertEqual(reply.body, message)
        let inbox = try XCTUnwrap(s.c.state.supervisorUpdates?.last { $0.goalID == s.goalID })
        XCTAssertEqual(inbox.kind, "Human action reply")
        XCTAssertTrue(inbox.detail.contains(pick) && inbox.detail.contains("ymux-app-result"), inbox.detail)
        XCTAssertNil(s.c.inlineAppRequest(s.goalID, block: saved), "answered: a second Send is an ordinary reply")
    }

    /// An app posted after its request names it in the current list; when the request is gone the
    /// app's Send is an ordinary reply and no other request closes. An index that names no request
    /// is reported to the lead, and an app without `action` answers none.
    func testAnAppLinksOnlyToARequestThatsOpen() throws {
        let s = try fixture()
        try update(s, ["human_actions": ["Review the PR", pick], "work_state": "human"])
        let later = try XCTUnwrap(blocks(try update(s, ["ledger_message": block(try app(s).path, extra: ",\"action\":1")]).entry).first)
        XCTAssertEqual(later.request, pick)
        try update(s, ["human_actions": ["Review the PR", "Choose again in the new app"]])
        XCTAssertNil(s.c.inlineAppRequest(s.goalID, block: later), "the request it answered was replaced")

        let (wrong, info) = try update(s, ["ledger_message": block(try app(s, "b.html").path, extra: ",\"action\":5") + "\n\n" + block(try app(s, "c.html").path)])
        XCTAssertEqual(blocks(wrong).map(\.request), [nil, nil])
        XCTAssertEqual(info["app_actions_dropped"] as? [String], ["app 0: action must be the index of a line in human_actions; its Send is an ordinary reply"])
        XCTAssertNil(s.c.inlineAppRequest(s.goalID, block: blocks(wrong)[1]))
        XCTAssertEqual(requests(s), ["Review the PR", "Choose again in the new app"])
    }

    /// The Mac showing a remote goal's app: Send answers the request on the host that owns the goal.
    func testARemoteGoalsAppAnswersItsRequestOnItsHost() async throws {
        let s = try fixture()
        let entry = try update(s, ["ledger_message": block(try app(s).path, extra: ",\"action\":0"), "human_actions": [pick, "Other"], "work_state": "human"]).entry
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "apps-host", name: "Coder", command: "x"), cacheDirectory: s.root.appendingPathComponent("mac-cache"),
                              baseSettings: { Settings() }, connector: link.connector(HostService(model: s.c, hostName: "coder", ymuxVersion: "9.9.9")))
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.view.goalLedger(s.goalID).contains { $0.id == entry.id } }
        let mirrored = try XCTUnwrap(InlineApp.fences(in: host.view.goalLedger(s.goalID).first { $0.id == entry.id }!.body).first?.block)
        let request = try XCTUnwrap(host.inlineAppRequest(s.goalID, block: mirrored))
        try host.answerHumanAction(s.goalID, action: request, text: "From the app", requestID: UUID().uuidString)
        await eventually("answered on the host") { self.requests(s) == ["Other"] }
        XCTAssertEqual(s.c.goalLedger(s.goalID).last?.quotedAction, pick)
    }

    // MARK: Host API

    private func connected(_ service: HostService) async throws -> HostClient {
        let pipe = MemoryPipe(); pipes.append(pipe)
        service.serve(pipe.host, caller: .human(via: "test"))
        let client = HostClient(timeout: 5)
        try await client.connect(pipe.client)
        return client
    }

    @discardableResult private func updateArtifacts(_ s: Setup, _ changes: Object) throws -> Goal {
        let base: Object = ["goal_id": s.goalID, "expected_revision": try XCTUnwrap(s.c.view.goal(s.goalID)?.revision)]
        return try s.c.updateGoal(managerID: s.owner, args: base.merging(changes) { $1 })
    }

    func testArtifactSharesStateWithDiscussionThroughHostAndSurvivesDeletion() async throws {
        let s = try fixture(), path = try app(s, "cards.htm").path
        let item = ["app": path, "title": "Cards", "description": "Daily"]
        let goal = try updateArtifacts(s, ["add_artifacts": [item], "ledger_message": block(path), "pin_artifacts": [path]])
        let entry = try XCTUnwrap(goal.ledgerEntries?.last)
        let snapshot = try XCTUnwrap(blocks(entry).first?.snapshot)
        let first = try XCTUnwrap(goal.artifacts?.first)
        XCTAssertEqual(first.appSnapshot, snapshot)
        XCTAssertEqual(first.summaryInfo["app"] as? String, path)
        XCTAssertEqual(first.info["snapshot"] as? String, snapshot)
        XCTAssertEqual(first.kind, .app)
        XCTAssertNil(first.destination)
        let ref = HostAPI.AppRef(goalID: goal.id, artifactID: first.id)
        let discussion = HostAPI.AppRef(goalID: goal.id, entryID: entry.id, index: 0)
        let service = HostService(model: s.c, hostName: "test", ymuxVersion: "1")
        let client = try await connected(service)
        try await client.watch(goal.id)
        let detail = await client.snapshot().details[goal.id]?.artifacts.first
        XCTAssertEqual(detail?.appSource, path)
        XCTAssertEqual(detail?.appSnapshot, snapshot)
        XCTAssertEqual(detail?.detail, "Daily")
        try await client.setAppState(ref, snapshot: snapshot, state: "1")
        let saved = try await client.appState(discussion)
        XCTAssertEqual(saved.state, "1")
        try await client.setAppState(discussion, snapshot: snapshot, state: "2")
        let finished = try updateArtifacts(s, ["finish_artifacts": [snapshot]])
        let current = try updateArtifacts(s, ["add_artifacts": [item], "ledger_message": block(path)])
        let second = try XCTUnwrap(current.artifacts?.first)
        XCTAssertEqual(second.id, first.id); XCTAssertEqual(second.pinnedAt, first.pinnedAt)
        XCTAssertEqual(second.addedAt, first.addedAt); XCTAssertEqual(second.finishedAt, finished.artifacts?.first?.finishedAt)
        XCTAssertEqual(second.appSnapshot, snapshot)
        XCTAssertEqual(blocks(current.ledgerEntries!.last!).first?.snapshot, snapshot)
        try s.c.deleteGoalLedgerComment(goal.id, entryID: entry.id, expectedRevision: 0)
        try s.c.editGoalLedgerComment(goal.id, entryID: current.ledgerEntries!.last!.id, text: "Removed", expectedRevision: 0)
        let after = try await client.appState(ref)
        XCTAssertEqual(after.state, "2")
        let data = try await client.attachment(goalID: goal.id, path: snapshot)
        XCTAssertEqual(data, try Data(contentsOf: URL(fileURLWithPath: path)))
        _ = try await client.reloadApp(ref)
        let fresh = try await client.appState(ref)
        XCTAssertNotEqual(fresh.snapshot, snapshot); XCTAssertNil(fresh.state)
        XCTAssertFalse(FileManager.default.fileExists(atPath: assets(s).appendingPathComponent(snapshot).path))
        try updateArtifacts(s, ["remove_artifacts": [first.id]])
        XCTAssertFalse(FileManager.default.fileExists(atPath: assets(s).appendingPathComponent(fresh.snapshot).path))
        do { _ = try await client.appState(ref); XCTFail() } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "not_found") }
        do { _ = try await client.attachment(goalID: goal.id, path: fresh.snapshot); XCTFail() } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "not_found") }
    }

    func testArtifactUpsertAndUndoRespectAllReferences() async throws {
        let s = try fixture(), path = try app(s).path
        let entry = try post(s, block(path))
        let snapshot = try XCTUnwrap(blocks(entry).first?.snapshot)
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: assets(s).appendingPathComponent(name).path) }
        let first = try updateArtifacts(s, ["artifacts": [["title": "App", "app": snapshot]]])
        let item = try XCTUnwrap(first.artifacts?.first)
        XCTAssertEqual(item.appSnapshot, snapshot); XCTAssertEqual(item.appSource, path)
        let same = try updateArtifacts(s, ["add_artifacts": [["title": "New", "app": path]]])
        XCTAssertEqual(same.artifacts?.first?.appSnapshot, snapshot)
        try updateArtifacts(s, ["remove_artifacts": [path]])
        XCTAssertTrue(exists(snapshot))
        let linked = try updateArtifacts(s, ["add_artifacts": [["title": "App", "app": path]]])
        let id = try XCTUnwrap(linked.artifacts?.first?.id)
        let token = try s.c.removeGoalArtifact(s.goalID, artifactID: id, expectedRevision: linked.revision)
        try s.c.deleteGoalLedgerComment(s.goalID, entryID: entry.id, expectedRevision: 0)
        XCTAssertTrue(exists(snapshot))
        try s.c.undoGoalArtifactRemoval(s.goalID, token: token)
        _ = try app(s, html: "changed")
        let updated = try updateArtifacts(s, ["add_artifacts": [["title": "App", "app": path]]])
        let changed = try XCTUnwrap(updated.artifacts?.first)
        XCTAssertEqual(changed.id, id); XCTAssertEqual(changed.addedAt, linked.artifacts?.first?.addedAt)
        XCTAssertNotEqual(changed.appSnapshot, snapshot); XCTAssertFalse(exists(snapshot))
        let now = Date()
        let expiry = try s.c.removeGoalArtifact(s.goalID, artifactID: id, expectedRevision: updated.revision, now: now)
        XCTAssertThrowsError(try s.c.undoGoalArtifactRemoval(s.goalID, token: expiry, now: now.addingTimeInterval(31)))
        XCTAssertFalse(exists(try XCTUnwrap(changed.appSnapshot)))
    }

    func testAppArtifactValidationAndFailedUpdateRollback() async throws {
        let s = try fixture(), path = try app(s).path
        let symlink = s.root.appendingPathComponent("link.html")
        try FileManager.default.createSymbolicLink(atPath: symlink.path, withDestinationPath: path)
        let bad = ["relative.html", symlink.path, try app(s, "empty.html", html: "").path, try app(s, "file.txt").path,
                   "assets/\(UUID().uuidString)/\(UUID().uuidString)/app.html", s.root.path]
        for name in bad { XCTAssertThrowsError(try updateArtifacts(s, ["add_artifacts": [["title": "Bad", "app": name]]])) }
        let valid = ["title": "App", "app": path]
        XCTAssertThrowsError(try updateArtifacts(s, ["artifacts": [["title": "Bad", "app": path, "url": "https://example.com"]]]))
        XCTAssertThrowsError(try updateArtifacts(s, ["artifacts": [valid, valid]]))
        XCTAssertThrowsError(try updateArtifacts(s, ["artifacts": [valid], "pin_artifacts": [path], "unpin_artifacts": [path]]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: assets(s).appendingPathComponent("assets/" + s.goalID).path))
        XCTAssertTrue(s.c.view.goal(s.goalID)?.artifacts?.isEmpty ?? true)
    }

    func testRemoteArtifactSnapshotAndReloadRefreshBothViews() async throws {
        let s = try fixture(), path = try app(s).path
        let saved = try updateArtifacts(s, ["ledger_message": block(path), "add_artifacts": [["title": "App", "app": path]]])
        let item = try XCTUnwrap(saved.artifacts?.first)
        let snapshot = try XCTUnwrap(item.appSnapshot)
        let link = Link(), service = HostService(model: s.c, hostName: "coder", ymuxVersion: "9.9.9")
        let host = RemoteHost(config: RemoteHostConfig(id: "apps-host", name: "Coder", command: "x"), cacheDirectory: s.root.appendingPathComponent("mac-cache"),
                              baseSettings: { Settings() }, connector: link.connector(service))
        host.start(); defer { host.stop() }
        await eventually("workspace") { host.view.goal(s.goalID)?.artifacts?.first?.appSnapshot == snapshot }
        try await host.editAppArtifact(.init(goalID: s.goalID, artifactID: item.id, expectedRevision: saved.revision, title: "Cards", detail: "Daily"))
        XCTAssertEqual(host.view.goal(s.goalID)?.artifacts?.first?.title, "Cards")
        let revision = try XCTUnwrap(host.view.goal(s.goalID)?.revision)
        try await host.editAppArtifact(.init(goalID: s.goalID, artifactID: item.id, expectedRevision: revision, finished: true))
        XCTAssertTrue(host.view.goal(s.goalID)?.artifacts?.first?.isFinished == true)
        do {
            try await host.editAppArtifact(.init(goalID: s.goalID, artifactID: item.id, expectedRevision: revision, finished: false))
            XCTFail("Accepted stale revision")
        } catch {}
        let ref = InlineApp.Ref(goalID: s.goalID, artifactID: item.id)
        let html = try await host.inlineAppSnapshot(ref, snapshot: snapshot)
        XCTAssertEqual(html, try Data(contentsOf: URL(fileURLWithPath: path)))
        try await host.setInlineAppState(ref, snapshot: snapshot, state: "true")
        let discussion = InlineApp.Ref(surface: .goal(s.goalID), entryID: saved.ledgerEntries!.last!.id, index: 0)
        XCTAssertEqual(try s.c.inlineAppStateNow(discussion), "true")
        try await host.reloadInlineApp(ref)
        let fresh = try XCTUnwrap(s.c.view.goal(s.goalID)?.artifacts?.first?.appSnapshot)
        XCTAssertNotEqual(fresh, snapshot)
        await eventually("both references reloaded") {
            host.view.goal(s.goalID)?.artifacts?.first?.appSnapshot == fresh &&
                host.view.goalLedger(s.goalID).contains { InlineApp.snapshots(in: $0.body).contains(fresh) }
        }
        XCTAssertNil(try s.c.inlineAppStateNow(discussion))
        XCTAssertThrowsError(try s.c.setInlineAppStateNow(ref, snapshot: snapshot, state: "1"))
    }

    func testTheHostAPIServesTheSnapshotAndState() async throws {
        let s = try fixture()
        let entry = try post(s, block(try app(s).path))
        let snapshot = try XCTUnwrap(blocks(entry).first?.snapshot)
        let service = HostService(model: s.c, hostName: "test-host", ymuxVersion: "9.9.9")
        let client = try await connected(service)
        let supported = await client.supports(.inlineApps)
        XCTAssertTrue(supported)
        let ref = HostAPI.AppRef(goalID: s.goalID, surface: "goal", entryID: entry.id, index: 0)
        let html = try await client.attachment(goalID: s.goalID, path: snapshot)
        XCTAssertEqual(String(decoding: html, as: UTF8.self), "<!doctype html><p>Pick</p>")
        let empty = try await client.appState(ref)
        XCTAssertEqual(empty.snapshot, snapshot); XCTAssertNil(empty.state)
        try await client.setAppState(ref, snapshot: snapshot, state: #"{"keep":["x"]}"#)
        let saved = try await client.appState(ref)
        XCTAssertEqual(saved.state, #"{"keep":["x"]}"#)
        do { try await client.setAppState(ref, snapshot: snapshot, state: "{oops"); XCTFail() } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "bad_request") }
        do { _ = try await client.appState(HostAPI.AppRef(goalID: s.goalID, entryID: entry.id, index: 3)); XCTFail() } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "not_found") }
        do { _ = try await client.appState(HostAPI.AppRef(goalID: "", surface: "quickChat", entryID: entry.id, index: 0)); XCTFail() } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "not_found") }
        let response = try await client.reloadApp(ref)
        let reloaded = try XCTUnwrap(response)
        XCTAssertNotEqual(InlineApp.snapshots(in: reloaded.markdown).first, snapshot)
        let state = try await client.appState(ref).state
        XCTAssertNil(state)
        // A snapshot path in a user's reply isn't readable, nor a deleted entry's.
        let current = try XCTUnwrap(InlineApp.snapshots(in: reloaded.markdown).first)
        try s.c.postGoalLedgerReply(s.goalID, text: "```ymux-app\n{\"path\":\"/x.html\",\"snapshot\":\"\(current)\"}\n```")
        try s.c.deleteGoalLedgerComment(s.goalID, entryID: entry.id, expectedRevision: 1)
        do { _ = try await client.attachment(goalID: s.goalID, path: current); XCTFail("Served a deleted app") } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "not_found") }
    }

    @MainActor private final class Link {
        var pipes: [MemoryPipe] = []
        func connector(_ service: HostService) -> @Sendable (String) throws -> RemoteLink {
            { [self] _ in
                MainActor.assumeIsolated {
                    let pipe = MemoryPipe(); pipes.append(pipe)
                    service.serve(pipe.host, caller: .human(via: "test"))
                    return RemoteLink(connection: pipe.client, stop: { pipe.client.close() }, diagnostics: { "" })
                }
            }
        }
    }
    private func eventually(_ what: String, seconds: Double = 15, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if await condition() { return }; try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("Timed out waiting: " + what)
    }

    /// The Mac showing a remote goal's app: the snapshot comes into its mirror, and the state is
    /// read and saved on the host that owns the goal. An older ymuxd says to update.
    func testARemoteGoalsAppGoesThroughItsHost() async throws {
        let s = try fixture()
        let entry = try post(s, block(try app(s).path))
        let snapshot = try XCTUnwrap(blocks(entry).first?.snapshot)
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "apps-host", name: "Coder", command: "x"), cacheDirectory: s.root.appendingPathComponent("mac-cache"),
                              baseSettings: { Settings() }, connector: link.connector(HostService(model: s.c, hostName: "coder", ymuxVersion: "9.9.9")))
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.view.goalLedger(s.goalID).contains { $0.id == entry.id } }
        XCTAssertTrue(host.supportsInlineApps)
        let ref = InlineApp.Ref(surface: .goal(s.goalID), entryID: entry.id, index: 0)
        let html = try await host.inlineAppSnapshot(ref, snapshot: snapshot)
        XCTAssertEqual(String(decoding: html, as: UTF8.self), "<!doctype html><p>Pick</p>")
        try await host.setInlineAppState(ref, snapshot: snapshot, state: #"{"from":"mac"}"#)
        let onHost = try await s.c.inlineAppState(ref)
        XCTAssertEqual(onHost, #"{"from":"mac"}"#, "Saved on the host that owns the goal")
        let read = try await host.inlineAppState(ref)
        XCTAssertEqual(read, #"{"from":"mac"}"#)
        try await host.reloadInlineApp(ref)
        await eventually("the reloaded entry shows here") { InlineApp.snapshots(in: host.view.goalLedger(s.goalID).first { $0.id == entry.id }?.body ?? "").first != snapshot }
        do { _ = try await host.inlineAppSnapshot(InlineApp.Ref(surface: .manager, entryID: entry.id, index: 0), snapshot: snapshot); XCTFail() } catch {}

        let oldService = HostService(model: s.c, hostName: "old", ymuxVersion: "0.236.0")
        oldService.withheldFeatures = [HostAPI.Feature.inlineApps.rawValue]
        let oldLink = Link()
        let old = RemoteHost(config: RemoteHostConfig(id: "apps-old", name: "Old", command: "x"), cacheDirectory: s.root.appendingPathComponent("old-cache"), baseSettings: { Settings() }, connector: oldLink.connector(oldService))
        old.start(); defer { old.stop() }
        await eventually("connected to the old host") { old.link == .connected }
        XCTAssertFalse(old.supportsInlineApps)
        do { _ = try await old.inlineAppState(ref); XCTFail("Read through an old host") } catch { XCTAssertTrue(error.localizedDescription.contains("Update ymuxd on Old"), error.localizedDescription) }
    }
}
