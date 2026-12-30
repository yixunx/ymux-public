import XCTest
import CSQLite
@testable import YmuxCore
import YmuxProtocol

@MainActor final class GoalLedgerMoveTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
    }

    private struct Workspace {
        let root: URL
        let data: URL
        let projectsRoot: URL
        let meta: URL
        let alpha: URL
        let beta: URL
        let gamma: URL
        let c: Coordinator
        let manager: Session
    }

    private func makeWorkspace() throws -> Workspace {
        let base = URL(fileURLWithPath: InlineAppFiles.realPath(FileManager.default.temporaryDirectory.path) ?? FileManager.default.temporaryDirectory.path)
        let root = base.appendingPathComponent("ymux-ledger-move-" + UUID().uuidString)
        roots.append(root)
        let data = root.appendingPathComponent("data")
        let projectsRoot = root.appendingPathComponent("projects")
        for name in ["meta", "alpha", "beta", "gamma"] {
            try FileManager.default.createDirectory(at: projectsRoot.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let c = try Coordinator(directory: data)
        c.state.settings.projectRoot = projectsRoot.path
        c.discoverProjects()
        let meta = URL(fileURLWithPath: try XCTUnwrap(c.projects.first { $0.name == "meta" }?.id))
        let alpha = URL(fileURLWithPath: try XCTUnwrap(c.projects.first { $0.name == "alpha" }?.id))
        let beta = URL(fileURLWithPath: try XCTUnwrap(c.projects.first { $0.name == "beta" }?.id))
        let gamma = URL(fileURLWithPath: try XCTUnwrap(c.projects.first { $0.name == "gamma" }?.id))
        let manager = Session(projectID: meta.path, title: "Manager", workspace: meta.path, manager: true)
        c.state.sessions = [manager]
        try c.persist()
        return Workspace(root: root, data: data, projectsRoot: projectsRoot, meta: meta, alpha: alpha, beta: beta, gamma: gamma, c: c, manager: manager)
    }

    private func writeApp(_ root: URL, name: String, html: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(html.utf8).write(to: url)
        return url
    }

    private func appBlock(_ path: String, title: String) -> String {
        "```ymux-app\n{\"path\":\"\(path)\",\"title\":\"\(title)\",\"height\":280}\n```"
    }

    private func leadSession(for goal: Goal, in project: URL, generation: Int = 1) -> Session {
        var lead = Session(projectID: project.path, title: "Lead", workspace: project.path, manager: true)
        lead.coordinatorGoalID = goal.id
        lead.coordinatorGeneration = generation
        return lead
    }

    private func sql(_ dbURL: URL, _ statement: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else {
            throw YmuxError.message(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Auto-routed goal starts in `<data>/goal-ledgers` with draft attachments, replies, external notes,
    /// an inline app (with state) and review media; routing via `ymux_update_goal` with a simultaneous
    /// `ledger_message` containing a second inline app relocates everything into `<primary>/_ymux/goals`,
    /// preserves external notes, cleans up `goal-ledgers`, and leaves `ledger_path`, attachments and
    /// inline-app state immediately usable.
    func testAutoRoutedGoalRelocatesArchiveNotesAttachmentsInlineAppAndReviewMediaOnUpdateGoal() async throws {
        let w = try makeWorkspace()
        let c = w.c

        // Create an unassigned goal from a NewGoalDraft carrying a draft attachment.
        var draft = NewGoalDraft()
        draft.title = "Auto-routed goal"
        let draftDir = c.newGoalDraftDirectory(draft)
        let draftAttachment = try LedgerAttachments.storeFile(Data("draft-spec".utf8), named: "spec.txt", directory: draftDir, namespace: draft.id)
        draft.detail = "Initial spec:\n\n" + draftAttachment
        c.stageNewGoalDraft(draft)
        let created = try c.createGoal(from: draft)
        c.flushLedgerExports()

        let fallbackDir = Coordinator.fallbackLedgerDirectory(in: w.data)
        XCTAssertEqual(Coordinator.canonicalLedgerPath(try XCTUnwrap(created.ledgerDirectory)), Coordinator.canonicalLedgerPath(fallbackDir.path))
        let oldMarkdown = fallbackDir.appendingPathComponent(created.id + ".md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldMarkdown.path))

        // Attach a routing lead in `meta` so `updateGoal` can act as the routing lead.
        let router = leadSession(for: created, in: w.meta)
        c.state.sessions.append(router)
        c.state.goals![0].managerID = router.id
        c.state.goals![0].coordinatorGeneration = 1
        try c.persist()

        // Add a discussion attachment, an inline app with saved state, review media and external notes.
        let goalAttachment = try LedgerAttachments.storeFile(Data("reply-evidence".utf8), named: "evidence.txt", directory: fallbackDir, namespace: created.id)
        try c.postGoalLedgerReply(created.id, text: "Evidence attached: " + goalAttachment)
        let pendingIDs = (c.state.supervisorUpdates ?? []).filter { $0.managerID == router.id }.map(\.id)
        if !pendingIDs.isEmpty { try c.acknowledgeInbox(router.id, ids: pendingIDs) }

        let app1URL = try writeApp(w.root, name: "app1.html", html: "<!doctype html><p>App One</p>")
        _ = try c.updateGoal(managerID: router.id, args: [
            "goal_id": created.id,
            "expected_revision": c.state.goals![0].revision,
            "ledger_message": "First app:\n\n" + appBlock(app1URL.path, title: "One"),
        ])
        let app1Entry = try XCTUnwrap(c.goalLedger(created.id).last)
        let app1Snapshot = try XCTUnwrap(InlineApp.snapshots(in: app1Entry.body).first)
        let app1Ref = InlineApp.Ref(surface: .goal(created.id), entryID: app1Entry.id, index: 0)
        try await c.setInlineAppState(app1Ref, snapshot: app1Snapshot, state: #"{"step":1}"#)

        let oldMediaDir = try XCTUnwrap(c.reviewMediaFolder(created.id))
        try FileManager.default.createDirectory(at: oldMediaDir, withIntermediateDirectories: true)
        let mediaName = String(repeating: "a", count: 64) + ".png"
        try Data("media-bytes".utf8).write(to: oldMediaDir.appendingPathComponent(mediaName))

        c.flushLedgerExports()
        let externalNote = "\n<!-- personal note -->\nHand-written Obsidian annotation to keep.\n"
        try (try String(contentsOf: oldMarkdown, encoding: .utf8) + externalNote).write(to: oldMarkdown, atomically: true, encoding: .utf8)

        // Route to Alpha while simultaneously posting a ledger_message with a second inline app.
        let app2URL = try writeApp(w.root, name: "app2.html", html: "<!doctype html><p>App Two</p>")
        var events: [ClientEvent] = []
        let token = c.addClientListener { events.append($0) }
        defer { c.removeClientListener(token) }

        let routed = try c.updateGoal(managerID: router.id, args: [
            "goal_id": created.id,
            "expected_revision": c.state.goals![0].revision,
            "project_ids": [w.alpha.path],
            "ledger_message": "Routed to Alpha:\n\n" + appBlock(app2URL.path, title: "Two"),
        ])

        let expectedDir = w.alpha.resolvingSymlinksInPath().appendingPathComponent("_ymux/goals")
        let expectedMarkdown = expectedDir.appendingPathComponent(created.id + ".md")

        // Immediately visible without an extra flush.
        XCTAssertEqual(Coordinator.canonicalLedgerPath(try XCTUnwrap(routed.ledgerDirectory)), Coordinator.canonicalLedgerPath(expectedDir.path))
        XCTAssertEqual(c.goalInfo(routed)["ledger_path"] as? String, expectedMarkdown.path)
        XCTAssertTrue(events.contains(.goalProjectsChanged(created.id)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedMarkdown.path))

        let movedArchive = try String(contentsOf: expectedMarkdown, encoding: .utf8)
        XCTAssertTrue(movedArchive.contains("Hand-written Obsidian annotation to keep."), "External notes must survive relocation")
        XCTAssertTrue(movedArchive.contains("Routed to Alpha:"))
        XCTAssertTrue(movedArchive.contains("Goal projects: alpha (primary first)."))

        // `ymux_read_goal_ledger` resolves attachment paths in the new primary project folder.
        let page = try c.goalLedgerPage(created.id, managerID: w.manager.id, limit: 20)
        let entries = try XCTUnwrap(page["entries"] as? [Object])
        let allAttachmentPaths = entries.flatMap { ($0["attachments"] as? [Object] ?? []).compactMap { $0["path"] as? String } }
        XCTAssertEqual(allAttachmentPaths.count, 2, "Both draft and goal attachments must resolve")
        for path in allAttachmentPaths {
            XCTAssertTrue(path.hasPrefix(expectedDir.path + "/assets/"), path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), path)
        }

        // Both old and newly prepared inline apps live under Alpha and keep/save state.
        let app2Entry = try XCTUnwrap(c.goalLedger(created.id).first { $0.body.contains("Routed to Alpha:") })
        let app2Snapshot = try XCTUnwrap(InlineApp.snapshots(in: app2Entry.body).first)
        let app2Ref = InlineApp.Ref(surface: .goal(created.id), entryID: app2Entry.id, index: 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedDir.appendingPathComponent(app1Snapshot).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedDir.appendingPathComponent(app2Snapshot).path))
        let html1 = try await c.inlineAppSnapshot(app1Ref, snapshot: app1Snapshot)
        let html2 = try await c.inlineAppSnapshot(app2Ref, snapshot: app2Snapshot)
        let state1Before = try await c.inlineAppState(app1Ref)
        XCTAssertEqual(String(decoding: html1, as: UTF8.self), "<!doctype html><p>App One</p>")
        XCTAssertEqual(String(decoding: html2, as: UTF8.self), "<!doctype html><p>App Two</p>")
        XCTAssertEqual(state1Before, #"{"step":1}"#)
        try await c.setInlineAppState(app1Ref, snapshot: app1Snapshot, state: #"{"step":2}"#)
        try await c.setInlineAppState(app2Ref, snapshot: app2Snapshot, state: #"{"ready":true}"#)
        let state1After = try await c.inlineAppState(app1Ref)
        let state2After = try await c.inlineAppState(app2Ref)
        XCTAssertEqual(state1After, #"{"step":2}"#)
        XCTAssertEqual(state2After, #"{"ready":true}"#)

        // Review media moved too.
        let movedMedia = expectedDir.appendingPathComponent("review-media/\(created.id)/\(mediaName)")
        XCTAssertEqual(try Data(contentsOf: movedMedia), Data("media-bytes".utf8))

        // Old copies in `goal-ledgers` are cleaned up.
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldMarkdown.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fallbackDir.appendingPathComponent("assets/\(created.id)").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fallbackDir.appendingPathComponent("assets/\(draft.id)").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fallbackDir.appendingPathComponent("assets").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fallbackDir.appendingPathComponent("review-media").path))

        // Subsequent replies write to Alpha and never recreate files in `goal-ledgers`.
        try c.postGoalLedgerReply(created.id, text: "Follow-up after routing")
        c.flushLedgerExports()
        XCTAssertTrue(try String(contentsOf: expectedMarkdown, encoding: .utf8).contains("Follow-up after routing"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldMarkdown.path))

        let persisted = try StoreReadback.snapshot(w.data.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(persisted.goals?.first(where: { $0.id == created.id })?.ledgerDirectory, expectedDir.path)
    }

    /// Reassigning primary project via `setGoalProjects` and `updateGoal` moves files cleanly without
    /// deleting sibling goals or unrelated files; clearing `project_ids` keeps an existing project archive
    /// in place until a new primary project is selected.
    func testReassigningPrimaryProjectViaSetGoalProjectsAndUpdateGoalPreservesSiblingGoals() async throws {
        let w = try makeWorkspace()
        let c = w.c

        let g1 = try c.createGoal(title: "Goal One", detail: "First", projectIDs: [w.alpha.path])
        let g2 = try c.createGoal(title: "Goal Two", detail: "Second", projectIDs: [w.alpha.path])
        let alphaGoals = w.alpha.resolvingSymlinksInPath().appendingPathComponent("_ymux/goals")
        let betaGoals = w.beta.resolvingSymlinksInPath().appendingPathComponent("_ymux/goals")
        let gammaGoals = w.gamma.resolvingSymlinksInPath().appendingPathComponent("_ymux/goals")

        _ = try LedgerAttachments.storeFile(Data("g1-data".utf8), named: "g1.txt", directory: alphaGoals, namespace: g1.id)
        _ = try LedgerAttachments.storeFile(Data("g2-data".utf8), named: "g2.txt", directory: alphaGoals, namespace: g2.id)
        c.flushLedgerExports()
        let unrelated = alphaGoals.appendingPathComponent("README.md")
        try "Keep me".write(to: unrelated, atomically: true, encoding: .utf8)

        // Move g1 from Alpha to Beta via `setGoalProjects`.
        try c.setGoalProjects(g1.id, projectIDs: [w.beta.path, w.alpha.path], expectedRevision: c.state.goals!.first { $0.id == g1.id }!.revision)
        XCTAssertEqual(c.goalLedgerURL(g1.id)?.path, betaGoals.appendingPathComponent(g1.id + ".md").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent(g1.id + ".md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent("assets/" + g1.id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: alphaGoals.appendingPathComponent(g1.id + ".md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: alphaGoals.appendingPathComponent("assets/" + g1.id).path))

        // Sibling goal g2 and unrelated README in Alpha must remain completely untouched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: alphaGoals.appendingPathComponent(g2.id + ".md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: alphaGoals.appendingPathComponent("assets/" + g2.id).path))
        XCTAssertEqual(try String(contentsOf: unrelated, encoding: .utf8), "Keep me")

        // Clearing project_ids to [] keeps g1's archive in Beta rather than bouncing it back to goal-ledgers.
        try c.setGoalProjects(g1.id, projectIDs: [], expectedRevision: c.state.goals!.first { $0.id == g1.id }!.revision)
        XCTAssertEqual(c.goalLedgerURL(g1.id)?.path, betaGoals.appendingPathComponent(g1.id + ".md").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent(g1.id + ".md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: Coordinator.fallbackLedgerDirectory(in: w.data).appendingPathComponent(g1.id + ".md").path))

        // Reassign g1 to Gamma via `updateGoal`.
        let lead = leadSession(for: g1, in: w.meta)
        c.state.sessions.append(lead)
        let idx = c.state.goals!.firstIndex { $0.id == g1.id }!
        c.state.goals![idx].managerID = lead.id
        c.state.goals![idx].coordinatorGeneration = 1
        try c.persist()

        let movedAgain = try c.updateGoal(managerID: lead.id, args: [
            "goal_id": g1.id,
            "expected_revision": c.state.goals![idx].revision,
            "project_ids": [w.gamma.path],
            "ledger_message": "Now in Gamma",
        ])
        XCTAssertEqual(movedAgain.ledgerDirectory, gammaGoals.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: gammaGoals.appendingPathComponent(g1.id + ".md").path))
        XCTAssertTrue(try String(contentsOf: gammaGoals.appendingPathComponent(g1.id + ".md"), encoding: .utf8).contains("Now in Gamma"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: gammaGoals.appendingPathComponent("assets/" + g1.id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent(g1.id + ".md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent("assets/" + g1.id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent("assets").path))
    }

    /// Single-writer rule: moved stubs (`.moved`) and arriving copies (`.arriving`) must never
    /// read, write, move or delete archive files during project edits or startup migration.
    func testSingleWriterProtectionSkipsMovedStubsAndArrivingCopies() throws {
        let data: URL
        let fallbackDir: URL
        let alphaGoals: URL
        let betaGoals: URL
        var movedStubID = ""
        var arrivingCopyID = ""

        do {
            let w = try makeWorkspace()
            data = w.data
            fallbackDir = Coordinator.fallbackLedgerDirectory(in: w.data)
            try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)

            func makeRemoteGoal(title: String, stage: GoalMoveMark.Stage) throws -> Goal {
                var g = try w.c.createGoal(title: title, detail: "Details", projectIDs: [])
                w.c.flushLedgerExports()
                _ = try LedgerAttachments.storeFile(Data(title.utf8), named: "f.txt", directory: fallbackDir, namespace: g.id)
                let idx = w.c.state.goals!.firstIndex { $0.id == g.id }!
                w.c.state.goals![idx].projectIDs = [w.alpha.path]
                w.c.state.goals![idx].move = GoalMoveMark(moveID: UUID().uuidString, stage: stage, peerName: "Remote", peerHostID: "remote-1")
                if stage == .moved { w.c.state.goals![idx].status = "done" }
                g = w.c.state.goals![idx]
                return g
            }

            let movedStub = try makeRemoteGoal(title: "Moved Stub", stage: .moved)
            let arrivingCopy = try makeRemoteGoal(title: "Arriving Copy", stage: .arriving)
            movedStubID = movedStub.id
            arrivingCopyID = arrivingCopy.id
            try w.c.persist()
            w.c.flushLedgerExports()

            alphaGoals = w.alpha.resolvingSymlinksInPath().appendingPathComponent("_ymux/goals")
            betaGoals = w.beta.resolvingSymlinksInPath().appendingPathComponent("_ymux/goals")

            // setGoalProjects must not move or delete their files.
            for id in [movedStubID, arrivingCopyID] {
                let rev = w.c.state.goals!.first { $0.id == id }!.revision
                try w.c.setGoalProjects(id, projectIDs: [w.beta.path], expectedRevision: rev)
                w.c.flushLedgerExports()
                let current = try XCTUnwrap(w.c.state.goals?.first { $0.id == id })
                XCTAssertEqual(Coordinator.canonicalLedgerPath(try XCTUnwrap(current.ledgerDirectory)), Coordinator.canonicalLedgerPath(fallbackDir.path))
                XCTAssertTrue(FileManager.default.fileExists(atPath: fallbackDir.appendingPathComponent(id + ".md").path))
                XCTAssertTrue(FileManager.default.fileExists(atPath: fallbackDir.appendingPathComponent("assets/" + id).path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent(id + ".md").path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent("assets/" + id).path))
            }
            w.c.flushSaves()
        }

        // Startup migration must also leave moved stubs and arriving copies untouched.
        let reloaded = try Coordinator(directory: data)
        for id in [movedStubID, arrivingCopyID] {
            let current = try XCTUnwrap(reloaded.state.goals?.first { $0.id == id })
            XCTAssertEqual(Coordinator.canonicalLedgerPath(try XCTUnwrap(current.ledgerDirectory)), Coordinator.canonicalLedgerPath(fallbackDir.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: fallbackDir.appendingPathComponent(id + ".md").path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: fallbackDir.appendingPathComponent("assets/" + id).path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: alphaGoals.appendingPathComponent(id + ".md").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent(id + ".md").path))
        }
    }

    /// Startup migration moves active, snoozed and done local goals (including symlinked fallback paths)
    /// from `<data>/goal-ledgers` to `<primary>/_ymux/goals`, persists and cleans old files, skips
    /// unassigned / invalid / moved / conflicted goals without blocking startup or losing data, and is
    /// idempotent with zero SQLite writes on subsequent restarts.
    func testStartupMigrationHandlesAllStatusesSymlinksConflictsAndIdempotency() async throws {
        let base = URL(fileURLWithPath: InlineAppFiles.realPath(FileManager.default.temporaryDirectory.path) ?? FileManager.default.temporaryDirectory.path)
        let root = base.appendingPathComponent("ymux-startup-migrate-" + UUID().uuidString)
        roots.append(root)
        let data = root.appendingPathComponent("data")
        let dataLink = root.appendingPathComponent("data-link")
        let alpha = root.appendingPathComponent("projects/alpha")
        let beta = root.appendingPathComponent("projects/beta")
        for dir in [data, alpha, beta] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: dataLink, withDestinationURL: data)

        let fallback = Coordinator.fallbackLedgerDirectory(in: data)
        let alphaGoals = alpha.resolvingSymlinksInPath().appendingPathComponent("_ymux/goals")
        let betaGoals = beta.resolvingSymlinksInPath().appendingPathComponent("_ymux/goals")

        var activeID = "", snoozedID = "", doneID = "", symlinkPathID = ""
        var unassignedID = "", invalidProjectID = "", blockedID = "", movedID = ""
        var appRef: InlineApp.Ref!
        var appSnapshot = ""

        do {
            let c = try Coordinator(directory: data)
            c.state.settings.projectRoot = root.appendingPathComponent("projects").path
            c.discoverProjects()
            let manager = Session(projectID: alpha.path, title: "Manager", workspace: alpha.path, manager: true)
            c.state.sessions = [manager]

            func addLegacyGoal(title: String, status: String, projects: [String], customLedgerDir: String? = nil, move: GoalMoveMark? = nil) throws -> Goal {
                let g = try c.createGoal(title: title, detail: "Detail for \(title)", projectIDs: [])
                c.flushLedgerExports()
                _ = try LedgerAttachments.storeFile(Data(title.utf8), named: "file.txt", directory: fallback, namespace: g.id)
                let i = c.state.goals!.firstIndex { $0.id == g.id }!
                c.state.goals![i].projectIDs = projects
                c.state.goals![i].status = status
                if status == "snoozed" { c.state.goals![i].snoozedUntil = Date().addingTimeInterval(3600) }
                if status == "done" { c.state.goals![i].completedAt = Date() }
                if let customLedgerDir { c.state.goals![i].ledgerDirectory = customLedgerDir }
                c.state.goals![i].move = move
                return c.state.goals![i]
            }

            let active = try addLegacyGoal(title: "Active Legacy", status: "active", projects: [alpha.path])
            activeID = active.id
            // Add an inline app with state and hand-written notes to the active goal.
            let appSource = try writeApp(root, name: "legacy.html", html: "<!doctype html><p>Legacy App</p>")
            let activeIdx = c.state.goals!.firstIndex { $0.id == activeID }!
            let preparedBody = InlineAppFiles.prepare("App:\n\n" + appBlock(appSource.path, title: "Legacy"), directory: fallback, namespace: activeID)
            let appEntry = GoalLedgerEntry(author: "Lead", authorID: manager.id, kind: "message", body: preparedBody)
            c.state.goals![activeIdx].ledgerEntries?.append(appEntry)
            appSnapshot = try XCTUnwrap(InlineApp.snapshots(in: preparedBody).first)
            appRef = InlineApp.Ref(surface: .goal(activeID), entryID: appEntry.id, index: 0)
            try await c.setInlineAppState(appRef, snapshot: appSnapshot, state: #"{"migrated":true}"#)
            try c.persist()
            c.flushLedgerExports()
            let activeOldMD = fallback.appendingPathComponent(activeID + ".md")
            try (try String(contentsOf: activeOldMD, encoding: .utf8) + "\nLegacy external note.\n").write(to: activeOldMD, atomically: true, encoding: .utf8)

            snoozedID = try addLegacyGoal(title: "Snoozed Legacy", status: "snoozed", projects: [alpha.path]).id
            doneID = try addLegacyGoal(title: "Done Legacy", status: "done", projects: [beta.path]).id
            symlinkPathID = try addLegacyGoal(title: "Symlinked Dir Legacy", status: "active", projects: [alpha.path], customLedgerDir: dataLink.appendingPathComponent("goal-ledgers").path).id
            unassignedID = try addLegacyGoal(title: "Unassigned", status: "active", projects: []).id
            invalidProjectID = try addLegacyGoal(title: "Missing Project", status: "active", projects: [root.appendingPathComponent("projects/deleted").path]).id
            blockedID = try addLegacyGoal(title: "Blocked Target", status: "active", projects: [beta.path]).id
            movedID = try addLegacyGoal(title: "Moved Away", status: "done", projects: [alpha.path], move: GoalMoveMark(moveID: UUID().uuidString, stage: .moved, peerName: "Server", peerHostID: "srv")).id

            try c.persist()
            c.flushSaves()
        }

        // Plant an unrelated file at blockedID's target location in Beta.
        try FileManager.default.createDirectory(at: betaGoals, withIntermediateDirectories: true)
        let blockedTarget = betaGoals.appendingPathComponent(blockedID + ".md")
        try "User unrelated file".write(to: blockedTarget, atomically: true, encoding: .utf8)

        // First restart: triggers startup migration.
        do {
            let c = try Coordinator(directory: data)
            for (id, expectedDir) in [(activeID, alphaGoals), (snoozedID, alphaGoals), (doneID, betaGoals), (symlinkPathID, alphaGoals)] {
                let goal = try XCTUnwrap(c.state.goals?.first { $0.id == id })
                XCTAssertEqual(goal.ledgerDirectory, expectedDir.path, "Migrated \(id)")
                XCTAssertNil(c.ledgerExportErrors[id], "No error for \(id)")
                XCTAssertTrue(FileManager.default.fileExists(atPath: expectedDir.appendingPathComponent(id + ".md").path), id)
                XCTAssertTrue(FileManager.default.fileExists(atPath: expectedDir.appendingPathComponent("assets/" + id).path), id)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fallback.appendingPathComponent(id + ".md").path), id)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fallback.appendingPathComponent("assets/" + id).path), id)
            }
            // Active goal kept external notes, inline app snapshot and state.
            XCTAssertTrue(try String(contentsOf: alphaGoals.appendingPathComponent(activeID + ".md"), encoding: .utf8).contains("Legacy external note."))
            let migratedHTML = try await c.inlineAppSnapshot(appRef, snapshot: appSnapshot)
            let migratedState = try await c.inlineAppState(appRef)
            XCTAssertEqual(String(decoding: migratedHTML, as: UTF8.self), "<!doctype html><p>Legacy App</p>")
            XCTAssertEqual(migratedState, #"{"migrated":true}"#)

            // Unassigned, missing project, moved stub and blocked goal stay untouched in goal-ledgers.
            for id in [unassignedID, invalidProjectID, blockedID, movedID] {
                let goal = try XCTUnwrap(c.state.goals?.first { $0.id == id })
                XCTAssertEqual(Coordinator.canonicalLedgerPath(try XCTUnwrap(goal.ledgerDirectory)), Coordinator.canonicalLedgerPath(fallback.path), id)
                XCTAssertTrue(FileManager.default.fileExists(atPath: fallback.appendingPathComponent(id + ".md").path), id)
                XCTAssertTrue(FileManager.default.fileExists(atPath: fallback.appendingPathComponent("assets/" + id).path), id)
            }
            XCTAssertNotNil(c.ledgerExportErrors[blockedID])
            XCTAssertEqual(try String(contentsOf: blockedTarget, encoding: .utf8), "User unrelated file")

            // Remove the blocker so we can also verify zero-write idempotency after all eligible goals are migrated.
            try FileManager.default.removeItem(at: blockedTarget)
            c.flushSaves()
        }

        // Second restart migrates the previously blocked goal cleanly.
        do {
            let c = try Coordinator(directory: data)
            XCTAssertEqual(c.state.goals?.first(where: { $0.id == blockedID })?.ledgerDirectory, betaGoals.path)
            XCTAssertNil(c.ledgerExportErrors[blockedID])
            XCTAssertTrue(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent(blockedID + ".md").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fallback.appendingPathComponent(blockedID + ".md").path))
            c.flushSaves()
        }

        // Third restart: nothing qualifies -> ZERO SQLite writes (trigger would abort if any save ran).
        let dbURL = data.appendingPathComponent("ymux.sqlite")
        try sql(dbURL, "CREATE TRIGGER forbid_writes BEFORE UPDATE ON meta BEGIN SELECT RAISE(ABORT,'unexpected write'); END")
        let idempotent = try Coordinator(directory: data)
        XCTAssertTrue(idempotent.ledgerExportErrors.isEmpty)
        XCTAssertEqual(idempotent.state.goals?.first(where: { $0.id == activeID })?.ledgerDirectory, alphaGoals.path)
        XCTAssertEqual(idempotent.state.goals?.first(where: { $0.id == doneID })?.ledgerDirectory, betaGoals.path)
    }

    /// Rejects symlinks (target directory, ledger file including dangling symlink, `assets/<goal-id>`,
    /// and source attachment symlinks), refuses to overwrite unrelated files, and rolls back state
    /// and staged files cleanly when SQLite persistence fails.
    func testSafetyProtectionsAndRollbackOnPersistFailure() throws {
        let data: URL
        let dbURL: URL
        let fallbackDir: URL
        let gammaGoals: URL
        var startupGoalID = ""

        do {
            let w = try makeWorkspace()
            let c = w.c
            data = w.data
            dbURL = w.data.appendingPathComponent("ymux.sqlite")
            fallbackDir = Coordinator.fallbackLedgerDirectory(in: w.data)
            gammaGoals = w.gamma.resolvingSymlinksInPath().appendingPathComponent("_ymux/goals")

            let goal = try c.createGoal(title: "Guarded", detail: "Original", projectIDs: [w.alpha.path])
            let alphaGoals = w.alpha.resolvingSymlinksInPath().appendingPathComponent("_ymux/goals")
            let betaGoals = w.beta.resolvingSymlinksInPath().appendingPathComponent("_ymux/goals")
            _ = try LedgerAttachments.storeFile(Data("keep".utf8), named: "a.txt", directory: alphaGoals, namespace: goal.id)
            c.flushLedgerExports()

            func rev() -> Int { c.state.goals!.first { $0.id == goal.id }!.revision }
            func assertStayedInAlpha(file: StaticString = #filePath, line: UInt = #line) {
                let current = c.state.goals!.first { $0.id == goal.id }!
                XCTAssertEqual(current.projectIDs, [w.alpha.path], file: file, line: line)
                XCTAssertEqual(current.ledgerDirectory, alphaGoals.path, file: file, line: line)
                XCTAssertTrue(FileManager.default.fileExists(atPath: alphaGoals.appendingPathComponent(goal.id + ".md").path), file: file, line: line)
                XCTAssertTrue(FileManager.default.fileExists(atPath: alphaGoals.appendingPathComponent("assets/" + goal.id).path), file: file, line: line)
            }

            // 1. Symlink at `<beta>/_ymux` is rejected.
            let outside = w.root.appendingPathComponent("outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let betaYmux = w.beta.appendingPathComponent("_ymux")
            try FileManager.default.createSymbolicLink(at: betaYmux, withDestinationURL: outside)
            XCTAssertThrowsError(try c.setGoalProjects(goal.id, projectIDs: [w.beta.path], expectedRevision: rev()))
            assertStayedInAlpha()
            try FileManager.default.removeItem(at: betaYmux)

            // 2. Symlink at `<beta>/_ymux/goals` is rejected.
            try FileManager.default.createDirectory(at: betaYmux, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: betaGoals, withDestinationURL: outside)
            XCTAssertThrowsError(try c.setGoalProjects(goal.id, projectIDs: [w.beta.path], expectedRevision: rev()))
            assertStayedInAlpha()
            try FileManager.default.removeItem(at: betaGoals)

            // 3. Dangling symlink at `<beta>/_ymux/goals/<id>.md` is rejected.
            try FileManager.default.createDirectory(at: betaGoals, withIntermediateDirectories: true)
            let dangling = betaGoals.appendingPathComponent(goal.id + ".md")
            try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: outside.appendingPathComponent("does-not-exist.md"))
            XCTAssertThrowsError(try c.setGoalProjects(goal.id, projectIDs: [w.beta.path], expectedRevision: rev()))
            assertStayedInAlpha()
            try FileManager.default.removeItem(at: dangling)

            // 4. Symlink at `<beta>/_ymux/goals/assets/<id>` is rejected.
            let betaAssets = betaGoals.appendingPathComponent("assets")
            try FileManager.default.createDirectory(at: betaAssets, withIntermediateDirectories: true)
            let assetLink = betaAssets.appendingPathComponent(goal.id)
            try FileManager.default.createSymbolicLink(at: assetLink, withDestinationURL: outside)
            XCTAssertThrowsError(try c.setGoalProjects(goal.id, projectIDs: [w.beta.path], expectedRevision: rev()))
            assertStayedInAlpha()
            try FileManager.default.removeItem(at: assetLink)

            // 5. Unrelated file at `<beta>/_ymux/goals/<id>.md` is never overwritten.
            let unrelated = betaGoals.appendingPathComponent(goal.id + ".md")
            try "Important non-ledger note".write(to: unrelated, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try c.setGoalProjects(goal.id, projectIDs: [w.beta.path], expectedRevision: rev()))
            XCTAssertEqual(try String(contentsOf: unrelated, encoding: .utf8), "Important non-ledger note")
            assertStayedInAlpha()
            try FileManager.default.removeItem(at: unrelated)
            try FileManager.default.removeItem(at: betaYmux)

            // 5b. Symlink inside source `assets/<id>/` is rejected and cleans up staged files in Beta.
            let sourceEvil = alphaGoals.appendingPathComponent("assets/\(goal.id)/evil-link")
            try FileManager.default.createSymbolicLink(at: sourceEvil, withDestinationURL: outside)
            XCTAssertThrowsError(try c.setGoalProjects(goal.id, projectIDs: [w.beta.path], expectedRevision: rev()))
            assertStayedInAlpha()
            XCTAssertFalse(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent(goal.id + ".md").path))
            try FileManager.default.removeItem(at: sourceEvil)

            // 6. SQLite persist failure rolls back both `setGoalProjects` and `updateGoal` (including newly prepared inline apps)
            //    and leaves old files intact while cleaning up staged copies in Beta.
            let lead = leadSession(for: goal, in: w.alpha)
            c.state.sessions.append(lead)
            c.state.goals![0].managerID = lead.id
            c.state.goals![0].coordinatorGeneration = 1
            try c.persist()

            try sql(dbURL, "CREATE TRIGGER fail_save BEFORE UPDATE ON meta BEGIN SELECT RAISE(ABORT,'fixture'); END")

            XCTAssertThrowsError(try c.setGoalProjects(goal.id, projectIDs: [w.beta.path], expectedRevision: rev()))
            assertStayedInAlpha()
            XCTAssertFalse(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent(goal.id + ".md").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent("assets/" + goal.id).path))

            let appSource = try writeApp(w.root, name: "rollback.html", html: "<!doctype html><p>Rollback</p>")
            XCTAssertThrowsError(try c.updateGoal(managerID: lead.id, args: [
                "goal_id": goal.id,
                "expected_revision": rev(),
                "project_ids": [w.beta.path],
                "ledger_message": "Should roll back:\n\n" + appBlock(appSource.path, title: "Rollback"),
            ]))
            assertStayedInAlpha()
            XCTAssertFalse(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent(goal.id + ".md").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: betaGoals.appendingPathComponent("assets/" + goal.id).path))

            try sql(dbURL, "DROP TRIGGER fail_save")

            // 7. Startup migration rollback when SQLite persistence fails: launch succeeds, old files stay intact,
            //    staged copies are cleaned up and the failure is surfaced in `ledgerExportErrors`.
            let startupGoal = try c.createGoal(title: "Startup Rollback", detail: "Keep safe", projectIDs: [])
            startupGoalID = startupGoal.id
            c.flushLedgerExports()
            _ = try LedgerAttachments.storeFile(Data("startup".utf8), named: "s.txt", directory: fallbackDir, namespace: startupGoalID)
            let sIdx = c.state.goals!.firstIndex { $0.id == startupGoalID }!
            c.state.goals![sIdx].projectIDs = [w.gamma.path]
            try c.persist()
            c.flushSaves()
        }

        try sql(dbURL, "CREATE TRIGGER fail_startup_save BEFORE UPDATE ON meta BEGIN SELECT RAISE(ABORT,'startup-fail'); END")
        let failedLaunch = try Coordinator(directory: data)
        XCTAssertNotNil(failedLaunch.ledgerExportErrors[startupGoalID])
        XCTAssertEqual(Coordinator.canonicalLedgerPath(try XCTUnwrap(failedLaunch.state.goals?.first(where: { $0.id == startupGoalID })?.ledgerDirectory)), Coordinator.canonicalLedgerPath(fallbackDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fallbackDir.appendingPathComponent(startupGoalID + ".md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fallbackDir.appendingPathComponent("assets/" + startupGoalID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: gammaGoals.appendingPathComponent(startupGoalID + ".md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: gammaGoals.appendingPathComponent("assets/" + startupGoalID).path))
        try sql(dbURL, "DROP TRIGGER fail_startup_save")
    }
}
