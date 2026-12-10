import XCTest
@testable import YmuxCore
import YmuxProtocol
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Guided review over the host API (feature `review`, remote plan step 6c): the lead's
/// tools run on the host, the guides come with the workspace, the page's git source and
/// pictures are reads, and the reviewer's actions are commands. Against a real git
/// checkout, over `MemoryPipe`, on macOS and Linux.
@MainActor final class HostReviewTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    /// A pipe closes when it goes away: each test keeps its own.
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    private struct Setup {
        let c: Coordinator, service: HostService, lead: Session, goal: Goal, repo: ReviewFixture, base: String, head: String
        @MainActor var guide: ReviewGuide { c.state.goals!.first { $0.id == goal.id }!.reviewGuides!.first! }
        var picture: String
    }
    /// A goal whose lead saved a guide of two steps through the real tools, the first
    /// step's explanation with a picture.
    private func fixture() async throws -> Setup {
        let (repo, review, base, head) = try ReviewFixture.feature()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-review-" + UUID().uuidString)
        roots += [repo.root, dir]
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Review it"])
        let diff = try review.diff(base: base, head: head)
        let store = Set(diff.files.filter { $0.path == "Sources/Store.swift" }.flatMap(\.units))
        // A picture beside the checkout, as an agent saves a screenshot.
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data((0..<3000).map { UInt8($0 % 251) })
        let shot = dir.appendingPathComponent("shot.png")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try png.write(to: shot)
        _ = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"])
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: [
            "goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "Drafts",
            "steps": [["title": "Store", "explanation": "The store. ![The page](\(shot.path))", "units": diff.units.filter { store.contains($0.number) }.map(\.label)],
                      ["title": "Others", "explanation": "The rest", "units": diff.units.filter { !store.contains($0.number) }.map(\.label)]],
        ]) as? Object
        XCTAssertNotNil(saved?["guide_id"])
        let picture = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined() + ".png"
        let service = HostService(model: c, hostName: "coder-ws", ymuxVersion: "9.9.9")
        return Setup(c: c, service: service, lead: lead, goal: try XCTUnwrap(c.state.goals?.first { $0.id == goal.id }), repo: repo, base: base, head: head, picture: picture)
    }
    private func connected(_ s: Setup) async throws -> HostClient {
        let pipe = MemoryPipe(); pipes.append(pipe)
        s.service.serve(pipe.host, caller: .human(via: "test"))
        let client = HostClient(timeout: 10)
        try await client.connect(pipe.client, protocols: [2, 1])
        return client
    }
    private func eventually(_ what: String, seconds: Double = 15, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if await condition() { return }; try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("Timed out waiting: " + what)
    }
    private func send(_ client: HostClient, _ command: HostAPI.ReviewCommand) async -> HostClient.Outcome? {
        await client.send(.review(command))
        // Another flush may be sending it (`send` then returns at once): wait for its answer.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline { if let outcome = await client.outcomes[command.requestID] { return outcome }; try? await Task.sleep(nanoseconds: 10_000_000) }
        return nil
    }
    private func failure(_ outcome: HostClient.Outcome?) -> HostAPI.Failure? { if case .failed(let f)? = outcome { return f }; return nil }
    private func result(_ outcome: HostClient.Outcome?) -> HostAPI.CommandResult? { if case .done(let r)? = outcome { return r }; return nil }

    // MARK: Guides in the workspace

    func testGuidesComeWithTheWorkspaceAsTheHostStoresThem() async throws {
        let s = try await fixture()
        let client = try await connected(s)
        let hello = await client.hello
        XCTAssertEqual(hello?.supports(.review), true)
        let fetched = await client.workspace
        let workspace = try XCTUnwrap(fetched)
        let wire = try XCTUnwrap(workspace.goals.first { $0.id == s.goal.id })
        XCTAssertEqual(wire.reviewGuides?.count, 1)
        let view = HostWorkspaceMapping.view(workspace, discussions: [:], settings: Settings(), connected: true, offline: nil)
        let goal = try XCTUnwrap(view.state.goals?.first { $0.id == s.goal.id })
        XCTAssertEqual(goal.reviewGuides, [s.guide], "the client's guide is the host's, dates and all")
        XCTAssertEqual(goal.listedReviewGuides.count, 1, "so the Review tab shows")
        XCTAssertEqual(view.reviewGuide(s.guide.id)?.goalID, s.goal.id)

        // A change to a guide reaches the client in `workspace.changed`.
        try s.c.setReviewStepViewed(guideID: s.guide.id, stepID: "summary", fingerprint: "seen")
        await eventually("the viewed mark reaches the client") {
            await HostReviewMapping.guides(client.workspace?.goals.first { $0.id == s.goal.id }?.reviewGuides)?.first?.viewed["summary"] == "seen"
        }
        // A goal without guides carries none.
        let plain = try s.c.updateGoal(managerID: s.lead.id, args: ["title": "No review"])
        XCTAssertNil(HostWorkspaceMapping.goal(plain).reviewGuides)
    }

    func testRemotePresenceAndDeletionPropagateThroughTheWorkspaceStream() async throws {
        let s = try await fixture(), guide = s.guide
        let client = try await connected(s)
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "review-deletion-" + UUID().uuidString, name: "Coder", command: "x"),
                              cacheDirectory: nil, baseSettings: { Settings() }, connector: link.connector(s.service))
        host.start(); defer { host.stop() }
        await eventually("remote guide") { host.link == .connected && host.view.reviewGuide(guide.id) != nil }
        let cachedMedia = await host.reviewMediaFile(goalID: s.goal.id, name: s.picture)
        let file = try XCTUnwrap(cachedMedia)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let source = await host.loadReviewSource(guide, version: 1, load: [], expanded: [], commits: [])
        XCTAssertNil(source.error)
        XCTAssertNotNil(host.cachedReviewSource(guide, version: 1))
        host.reportViewing(client: "window", goals: [], reviews: [guide.id])
        await eventually("remote viewer") { s.c.isReviewGuideViewed(guide.id) }

        let args: Object = ["goal_id": s.goal.id, "guide_ids": [guide.id], "discard_user_comments": true]
        let showing = try s.c.deleteReviews(manager: s.lead, args: args)
        XCTAssertEqual((showing["deleted"] as? [Object])?.count, 0)
        host.reportReviewDraft(guideID: guide.id, hasText: true)
        host.reportViewing(client: "window", goals: [], reviews: [])
        await eventually("remote draft") { !s.c.isReviewGuideViewed(guide.id) && s.c.hasUnsentReviewDraft(guide.id) }
        let drafting = try s.c.deleteReviews(manager: s.lead, args: args)
        XCTAssertEqual((drafting["deleted"] as? [Object])?.count, 0)
        host.reportReviewDraft(guideID: guide.id, hasText: false)
        await eventually("draft sent or discarded") { !s.c.hasUnsentReviewDraft(guide.id) }

        let available = try await client.reviewIsAvailable(guide.id)
        XCTAssertTrue(available)
        let response = await s.c.executeTool(id: 1, params: [
            "threadId": s.lead.threadID, "callId": "delete", "tool": "ymux_delete_reviews", "arguments": args
        ])
        XCTAssertEqual(response["success"] as? Bool, true, jsonText(response))
        await eventually("remote deletion") { host.view.reviewGuide(guide.id) == nil }
        await eventually("workspace deletion") {
            await client.workspace?.goals.first { $0.id == s.goal.id }?.reviewGuides == nil
        }
        let deleted = try await client.reviewIsAvailable(guide.id)
        XCTAssertFalse(deleted)
        XCTAssertNil(host.view.state.goals?.first { $0.id == s.goal.id }?.shownReviewGuideID)
        XCTAssertNil(host.cachedReviewSource(guide, version: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testClosingAReviewConnectionReleasesItsPresence() async throws {
        let s = try await fixture(), guideID = s.guide.id
        let client = try await connected(s)
        try await client.reportReviewPresence(.init(sequence: 2, viewing: [guideID], drafts: [guideID]))
        try await client.reportReviewPresence(.init(sequence: 1, viewing: [], drafts: []))
        XCTAssertTrue(s.c.isReviewGuideViewed(guideID))
        XCTAssertTrue(s.c.hasUnsentReviewDraft(guideID))
        await client.disconnect()
        await eventually("viewer disconnects") { !s.c.isReviewGuideViewed(guideID) && !s.c.hasUnsentReviewDraft(guideID) }
    }

    func testLeadReorderPropagatesThroughTheWorkspaceStream() async throws {
        let s = try await fixture(), first = s.guide
        let second = ReviewGuide(goalID: s.goal.id, worktree: "/tmp/second")
        s.c.state.goals![0].reviewGuides!.append(second)
        let client = try await connected(s)
        let expected = [first.id, second.id], desired = [second.id, first.id]
        let response = await s.c.executeTool(id: 1, params: [
            "threadId": s.lead.threadID, "callId": "reorder", "tool": "ymux_reorder_reviews",
            "arguments": ["goal_id": s.goal.id, "guide_ids": desired, "expected_order": expected]
        ])
        XCTAssertEqual(response["success"] as? Bool, true, jsonText(response))
        await eventually("the review order reaches the client") {
            await client.workspace?.goals.first { $0.id == s.goal.id }?.reviewGuideOrder == desired
        }
        let received = await client.workspace
        let wire = try XCTUnwrap(received?.goals.first { $0.id == s.goal.id })
        XCTAssertEqual(HostReviewMapping.guides(wire.reviewGuides)?.map(\.id), expected)
        XCTAssertEqual(HostWorkspaceMapping.goal(wire, entries: []).orderedReviewGuides.map(\.id), desired)
    }

    func testReviewerReordersOnTheRemoteHostAndAStaleDropKeepsTheLeadOrder() async throws {
        let s = try await fixture()
        let first = s.guide, second = ReviewGuide(goalID: s.goal.id, worktree: "/tmp/second")
        s.c.state.goals![0].reviewGuides!.append(second)
        let original = [first.id, second.id], desired = [second.id, first.id]
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "review-order", name: "Coder", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: link.connector(s.service))
        host.start(); defer { host.stop() }
        await eventually("the order and ability are available") { host.link == .connected && host.reviewReorderUnavailable == nil }
        let applied = try await host.setReviewGuideOrder(goalID: s.goal.id, guideIDs: desired, expectedOrder: original)
        XCTAssertTrue(applied)
        await eventually("the Mac sidebar follows the host") {
            host.projection.applyIfStale()
            return host.projection.reviews[s.goal.id]?.map(\.id) == desired
        }
        let saved = try StoreReadback.snapshot(s.c.directory.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(saved.goals?.first { $0.id == s.goal.id }?.orderedReviewGuides.map(\.id), desired)

        _ = try s.c.reorderReviews(manager: s.lead, args: ["goal_id": s.goal.id, "guide_ids": original, "expected_order": desired])
        do {
            try await host.setReviewGuideOrder(goalID: s.goal.id, guideIDs: desired, expectedOrder: desired)
            XCTFail("Accepted a drop that raced the lead")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("review order changed"), error.localizedDescription)
        }
        await eventually("the host's current order is shown after rejection") {
            host.projection.applyIfStale()
            return host.projection.reviews[s.goal.id]?.map(\.id) == original
        }
        XCTAssertEqual(s.c.state.goals!.first?.reviewGuideOrder, original)
    }

    func testReviewReorderIsUnavailableOnOlderHosts() async throws {
        let s = try await fixture()
        s.service.withheldFeatures = [HostAPI.Feature.reviewReorder.rawValue]
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "review-order-old", name: "Old", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: link.connector(s.service))
        host.start(); defer { host.stop() }
        await eventually("connected to the older host") { host.link == .connected && host.view.reviewGuide(s.guide.id) != nil }
        XCTAssertTrue(host.reviewReorderUnavailable?.contains("Update ymux on Old") == true)
        do {
            try await host.setReviewGuideOrder(goalID: s.goal.id, guideIDs: [s.guide.id], expectedOrder: [s.guide.id])
            XCTFail("Sent a reorder to an older host")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Update ymux on Old"), error.localizedDescription)
        }
        XCTAssertTrue(host.queue.isEmpty)
    }

    // MARK: review.source

    func testTheSourceIsTheLocalOneReadOnTheHost() async throws {
        let s = try await fixture()
        try s.repo.write("Sources/Store.swift", ReviewFixture.lines("edited", 3))  // uncommitted
        let client = try await connected(s)
        let wire = try await client.reviewSource(HostAPI.ReviewSourceQuery(goalID: s.goal.id, guideID: s.guide.id))
        let remote = HostReviewMapping.source(wire, guide: s.guide, expanded: [], load: [], host: "coder-ws")
        let local = ReviewSource.load(s.guide, version: nil)
        XCTAssertNil(remote.error)
        XCTAssertEqual(remote.diff, local.diff, "the same files, hunks and units")
        XCTAssertEqual(remote.contents, local.contents)
        XCTAssertEqual(remote.uncommitted, local.uncommitted)
        XCTAssertEqual(remote.uncommittedContents, local.uncommittedContents)
        XCTAssertEqual(remote.head, s.head); XCTAssertEqual(remote.checkoutHead, s.head); XCTAssertEqual(remote.branch, "feature")
        XCTAssertEqual(remote.remoteHost, "coder-ws")
        // The page built over it is the same page.
        let a = ReviewPresentation(guide: s.guide, source: remote), b = ReviewPresentation(guide: s.guide, source: local)
        XCTAssertEqual(a.steps.map(\.fingerprint), b.steps.map(\.fingerprint))
        XCTAssertEqual(a.assignment.unassigned, b.assignment.unassigned)
        XCTAssertTrue(ReviewPage.html(a, view: .all, expansion: ReviewExpansion()).contains("Copy path"), "a remote checkout's files offer their path")
        XCTAssertFalse(ReviewPage.html(b, view: .all, expansion: ReviewExpansion()).contains("Copy path"))

        // Unknown guides, and another goal's, are not found.
        do { _ = try await client.reviewSource(HostAPI.ReviewSourceQuery(goalID: "nope", guideID: s.guide.id)); XCTFail("read another goal's guide") }
        catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "not_found") }
    }

    func testALargeSourceDropsItsContentsThenBecomesAnError() async throws {
        let s = try await fixture()
        let source = ReviewSource.read(s.guide, version: nil)
        let full = HostReviewMapping.wire(source, host: "ws")
        XCTAssertFalse(full.contents.isEmpty)
        let size = HostReviewMapping.size(full)
        let trimmed = HostReviewMapping.wire(source, host: "ws", maximumBytes: size - 1)
        XCTAssertTrue(trimmed.contents.isEmpty); XCTAssertEqual(trimmed.files, full.files); XCTAssertNil(trimmed.error)
        XCTAssertTrue(trimmed.notes.last?.contains("too large") == true)
        let refused = HostReviewMapping.wire(source, host: "ws", maximumBytes: 10)
        XCTAssertTrue(refused.files.isEmpty)
        XCTAssertTrue(refused.error?.contains("too large to show from ws") == true)
    }

    // MARK: review.pullRequest

    private func pullRequestRemote(_ s: Setup) throws -> ReviewFixture {
        let bare = ReviewFixture(root: s.c.directory.appendingPathComponent("origin.git"))
        try FileManager.default.createDirectory(at: bare.root, withIntermediateDirectories: true)
        try bare.git(["init", "-q", "--bare"])
        let remote = "https://ghe.example.invalid/team/app.git"
        try s.repo.git(["remote", "add", "origin", remote])
        try s.repo.git(["config", "url.\(bare.root.path).insteadOf", remote])
        try s.repo.git(["push", "-q", "-u", "origin", "feature"])
        return bare
    }

    func testRemoteReviewPullRequestFindsTheLinkWithoutChangingTheGuide() async throws {
        let s = try await fixture()
        let bare = try pullRequestRemote(s)
        try bare.git(["update-ref", "refs/pull/42/head", s.head])
        let before = s.guide
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "review-pr", name: "Coder", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: link.connector(s.service))
        host.start(); defer { host.stop() }
        await eventually("the guide arrives from the host") { host.link == .connected && host.view.reviewGuide(before.id) != nil }
        XCTAssertTrue(host.supportsReviewPullRequest)
        let guide = try XCTUnwrap(host.view.reviewGuide(before.id))
        let inferred = try await host.inferredReviewPullRequest(guide)
        XCTAssertEqual(inferred, ReviewPullRequest(url: "https://ghe.example.invalid/team/app/pull/42", number: 42))
        XCTAssertNil(guide.pullRequest)
        XCTAssertEqual(s.guide, before)
        XCTAssertEqual(host.view.reviewGuide(before.id), guide)
        let diff = try await s.c.reviewTool("ymux_review_diff", manager: s.lead, args: ["goal_id": s.goal.id, "worktree": s.repo.root.path, "base": "main"]) as? Object
        let latest = try XCTUnwrap(diff?["latest_guide"] as? Object)
        XCTAssertNil(latest["pull_request"])
        XCTAssertNil(latest["pull_request_note"])
        XCTAssertNil(ReviewFileEdit.unavailable(guide: s.guide))
    }

    func testRemoteReviewPullRequestReturnsNilWhenNoPRMatches() async throws {
        let s = try await fixture()
        _ = try pullRequestRemote(s)
        let client = try await connected(s)
        let found = try await client.reviewPullRequest(.init(goalID: s.goal.id, guideID: s.guide.id))
        XCTAssertNil(found)
    }

    func testRemoteReviewPullRequestRejectsAnotherGoalsGuide() async throws {
        let s = try await fixture()
        let other = try s.c.updateGoal(managerID: s.lead.id, args: ["title": "Other goal"])
        let client = try await connected(s)
        do {
            _ = try await client.reviewPullRequest(.init(goalID: other.id, guideID: s.guide.id))
            XCTFail("read another goal's checkout")
        } catch let failure as HostAPI.Failure {
            XCTAssertEqual(failure.code, "not_found")
        }
    }

    func testRemoteReviewPullRequestReportsAnUnreachableRemote() async throws {
        let s = try await fixture()
        let remote = "https://ghe.example.invalid/team/app.git"
        try s.repo.git(["remote", "add", "origin", remote])
        try s.repo.git(["config", "url.\(s.c.directory.appendingPathComponent("missing.git").path).insteadOf", remote])
        let client = try await connected(s)
        do {
            _ = try await client.reviewPullRequest(.init(goalID: s.goal.id, guideID: s.guide.id))
            XCTFail("treated an unreachable remote as no PR")
        } catch let failure as HostAPI.Failure {
            XCTAssertEqual(failure.code, "rejected")
            XCTAssertTrue(failure.message.contains("No remote"))
        }
    }

    func testRemoteReviewPullRequestStopsAHangingGitHelper() async throws {
        let s = try await fixture()
        try s.repo.write("slow-ssh", """
        #!/bin/sh
        trap '' TERM
        touch helper-started
        sleep 30
        """)
        try s.repo.git(["config", "core.sshCommand", "/bin/sh ./slow-ssh"])
        try s.repo.git(["config", "ssh.variant", "simple"])
        try s.repo.git(["remote", "add", "origin", "git@ghe.example.invalid:team/app.git"])
        let client = try await connected(s)
        let start = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await client.reviewPullRequest(.init(goalID: s.goal.id, guideID: s.guide.id))
            XCTFail("treated a timed-out remote as no PR")
        } catch let failure as HostAPI.Failure {
            XCTAssertEqual(failure.code, "rejected")
            XCTAssertEqual(failure.message, "Pull request lookup timed out")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: s.repo.path("helper-started").path))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 10)
    }

    func testRemoteReviewPullRequestSkipsAnOlderHostWithoutTheFeature() async throws {
        let s = try await fixture()
        let bare = try pullRequestRemote(s)
        try bare.git(["update-ref", "refs/pull/42/head", s.head])
        s.service.withheldFeatures = [HostAPI.Feature.reviewPullRequest.rawValue]
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "review-pr-old", name: "Old", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: link.connector(s.service))
        host.start(); defer { host.stop() }
        await eventually("the old host's guide arrives") { host.link == .connected && host.view.reviewGuide(s.guide.id) != nil }
        XCTAssertFalse(host.supportsReviewPullRequest)
        // The service refuses the method when the feature is withheld, so passing
        // here also shows that the client skips the wire request.
        let found = try await host.inferredReviewPullRequest(XCTUnwrap(host.view.reviewGuide(s.guide.id)))
        XCTAssertNil(found)
    }

    // MARK: review.media

    func testAGuidesPictureIsReadButNothingElseIs() async throws {
        let s = try await fixture()
        XCTAssertTrue(s.guide.latest!.steps[0].explanation.contains("ymux-media:" + s.picture))
        let client = try await connected(s)
        let data = try await client.reviewMedia(goalID: s.goal.id, name: s.picture)
        let stored = try Data(contentsOf: try XCTUnwrap(s.c.reviewMediaFolder(s.goal.id)).appendingPathComponent(s.picture))
        XCTAssertEqual(data, stored)

        // Not a stored name, not this goal's, or not referenced: the same not_found.
        let folder = try XCTUnwrap(s.c.reviewMediaFolder(s.goal.id))
        let unreferenced = String(repeating: "b", count: 64) + ".png"
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent(unreferenced))
        let other = try s.c.updateGoal(managerID: s.lead.id, args: ["title": "Other"])
        for (goal, name) in [(s.goal.id, "../" + s.picture), (s.goal.id, s.picture + "/"), (s.goal.id, "host-id"), (s.goal.id, unreferenced), (other.id, s.picture)] {
            do { _ = try await client.reviewMedia(goalID: goal, name: name); XCTFail("read \(name)") }
            catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "not_found", name) }
        }
        // A symbolic link in the folder isn't followed.
        try FileManager.default.removeItem(at: folder.appendingPathComponent(s.picture))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent(s.picture), withDestinationURL: folder.appendingPathComponent(unreferenced))
        do { _ = try await client.reviewMedia(goalID: s.goal.id, name: s.picture); XCTFail("followed a link") }
        catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "not_found") }
    }

    // MARK: Commands

    func testRemoteReviewReplySteersHostLeadOnceEvenWhenRequestIsResent() async throws {
        let s = try await fixture()
        let comment = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: nil, anchor: nil, text: "Original")
        try s.c.acknowledgeInbox(s.lead.id, ids: (s.c.state.supervisorUpdates ?? []).map(\.id))
        s.c.state.goals?[0].automaticOwner = true
        s.c.state.goals?[0].coordinatorGeneration = 1
        s.c.state.goals?[0].projectIDs = [s.lead.workspace]
        s.c.state.sessions[0].projectID = s.lead.workspace
        s.c.state.sessions[0].coordinatorGoalID = s.goal.id
        s.c.state.sessions[0].coordinatorGeneration = 1
        s.c.state.sessions[0].activity = "Running"
        s.c.state.sessions[0].activeTurn = "host-turn"
        s.c.noteReviewSeen(sessionID: s.lead.id, ids: [comment.id])
        let peer = try WebSocketFixture()
        defer { s.c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await s.c.client.connect(endpoint: peer.endpoint, token: "fixture")
        let client = try await connected(s)
        let id = UUID().uuidString
        let reply = HostAPI.ReviewCommand.reply(HostAPI.ReviewReplyPost(goalID: s.goal.id, guideID: s.guide.id, commentID: comment.id, text: "Remote feedback", requestID: id))
        let outcome = await send(client, reply)
        XCTAssertEqual(result(outcome)?.outcome, "replied")
        await s.c.goalWorkTasks[s.goal.id]?.value

        let duplicate = try await s.service.reviewCommand(reply)
        XCTAssertTrue(duplicate.duplicate)
        XCTAssertEqual(s.c.state.sessions[0].activeTurn, "host-turn")
        XCTAssertEqual(s.c.state.receipts.map(\.operation), ["turn/steer"])
        XCTAssertEqual(s.c.state.receipts.map(\.state), ["Accepted"])
        let text = s.c.state.sessions[0].intent
        XCTAssertTrue(text.contains("<review_reply") && text.contains("Remote feedback"))
        XCTAssertEqual(s.guide.comment(comment.id)?.replies.map(\.id), [id])
        XCTAssertEqual(s.c.state.sessions[0].seenReview?.messages, [comment.id, id])
        XCTAssertTrue(s.c.state.supervisorUpdates?.isEmpty == true)
    }

    func testCommentsAndRepliesTakeTheirRequestIDAndAResendDoesNothingAgain() async throws {
        let s = try await fixture()
        let client = try await connected(s)
        let step = s.guide.latest!.steps[0].id
        let anchor = HostAPI.ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 5, end: 6, head: s.head, lines: ["store 5 changed", "store inserted"])
        let id = UUID().uuidString
        let post = HostAPI.ReviewCommand.comment(HostAPI.ReviewCommentPost(goalID: s.goal.id, guideID: s.guide.id, version: 1, stepID: step, anchor: anchor, text: "Why two lines?", requestID: id))
        let postOutcome = await send(client, post)
        let posted = try XCTUnwrap(result(postOutcome))
        XCTAssertEqual(posted.outcome, "posted"); XCTAssertFalse(posted.duplicate); XCTAssertEqual(posted.entryID, id)
        let comment = try XCTUnwrap(s.guide.comment(id), "the comment's ID is the request's")
        XCTAssertEqual(comment.anchor?.lines, anchor.lines); XCTAssertEqual(comment.stepID, step); XCTAssertEqual(comment.authorID, "human")
        let message = try XCTUnwrap(s.c.state.supervisorUpdates?.last { $0.kind == "Review comment" })
        XCTAssertEqual(message.managerID, s.lead.id, "it went to the lead, as from the host's own page")
        let messages = s.c.state.supervisorUpdates?.count

        // The same request again (a lost response): nothing new.
        let again = try await s.service.reviewCommand(post)
        XCTAssertTrue(again.duplicate); XCTAssertEqual(s.guide.comments.filter { $0.id == id }.count, 1); XCTAssertEqual(s.c.state.supervisorUpdates?.count, messages)

        // A reply, likewise.
        let replyID = UUID().uuidString
        let reply = HostAPI.ReviewCommand.reply(HostAPI.ReviewReplyPost(goalID: s.goal.id, guideID: s.guide.id, commentID: id, text: "And the other?", requestID: replyID))
        let outcome1 = await send(client, reply)
        XCTAssertEqual(result(outcome1)?.outcome, "replied")
        XCTAssertEqual(s.guide.comment(id)?.replies.map(\.id), [replyID])
        let replyAgain = try await s.service.reviewCommand(reply)
        XCTAssertTrue(replyAgain.duplicate)
        XCTAssertEqual(s.guide.comment(id)?.replies.count, 1)
        // Its ID can't name something else (the client never resends a used ID; the host checks anyway).
        let reused = HostAPI.ReviewCommand.comment(HostAPI.ReviewCommentPost(goalID: s.goal.id, guideID: s.guide.id, version: 1, text: "x", requestID: replyID))
        do { _ = try await s.service.reviewCommand(reused); XCTFail("reused a reply's ID") }
        catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "request_conflict") }

        // The coordinator's own checks hold: an empty comment, a version the guide doesn't have.
        let empty = HostAPI.ReviewCommand.comment(HostAPI.ReviewCommentPost(goalID: s.goal.id, guideID: s.guide.id, version: 1, text: " ", requestID: UUID().uuidString))
        let outcome3 = await send(client, empty)
        XCTAssertEqual(failure(outcome3)?.code, "rejected")
        let wrong = HostAPI.ReviewCommand.comment(HostAPI.ReviewCommentPost(goalID: s.goal.id, guideID: s.guide.id, version: 9, text: "x", requestID: UUID().uuidString))
        let outcome4 = await send(client, wrong)
        XCTAssertEqual(failure(outcome4)?.message, "This guide has no version 9")

        // Kept to post later, then sent.
        let keptID = UUID().uuidString
        let kept = HostAPI.ReviewCommand.comment(HostAPI.ReviewCommentPost(goalID: s.goal.id, guideID: s.guide.id, version: 1, text: "Later", keep: true, requestID: keptID))
        let outcome5 = await send(client, kept)
        XCTAssertEqual(result(outcome5)?.outcome, "kept")
        XCTAssertEqual(s.guide.comment(keptID)?.held, true)
        let sendKept = HostAPI.ReviewCommand.sendKept(HostAPI.ReviewKeptSend(goalID: s.goal.id, guideID: s.guide.id, commentID: keptID, requestID: UUID().uuidString))
        let outcome6 = await send(client, sendKept)
        XCTAssertEqual(result(outcome6)?.duplicate, false)
        XCTAssertNil(s.guide.comment(keptID)?.held)
        let sentAgain = try await s.service.reviewCommand(sendKept)
        XCTAssertTrue(sentAgain.duplicate, "sent already")

        // An update request, once.
        let update = HostAPI.ReviewCommand.requestUpdate(HostAPI.ReviewUpdateRequest(goalID: s.goal.id, guideID: s.guide.id, detail: "HEAD moved", requestID: UUID().uuidString))
        let outcome7 = await send(client, update)
        XCTAssertEqual(result(outcome7)?.outcome, "requested")
        XCTAssertNotNil(s.guide.updateRequestedAt)
        let updateAgain = try await s.service.reviewCommand(update)
        XCTAssertTrue(updateAgain.duplicate)
    }

    func testTheReviewersStateIsSetByValue() async throws {
        let s = try await fixture()
        let client = try await connected(s)
        let comment = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: nil, anchor: nil, text: "On the summary")
        func set(_ change: String, commentID: String? = nil, stepID: String? = nil, on: Bool? = nil, fingerprint: String? = nil) async -> HostAPI.CommandResult? {
            result(await send(client, .set(HostAPI.ReviewChange(goalID: s.goal.id, guideID: s.guide.id, change: change, commentID: commentID, stepID: stepID, on: on, fingerprint: fingerprint, requestID: UUID().uuidString))))
        }
        let resolved = await set("resolved", commentID: comment.id, on: true)
        XCTAssertEqual(resolved?.duplicate, false); XCTAssertNotNil(s.guide.comment(comment.id)?.resolvedAt)
        let resolvedAgain = await set("resolved", commentID: comment.id, on: true)
        XCTAssertEqual(resolvedAgain?.duplicate, true)
        _ = await set("resolved", commentID: comment.id, on: false)
        XCTAssertNil(s.guide.comment(comment.id)?.resolvedAt)

        let step = s.guide.latest!.steps[1].id
        _ = await set("viewed", stepID: step, fingerprint: "f1")
        XCTAssertEqual(s.guide.viewed[step], "f1")
        _ = await set("viewed", stepID: step)
        XCTAssertNil(s.guide.viewed[step])

        _ = await set("shown")
        XCTAssertEqual(s.c.state.goals?.first { $0.id == s.goal.id }?.shownReviewGuideID, s.guide.id)
        // A goal's last review can be marked done (#309; the Review tab kept one before), and brought back.
        let done = await set("removed", on: true)
        XCTAssertEqual(done?.duplicate, false); XCTAssertNotNil(s.guide.removedAt)
        XCTAssertEqual(s.c.state.goals?.first { $0.id == s.goal.id }?.listedReviewGuides.count, 0)
        _ = await set("removed", on: false)
        XCTAssertNil(s.guide.removedAt)

        // repliesSeen with a guide clears that review's mark (#309); without one, all of the goal's.
        let marked = Date()
        s.c.state.goals?[0].reviewGuides?[0].unseenAt = marked; s.c.state.goals?[0].unseenReplyAt = marked
        _ = await set("repliesSeen")
        XCTAssertNil(s.c.state.goals?[0].unseenReplyAt); XCTAssertNil(s.guide.unseenAt)
        s.c.state.goals?[0].reviewGuides?[0].unseenAt = marked; s.c.state.goals?[0].unseenReplyAt = marked
        let all = result(await send(client, .set(HostAPI.ReviewChange(goalID: s.goal.id, guideID: "", change: "repliesSeen", requestID: UUID().uuidString))))
        XCTAssertEqual(all?.duplicate, false)
        XCTAssertNil(s.c.state.goals?[0].unseenReplyAt); XCTAssertNil(s.guide.unseenAt)
        let again = await set("repliesSeen")
        XCTAssertEqual(again?.duplicate, true)
        // An agent's comment can be adopted and dismissed only; and an unknown change is refused.
        let refusedAdopt = HostAPI.ReviewCommand.set(HostAPI.ReviewChange(goalID: s.goal.id, guideID: s.guide.id, change: "adopted", commentID: comment.id, on: true, requestID: UUID().uuidString))
        let outcome9 = await send(client, refusedAdopt)
        XCTAssertEqual(failure(outcome9)?.code, "rejected")
        let unknown = HostAPI.ReviewCommand.set(HostAPI.ReviewChange(goalID: s.goal.id, guideID: s.guide.id, change: "approve", requestID: UUID().uuidString))
        let outcome10 = await send(client, unknown)
        XCTAssertEqual(failure(outcome10)?.code, "bad_request")
    }

    /// #285, #286: `review.edit` changes a comment waiting to be posted and `review.set`
    /// `deleted` removes a kept one, by value; anything sent to the lead is refused.
    func testCommentsToPostAreEditedAndDeletedByValue() async throws {
        let s = try await fixture()
        let client = try await connected(s)
        let supported = await client.supports(.reviewEdit)
        XCTAssertTrue(supported)
        let kept = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: nil, anchor: nil, text: "Post later", keep: true)
        let sent = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: nil, anchor: nil, text: "For the lead")
        func edit(_ id: String, _ text: String) async -> HostClient.Outcome? {
            await send(client, .edit(HostAPI.ReviewCommentEdit(goalID: s.goal.id, guideID: s.guide.id, commentID: id, text: text, requestID: UUID().uuidString)))
        }
        func delete(_ id: String) async -> HostClient.Outcome? {
            await send(client, .set(HostAPI.ReviewChange(goalID: s.goal.id, guideID: s.guide.id, change: "deleted", commentID: id, requestID: UUID().uuidString)))
        }
        let edited = await edit(kept.id, "Post this later")
        XCTAssertEqual(result(edited)?.outcome, "edited"); XCTAssertEqual(result(edited)?.duplicate, false)
        XCTAssertEqual(s.guide.comment(kept.id)?.body, "Post this later")
        let again = await edit(kept.id, "Post this later")
        XCTAssertEqual(result(again)?.duplicate, true)
        let refusedEdit = await edit(sent.id, "Changed")
        XCTAssertEqual(failure(refusedEdit)?.code, "rejected")
        XCTAssertEqual(s.guide.comment(sent.id)?.body, "For the lead")

        let refusedDelete = await delete(sent.id)
        XCTAssertEqual(failure(refusedDelete)?.code, "rejected")
        XCTAssertNotNil(s.guide.comment(sent.id))
        let deleted = await delete(kept.id)
        XCTAssertEqual(result(deleted)?.duplicate, false); XCTAssertNil(s.guide.comment(kept.id))
        let deletedAgain = await delete(kept.id)
        XCTAssertEqual(result(deletedAgain)?.duplicate, true, "a repeated request finds it gone")
    }

    /// The Mac editing and deleting a remote host's comments to post; a host without them says to update.
    func testARemoteHostEditsAndDeletesCommentsToPost() async throws {
        let s = try await fixture()
        let kept = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: nil, anchor: nil, text: "Post later", keep: true)
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "review-edit", name: "Coder", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: link.connector(s.service))
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.view.reviewGuide(s.guide.id)?.comment(kept.id) != nil }
        try await host.editReviewComment(guideID: s.guide.id, commentID: kept.id, text: "Post this later")
        XCTAssertEqual(s.guide.comment(kept.id)?.body, "Post this later")
        XCTAssertEqual(host.view.reviewGuide(s.guide.id)?.comment(kept.id)?.body, "Post this later", "shown here when the call returns")
        try host.deleteReviewComment(guideID: s.guide.id, commentID: kept.id)
        await eventually("deleted on the host and here") { s.guide.comment(kept.id) == nil && host.view.reviewGuide(s.guide.id)?.comment(kept.id) == nil }

        // An older ymuxd: the page says to update rather than sending what it can't do.
        let other = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: nil, anchor: nil, text: "Another", keep: true)
        let oldService = HostService(model: s.c, hostName: "old", ymuxVersion: "0.194.0")
        oldService.withheldFeatures = [HostAPI.Feature.reviewEdit.rawValue]
        let oldLink = Link()
        let old = RemoteHost(config: RemoteHostConfig(id: "review-old", name: "Old", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: oldLink.connector(oldService))
        old.start(); defer { old.stop() }
        await eventually("connected to the old host") { old.link == .connected && old.view.reviewGuide(s.guide.id)?.comment(other.id) != nil }
        do { try await old.editReviewComment(guideID: s.guide.id, commentID: other.id, text: "x"); XCTFail("edited through an old host") }
        catch { XCTAssertTrue(error.localizedDescription.contains("needs a newer ymuxd on Old"), error.localizedDescription) }
        do { try old.deleteReviewComment(guideID: s.guide.id, commentID: other.id); XCTFail("deleted through an old host") }
        catch { XCTAssertTrue(error.localizedDescription.contains("needs a newer ymuxd on Old"), error.localizedDescription) }
        XCTAssertEqual(s.guide.comment(other.id)?.body, "Another")
    }

    /// #452: the Mac posts a remote host's comments with the host's gh (`review.postPlan`, then
    /// `review.post`) and asks its lead to proofread them (`review.proofread`); an older host
    /// has neither, and the page says to update it.
    func testARemoteHostPostsCommentsAndAsksForProofreading() async throws {
        let s = try await fixture()
        if let g = s.c.state.goals?.firstIndex(where: { $0.id == s.goal.id }) {
            s.c.state.goals![g].reviewGuides![0].pullRequest = ReviewPullRequest(url: "https://github.com/owner/repo/pull/7", number: 7)
        }
        let github = FakeGitHub(head: s.head, files: try FakeGitHub.files(s.repo, base: s.base, head: s.head))
        s.c.gitHubRunOverride = github.run
        let kept = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: s.guide.latest!.steps[0].id,
                                                   anchor: ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 6, end: 6, head: s.head, lines: ["store inserted"]), text: "Why here?", keep: true)
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "review-post", name: "Coder", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: link.connector(s.service))
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.view.reviewGuide(s.guide.id)?.comment(kept.id) != nil }
        XCTAssertNil(host.reviewPostUnavailable)

        try await host.requestReviewProofread(guideID: s.guide.id, commentIDs: [])
        XCTAssertNotNil(s.guide.comment(kept.id)?.proofreadAt)
        XCTAssertEqual(s.c.state.supervisorUpdates?.last?.kind, "Review proofreading request")
        XCTAssertEqual(host.view.reviewGuide(s.guide.id)?.comment(kept.id)?.proofreadPending(), true, "shown here when the call returns")

        let plan = try await host.prepareReviewPost(guideID: s.guide.id)
        XCTAssertEqual(plan.items.map(\.target), ["Sources/Store.swift:6"]); XCTAssertEqual(plan.login, "octocat")
        let result = try await host.postReviewComments(plan)
        XCTAssertFalse(result.found); XCTAssertEqual(github.reviewCount, 1)
        XCTAssertNotNil(s.guide.comment(kept.id)?.postedAt)
        XCTAssertNotNil(host.view.reviewGuide(s.guide.id)?.comment(kept.id)?.postedAt)
        // The same plan again finds it posted.
        let again = try await host.postReviewComments(plan)
        XCTAssertTrue(again.found); XCTAssertEqual(github.reviewCount, 1)
        // A refusal on the host comes back as its message.
        do { _ = try await host.prepareReviewPost(guideID: s.guide.id); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "No comments are waiting to be posted") }

        let oldService = HostService(model: s.c, hostName: "old", ymuxVersion: "0.303.0")
        oldService.withheldFeatures = [HostAPI.Feature.reviewPost.rawValue]
        let oldLink = Link()
        let old = RemoteHost(config: RemoteHostConfig(id: "review-post-old", name: "Old", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: oldLink.connector(oldService))
        old.start(); defer { old.stop() }
        await eventually("connected to the old host") { old.link == .connected }
        XCTAssertEqual(old.reviewPostUnavailable, "Update ymux on Old to post comments and ask for suggestions (Settings → Remote hosts).")
        do { _ = try await old.prepareReviewPost(guideID: s.guide.id); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.hasPrefix("Update ymux on Old"), error.localizedDescription) }
        do { try await old.requestReviewProofread(guideID: s.guide.id, commentIDs: []); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.hasPrefix("Update ymux on Old"), error.localizedDescription) }
    }

    /// #320: `review.set` `renamed` sets the reviewer's name by value, and none resets it.
    func testAReviewIsRenamedByValue() async throws {
        let s = try await fixture()
        let client = try await connected(s)
        let supported = await client.supports(.reviewNames)
        XCTAssertTrue(supported)
        func rename(_ name: String?) async -> HostClient.Outcome? {
            await send(client, .set(HostAPI.ReviewChange(goalID: s.goal.id, guideID: s.guide.id, change: "renamed", name: name, requestID: UUID().uuidString)))
        }
        let renamed = await rename("Drafts on the host")
        XCTAssertEqual(result(renamed)?.duplicate, false); XCTAssertEqual(s.guide.userTitle, "Drafts on the host")
        let again = await rename(" Drafts  on the host ")
        XCTAssertEqual(result(again)?.duplicate, true, "the same name once normalized")
        let reset = await rename(nil)
        XCTAssertEqual(result(reset)?.duplicate, false); XCTAssertNil(s.guide.userTitle)
        XCTAssertEqual(s.guide.name, s.repo.root.lastPathComponent + ": Store", "back to the repository's name and the first step's title (#326)")
        let resetAgain = await rename("")
        XCTAssertEqual(result(resetAgain)?.duplicate, true)
    }

    /// The Mac renaming a remote host's review (#320); a host from before it has rename off,
    /// with the reason, and nothing is sent to it.
    func testARemoteHostRenamesAReviewAndAnOlderHostSaysToUpdate() async throws {
        let s = try await fixture()
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "review-names", name: "Coder", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: link.connector(s.service))
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.view.reviewGuide(s.guide.id) != nil }
        XCTAssertNil(host.reviewRenameUnavailable)
        try host.renameReviewGuide(s.guide.id, to: "Drafts on the host")
        await eventually("named on the host and here") { s.guide.userTitle == "Drafts on the host" && host.view.reviewGuide(s.guide.id)?.name == "Drafts on the host" }
        host.projection.applyIfStale()
        XCTAssertEqual(host.projection.reviews[s.goal.id]?.first?.title, "Drafts on the host", "the sidebar row")
        XCTAssertEqual(host.projection.reviews[s.goal.id]?.first?.renamed, true)
        try host.renameReviewGuide(s.guide.id, to: nil)
        await eventually("reset on the host and here") { s.guide.userTitle == nil && host.view.reviewGuide(s.guide.id)?.userTitle == nil }
        // The Mac names the host's review as the host does (#326): the repository's name first.
        host.projection.applyIfStale()
        XCTAssertEqual(host.view.reviewGuide(s.guide.id)?.name, s.guide.name)
        XCTAssertEqual(host.projection.reviews[s.goal.id]?.first?.title, s.repo.root.lastPathComponent + ": Store")

        let oldService = HostService(model: s.c, hostName: "old", ymuxVersion: "0.207.0")
        oldService.withheldFeatures = [HostAPI.Feature.reviewNames.rawValue]
        let oldLink = Link()
        let old = RemoteHost(config: RemoteHostConfig(id: "review-names-old", name: "Old", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: oldLink.connector(oldService))
        old.start(); defer { old.stop() }
        await eventually("connected to the old host") { old.link == .connected && old.view.reviewGuide(s.guide.id) != nil }
        XCTAssertEqual(old.reviewRenameUnavailable, "Update ymux on Old to rename its reviews (Settings → Remote hosts).")
        do { try old.renameReviewGuide(s.guide.id, to: "x"); XCTFail("renamed through an old host") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Nothing was changed"), error.localizedDescription) }
        XCTAssertTrue(old.queue.isEmpty, "nothing was sent")
        XCTAssertNil(s.guide.userTitle)
        // Its reviews still list, named as before.
        old.projection.applyIfStale()
        XCTAssertEqual(old.projection.reviews[s.goal.id]?.first?.title, s.repo.root.lastPathComponent + ": Store")
    }

    /// #323: `review.set` `hidden` hides a review from the sidebar and shows it again; a
    /// repeat is a duplicate, and the guide carries `hiddenAt` to the client.
    func testAReviewIsHiddenOverTheHostAPI() async throws {
        let s = try await fixture()
        let client = try await connected(s)
        let supported = await client.supports(.reviewHide)
        XCTAssertTrue(supported)
        func hide(_ on: Bool) async -> HostClient.Outcome? {
            await send(client, .set(HostAPI.ReviewChange(goalID: s.goal.id, guideID: s.guide.id, change: "hidden", on: on, requestID: UUID().uuidString)))
        }
        let hidden = await hide(true)
        XCTAssertEqual(result(hidden)?.duplicate, false); XCTAssertNotNil(s.guide.hiddenAt); XCTAssertNil(s.guide.removedAt)
        let again = await hide(true)
        XCTAssertEqual(result(again)?.duplicate, true)
        let shown = await hide(false)
        XCTAssertEqual(result(shown)?.duplicate, false); XCTAssertNil(s.guide.hiddenAt)
    }

    /// The Mac hiding a remote host's review (#323): its row leaves this Mac's sidebar once the
    /// host's guide comes back hidden. A host from before it has Hide off, with the reason, and
    /// nothing is sent; its reviews still list, and done still works there.
    func testARemoteHostHidesAReviewAndAnOlderHostSaysToUpdate() async throws {
        let s = try await fixture()
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "review-hide", name: "Coder", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: link.connector(s.service))
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.view.reviewGuide(s.guide.id) != nil }
        XCTAssertNil(host.reviewHideUnavailable)
        try host.setReviewGuideHidden(s.guide.id, true)
        await eventually("hidden on the host and here") { s.guide.hiddenAt != nil && host.view.reviewGuide(s.guide.id)?.hiddenAt != nil }
        host.projection.applyIfStale()
        XCTAssertNil(host.projection.reviews[s.goal.id], "no row in the sidebar")
        XCTAssertEqual(host.view.state.goals?.first { $0.id == s.goal.id }?.reviewGuides?.count, 1, "the goal still has it, for the Reviews tab")
        try host.setReviewGuideHidden(s.guide.id, false)
        await eventually("shown on the host and here") { s.guide.hiddenAt == nil && host.view.reviewGuide(s.guide.id)?.hiddenAt == nil }
        host.projection.applyIfStale()
        XCTAssertEqual(host.projection.reviews[s.goal.id]?.map(\.id), [s.guide.id])

        let oldService = HostService(model: s.c, hostName: "old", ymuxVersion: "0.209.0")
        oldService.withheldFeatures = [HostAPI.Feature.reviewHide.rawValue]
        let oldLink = Link()
        let old = RemoteHost(config: RemoteHostConfig(id: "review-hide-old", name: "Old", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: oldLink.connector(oldService))
        old.start(); defer { old.stop() }
        await eventually("connected to the old host") { old.link == .connected && old.view.reviewGuide(s.guide.id) != nil }
        XCTAssertEqual(old.reviewHideUnavailable, "Update ymux on Old to hide its reviews (Settings → Remote hosts).")
        do { try old.setReviewGuideHidden(s.guide.id, true); XCTFail("hidden through an old host") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Nothing was changed"), error.localizedDescription) }
        XCTAssertTrue(old.queue.isEmpty, "nothing was sent")
        XCTAssertNil(s.guide.hiddenAt)
        old.projection.applyIfStale()
        XCTAssertEqual(old.projection.reviews[s.goal.id]?.map(\.id), [s.guide.id], "its reviews still list")
    }

    func testReviewNeedsProtocolTwo() async throws {
        let s = try await fixture()
        let pipe = MemoryPipe(); pipes.append(pipe)
        s.service.serve(pipe.host, caller: .human(via: "test"))
        let phone = HostClient(timeout: 5)
        try await phone.connect(pipe.client)
        do { _ = try await phone.reviewSource(HostAPI.ReviewSourceQuery(goalID: s.goal.id, guideID: s.guide.id)); XCTFail("v1 read review") }
        catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "unknown_method") }
    }

    // MARK: RemoteHost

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

    /// The e2e path: the Mac opens a remote checkout's guided review and comments on it.
    func testARemoteHostShowsAGuideAndCommentsOnIt() async throws {
        let s = try await fixture()
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "review-host", name: "Coder", command: "coder ssh ws -- ymuxd connect"), cacheDirectory: nil,
                              baseSettings: { Settings() }, connector: link.connector(s.service))
        host.start(); defer { host.stop() }
        await eventually("connected") { host.link == .connected && host.canReadReviewSource }
        await eventually("the guide shows") { host.view.state.goals?.first { $0.id == s.goal.id }?.shownReviewGuide?.id == s.guide.id }
        let guide = try XCTUnwrap(host.view.reviewGuide(s.guide.id))
        XCTAssertNil(host.reviewUnavailableNote, "this host has review")
        // The review is a sidebar item under the remote goal (#309), from that host's projection.
        host.projection.applyIfStale()
        XCTAssertEqual(host.projection.reviews[s.goal.id]?.map(\.id), [s.guide.id])

        // The page's load, through the host.
        let source = await host.loadReviewSource(guide, version: nil, load: [], expanded: [], commits: [])
        XCTAssertNil(source.error)
        XCTAssertEqual(source.diff, ReviewSource.load(s.guide, version: nil).diff)
        let page = ReviewPresentation(guide: guide, source: source)
        XCTAssertEqual(page.steps.count, 2)

        // Its picture, fetched into this Mac's folder for the page.
        let picture = await host.reviewMediaFile(goalID: s.goal.id, name: s.picture)
        let file = try XCTUnwrap(picture)
        XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: s.c.reviewMediaFolder(s.goal.id)!.appendingPathComponent(s.picture)))
        XCTAssertEqual(file.deletingLastPathComponent().path, host.reviewMediaFolder(s.goal.id)?.path)
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        let missing = await host.reviewMediaFile(goalID: s.goal.id, name: String(repeating: "c", count: 64) + ".png")
        XCTAssertNil(missing)

        // A line comment: on the host, sent to its lead, and shown here when the call returns.
        let anchor = ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 5, end: 6, head: s.head, lines: ["store 5 changed", "store inserted"])
        let comment = try await host.postReviewComment(guideID: guide.id, version: 1, stepID: guide.latest!.steps[0].id, anchor: anchor, text: "Why two lines?")
        XCTAssertEqual(s.guide.comment(comment.id)?.body, "Why two lines?")
        XCTAssertEqual(host.view.reviewGuide(guide.id)?.comment(comment.id)?.body, "Why two lines?")
        XCTAssertEqual(s.c.state.supervisorUpdates?.last { $0.kind == "Review comment" }?.managerID, s.lead.id)
        await eventually("nothing waits") { host.queue.isEmpty }

        // A reply, a resolution and a viewed mark.
        try await host.replyToReviewComment(guideID: guide.id, commentID: comment.id, text: "Answer here")
        XCTAssertEqual(host.view.reviewGuide(guide.id)?.comment(comment.id)?.replies.last?.body, "Answer here")
        try host.setReviewCommentResolved(guideID: guide.id, commentID: comment.id, resolved: true)
        try host.setReviewStepViewed(guideID: guide.id, stepID: "summary", fingerprint: page.summaryFingerprint)
        await eventually("resolved and viewed on the host and here") {
            s.guide.comment(comment.id)?.resolvedAt != nil && host.view.reviewGuide(guide.id)?.viewed["summary"] == page.summaryFingerprint
        }

        // A refusal comes back to the caller, not as the host's error too.
        var told: [String] = []
        host.onCommandFailed = { told.append($0) }
        do { _ = try await host.postReviewComment(guideID: guide.id, version: 7, stepID: nil, anchor: nil, text: "x"); XCTFail("posted on a missing version") }
        catch { XCTAssertEqual(error.localizedDescription, "This guide has no version 7") }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(told, [])

        // The review on screen marks the agent's replies seen (#309: by its guide).
        let marked = Date()
        s.c.state.goals?[0].reviewGuides?[0].unseenAt = marked; s.c.state.goals?[0].unseenReplyAt = marked; s.c.objectWillChange.send()
        await eventually("the mark reached this Mac") { host.view.state.goals?.first { $0.id == s.goal.id }?.reviewGuides?.first?.unseenAt != nil }
        host.reportViewing(client: "window", goals: [], reviews: [s.guide.id])
        await eventually("the reply was marked seen on the host") { s.c.state.goals?[0].unseenReplyAt == nil && s.guide.unseenAt == nil }

        // Marking it done works for the goal's last review, then it comes back.
        try host.setReviewGuideRemoved(guide.id, true)
        await eventually("done on the host and here") { s.guide.removedAt != nil && host.view.reviewGuide(guide.id)?.removedAt != nil }
        try host.setReviewGuideRemoved(guide.id, false)
        await eventually("back on the host") { s.guide.removedAt == nil }
    }

    func testDoneReviewUpdatesAndUnreadMarksAreDecidedOnTheHost() async throws {
        let s = try await fixture()
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "review-done", name: "Coder", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: link.connector(s.service))
        host.start()
        defer { host.stop() }
        let id = s.guide.id
        await eventually("the host's review is listed") { host.view.reviewGuide(id)?.isListed == true }
        let comment = try await host.postReviewComment(guideID: id, version: 1, stepID: nil, anchor: nil, text: "Did this pass?")
        try host.setReviewGuideRemoved(id, true)
        await eventually("the host marked the review done") { s.guide.removedAt != nil && host.view.reviewGuide(id)?.removedAt != nil }

        _ = try await s.c.reviewTool("ymux_reply_review_comment", manager: s.lead, args: ["comment_id": comment.id, "text": "Passed.", "asks_user": false])
        await eventually("the client receives the unread reply on the done review") {
            host.projection.applyIfStale()
            guard let goal = host.view.state.goals?.first(where: { $0.id == s.goal.id }),
                  let guide = goal.reviewGuides?.first(where: { $0.id == id }) else { return false }
            return guide.removedAt != nil && goal.reviewUnseenAt(guide) != nil && goal.unseenReplyAt == nil
                && host.projection.reviews[s.goal.id]?.contains { $0.id == id } != true
        }

        let diff = try ReviewRepository.open(s.repo.root.path).diff(base: s.base, head: s.head)
        _ = try await s.c.reviewTool("ymux_save_review_guide", manager: s.lead, args: [
            "goal_id": s.goal.id, "worktree": s.repo.root.path, "base": s.base, "head": s.head, "revises": 1,
            "summary": "Updated explanation", "steps": [["title": "Drafts", "explanation": "How drafts work", "units": diff.units.map(\.label)]],
        ])
        await eventually("the host's same-diff version keeps the review done") {
            guard let guide = host.view.reviewGuide(id) else { return false }
            return guide.latest?.number == 2 && guide.removedAt != nil
        }

        _ = try await s.c.reviewTool("ymux_reply_review_comment", manager: s.lead, args: ["comment_id": comment.id, "text": "Can you confirm?", "asks_user": true])
        await eventually("the host's question brings the review back with its unread mark") {
            host.projection.applyIfStale()
            return host.view.reviewGuide(id)?.isListed == true
                && host.projection.reviews[s.goal.id]?.first { $0.id == id }?.unseen == true
                && host.view.state.goals?.first { $0.id == s.goal.id }?.unseenReplyAt != nil
        }
    }

    func testOfflineTheLastSourceShowsWithANoteAndACommentWaits() async throws {
        let s = try await fixture()
        let link = Link()
        let host = RemoteHost(config: RemoteHostConfig(id: "review-offline", name: "Coder", command: "x"), cacheDirectory: nil, baseSettings: { Settings() }, connector: link.connector(s.service))
        host.start()
        await eventually("connected") { host.canReadReviewSource }
        await eventually("the guide shows") { host.view.reviewGuide(s.guide.id) != nil }
        let guide = try XCTUnwrap(host.view.reviewGuide(s.guide.id))
        let first = await host.loadReviewSource(guide, version: nil, load: [], expanded: [], commits: [])
        XCTAssertNil(first.error)
        host.stop()
        await eventually("offline") { await !host.client.connected && !host.canReadReviewSource }
        let offline = await host.loadReviewSource(guide, version: nil, load: [], expanded: [], commits: [])
        XCTAssertEqual(offline.diff, first.diff, "what was read last")
        XCTAssertTrue(offline.notes.first?.contains("Coder is offline") == true, offline.notes.description)

        // A comment waits for the host, and gives up when taken off the waiting list.
        let posting = Task { try await host.postReviewComment(guideID: guide.id, version: 1, stepID: nil, anchor: nil, text: "Offline thought") }
        await eventually("it waits to be sent") { host.queue.contains { if case .review = $0 { return true }; return false } }
        XCTAssertEqual(RemoteHost.describe(host.queue.last!).title, "Review comment")
        host.removeQueued(host.queue.last!.requestID)
        do { _ = try await posting.value; XCTFail("posted though removed") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Not sent")) }
        XCTAssertNil(s.guide.comments.first { $0.body == "Offline thought" })
    }
}
