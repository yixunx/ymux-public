import XCTest
@testable import YmuxCore

/// Hiding a review from the sidebar (#323): it leaves the sidebar but not the goal, survives a
/// restart, stays hidden through a new version or an agent reply, keeps its
/// unseen mark on the review without counting toward the goal's, and comes back in its place.
final class ReviewHideTests: XCTestCase {
    private struct Setup {
        let lead: Session, goal: Goal, guides: [ReviewGuide], repos: [ReviewFixture], dir: URL
        func cleanUp() { repos.forEach { try? FileManager.default.removeItem(at: $0.root) }; try? FileManager.default.removeItem(at: dir) }
    }

    @MainActor private func save(_ c: Coordinator, lead: Session, goalID: String, repo: ReviewFixture, revises: Int? = nil, reopen: Bool = false) async throws -> String {
        let read = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goalID, "worktree": repo.root.path, "base": "main"])
        let map = try XCTUnwrap(read as? Object)
        let review = try ReviewRepository.open(repo.root.path)
        let units = try review.diff(base: string(map["base"]), head: string(map["head"])).units.map(\.label)
        var args: Object = ["goal_id": goalID, "worktree": repo.root.path, "base": string(map["base"]), "head": string(map["head"]), "summary": "s",
                            "steps": [["title": "All", "explanation": "x", "units": units]]]
        if let revises { args["revises"] = revises }
        if reopen { args["reopen"] = true }
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: args)
        return string(try XCTUnwrap(saved as? Object)["guide_id"])
    }

    /// A goal with a guide on each of three checkouts, all seen.
    @MainActor private func setup(_ c: Coordinator, dir: URL) async throws -> Setup {
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Long-running"])
        var repos: [ReviewFixture] = [], guides: [ReviewGuide] = []
        for _ in 0..<3 {
            let (repo, _, _, _) = try ReviewFixture.feature()
            repos.append(repo)
            let id = try await save(c, lead: lead, goalID: goal.id, repo: repo)
            guides.append(try XCTUnwrap(c.reviewGuide(id)))
        }
        for g in guides { c.markReviewGuideSeen(g.id) }
        return Setup(lead: lead, goal: goal, guides: guides, repos: repos, dir: dir)
    }

    private func directory() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-hide-" + UUID().uuidString) }
    @MainActor private func rows(_ c: Coordinator, _ goalID: String) -> [String] {
        c.projection.applyIfStale()
        return c.projection.reviews[goalID]?.map(\.id) ?? []
    }

    @MainActor func testAHiddenReviewLeavesTheSidebarAndComesBackAfterARestart() async throws {
        let dir = directory()
        var first: Coordinator? = try Coordinator(directory: dir)
        let s = try await setup(first!, dir: dir); defer { s.cleanUp() }
        let ids = s.guides.map(\.id), target = ids[1]
        let revision = first!.state.goals![0].revision
        let at = Date(timeIntervalSince1970: 2_000_000)

        try first!.setReviewGuideHidden(target, true, now: at)
        XCTAssertEqual(rows(first!, s.goal.id), [ids[0], ids[2]], "off the sidebar")
        XCTAssertEqual(first!.state.goals![0].listedReviewGuides.map(\.id), [ids[0], ids[2]])
        XCTAssertEqual(first!.state.goals![0].reviewGuides?.map(\.id), ids, "still the goal's, for its Reviews tab")
        XCTAssertEqual(first!.reviewGuide(target)?.hiddenAt, at)
        XCTAssertNil(first!.reviewGuide(target)?.removedAt, "hiding isn't marking done")
        XCTAssertEqual(first!.state.goals![0].revision, revision, "the reviewer's view isn't news to agents")
        XCTAssertNoThrow(try first!.setReviewGuideHidden(target, true), "hiding it again changes nothing")
        XCTAssertEqual(first!.reviewGuide(target)?.hiddenAt, at)
        XCTAssertTrue(first!.projection.matchesModel)
        first!.flushSaves(); first = nil

        let restored = try Coordinator(directory: dir)
        XCTAssertEqual(rows(restored, s.goal.id), [ids[0], ids[2]], "still hidden after a restart")
        try restored.setReviewGuideHidden(target, false)
        XCTAssertEqual(rows(restored, s.goal.id), ids, "shown again, in its place")
        XCTAssertNil(restored.reviewGuide(target)?.hiddenAt)
    }

    /// New work sets an unseen mark on the hidden review (the Reviews tab shows it).
    /// The mark doesn't make the goal unread for the phone or
    /// an older Mac; showing the review again brings the mark to its row and the goal.
    @MainActor func testAHiddenReviewStaysHiddenThroughNewWorkAndKeepsItsMark() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        let ids = s.guides.map(\.id)
        let comment = try await c.postReviewComment(guideID: ids[0], version: 1, stepID: nil, anchor: nil, text: "Why?")
        try c.setReviewGuideHidden(ids[0], true)
        XCTAssertNil(c.state.goals![0].unseenReplyAt)

        let saved = try await save(c, lead: s.lead, goalID: s.goal.id, repo: s.repos[0], revises: 1)
        XCTAssertEqual(saved, ids[0])
        XCTAssertNotNil(c.reviewGuide(ids[0])?.hiddenAt, "a new version leaves it hidden")
        let mark = try XCTUnwrap(c.reviewGuide(ids[0])?.unseenAt, "the review itself is unread")
        XCTAssertNil(c.state.goals![0].unseenReplyAt, "but the goal isn't")
        XCTAssertEqual(rows(c, s.goal.id), [ids[1], ids[2]])

        _ = try await c.reviewTool("ymux_reply_review_comment", manager: s.lead, args: ["comment_id": comment.id, "text": "Because.", "asks_user": true])
        XCTAssertNotNil(c.reviewGuide(ids[0])?.hiddenAt, "an agent reply leaves it hidden")
        XCTAssertNil(c.state.goals![0].unseenReplyAt)

        // An unread review that's listed still marks the goal, as before.
        _ = try await save(c, lead: s.lead, goalID: s.goal.id, repo: s.repos[1], revises: 1)
        let listedMark = try XCTUnwrap(c.reviewGuide(ids[1])?.unseenAt)
        XCTAssertEqual(c.state.goals![0].unseenReplyAt, listedMark)

        try c.setReviewGuideHidden(ids[0], false)
        XCTAssertEqual(c.state.goals![0].unseenReplyAt, min(mark, listedMark), "shown again, its mark counts")
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.reviews[s.goal.id]?.first { $0.id == ids[0] }?.unseen, true, "its row is unread")
    }

    /// Hidden and done are separate: a review can be both, reopen clears done, and
    /// marking a hidden review done clears its mark as done always has.
    @MainActor func testHiddenAndDoneAreSeparate() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        let id = s.guides[2].id
        try c.setReviewGuideHidden(id, true)
        try c.setReviewGuideRemoved(id, true)
        try s.repos[2].write("Sources/Extra.swift", "struct Extra {}\n")
        try s.repos[2].commit("Add a change unit")
        _ = try await save(c, lead: s.lead, goalID: s.goal.id, repo: s.repos[2], revises: 1, reopen: true)
        XCTAssertNil(c.reviewGuide(id)?.removedAt)
        XCTAssertNotNil(c.reviewGuide(id)?.hiddenAt)
        XCTAssertFalse(rows(c, s.goal.id).contains(id))
        try c.setReviewGuideRemoved(id, true)
        XCTAssertNil(c.reviewGuide(id)?.unseenAt, "done has nothing unseen")
        try c.setReviewGuideHidden(id, false)
        XCTAssertFalse(rows(c, s.goal.id).contains(id), "shown, but still done")
        try c.setReviewGuideRemoved(id, false)
        XCTAssertEqual(rows(c, s.goal.id), s.guides.map(\.id))
    }

    /// A goal whose reviews are all hidden lists none under it; the goal keeps them all.
    @MainActor func testAGoalWithEveryReviewHiddenHasNoReviewRows() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        for g in s.guides { try c.setReviewGuideHidden(g.id, true) }
        c.projection.applyIfStale()
        XCTAssertNil(c.projection.reviews[s.goal.id])
        XCTAssertEqual(c.state.goals![0].reviewGuides?.count, 3)
        XCTAssertNil(c.state.goals![0].shownReviewGuide, "an older Mac's Review tab has none to show")
    }

    /// The Reviews tab label (#324) counts the reviews not done: hiding one doesn't finish it,
    /// and the count follows Mark as Done, bringing one back, and an explicit reopen.
    @MainActor func testTheReviewsTabCountsReviewsNotDone() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        let title = { ReviewGuide.tabTitle(c.state.goals?.first { $0.id == s.goal.id }?.reviewGuides) }
        XCTAssertEqual(title(), "Reviews (3)")
        try c.setReviewGuideHidden(s.guides[0].id, true)
        XCTAssertEqual(title(), "Reviews (3)", "a hidden review still counts")
        try c.setReviewGuideRemoved(s.guides[1].id, true)
        XCTAssertEqual(title(), "Reviews (2)")
        try c.setReviewGuideRemoved(s.guides[0].id, true)
        try c.setReviewGuideRemoved(s.guides[2].id, true)
        XCTAssertEqual(title(), "Reviews", "every review done")
        try c.setReviewGuideRemoved(s.guides[2].id, false)
        XCTAssertEqual(title(), "Reviews (1)", "brought back")
        try s.repos[1].write("Sources/Extra.swift", "struct Extra {}\n")
        try s.repos[1].commit("Add a change unit")
        _ = try await save(c, lead: s.lead, goalID: s.goal.id, repo: s.repos[1], revises: 1)
        XCTAssertEqual(title(), "Reviews (1)", "the new version stays done")
        _ = try await save(c, lead: s.lead, goalID: s.goal.id, repo: s.repos[1], revises: 2, reopen: true)
        XCTAssertEqual(title(), "Reviews (2)", "the lead reopened one")
        XCTAssertEqual(ReviewGuide.tabTitle(nil), "Reviews")
        XCTAssertEqual(ReviewGuide.tabTitle([]), "Reviews")
    }

    @MainActor func testHidingAnUnknownReviewIsRefused() throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        XCTAssertThrowsError(try c.setReviewGuideHidden("missing", true))
    }
}
