import XCTest
@testable import YmuxCore
import YmuxProtocol

/// #336: the Mac's one durable composer, across local and remote destinations.
@MainActor final class SharedNewGoalDraftTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    nonisolated(unsafe) private var hosts: [RemoteHost] = []
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []; hosts = []; pipes = []
    }
    private func local() throws -> Coordinator {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-shared-draft-" + UUID().uuidString).resolvingSymlinksInPath()
        roots.append(root)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        let project = root.appendingPathComponent("projects/Alpha")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.state.settings.executable = root.appendingPathComponent("offline").path
        c.discoverProjects()
        return c
    }
    private func remote(_ name: String, cache: URL? = nil, service: HostService? = nil) -> RemoteHost {
        let pipe = MemoryPipe(); pipes.append(pipe)
        let host = RemoteHost(config: RemoteHostConfig(id: name, name: name, command: "fixture"), cacheDirectory: cache, baseSettings: { Settings() }, connector: { _ in
            if let service { Task { @MainActor in service.serve(pipe.host, caller: .human(via: "test")) } }
            return RemoteLink(connection: pipe.client, stop: { pipe.client.close() }, diagnostics: { "" })
        })
        hosts.append(host)
        return host
    }
    private func eventually(_ label: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out: " + label)
    }
    func testSwitchLocalRemoteAndRemoteRemotePreservesTextOptionsAndAttachmentsAcrossRestart() async throws {
        let c = try local(), a = remote("A"), b = remote("B")
        try a.shareNewGoalDraft(with: c); try b.shareNewGoalDraft(with: c)
        var draft = NewGoalDraft(); draft.title = "One app draft"; draft.detail = "Context 中文"; draft.workState = "human"; draft.humanAction = "Review before starting"; draft.newProject = true
        let link = try LedgerAttachments.storeFile(Data("evidence".utf8), named: "notes.txt", directory: c.newGoalDraftDirectory(draft), namespace: draft.id)
        draft.detail += "\n" + link
        c.stageNewGoalDraft(draft)
        XCTAssertEqual(a.newGoalDraft(), draft)
        XCTAssertEqual(b.newGoalDraft(), draft)
        XCTAssertEqual(a.newGoalDraftDirectory(draft), c.newGoalDraftDirectory(draft))
        draft.title += " edited remotely"; b.stageNewGoalDraft(draft)
        XCTAssertEqual(c.newGoalDraft(), draft); XCTAssertEqual(a.newGoalDraft(), draft)
        try b.flushGoalLedgerDrafts()
        let snapshot = try StoreReadback.snapshot(c.directory.appendingPathComponent("ymux.sqlite"))
        let restart = c.directory.deletingLastPathComponent().appendingPathComponent("restart")
        do { let store = try Store(url: restart.appendingPathComponent("ymux.sqlite")); try store.save(snapshot) }
        let restored = try Coordinator(directory: restart)
        XCTAssertEqual(restored.newGoalDraft(), draft)
        XCTAssertTrue(FileManager.default.fileExists(atPath: c.newGoalDraftDirectory(draft).path))
        a.stop(); b.stop()
    }
    func testHostReconciliationKeepsExactIDsPromotesMatchingAdditionalAndClearsUnavailableChoices() throws {
        var draft = NewGoalDraft(project: "/one/Alpha"); draft.title = "Keep me"; draft.detail = "正文"; draft.additional = ["/shared/Beta", "/gone/Gamma"]
        draft.modelSelection = "codex/test/high"; draft.newProject = true; draft.workState = "human"; draft.humanAction = "Check"
        let matching = draft.reconciled(projectIDs: [draft.project, "/shared/Beta"], modelIDs: [draft.modelSelection])
        XCTAssertEqual(matching.project, draft.project); XCTAssertEqual(matching.additional, ["/shared/Beta"]); XCTAssertEqual(matching.modelSelection, draft.modelSelection)
        let other = draft.reconciled(projectIDs: ["/shared/Beta", "/two/Alpha"], modelIDs: ["codex/test/medium"])
        XCTAssertEqual(other.project, "/shared/Beta"); XCTAssertTrue(other.additional.isEmpty); XCTAssertTrue(other.modelSelection.isEmpty)
        let none = draft.reconciled(projectIDs: [], modelIDs: [])
        XCTAssertTrue(none.project.isEmpty); XCTAssertTrue(none.additional.isEmpty); XCTAssertTrue(none.modelSelection.isEmpty)
        XCTAssertEqual(none.title, draft.title); XCTAssertEqual(none.detail, draft.detail); XCTAssertEqual(none.workState, "human"); XCTAssertEqual(none.humanAction, "Check"); XCTAssertEqual(none.newProject, true)
    }
    func testSwitchToAnUncachedOfflineHostDoesNotEraseChoicesPrematurely() throws {
        let c = try local(), host = remote("uncached")
        var draft = NewGoalDraft(project: c.projects[0].id); draft.title = "Offline"; draft.modelSelection = "saved/model/high"
        c.stageNewGoalDraft(draft); try host.shareNewGoalDraft(with: c)
        XCTAssertEqual(host.reconciledNewGoalDraft(), draft)
        XCTAssertThrowsError(try host.createGoal(from: draft))
        XCTAssertEqual(c.newGoalDraft(), draft)
    }
    func testOldRemoteCacheMigratesOnceWithFilesAndConflictingDraftRemainsRecoverable() async throws {
        let c = try local(), cache = c.directory.appendingPathComponent("remote-hosts")
        let old = remote("old", cache: cache)
        var draft = NewGoalDraft(); draft.title = "Old host draft"
        let source = old.newGoalDraftDirectory(draft); roots.append(source)
        draft.detail = try LedgerAttachments.storeFile(Data("legacy file".utf8), named: "old.txt", directory: source, namespace: draft.id)
        old.stageNewGoalDraft(draft); await old.save()
        let restored = remote("old", cache: cache)
        try restored.shareNewGoalDraft(with: c)
        XCTAssertEqual(c.newGoalDraft(), draft)
        XCTAssertEqual(c.state.recoveredNewGoalDrafts?[draft.id]?.draft, draft)
        let target = LedgerMarkdown.attachmentTargets(in: draft.detail)[0]
        XCTAssertEqual(try Data(contentsOf: c.newGoalDraftDirectory(draft).appendingPathComponent(target)), Data("legacy file".utf8))
        try c.discardNewGoalDraft()
        try restored.shareNewGoalDraft(with: c)
        XCTAssertTrue(c.newGoalDraft().isEmpty, "A consumed/discarded legacy draft is never automatically imported again")
        var current = NewGoalDraft(); current.title = "Current idea"; c.stageNewGoalDraft(current)
        let another = remote("another")
        var conflict = NewGoalDraft(); conflict.title = "Other old idea"
        another.stageNewGoalDraft(conflict); try another.shareNewGoalDraft(with: c)
        XCTAssertEqual(c.newGoalDraft(), current)
        XCTAssertEqual(c.state.recoveredNewGoalDrafts?[conflict.id]?.draft, conflict)
        try c.recoverNewGoalDraft(draft.id)
        let recovered = c.newGoalDraft()
        XCTAssertNotEqual(recovered.id, draft.id); XCTAssertEqual(recovered.title, draft.title)
        XCTAssertTrue(recovered.detail.contains("assets/" + recovered.id + "/"))
        _ = try c.createGoal(from: { var d = recovered; d.workState = "human"; d.humanAction = "Read"; c.stageNewGoalDraft(d); return d }())
        XCTAssertTrue(c.newGoalDraft().isEmpty)
        try c.recoverNewGoalDraft(draft.id)
        XCTAssertEqual(c.newGoalDraft().title, draft.title, "Creating a recovery copy does not remove backup attachments")
        XCTAssertTrue(FileManager.default.fileExists(atPath: c.newGoalDraftDirectory(draft).appendingPathComponent(target).path))
        let snapshot = try StoreReadback.snapshot(c.directory.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(snapshot.recoveredNewGoalDrafts?.count, 2)
        let restart = c.directory.deletingLastPathComponent().appendingPathComponent("restart")
        var saved = snapshot; saved.newGoalDraft = nil
        do { let store = try Store(url: restart.appendingPathComponent("ymux.sqlite")); try store.save(saved) }
        let restarted = try Coordinator(directory: restart)
        let oldCacheAgain = remote("old", cache: cache)
        try oldCacheAgain.shareNewGoalDraft(with: restarted)
        XCTAssertTrue(restarted.newGoalDraft().isEmpty, "The migration marker survives app restart, so an old cache cannot resurrect the draft")
    }
    func testRemoteAttachmentsAreExplicitlyBlockedWithoutQueuingOrClearingTheSharedDraft() throws {
        let c = try local(), host = remote("Server")
        try host.shareNewGoalDraft(with: c)
        var draft = NewGoalDraft(); draft.title = "With a file"
        draft.detail = try LedgerAttachments.storeFile(Data("keep".utf8), named: "notes.txt", directory: host.newGoalDraftDirectory(draft), namespace: draft.id)
        host.stageNewGoalDraft(draft)
        XCTAssertTrue(host.newGoalCreationBlocker(draft)?.contains("Attachments aren't sent to Server yet") == true)
        XCTAssertThrowsError(try host.createGoal(from: draft))
        XCTAssertTrue(host.queue.isEmpty); XCTAssertEqual(c.newGoalDraft(), draft)
        draft.workState = "human"; draft.humanAction = "Check"; c.stageNewGoalDraft(draft)
        let goal = try c.createGoal(from: draft)
        XCTAssertTrue(c.newGoalDraft().isEmpty)
        let file = LedgerMarkdown.attachmentTargets(in: draft.detail)[0]
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(goal.ledgerDirectory)).appendingPathComponent(file)), Data("keep".utf8))
    }
    func testRemoteSuccessClearsSharedDraftOnlyAfterAcknowledgementAndRejectsLateEdits() async throws {
        let c = try local(), server = try local()
        let service = HostService(model: server, hostName: "server", ymuxVersion: "9.9.9")
        let host = remote("Server", service: service); try host.shareNewGoalDraft(with: c)
        var draft = NewGoalDraft(); draft.title = "Accepted"; draft.detail = "Body"
        c.stageNewGoalDraft(draft)
        var stale = draft; stale.detail = "Stale editor value"
        XCTAssertThrowsError(try host.createGoal(from: stale), "A shared editor must submit the current draft")
        let goal = try host.createGoal(from: draft)
        XCTAssertEqual(c.newGoalDraft(), draft, "Queuing offline is not success")
        XCTAssertThrowsError(try host.createGoal(from: draft), "A pending draft cannot be submitted twice")
        host.start()
        defer { host.stop() }
        try await eventually("created and cleared") { server.state.goals?.contains { $0.id == goal.id } == true && c.newGoalDraft().isEmpty }
        c.stageNewGoalDraft(draft)
        XCTAssertTrue(c.newGoalDraft().isEmpty, "A closing editor cannot resurrect an accepted draft")
        XCTAssertNil(try StoreReadback.snapshot(c.directory.appendingPathComponent("ymux.sqlite")).newGoalDraft)
    }
    func testMigrationRejectsSymlinksWithoutReplacingEitherDraft() throws {
        let c = try local(), host = remote("unsafe")
        var current = NewGoalDraft(); current.title = "Keep current"; c.stageNewGoalDraft(current)
        var old = NewGoalDraft(); old.title = "Keep old"; host.stageNewGoalDraft(old)
        let source = host.newGoalDraftDirectory(old); roots.append(source)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("link"), withDestinationURL: c.directory)
        XCTAssertThrowsError(try host.shareNewGoalDraft(with: c))
        XCTAssertEqual(c.newGoalDraft(), current); XCTAssertEqual(host.newGoalDraft(), old)
        XCTAssertNil(c.state.recoveredNewGoalDrafts)
    }
    func testPendingRemoteCreationSurvivesCacheRestartAndClearsAfterReconnect() async throws {
        let c = try local(), server = try local()
        let cache = c.directory.appendingPathComponent("remote-hosts")
        let service = HostService(model: server, hostName: "server", ymuxVersion: "9.9.9")
        let first = remote("Server", cache: cache)
        try first.shareNewGoalDraft(with: c)
        var draft = NewGoalDraft(); draft.title = "Queued across restart"; c.stageNewGoalDraft(draft)
        let made = try first.createGoal(from: draft)
        // enqueue sends to the client actor; let that queued command reach the saved snapshot.
        try await eventually("command enqueued") { !first.queue.isEmpty }
        try await Task.sleep(nanoseconds: 100_000_000)
        await first.save(); first.stop()
        let restored = remote("Server", cache: cache, service: service)
        try restored.shareNewGoalDraft(with: c)
        XCTAssertEqual(restored.newGoalDraft(), draft)
        restored.start(); defer { restored.stop() }
        try await eventually("replayed queue confirmed") { server.state.goals?.contains { $0.id == made.id } == true && c.newGoalDraft().isEmpty }
        XCTAssertEqual(server.state.goals?.filter { $0.id == made.id }.count, 1)
    }

    func testRemoteRejectionAndNewerEditsRetainTheDraft() async throws {
        let c = try local(), server = try local()
        let service = HostService(model: server, hostName: "server", ymuxVersion: "9.9.9")
        let host = remote("Server", service: service); try host.shareNewGoalDraft(with: c)
        var draft = NewGoalDraft(); draft.title = "First submission"; c.stageNewGoalDraft(draft)
        _ = try host.createGoal(from: draft)
        draft.detail = "Added after queuing"; c.stageNewGoalDraft(draft)
        host.start(); defer { host.stop() }
        try await eventually("first accepted") { server.state.goals?.contains { $0.title == "First submission" } == true && host.queue.isEmpty }
        XCTAssertEqual(c.newGoalDraft(), draft, "Success cannot clear newer text")
        let project = server.projects[0].id
        var rejected = NewGoalDraft(project: project); rejected.title = "Rejected"
        c.stageNewGoalDraft(rejected)
        let oldSettings = server.state.settings.projectRoot
        server.state.settings.projectRoot = server.directory.appendingPathComponent("empty-projects").path
        server.discoverProjects()
        // The Mac still has the previous catalog; the host refuses the stale project.
        var failure: String?
        host.onCommandFailed = { failure = $0 }
        _ = try host.createGoal(from: rejected)
        try await eventually("host rejection") { failure != nil }
        XCTAssertEqual(c.newGoalDraft(), rejected)
        XCTAssertFalse(server.state.goals?.contains { $0.title == "Rejected" } == true)
        server.state.settings.projectRoot = oldSettings
    }
}
