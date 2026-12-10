import XCTest
import CSQLite
@testable import YmuxCore

/// A goal's reviews, one per checkout (#248, #309): the one the reviewer chose on an older
/// Mac's Review tab survives a restart, and the ones they're done with leave the sidebar
/// without losing anything.
final class ReviewGuideListTests: XCTestCase {
    private struct Setup {
        let lead: Session, goal: Goal, guides: [ReviewGuide], repos: [ReviewFixture], dir: URL
        func cleanUp() { repos.forEach { try? FileManager.default.removeItem(at: $0.root) }; try? FileManager.default.removeItem(at: dir) }
    }

    /// Saves the next version of a checkout's guide, as a lead does.
    @MainActor private func save(_ c: Coordinator, lead: Session, goalID: String, repo: ReviewFixture, revises: Int? = nil, comments: [Object] = []) async throws -> String {
        let read = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goalID, "worktree": repo.root.path, "base": "main"])
        let map = try XCTUnwrap(read as? Object)
        let review = try ReviewRepository.open(repo.root.path)
        let units = try review.diff(base: string(map["base"]), head: string(map["head"])).units.map(\.label)
        var args: Object = ["goal_id": goalID, "worktree": repo.root.path, "base": string(map["base"]), "head": string(map["head"]), "summary": "s",
                            "steps": [["title": "All", "explanation": "x", "units": units]]]
        if let revises { args["revises"] = revises }
        if !comments.isEmpty { args["comments"] = comments }
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: args)
        return string(try XCTUnwrap(saved as? Object)["guide_id"])
    }

    /// A goal with a guide on each of three checkouts.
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
        return Setup(lead: lead, goal: goal, guides: guides, repos: repos, dir: dir)
    }

    private func directory() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-list-" + UUID().uuidString) }

    @MainActor func testLeadReordersSidebarAndReviewsAcrossRestartAndNewVersions() async throws {
        let dir = directory()
        var first: Coordinator? = try Coordinator(directory: dir)
        let s = try await setup(first!, dir: dir); defer { s.cleanUp() }
        let ids = s.guides.map(\.id)
        try first!.setReviewGuideHidden(ids[1], true)
        first!.showReviewGuide(ids[0])
        let revision = first!.state.goals![0].revision
        let order = [ids[2], ids[1], ids[0]]
        let args: Object = ["goal_id": s.goal.id, "guide_ids": order, "expected_order": ids]
        let result = try await first!.reviewTool("ymux_reorder_reviews", manager: s.lead, args: args) as! Object
        XCTAssertEqual(result["changed"] as? Bool, true)
        XCTAssertEqual(result["guide_ids"] as? [String], order)
        let goal = first!.state.goals![0]
        XCTAssertEqual(goal.reviewGuides?.map(\.id), ids, "legacy clients keep the storage order")
        XCTAssertEqual(goal.listedReviewGuides.map(\.id), [ids[2], ids[0]])
        first!.projection.applyIfStale()
        XCTAssertEqual(first!.projection.reviews[s.goal.id]?.map(\.id), [ids[2], ids[0]])
        XCTAssertEqual(goal.shownReviewGuide?.id, ids[0])
        XCTAssertEqual(goal.revision, revision)
        let info = first!.goalInfo(goal, details: true)
        XCTAssertEqual((info["reviews"] as? [Object])?.map { string($0["guide_id"]) }, order)
        first!.flushSaves(); first = nil

        let restored = try Coordinator(directory: dir)
        try restored.setReviewGuideHidden(ids[1], false)
        XCTAssertEqual(restored.state.goals![0].listedReviewGuides.map(\.id), order)
        try restored.setReviewGuideRemoved(ids[1], true)
        let revised = try await save(restored, lead: s.lead, goalID: s.goal.id, repo: s.repos[2], revises: 1)
        XCTAssertEqual(revised, ids[2])
        let (repo, _, _, _) = try ReviewFixture.feature()
        defer { try? FileManager.default.removeItem(at: repo.root) }
        let added = try await save(restored, lead: s.lead, goalID: s.goal.id, repo: repo)
        let latest = restored.state.goals![0]
        XCTAssertEqual(latest.listedReviewGuides.map(\.id), [ids[2], ids[0], added])
        let received = HostWorkspaceMapping.goal(HostWorkspaceMapping.goal(latest), entries: [])
        XCTAssertEqual(received.listedReviewGuides.map(\.id), [ids[2], ids[0], added])
        XCTAssertEqual((restored.goalInfo(latest, details: true)["reviews"] as? [Object])?.map { string($0["guide_id"]) }, order + [added])
    }

    @MainActor func testReviewOrderRejectsStaleAndChangedMembershipAndOnlyTheLeadCanSetIt() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        let ids = s.guides.map(\.id), desired = Array(ids.reversed())
        let other = Session(projectID: "meta", title: "Other manager", workspace: dir.path, manager: true)
        c.state.sessions.append(other)
        func reorder(_ expected: [String], _ requested: [String], as caller: Session) async throws -> Object {
            try await c.reviewTool("ymux_reorder_reviews", manager: caller, args: ["goal_id": s.goal.id, "guide_ids": requested, "expected_order": expected]) as! Object
        }
        func reject(_ expected: [String], _ requested: [String], as caller: Session, mentioning: String) async {
            do {
                _ = try await reorder(expected, requested, as: caller)
                XCTFail("Accepted invalid review order")
            } catch { XCTAssertTrue(error.localizedDescription.contains(mentioning), error.localizedDescription) }
        }
        await reject(ids, desired, as: other, mentioning: "own goals")
        await reject(ids, [ids[0], ids[0], ids[2]], as: s.lead, mentioning: "distinct")
        await reject(ids, [ids[0], ids[1]], as: s.lead, mentioning: "every current")
        await reject([ids[0], ids[1], "deleted"], [ids[1], "deleted", ids[0]], as: s.lead, mentioning: "every current")
        let applied = try await reorder(ids, desired, as: s.lead)
        XCTAssertEqual(applied["changed"] as? Bool, true)
        await reject(ids, desired, as: s.lead, mentioning: "order changed")
        await reject(ids, ids, as: s.lead, mentioning: "order changed")
        let repeated = try await reorder(desired, desired, as: s.lead)
        XCTAssertEqual(repeated["changed"] as? Bool, false)
    }

    @MainActor func testReviewerMovePersistsAndKeepsHiddenAndDoneSlots() async throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true)
        lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        var goal = try c.updateGoal(managerID: lead.id, args: ["title": "Reviews"])
        var guides = (0..<5).map { ReviewGuide(goalID: goal.id, worktree: "/tmp/review-\($0)") }
        guides[1].hiddenAt = Date()
        guides[3].removedAt = Date()
        goal.reviewGuides = guides
        let ids = guides.map(\.id)

        // Sidebar moves keep the full order and the off-sidebar guides' positions.
        let desired = try XCTUnwrap(goal.reviewOrder(moving: ids[4], relativeTo: ids[0], after: false, listedOnly: true))
        XCTAssertEqual(desired, [ids[4], ids[1], ids[0], ids[3], ids[2]])
        XCTAssertNil(goal.reviewOrder(moving: ids[0], relativeTo: ids[2], after: false, listedOnly: true), "already adjacent")
        XCTAssertNil(goal.reviewOrder(moving: ids[0], relativeTo: ids[1], after: false, listedOnly: true), "hidden target")
        let fromTab = try XCTUnwrap(goal.reviewOrder(moving: ids[1], relativeTo: ids[2], after: true, listedOnly: false))
        XCTAssertEqual(fromTab, [ids[0], ids[2], ids[1], ids[3], ids[4]])
        c.state.goals = [goal]
        let workspace: any WorkspaceHost = c
        let changed = try await workspace.setReviewGuideOrder(goalID: goal.id, guideIDs: desired, expectedOrder: ids)
        XCTAssertTrue(changed)
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.reviews[goal.id]?.map(\.id), [ids[4], ids[0], ids[2]])

        let restored = try StoreReadback.snapshot(dir.appendingPathComponent("ymux.sqlite"))
        let saved = try XCTUnwrap(restored.goals?.first)
        XCTAssertEqual(saved.orderedReviewGuides.map(\.id), desired)
        XCTAssertEqual(saved.reviewGuides, guides, "hide, done, and guide contents survive")
    }

    @MainActor func testReviewerMoveRejectsAnotherGoalsGuideAndAnOrderChangedByTheLead() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        let ids = s.guides.map(\.id)
        var other = Goal(managerID: "other-lead", title: "Other goal")
        let foreign = ReviewGuide(goalID: other.id, worktree: "/tmp/other")
        other.reviewGuides = [foreign]
        c.state.goals?.append(other)
        let before = try XCTUnwrap(c.state.goals?.first { $0.id == s.goal.id })
        XCTAssertNil(before.reviewOrder(moving: ids[2], relativeTo: foreign.id, after: false, listedOnly: true))
        XCTAssertThrowsError(try c.setReviewGuideOrder(goalID: s.goal.id, guideIDs: [ids[1], foreign.id, ids[0]], expectedOrder: ids)) {
            XCTAssertEqual($0 as? ReviewOrderConflict, .membership)
        }
        let pendingDrop = try XCTUnwrap(before.reviewOrder(moving: ids[2], relativeTo: ids[0], after: false, listedOnly: true))
        let leadOrder = [ids[0], ids[2], ids[1]]
        _ = try c.reorderReviews(manager: s.lead, args: ["goal_id": s.goal.id, "guide_ids": leadOrder, "expected_order": ids])
        XCTAssertThrowsError(try c.setReviewGuideOrder(goalID: s.goal.id, guideIDs: pendingDrop, expectedOrder: ids)) {
            XCTAssertEqual($0 as? ReviewOrderConflict, .order)
        }
        let snapshot = try StoreReadback.snapshot(dir.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(snapshot.goals?.first { $0.id == s.goal.id }?.reviewGuideOrder, leadOrder)
        XCTAssertEqual(snapshot.goals?.first { $0.id == other.id }?.reviewGuides, [foreign])
    }

    @MainActor func testFailedReviewOrderSaveRollsBack() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        let original = s.guides.map(\.id)
        let database = dir.appendingPathComponent("ymux.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER fail_reorder BEFORE UPDATE ON meta BEGIN SELECT RAISE(ABORT,'fixture'); END", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try c.reorderReviews(manager: s.lead, args: [
            "goal_id": s.goal.id, "guide_ids": Array(original.reversed()), "expected_order": original
        ]))
        XCTAssertNil(c.state.goals![0].reviewGuideOrder)
        XCTAssertNil(try StoreReadback.snapshot(database).goals?.first?.reviewGuideOrder)
    }

    @MainActor func testTheChosenGuideSurvivesARestart() async throws {
        let dir = directory()
        var first: Coordinator? = try Coordinator(directory: dir)
        let s = try await setup(first!, dir: dir); defer { s.cleanUp() }
        XCTAssertEqual(first!.state.goals![0].shownReviewGuide?.id, s.guides[0].id, "before any choice, the first")
        let revision = first!.state.goals![0].revision

        first!.showReviewGuide(s.guides[1].id)
        XCTAssertEqual(first!.state.goals![0].shownReviewGuide?.id, s.guides[1].id)
        XCTAssertEqual(first!.state.goals![0].revision, revision, "the reviewer's view isn't news to agents")
        first!.flushSaves(); first = nil

        let restored = try Coordinator(directory: dir)
        XCTAssertEqual(restored.state.goals![0].shownReviewGuide?.id, s.guides[1].id)
    }

    @MainActor func testRemovingTakesAGuideOffTheListAndKeepsEverythingAcrossARestart() async throws {
        let dir = directory()
        var first: Coordinator? = try Coordinator(directory: dir)
        let s = try await setup(first!, dir: dir); defer { s.cleanUp() }
        let target = s.guides[1].id
        let comment = try await first!.postReviewComment(guideID: target, version: 1, stepID: nil, anchor: nil, text: "Worth keeping")
        first!.showReviewGuide(target)
        let revision = first!.state.goals![0].revision
        let at = Date(timeIntervalSince1970: 1_000_000)

        try first!.setReviewGuideRemoved(target, true, now: at)
        let goal = first!.state.goals![0]
        XCTAssertEqual(goal.listedReviewGuides.map(\.id), [s.guides[0].id, s.guides[2].id])
        XCTAssertEqual(goal.shownReviewGuide?.id, s.guides[0].id, "a removed guide can't stay on screen")
        XCTAssertEqual(goal.revision, revision)
        let kept = try XCTUnwrap(first!.reviewGuide(target), "links and the lead's tools still find it")
        XCTAssertEqual(kept.comment(comment.id)?.body, "Worth keeping")
        XCTAssertEqual(kept.versions.count, 1)
        XCTAssertEqual(kept.removedAt, at)
        first!.flushSaves(); first = nil

        let restored = try Coordinator(directory: dir)
        XCTAssertEqual(restored.state.goals![0].listedReviewGuides.map(\.id), [s.guides[0].id, s.guides[2].id])
        try restored.setReviewGuideRemoved(target, false)
        XCTAssertEqual(restored.state.goals![0].listedReviewGuides.map(\.id), s.guides.map(\.id), "back in its place")
        XCTAssertEqual(restored.reviewGuide(target)?.comment(comment.id)?.body, "Worth keeping")
    }

    /// #309: every review can be marked done, the goal's last one too, clearing current marks.
    @MainActor func testMarkingEveryReviewDoneClearsTheirUnreadMarks() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        XCTAssertTrue(c.state.goals![0].reviewGuides!.allSatisfy { $0.unseenAt != nil }, "a new review is news")
        try c.setReviewGuideRemoved(s.guides[0].id, true)
        try c.setReviewGuideRemoved(s.guides[1].id, true)
        XCTAssertNoThrow(try c.setReviewGuideRemoved(s.guides[2].id, true))
        XCTAssertEqual(c.state.goals![0].listedReviewGuides.map(\.id), [])
        XCTAssertTrue(c.state.goals![0].reviewGuides!.allSatisfy { $0.unseenAt == nil })
        XCTAssertNil(c.state.goals![0].unseenReplyAt, "nothing unseen is left on the goal either")
        c.projection.applyIfStale()
        XCTAssertNil(c.projection.reviews[s.goal.id], "the sidebar lists none under the goal")
        // Marking one done again asks for nothing new, so it isn't refused.
        XCTAssertNoThrow(try c.setReviewGuideRemoved(s.guides[0].id, true))
    }

    @MainActor func testAVersionWithNewUnitsListsADoneReviewAgainWithoutChangingTheChoice() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        c.showReviewGuide(s.guides[2].id)
        try c.setReviewGuideRemoved(s.guides[0].id, true)

        try s.repos[0].write("Sources/Extra.swift", "struct Extra {}\n")
        try s.repos[0].commit("Add a change unit")
        let saved = try await save(c, lead: s.lead, goalID: s.goal.id, repo: s.repos[0], revises: 1)
        XCTAssertEqual(saved, s.guides[0].id, "the same guide, not a new one")
        XCTAssertEqual(c.state.goals![0].listedReviewGuides.map(\.id), s.guides.map(\.id))
        XCTAssertEqual(c.state.goals![0].shownReviewGuide?.id, s.guides[2].id, "the reviewer stays where they are")
        XCTAssertNotNil(c.reviewGuide(s.guides[0].id)?.unseenAt, "the new version marks the review unread (#309)")

        // A version saved while the review is on screen arrives seen.
        c.markReviewGuideSeen(s.guides[2].id)
        c.ui.viewedReviewGuideID = s.guides[2].id
        _ = try await save(c, lead: s.lead, goalID: s.goal.id, repo: s.repos[2], revises: 1)
        XCTAssertNil(c.reviewGuide(s.guides[2].id)?.unseenAt)
        c.ui.viewedReviewGuideID = nil
    }

    @MainActor func testInformationalReplyKeepsReviewDoneAndOnlyItsReviewTabMark() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        let id = s.guides[0].id
        let comment = try await c.postReviewComment(guideID: id, version: 1, stepID: nil, anchor: nil, text: "Why?")
        for guide in s.guides { c.markReviewGuideSeen(guide.id) }
        let doneAt = Date(timeIntervalSince1970: 2_000_000)
        let replyAt = doneAt.addingTimeInterval(60)
        try c.setReviewGuideRemoved(id, true, now: doneAt)

        _ = try await c.replyReviewCommentTool(manager: s.lead, args: ["comment_id": comment.id, "text": "Because.", "asks_user": false], now: replyAt)

        let goal = c.state.goals![0]
        let review = try XCTUnwrap(goal.reviewGuides?.first { $0.id == id })
        XCTAssertEqual(review.removedAt, doneAt)
        XCTAssertEqual(goal.reviewUnseenAt(review), replyAt, "the Reviews tab uses this mark")
        XCTAssertNil(goal.unseenReplyAt, "the goal's mark excludes done reviews")
        c.projection.applyIfStale()
        XCTAssertFalse(c.projection.reviews[s.goal.id]?.contains { $0.id == id } ?? false)

        try c.setReviewGuideRemoved(id, false)
        XCTAssertEqual(c.state.goals![0].unseenReplyAt, replyAt, "bringing it back includes its existing mark")
    }

    @MainActor func testQuestionReplyBringsBackAnAlreadyUnreadDoneReview() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        let id = s.guides[0].id
        let comment = try await c.postReviewComment(guideID: id, version: 1, stepID: nil, anchor: nil, text: "Why?")
        for guide in s.guides { c.markReviewGuideSeen(guide.id) }
        try c.setReviewGuideRemoved(id, true)
        _ = try await c.reviewTool("ymux_reply_review_comment", manager: s.lead, args: ["comment_id": comment.id, "text": "Because.", "asks_user": false])
        let mark = try XCTUnwrap(c.reviewGuide(id)?.unseenAt)

        _ = try await c.reviewTool("ymux_reply_review_comment", manager: s.lead, args: ["comment_id": comment.id, "text": "Does that address it?", "asks_user": true])

        XCTAssertNil(c.reviewGuide(id)?.removedAt)
        XCTAssertEqual(c.reviewGuide(id)?.comment(comment.id)?.status, .asked)
        XCTAssertEqual(c.state.goals![0].unseenReplyAt, mark, "the existing mark counts as soon as the review is listed")
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.reviews[s.goal.id]?.first { $0.id == id }?.unseen, true)
    }

    @MainActor func testRebasingTheSameUnitsKeepsReviewDone() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        let guide = s.guides[0], repo = s.repos[0]
        try c.setReviewGuideRemoved(guide.id, true)
        let doneAt = try XCTUnwrap(c.reviewGuide(guide.id)?.removedAt)

        try repo.git(["checkout", "main"])
        try repo.write("README.md", "# Unrelated change on the base\n")
        try repo.commit("Advance main")
        try repo.git(["checkout", "feature"])
        try repo.git(["rebase", "main"])
        _ = try await save(c, lead: s.lead, goalID: s.goal.id, repo: repo, revises: 1)

        let rebased = try XCTUnwrap(c.reviewGuide(guide.id))
        let old = try XCTUnwrap(guide.latest), new = try XCTUnwrap(rebased.latest)
        XCTAssertEqual(new.number, 2)
        XCTAssertNotEqual(old.base, new.base)
        XCTAssertNotEqual(old.head, new.head)
        XCTAssertEqual(Set(try XCTUnwrap(old.unitKeys)), Set(try XCTUnwrap(new.unitKeys)))
        XCTAssertEqual(rebased.removedAt, doneAt)
        XCTAssertFalse(c.state.goals![0].listedReviewGuides.contains { $0.id == guide.id })
    }

    @MainActor func testSameUnitsWithANewAgentQuestionBringBackADoneReview() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        let id = s.guides[0].id
        try c.setReviewGuideRemoved(id, true)
        let doneAt = try XCTUnwrap(c.reviewGuide(id)?.removedAt)

        _ = try await save(c, lead: s.lead, goalID: s.goal.id, repo: s.repos[0], revises: 1,
                           comments: [["step": 1, "kind": "nit", "text": "Consider a shorter name."]])
        XCTAssertEqual(c.reviewGuide(id)?.removedAt, doneAt, "a nit does not require an answer")
        _ = try await save(c, lead: s.lead, goalID: s.goal.id, repo: s.repos[0], revises: 2,
                           comments: [["step": 1, "kind": "question", "text": "Which callers rely on this behavior?"]])
        let updated = try XCTUnwrap(c.reviewGuide(id))
        XCTAssertEqual(updated.latest?.unitKeys, s.guides[0].latest?.unitKeys)
        XCTAssertEqual(updated.comments.last?.kind, "question")
        XCTAssertNil(updated.removedAt)
        XCTAssertTrue(c.state.goals![0].listedReviewGuides.contains { $0.id == id })
    }

    @MainActor func testTheLeadsToolsStillReachARemovedGuide() async throws {
        let dir = directory()
        let c = try Coordinator(directory: dir)
        let s = try await setup(c, dir: dir); defer { s.cleanUp() }
        try c.setReviewGuideRemoved(s.guides[0].id, true)
        let read = try await c.reviewTool("ymux_review_diff", manager: s.lead, args: ["goal_id": s.goal.id, "worktree": s.repos[0].root.path, "base": "main"])
        XCTAssertEqual(string(try XCTUnwrap(read as? Object)["worktree"]), s.repos[0].root.path)
        XCTAssertNotNil(c.reviewGuide(s.guides[0].id)?.removedAt, "reading isn't new work for the reviewer")
    }
}
