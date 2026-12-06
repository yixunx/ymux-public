import XCTest
@testable import YmuxCore

/// What a review is called (#320): the lead's title from `ymux_save_review_guide`, kept by later
/// versions; without one, the first step's title, then the checkout and branch; and the
/// reviewer's own name, which wins until they reset it and survives a restart.
final class ReviewNamesTests: XCTestCase {
    private struct Setup {
        let lead: Session, goal: Goal, repo: ReviewFixture, dir: URL
        func cleanUp() { try? FileManager.default.removeItem(at: repo.root); try? FileManager.default.removeItem(at: dir) }
    }
    @MainActor private func setup(_ c: Coordinator, dir: URL) throws -> Setup {
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Names"])
        let (repo, _, _, _) = try ReviewFixture.feature()
        return Setup(lead: lead, goal: goal, repo: repo, dir: dir)
    }
    private func directory() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-names-" + UUID().uuidString) }

    /// `ymux_review_diff`, then a save with `extra` arguments; returns both results.
    @MainActor private func save(_ c: Coordinator, _ s: Setup, revises: Int? = nil, step: String = "Save drafts in the store", _ extra: Object = [:]) async throws -> (diff: Object, saved: Object) {
        let readResult = try await c.reviewTool("ymux_review_diff", manager: s.lead, args: ["goal_id": s.goal.id, "worktree": s.repo.root.path, "base": "main"])
        let read = try XCTUnwrap(readResult as? Object)
        let units = try ReviewRepository.open(s.repo.root.path).diff(base: string(read["base"]), head: string(read["head"])).units.map(\.label)
        var args: Object = ["goal_id": s.goal.id, "worktree": s.repo.root.path, "base": string(read["base"]), "head": string(read["head"]), "summary": "s",
                            "least_certain": "l", "not_verified": "n", "steps": [["title": step, "explanation": "x", "units": units]]]
        if let revises { args["revises"] = revises }
        for (key, value) in extra { args[key] = value }
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: s.lead, args: args)
        return (read, try XCTUnwrap(saved as? Object))
    }
    @MainActor private func guide(_ c: Coordinator) -> ReviewGuide { c.state.goals![0].reviewGuides![0] }
    @MainActor private func row(_ c: Coordinator) -> SidebarReview? { c.projection.applyIfStale(); return c.projection.reviews[c.state.goals![0].id]?.first }

    /// A conversation whose tool catalog predates `title` saves without it and gets the first
    /// step's title; a later version with a title names the review, and versions after it keep
    /// it. The lead hears whether the review has one.
    @MainActor func testTheLeadsTitleNamesTheReviewAndLaterVersionsKeepIt() async throws {
        let dir = directory(); let c = try Coordinator(directory: dir)
        let s = try setup(c, dir: dir); defer { s.cleanUp() }

        // An older catalog: exactly the arguments it had, no title.
        let first = try await save(c, s)
        let repo = s.repo.root.lastPathComponent + ": "
        XCTAssertNil(guide(c).title)
        XCTAssertEqual(guide(c).name, repo + "Save drafts in the store", "named after its first step, after the repository's name (#326)")
        XCTAssertEqual(row(c)?.title, repo + "Save drafts in the store")
        XCTAssertEqual(row(c)?.checkout, s.repo.root.lastPathComponent + " · feature", "the checkout and branch stay with the row")
        XCTAssertEqual(row(c)?.renamed, false)
        XCTAssertTrue(string(first.saved["title"]).hasPrefix("none"), "the lead hears it has no title")
        XCTAssertTrue(string(first.diff["next"]).contains("title"), "the first call asks for one")
        XCTAssertTrue(string(first.diff["writing_guide"]).contains("`title`"), "the writing guide explains it")

        // A revision with a title (whitespace and a newline become one space).
        let second = try await save(c, s, revises: 1, ["title": "  Drafts survive\n a restart "])
        XCTAssertEqual(guide(c).title, "Drafts survive a restart")
        XCTAssertEqual(row(c)?.title, repo + "Drafts survive a restart")
        XCTAssertEqual(string(second.saved["title"]), "Drafts survive a restart")
        XCTAssertEqual((second.diff["latest_guide"] as? Object)?["title"] as? NSNull, NSNull(), "the diff before it said there was none")
        XCTAssertNotNil((second.diff["latest_guide"] as? Object)?["title_note"])

        // Without one, a later version keeps it, even when its first step is new.
        let third = try await save(c, s, revises: 2, step: "Rename the store")
        XCTAssertEqual(guide(c).name, repo + "Drafts survive a restart")
        XCTAssertEqual(string(third.saved["title"]), "Drafts survive a restart (kept from an earlier version)")
        XCTAssertEqual(string((third.diff["latest_guide"] as? Object)?["title"]), "Drafts survive a restart", "ymux_review_diff shows the lead its title")
        XCTAssertNil((third.diff["latest_guide"] as? Object)?["title_note"])
        XCTAssertFalse(string(third.diff["next"]).contains("title"), "nothing to ask for")

        // A new one replaces it; a long one is kept with a warning, a very long one cut.
        _ = try await save(c, s, revises: 3, ["title": "Drafts in one store"])
        XCTAssertEqual(guide(c).name, repo + "Drafts in one store")
        let long = String(repeating: "word ", count: 40)
        let fourth = try await save(c, s, revises: 4, ["title": long])
        XCTAssertEqual(guide(c).title?.count, ReviewGuide.nameLimit)
        XCTAssertTrue(guide(c).title!.hasSuffix("…"))
        XCTAssertTrue((fourth.saved["warnings"] as? [String] ?? []).contains { $0.hasPrefix("title has") }, "\(fourth.saved["warnings"] ?? "")")
        do { _ = try await save(c, s, revises: 5, ["title": 7]); XCTFail("saved a number as the title") }
        catch { XCTAssertTrue(error.localizedDescription.contains("title must be"), error.localizedDescription) }
        // An empty title sends none: the review keeps its name.
        _ = try await save(c, s, revises: 5, ["title": "  "])
        XCTAssertEqual(guide(c).title?.count, ReviewGuide.nameLimit)
    }

    /// The name without a title: the first step's title, else the checkout's folder and branch,
    /// else the folder.
    func testTheAutomaticNameFallsBackToTheCheckout() {
        var g = ReviewGuide(goalID: "g", worktree: "/src/ymux_review-names-320")
        XCTAssertEqual(g.name, "ymux_review-names-320", "no version yet")
        let step = ReviewStep(title: "Name reviews\nafter what they change", explanation: "x", refs: [])
        g.versions = [ReviewGuideVersion(number: 1, base: "b", head: "h", branch: "issue/review-names-320", summary: "s", leastCertain: "", notVerified: "", steps: [], authorID: "m")]
        XCTAssertEqual(g.name, "ymux_review-names-320 · issue/review-names-320")
        XCTAssertEqual(g.checkout, "ymux_review-names-320 · issue/review-names-320")
        g.versions[0].steps = [step]
        XCTAssertEqual(g.name, "Name reviews after what they change", "the first step's title, on one line")
        g.title = "Readable review names"
        XCTAssertEqual(g.name, "Readable review names")
        XCTAssertEqual(g.automaticName, "Readable review names")
        g.userTitle = "Mine"
        XCTAssertEqual(g.name, "Mine")
        XCTAssertEqual(g.automaticName, "Readable review names")
        XCTAssertEqual(g.checkout, "ymux_review-names-320 · issue/review-names-320", "the checkout doesn't change with the name")
    }

    /// The reviewer's name wins over the lead's title, including one the lead sends later, until
    /// they reset it (an empty name, or the automatic name itself, resets too). It's their view:
    /// the goal's revision stays, and it survives a restart.
    @MainActor func testTheReviewersNameWinsUntilResetAndSurvivesARestart() async throws {
        let dir = directory()
        var c: Coordinator? = try Coordinator(directory: dir)
        let s = try setup(c!, dir: dir); defer { s.cleanUp() }
        _ = try await save(c!, s, ["title": "Drafts survive a restart"])
        let id = guide(c!).id, revision = c!.state.goals![0].revision

        try c!.renameReviewGuide(id, to: "  My  review ")
        XCTAssertEqual(guide(c!).userTitle, "My review")
        XCTAssertEqual(row(c!)?.title, "My review"); XCTAssertEqual(row(c!)?.renamed, true)
        XCTAssertEqual(c!.state.goals![0].revision, revision, "the reviewer's view isn't news to agents")

        // The lead's next title doesn't replace it.
        _ = try await save(c!, s, revises: 1, ["title": "Drafts in one store"])
        XCTAssertEqual(guide(c!).name, "My review")
        XCTAssertEqual(guide(c!).title, "Drafts in one store")
        let repo = s.repo.root.lastPathComponent + ": "

        // Across a restart.
        c!.flushSaves(); c = nil
        c = try Coordinator(directory: dir)
        XCTAssertEqual(guide(c!).userTitle, "My review"); XCTAssertEqual(guide(c!).title, "Drafts in one store")
        XCTAssertEqual(row(c!)?.title, "My review")

        // Reset: back to the lead's title.
        try c!.renameReviewGuide(id, to: nil)
        XCTAssertNil(guide(c!).userTitle)
        XCTAssertEqual(row(c!)?.title, repo + "Drafts in one store"); XCTAssertEqual(row(c!)?.renamed, false)
        // Naming it what it's already called, or nothing, keeps following the lead.
        try c!.renameReviewGuide(id, to: repo + "Drafts in one store")
        XCTAssertNil(guide(c!).userTitle)
        try c!.renameReviewGuide(id, to: "Other"); try c!.renameReviewGuide(id, to: "   ")
        XCTAssertNil(guide(c!).userTitle)
        XCTAssertThrowsError(try c!.renameReviewGuide("missing", to: "x"))
    }

    /// The tool a new conversation gets describes `title`; nothing requires it.
    @MainActor func testTheCatalogOffersTitleWithoutRequiringIt() throws {
        let tool = try XCTUnwrap(Coordinator.tools.first { string($0["name"]) == "ymux_save_review_guide" })
        let schema = try XCTUnwrap(tool["inputSchema"] as? Object)
        XCTAssertNotNil((schema["properties"] as? Object)?["title"])
        XCTAssertFalse((schema["required"] as? [String] ?? []).contains("title"))
        XCTAssertTrue(string(tool["description"]).contains("title:"))
    }

    // MARK: The repository's name (#326)

    /// The automatic name is `<repository>: <description>`, whatever the description falls back
    /// to; a title that already starts with the prefix doesn't get it twice; without a known
    /// repository it's the description alone. The reviewer's name is shown as typed.
    func testTheAutomaticNameStartsWithTheRepositorysName() {
        var g = ReviewGuide(goalID: "g", worktree: "/src/_Projects_/48_ymux/ymux_attachments-325")
        g.repository = "ymux"
        XCTAssertEqual(g.name, "ymux: ymux_attachments-325", "no version yet: the checkout")
        g.versions = [ReviewGuideVersion(number: 1, base: "b", head: "h", branch: "issue/attachments-325", summary: "s", leastCertain: "", notVerified: "", steps: [], authorID: "m")]
        XCTAssertEqual(g.name, "ymux: ymux_attachments-325 · issue/attachments-325")
        XCTAssertEqual(g.checkout, "ymux_attachments-325 · issue/attachments-325", "the checkout line has no prefix")
        g.versions[0].steps = [ReviewStep(title: "Attach files\nto messages", explanation: "x", refs: [])]
        XCTAssertEqual(g.name, "ymux: Attach files to messages", "the first step's title")
        g.title = "Attachments in the manager chat"
        XCTAssertEqual(g.name, "ymux: Attachments in the manager chat", "the lead's title")
        XCTAssertEqual(g.automaticName, g.name)

        // A lead that wrote the prefix itself, in any case, doesn't get it twice.
        g.title = "ymux: Attachments in the manager chat"
        XCTAssertEqual(g.name, "ymux: Attachments in the manager chat")
        g.title = "YMUX: Attachments"
        XCTAssertEqual(g.name, "YMUX: Attachments")
        // Only the whole prefix counts: a title that merely starts with the word gets it.
        g.title = "ymux-probe fixtures"
        XCTAssertEqual(g.name, "ymux: ymux-probe fixtures")

        // Unknown repository: the name as before #326.
        g.title = "Attachments in the manager chat"
        g.repository = nil
        XCTAssertEqual(g.name, "Attachments in the manager chat")
        g.repository = "  "
        XCTAssertEqual(g.name, "Attachments in the manager chat", "a blank name is none")

        // The reviewer's name is theirs: no prefix, even without one typed.
        g.repository = "ymux"
        XCTAssertEqual(g.userTitle(for: "Attachments"), "Attachments")
        g.userTitle = "Attachments"
        XCTAssertEqual(g.name, "Attachments")
        XCTAssertEqual(g.automaticName, "ymux: Attachments in the manager chat")
        // Accepting the prefilled automatic name, or resetting, follows the lead again.
        XCTAssertNil(g.userTitle(for: "ymux: Attachments in the manager chat"))
        XCTAssertNil(g.userTitle(for: nil))
        // The bare title is a different name from the automatic one, so it's kept as typed.
        XCTAssertEqual(g.userTitle(for: "Attachments in the manager chat"), "Attachments in the manager chat")
    }

    /// The name from git's common directory: a repository's main folder for it and every
    /// linked worktree, a bare repository without `.git`, a submodule's own name.
    func testTheRepositorysNameComesFromGitsCommonDirectory() {
        XCTAssertEqual(ReviewGuide.repositoryName(commonDirectory: "/Users/me/git/ymux/.git"), "ymux")
        XCTAssertEqual(ReviewGuide.repositoryName(commonDirectory: "/Users/me/git/ymux/.git/"), "ymux")
        XCTAssertEqual(ReviewGuide.repositoryName(commonDirectory: "/Users/me/git/ymux/./.git"), "ymux")
        XCTAssertEqual(ReviewGuide.repositoryName(commonDirectory: "/srv/repos/ymux.git"), "ymux", "a bare repository")
        XCTAssertEqual(ReviewGuide.repositoryName(commonDirectory: "/Users/me/git/app/.git/modules/vendor-lib"), "vendor-lib", "a submodule")
        XCTAssertNil(ReviewGuide.repositoryName(commonDirectory: ".git"), "relative: the caller resolves it first")
        XCTAssertNil(ReviewGuide.repositoryName(commonDirectory: "/.git"))
    }

    /// A review saved from a linked worktree is named after the repository, not the
    /// worktree's folder or branch, in the sidebar row too; the reviewer's name stays as typed
    /// and Reset Name brings the prefixed name back.
    @MainActor func testALinkedWorktreesReviewIsNamedAfterItsRepository() async throws {
        let dir = directory(); let c = try Coordinator(directory: dir)
        let s = try setup(c, dir: dir); defer { s.cleanUp() }
        let worktree = try linkedWorktree(s.repo, "app_review-326")
        defer { try? FileManager.default.removeItem(at: worktree) }
        XCTAssertEqual(try ReviewRepository.open(worktree.path).repositoryName(), s.repo.root.lastPathComponent)
        XCTAssertEqual(try ReviewRepository.open(s.repo.root.path).repositoryName(), s.repo.root.lastPathComponent, "the main checkout")

        let saved = try await save(c, s, worktree: worktree, ["title": "Drafts survive a restart"])
        XCTAssertEqual(guide(c).worktree, worktree.path)
        XCTAssertEqual(guide(c).repository, s.repo.root.lastPathComponent)
        let repo = s.repo.root.lastPathComponent + ": "
        XCTAssertEqual(guide(c).name, repo + "Drafts survive a restart")
        XCTAssertEqual(row(c)?.title, repo + "Drafts survive a restart")
        XCTAssertEqual(row(c)?.checkout, worktree.lastPathComponent + " · feature", "the row's checkout line names the worktree")
        XCTAssertEqual(string(saved["title"]), "Drafts survive a restart", "the lead hears its own title")

        try c.renameReviewGuide(guide(c).id, to: "Mine")
        XCTAssertEqual(row(c)?.title, "Mine"); XCTAssertEqual(row(c)?.renamed, true)
        try c.renameReviewGuide(guide(c).id, to: nil)
        XCTAssertEqual(row(c)?.title, repo + "Drafts survive a restart"); XCTAssertEqual(row(c)?.renamed, false)
    }

    /// Guides saved before #326 get the repository's name once at launch, kept across a
    /// restart; a guide whose checkout is gone keeps its old name.
    @MainActor func testGuidesSavedBeforeGetTheRepositorysNameAtLaunch() async throws {
        let dir = directory()
        var c: Coordinator? = try Coordinator(directory: dir)
        let s = try setup(c!, dir: dir); defer { s.cleanUp() }
        let worktree = try linkedWorktree(s.repo, "app_old-review")
        defer { try? FileManager.default.removeItem(at: worktree) }
        _ = try await save(c!, s, worktree: worktree, ["title": "Old review"])
        // As saved by a build before #326, plus one whose checkout was removed since.
        c!.state.goals![0].reviewGuides![0].repository = nil
        var gone = ReviewGuide(goalID: s.goal.id, worktree: s.repo.root.deletingLastPathComponent().appendingPathComponent("removed-" + UUID().uuidString).path)
        gone.title = "Gone checkout"
        c!.state.goals![0].reviewGuides!.append(gone)
        XCTAssertEqual(guide(c!).name, "Old review")

        await c!.recordReviewRepositories()
        XCTAssertEqual(guide(c!).repository, s.repo.root.lastPathComponent)
        XCTAssertEqual(row(c!)?.title, s.repo.root.lastPathComponent + ": Old review")
        XCTAssertNil(c!.state.goals![0].reviewGuides![1].repository)
        XCTAssertEqual(c!.state.goals![0].reviewGuides![1].name, "Gone checkout", "unknown: the name as before")

        c!.flushSaves(); c = nil
        c = try Coordinator(directory: dir)
        XCTAssertEqual(guide(c!).repository, s.repo.root.lastPathComponent, "kept across a restart")
    }

    /// A remote host's guide reaches the Mac with its repository (the guide's own JSON), so both
    /// name it alike; a guide from a host before #326 has none and keeps its old name.
    func testARemoteGuideCarriesItsRepository() throws {
        var g = ReviewGuide(goalID: "g", worktree: "/home/coder/git/_Projects_/server_tls-13")
        g.title = "TLS 1.3"; g.repository = "server"
        let client = try XCTUnwrap(HostReviewMapping.guides(HostReviewMapping.wire([g]))?.first)
        XCTAssertEqual(client.name, "server: TLS 1.3")
        XCTAssertEqual(client.name, g.name)
        let wire = try XCTUnwrap(HostReviewMapping.wire([g])?.first)
        guard case .object(var fields) = wire else { return XCTFail("not an object") }
        fields["repository"] = nil
        let older = try XCTUnwrap(HostReviewMapping.guides([.object(fields)])?.first)
        XCTAssertNil(older.repository)
        XCTAssertEqual(older.name, "TLS 1.3")
    }

    /// A linked worktree of `repo`'s `feature` branch in a sibling folder named `name`.
    private func linkedWorktree(_ repo: ReviewFixture, _ name: String) throws -> URL {
        let path = repo.root.deletingLastPathComponent().appendingPathComponent(name + "-" + UUID().uuidString.prefix(8)).resolvingSymlinksInPath()
        try repo.git(["checkout", "-q", "main"])
        try repo.git(["worktree", "add", "-q", path.path, "feature"])
        return path
    }
    /// `save` for another checkout of the fixture.
    @MainActor private func save(_ c: Coordinator, _ s: Setup, worktree: URL, _ extra: Object = [:]) async throws -> Object {
        let readResult = try await c.reviewTool("ymux_review_diff", manager: s.lead, args: ["goal_id": s.goal.id, "worktree": worktree.path, "base": "main"])
        let read = try XCTUnwrap(readResult as? Object)
        let units = try ReviewRepository.open(worktree.path).diff(base: string(read["base"]), head: string(read["head"])).units.map(\.label)
        var args: Object = ["goal_id": s.goal.id, "worktree": worktree.path, "base": string(read["base"]), "head": string(read["head"]), "summary": "s",
                            "least_certain": "l", "not_verified": "n", "steps": [["title": "Save drafts in the store", "explanation": "x", "units": units]]]
        for (key, value) in extra { args[key] = value }
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: s.lead, args: args)
        return try XCTUnwrap(saved as? Object)
    }
}
