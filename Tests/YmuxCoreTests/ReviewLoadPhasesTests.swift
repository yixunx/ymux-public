import XCTest
@testable import YmuxCore
import YmuxProtocol

/// #291: in a large checkout the scan for uncommitted changes takes seconds, so the Review
/// tab reads the commit side first and shows it, then the scan finishes the source; the
/// last read of each guide version is kept to show at once when the tab opens again.
@MainActor final class ReviewLoadPhasesTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    private struct Setup { let c: Coordinator; let repo: ReviewFixture; let head: String; let guideID: String
        @MainActor var guide: ReviewGuide { c.reviewGuide(guideID)! }
    }
    /// A guide of two steps saved through the lead's tools over the fixture's feature branch.
    private func fixture() async throws -> Setup {
        let (repo, review, base, head) = try ReviewFixture.feature()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-phases-" + UUID().uuidString)
        roots += [repo.root, dir]
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Review it"])
        let diff = try review.diff(base: base, head: head)
        let store = Set(diff.files.filter { $0.path == "Sources/Store.swift" }.flatMap(\.units))
        _ = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"])
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: [
            "goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "Drafts",
            "steps": [["title": "Store", "explanation": "The store.", "units": diff.units.filter { store.contains($0.number) }.map(\.label)],
                      ["title": "Others", "explanation": "The rest", "units": diff.units.filter { !store.contains($0.number) }.map(\.label)]],
        ]) as! Object
        return Setup(c: c, repo: repo, head: head, guideID: saved["guide_id"] as! String)
    }

    func testSavedGuideRendersBeforeTheCheckoutAndSurvivesItsDisappearance() async throws {
        let s = try await fixture()
        var guide = s.guide
        var pr = ReviewStep(title: "PR description", explanation: "Saved PR text.", refs: [])
        pr.isPullRequestDescription = true
        guide.versions[0].steps.insert(pr, at: 0)
        guide.versions[0].diagram = ReviewDiagram(nodes: [.init(id: "store", label: "Draft store", kind: "changed")])
        let step = guide.versions[0].steps[1]
        guide.versions[0].steps[1].context = [.init(file: "Sources/Store.swift", start: 1, end: 1, lines: ["store 1"])]
        guide.viewed[step.id] = "a saved mark"
        let anchor = ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 1, end: 1, head: s.head, lines: ["store 1"])
        let codeThread = ReviewComment(version: 1, stepID: step.id, anchor: anchor, authorID: "human", body: "A saved code thread")
        let stepThread = ReviewComment(version: 1, stepID: step.id, anchor: nil, authorID: "human", body: "A whole step thread")
        guide.comments = [codeThread, stepThread]
        func html(_ page: ReviewPresentation, _ view: ReviewView) -> String { ReviewPage.html(page, view: view, expansion: ReviewExpansion()) }

        let pending = try XCTUnwrap(ReviewPresentation(guide: guide, version: 1))
        XCTAssertTrue(pending.readingCheckout)
        XCTAssertFalse(pending.hasDiff)
        XCTAssertNil(ReviewPage.codeTarget("Sources/Store.swift:1", pending, needsLine: true), "a path on disk doesn't get checked yet")
        let summary = html(pending, .summary)
        for text in ["Drafts", "Draft store", "Reading diff…", "PR description", "Mark viewed"] {
            XCTAssertTrue(summary.contains(text), text)
        }
        XCTAssertFalse(summary.contains("0 files"))
        XCTAssertFalse(summary.contains("0 lines"))
        let savedStep = html(pending, .step(step.id))
        for text in ["The store.", "A whole step thread", "Reading diff…", "As quoted in the guide.", "store 1"] {
            XCTAssertTrue(savedStep.contains(text), text)
        }
        XCTAssertFalse(savedStep.contains("changed since you viewed it"))
        XCTAssertFalse(savedStep.contains("Mark viewed"))
        XCTAssertFalse(savedStep.contains("Comment on this line"))
        let savedPR = html(pending, .step(pr.id))
        XCTAssertTrue(savedPR.contains("Saved PR text.") && savedPR.contains("Mark viewed"))
        XCTAssertFalse(savedPR.contains("Reading diff…"))
        let comments = html(pending, .comments)
        XCTAssertTrue(comments.contains("A saved code thread"))
        XCTAssertFalse(comments.contains("line 1 (outdated)"))
        XCTAssertNil(pending.comments.first?.range)
        for view in [ReviewView.all, .unassigned] {
            let diff = html(pending, view)
            XCTAssertTrue(diff.contains("Reading diff…"))
            XCTAssertFalse(diff.contains("No committed changes") || diff.contains("Nothing is unassigned"))
        }

        let loaded = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: 1))
        XCTAssertEqual(loaded.version.number, pending.version.number)
        XCTAssertTrue(loaded.hasDiff)
        XCTAssertEqual(loaded.comments.first?.range, 1...1)
        let renderedStep = html(loaded, .step(step.id))
        XCTAssertTrue(renderedStep.contains("Comment on this line") && renderedStep.contains("Mark viewed"))
        XCTAssertFalse(renderedStep.contains("Reading diff…"))
        XCTAssertTrue(html(loaded, .all).contains("Sources/Store.swift"))

        let moved = s.repo.root.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: s.repo.root, to: moved); roots.append(moved)
        let failed = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: 1))
        XCTAssertFalse(failed.readingCheckout)
        XCTAssertFalse(failed.hasDiff)
        let failedStep = html(failed, .step(step.id))
        XCTAssertTrue(failedStep.contains("does not exist") && failedStep.contains("The store.") && failedStep.contains("A whole step thread"))
        XCTAssertFalse(failedStep.contains("Reading diff…"))
        XCTAssertTrue(html(failed, .step(pr.id)).contains("Saved PR text."))
        XCTAssertTrue(html(failed, .comments).contains("A saved code thread"))
    }

    // MARK: Two phases

    func testTheCommitSideComesFirstAndTheScanFinishesIt() async throws {
        let s = try await fixture()
        try s.repo.write("Sources/Store.swift", ReviewFixture.lines("edited", 3))
        try s.repo.write("Notes.txt", "untracked\n")
        let whole = ReviewSource.load(s.guide, version: nil)
        XCTAssertFalse(whole.workingTreePending)
        XCTAssertEqual(whole.uncommitted?.files.map(\.path).sorted(), ["Notes.txt", "Sources/Store.swift"])

        // Phase A: steps and diff, no scan yet. The page says it's checking where the changes go.
        var source = ReviewSource.read(s.guide, version: nil, workingTree: false)
        source.highlight(s.guide, expanded: [])
        XCTAssertTrue(source.workingTreePending)
        XCTAssertNil(source.uncommitted)
        XCTAssertEqual(source.diff, whole.diff); XCTAssertEqual(source.contents, whole.contents)
        var page = ReviewPresentation(guide: s.guide, source: source)
        XCTAssertEqual(page.steps.count, 2)
        XCTAssertTrue(page.checkingWorkingTree)
        let checking = ReviewPage.html(page, view: .unassigned, expansion: ReviewExpansion())
        XCTAssertTrue(checking.contains("Checking for uncommitted changes…"))
        XCTAssertFalse(checking.contains("Nothing is unassigned"), "it doesn't claim there's nothing before the scan")

        // Phase B: the same uncommitted changes as one whole read, and the page lists them.
        source.readWorkingTree()
        source.highlightUncommitted(expanded: [])
        XCTAssertFalse(source.workingTreePending)
        XCTAssertEqual(source.uncommitted, whole.uncommitted)
        XCTAssertEqual(source.uncommittedContents, whole.uncommittedContents)
        XCTAssertGreaterThanOrEqual(source.loadedAt, whole.loadedAt)
        page = ReviewPresentation(guide: s.guide, source: source)
        XCTAssertFalse(page.checkingWorkingTree)
        XCTAssertEqual(page.uncommittedFileCount, 2)
        let listed = ReviewPage.html(page, view: .unassigned, expansion: ReviewExpansion())
        XCTAssertTrue(listed.contains("Uncommitted changes")); XCTAssertFalse(listed.contains("Checking for uncommitted changes…"))
    }

    func testAFailedScanStillShowsTheCommitSideWithTheNote() async throws {
        let s = try await fixture()
        var source = ReviewSource.read(s.guide, version: nil, workingTree: false)
        // The checkout disappears between the two phases.
        let moved = s.repo.root.deletingLastPathComponent().appendingPathComponent(s.repo.root.lastPathComponent + "-moved")
        try FileManager.default.moveItem(at: s.repo.root, to: moved); roots.append(moved)
        source.readWorkingTree()
        XCTAssertFalse(source.workingTreePending)
        XCTAssertNil(source.uncommitted)
        XCTAssertTrue(source.notes.contains { $0.hasPrefix("Uncommitted changes couldn't be read (") && $0.hasSuffix("refresh to try again.") }, source.notes.description)
        XCTAssertFalse(source.diff.files.isEmpty, "the diff is still shown")
        XCTAssertFalse(ReviewPresentation(guide: s.guide, source: source).checkingWorkingTree)
    }

    func testAfterHeadMovedTheScanOnlyCountsForTheBanner() async throws {
        let s = try await fixture()
        try s.repo.write("Sources/Store.swift", ReviewFixture.lines("fixed", 4))
        _ = try s.repo.commit("A fix")
        try s.repo.write("README.md", "# Edited\n")                                // modified
        try s.repo.git(["mv", "Sources/Draft.swift", "Sources/Drafts.swift"])    // staged rename
        try FileManager.default.removeItem(at: s.repo.path("Tests/DraftTests.swift"))  // deleted
        try s.repo.write("Small.txt", "untracked\n")                               // untracked
        try s.repo.write("Scratch/new.txt", ReviewFixture.lines("new", 50_000))    // untracked, large
        let repo = try ReviewRepository.open(s.repo.root.path)
        XCTAssertEqual(try repo.uncommittedCount(), try repo.uncommitted(budget: 0).files.count, "the count is the number of files the full scan lists")

        var source = ReviewSource.read(s.guide, version: nil, workingTree: false)
        XCTAssertTrue(source.workingTreePending)
        XCTAssertEqual(source.commitsSince, 1)
        let before = ReviewPresentation(guide: s.guide, source: source)
        XCTAssertTrue(before.behind); XCTAssertTrue(before.checkingWorkingTree); XCTAssertFalse(before.listsUncommitted)
        XCTAssertFalse(before.behindText!.contains("uncommitted"))
        XCTAssertFalse(ReviewPage.html(before, view: .unassigned, expansion: ReviewExpansion()).contains("Checking"), "these changes go to the banner, not Unassigned")
        source.readWorkingTree()
        XCTAssertEqual(source.uncommittedSince, try repo.uncommitted(budget: 0).files.count)
        XCTAssertNil(source.uncommitted, "counted, not listed")
        XCTAssertTrue(ReviewPresentation(guide: s.guide, source: source).behindText!.contains("\(source.uncommittedSince) files have uncommitted changes"))
    }

    // MARK: Waiting for the scan

    private actor Shown { var sources: [ReviewSource] = []; func add(_ s: ReviewSource) { sources.append(s) } }
    nonisolated private static func source(_ pending: Bool, note: String = "") -> ReviewSource {
        var source = ReviewSource(guideID: "g", version: 1, isLatest: true, worktree: "/w", head: "h")
        source.workingTreePending = pending; source.notes = note.isEmpty ? [] : [note]
        return source
    }

    func testTheCommitSideShowsOnlyWhenTheScanTakesAWhile() async {
        let slow = Shown()
        let finished = await ReviewSource.phased(patience: 50_000_000, first: { Self.source(true) }, second: { _ in
            try? await Task.sleep(nanoseconds: 400_000_000); return Self.source(false, note: "scanned")
        }, partial: { await slow.add($0) })
        let slowShown = await slow.sources
        XCTAssertEqual(slowShown.map(\.workingTreePending), [true], "the commit side once, while the scan runs")
        XCTAssertEqual(finished.notes, ["scanned"])

        let fast = Shown()
        let quick = await ReviewSource.phased(patience: 300_000_000, first: { Self.source(true) }, second: { _ in Self.source(false, note: "scanned") }, partial: { await fast.add($0) })
        let fastShown = await fast.sources
        XCTAssertTrue(fastShown.isEmpty, "a quick scan doesn't flash the commit side first")
        XCTAssertEqual(quick.notes, ["scanned"])

        // Nothing to scan (an older version, or the diff couldn't be read): no second phase.
        let none = Shown()
        let older = await ReviewSource.phased(first: { Self.source(false, note: "older") }, second: { _ in XCTFail("scanned"); return Self.source(false) }, partial: { await none.add($0) })
        let noneShown = await none.sources
        XCTAssertEqual(older.notes, ["older"]); XCTAssertTrue(noneShown.isEmpty)
    }

    func testTheScanFinishesWhenTheTabIsLeft() async {
        // The page's task is cancelled when the reviewer switches away; the scan still ends, so its read is kept.
        let task = Task {
            await ReviewSource.phased(patience: 20_000_000, first: { Self.source(true) }, second: { _ in
                try? await Task.sleep(nanoseconds: 200_000_000); return Self.source(false, note: "scanned")
            }, partial: { _ in })
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let finished = await task.value
        XCTAssertFalse(finished.workingTreePending); XCTAssertEqual(finished.notes, ["scanned"])
    }

    // MARK: What the page shows meanwhile

    func testANewCommitSideKeepsTheShownUncommittedChangesOnlyAtTheSameHeads() {
        var shown = ReviewSource(guideID: "g", version: 2, isLatest: true, worktree: "/w", head: "h1")
        shown.checkoutHead = "h1"
        shown.uncommitted = ReviewDiff(files: [ReviewDiffFile(path: "a.txt")]); shown.uncommittedContents = ["a.txt": ["x"]]
        shown.notes = ["Unchanged lines around the changes couldn't be read (x); the changed lines are shown without them."]
        var partial = ReviewSource(guideID: "g", version: 2, isLatest: true, worktree: "/w", head: "h1")
        partial.checkoutHead = "h1"; partial.workingTreePending = true

        // The same commit side as shown: the page keeps what it shows, read time and all, until the scan ends.
        var same = shown; same.uncommitted = nil; same.uncommittedContents = [:]; same.workingTreePending = true; same.loadedAt = Date().addingTimeInterval(5)
        XCTAssertEqual(ReviewSource.showing(same, over: shown).loadedAt, shown.loadedAt)
        XCTAssertEqual(ReviewSource.showing(same, over: shown).uncommitted?.files.map(\.path), ["a.txt"])

        // A changed commit side (here, a reply commit the reviewer opened) with the shown uncommitted changes.
        partial.commits["c0ffee"] = .success(ReviewDiff())
        let merged = ReviewSource.showing(partial, over: shown)
        XCTAssertEqual(merged.loadedAt, partial.loadedAt)
        XCTAssertFalse(merged.workingTreePending, "a refresh doesn't blank what the page listed")
        XCTAssertEqual(merged.uncommitted?.files.map(\.path), ["a.txt"]); XCTAssertEqual(merged.uncommittedContents, ["a.txt": ["x"]])
        XCTAssertTrue(merged.notes.isEmpty, "only the scan's own note carries over")

        var failed = shown; failed.uncommitted = nil; failed.workingTreeFailed("git crashed")
        XCTAssertEqual(ReviewSource.showing(partial, over: failed).notes, [ReviewSource.workingTreeNote("git crashed")])

        // HEAD moved since the shown read: its uncommitted changes were against another head.
        var moved = partial; moved.checkoutHead = "h2"
        XCTAssertTrue(ReviewSource.showing(moved, over: shown).workingTreePending)
        XCTAssertNil(ReviewSource.showing(moved, over: shown).uncommitted)
        // Another version or guide, nothing shown yet, or a shown read still scanning.
        var other = partial; other.version = 1
        XCTAssertTrue(ReviewSource.showing(other, over: shown).workingTreePending)
        XCTAssertTrue(ReviewSource.showing(partial, over: nil).workingTreePending)
        var scanning = shown; scanning.workingTreePending = true
        XCTAssertTrue(ReviewSource.showing(partial, over: scanning).workingTreePending)
        // A finished read replaces the shown one whole.
        var finished = partial; finished.workingTreePending = false
        XCTAssertNil(ReviewSource.showing(finished, over: shown).uncommitted)
    }

    // MARK: The last read, kept

    func testTheCacheKeepsTheNewestFinishedReadPerVersionWithinBounds() {
        func read(_ guide: String, _ version: Int, _ note: String, lines: Int = 0) -> ReviewSource {
            var source = ReviewSource(guideID: guide, version: version, isLatest: true, worktree: "/w", head: "h")
            source.notes = [note]
            if lines > 0 { source.contents = ["big.txt": Array(repeating: String(repeating: "x", count: 1000), count: lines)] }
            return source
        }
        var cache = ReviewSourceCache(count: 3, bytes: 10 * 1024 * 1024)
        // A newer refresh superseding an older one: the older finishing last doesn't overwrite it.
        let older = cache.begin(), newer = cache.begin()
        XCTAssertTrue(cache.store(read("g", 1, "newer"), ticket: newer))
        XCTAssertFalse(cache.store(read("g", 1, "older"), ticket: older))
        XCTAssertEqual(cache.source(guideID: "g", version: 1)?.notes, ["newer"])
        XCTAssertNil(cache.source(guideID: "g", version: 2), "per version")

        // Unfinished or failed reads aren't kept.
        var pending = read("g", 1, "pending"); pending.workingTreePending = true
        XCTAssertFalse(cache.store(pending, ticket: cache.begin()))
        var failed = read("g", 1, "failed"); failed.error = "no such commit"
        XCTAssertFalse(cache.store(failed, ticket: cache.begin()))
        XCTAssertEqual(cache.source(guideID: "g", version: 1)?.notes, ["newer"])

        // At most three versions: the oldest kept goes first.
        for guide in ["a", "b", "c"] { cache.store(read(guide, 1, guide), ticket: cache.begin()) }
        XCTAssertEqual(cache.storedCount, 3)
        XCTAssertNil(cache.source(guideID: "g", version: 1))
        XCTAssertNotNil(cache.source(guideID: "c", version: 1))

        // And within the size bound (about 6 MB here, then 12 MB), keeping the newest even when it alone is larger.
        cache.store(read("big", 1, "big", lines: 6000), ticket: cache.begin())
        XCTAssertLessThanOrEqual(cache.totalBytes, 10 * 1024 * 1024)
        XCTAssertNotNil(cache.source(guideID: "big", version: 1)); XCTAssertNil(cache.source(guideID: "a", version: 1))
        XCTAssertEqual(cache.storedCount, 3)
        cache.store(read("huge", 1, "huge", lines: 12000), ticket: cache.begin())
        XCTAssertEqual(cache.storedCount, 1); XCTAssertNotNil(cache.source(guideID: "huge", version: 1))
    }

    func testTheCoordinatorKeepsTheLastReadAndARefreshCorrectsIt() async throws {
        let s = try await fixture()
        XCTAssertNil(s.c.cachedReviewSource(s.guide, version: nil), "nothing read yet")
        let first = await s.c.loadReviewSource(s.guide, version: nil, load: [], expanded: [], commits: [])
        XCTAssertFalse(first.workingTreePending)
        let kept = try XCTUnwrap(s.c.cachedReviewSource(s.guide, version: nil))
        XCTAssertEqual(kept.loadedAt, first.loadedAt); XCTAssertEqual(kept.diff, first.diff)
        XCTAssertEqual(s.c.cachedReviewSource(s.guide, version: 1)?.loadedAt, first.loadedAt, "the latest is version 1")

        // HEAD moves while the tab is away: the kept read still says the old HEAD until the refresh replaces it.
        try s.repo.write("Sources/Store.swift", ReviewFixture.lines("fixed", 4))
        let fix = try s.repo.commit("A fix")
        XCTAssertEqual(s.c.cachedReviewSource(s.guide, version: nil)?.checkoutHead, s.head)
        let refreshed = await s.c.loadReviewSource(s.guide, version: nil, load: [], expanded: [], commits: [])
        XCTAssertEqual(refreshed.checkoutHead, fix); XCTAssertEqual(refreshed.commitsSince, 1)
        XCTAssertEqual(s.c.cachedReviewSource(s.guide, version: nil)?.checkoutHead, fix)
    }

    // MARK: A remote host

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

    func testARemoteHostSendsTheCommitSideFirstAndKeepsTheLastRead() async throws {
        let s = try await fixture()
        try s.repo.write("Sources/Store.swift", ReviewFixture.lines("edited", 3))
        let service = HostService(model: s.c, hostName: "coder-ws", ymuxVersion: "9.9.9")
        let goalID = s.guide.goalID
        let pipe = MemoryPipe(); pipes.append(pipe)
        service.serve(pipe.host, caller: .human(via: "test"))
        let client = HostClient(timeout: 10)
        try await client.connect(pipe.client, protocols: [2, 1])
        let split = await client.supports(.reviewSourceWorkingTree)
        XCTAssertTrue(split)

        let commitSide = try await client.reviewSource(HostAPI.ReviewSourceQuery(goalID: goalID, guideID: s.guideID, workingTree: false))
        XCTAssertEqual(commitSide.uncommittedPending, true); XCTAssertNil(commitSide.uncommitted)
        let mapped = HostReviewMapping.source(commitSide, guide: s.guide, expanded: [], load: [], host: "coder-ws")
        XCTAssertTrue(mapped.workingTreePending)
        XCTAssertEqual(mapped.diff, ReviewSource.load(s.guide, version: nil).diff)
        let whole = try await client.reviewSource(HostAPI.ReviewSourceQuery(goalID: goalID, guideID: s.guideID))
        XCTAssertNil(whole.uncommittedPending); XCTAssertEqual(whole.uncommitted?.map(\.path), ["Sources/Store.swift"])

        // Through RemoteHost: a finished read, kept for the next visit; also from a host without the feature.
        for withheld in [[], [HostAPI.Feature.reviewSourceWorkingTree.rawValue]] {
            let hostService = HostService(model: s.c, hostName: "coder-ws", ymuxVersion: "9.9.9")
            hostService.withheldFeatures = Set(withheld)
            let link = Link()
            let host = RemoteHost(config: RemoteHostConfig(id: "review-phases-\(withheld.count)", name: "Coder", command: "x"), cacheDirectory: nil,
                                  baseSettings: { Settings() }, connector: link.connector(hostService))
            host.start(); defer { host.stop() }
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline, !(host.canReadReviewSource && host.view.reviewGuide(s.guideID) != nil) { try await Task.sleep(nanoseconds: 20_000_000) }
            let guide = try XCTUnwrap(host.view.reviewGuide(s.guideID))
            XCTAssertNil(host.cachedReviewSource(guide, version: nil))
            let source = await host.loadReviewSource(guide, version: nil, load: [], expanded: [], commits: [])
            XCTAssertNil(source.error); XCTAssertFalse(source.workingTreePending)
            XCTAssertEqual(source.uncommitted?.files.map(\.path), ["Sources/Store.swift"])
            XCTAssertEqual(host.cachedReviewSource(guide, version: nil)?.loadedAt, source.loadedAt)
        }
    }
}
