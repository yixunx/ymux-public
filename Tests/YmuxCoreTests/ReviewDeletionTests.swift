import Foundation
import XCTest
import CSQLite
@testable import YmuxCore

@MainActor final class ReviewDeletionTests: XCTestCase {
    @MainActor private struct Fixture {
        let coordinator: Coordinator
        let lead: Session
        let directory: URL
        var goal: Goal {
            get { coordinator.state.goals![0] }
            nonmutating set { coordinator.state.goals![0] = newValue }
        }
        func delete(_ ids: [String], discard: Bool = false, as caller: Session? = nil) throws -> Object {
            try coordinator.deleteReviews(manager: caller ?? lead, args: ["goal_id": goal.id, "guide_ids": ids, "discard_user_comments": discard])
        }
        func guide(_ title: String, comments: [ReviewComment] = [], unseenAt: Date? = nil) -> ReviewGuide {
            var guide = ReviewGuide(goalID: goal.id, worktree: "/tmp/" + title)
            guide.title = title
            guide.comments = comments
            guide.unseenAt = unseenAt
            return guide
        }
        func writeMedia(_ title: String) throws -> String {
            let name = String(repeating: title, count: 64) + ".png"
            let folder = try XCTUnwrap(coordinator.reviewMediaFolder(goal.id))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([0x89, 0x50]).write(to: folder.appendingPathComponent(name))
            return name
        }
        func hasMedia(_ name: String) -> Bool {
            coordinator.reviewMediaFolder(goal.id).map { FileManager.default.fileExists(atPath: $0.appendingPathComponent(name).path) } == true
        }
    }

    private func fixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-deletion-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true)
        lead.threadID = "review-deletion-lead"
        c.state.sessions = [lead]
        _ = try c.updateGoal(managerID: lead.id, args: ["title": "Long-running goal"])
        return Fixture(coordinator: c, lead: lead, directory: dir)
    }

    private func rows(_ result: Object, _ key: String) throws -> [Object] {
        try XCTUnwrap(result[key] as? [Object])
    }
    private func ids(_ result: Object, _ key: String) throws -> [String] { try rows(result, key).map { string($0["id"]) } }
    private func reason(_ result: Object, _ id: String) throws -> String {
        string(try XCTUnwrap(rows(result, "kept").first { string($0["id"]) == id })["reason"])
    }
    private func comment(author: String = "human", text: String = "My feedback") -> ReviewComment {
        ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: author, body: text)
    }
    private func update(_ f: Fixture, for guide: ReviewGuide, kind: String = "Review reply") -> SupervisorUpdate {
        var update = SupervisorUpdate(sourceID: "human", managerID: f.lead.id, kind: kind, detail: "<review_reply guide=\"\(guide.id)\">")
        update.goalID = f.goal.id
        return update
    }
    private func version(_ n: Int, with summary: String) -> ReviewGuideVersion {
        ReviewGuideVersion(number: n, base: "base", head: "head", branch: nil, summary: summary, leastCertain: "", notVerified: "", steps: [], authorID: "lead")
    }
    private func image(_ name: String) -> String { "![screenshot](ymux-media:\(name))" }

    func testOnlyCurrentOwnerCanDeleteAndMovingGoalIsProtected() async throws {
        let f = try fixture(), guide = f.guide("One")
        f.goal.reviewGuides = [guide]
        let other = Session(projectID: "meta", title: "Other manager", workspace: f.directory.path, manager: true)
        f.coordinator.state.sessions.append(other)
        XCTAssertThrowsError(try f.delete([guide.id], as: other))
        XCTAssertNotNil(f.coordinator.reviewGuide(guide.id))
        XCTAssertThrowsError(try f.delete([]))
        f.goal.move = GoalMoveMark(moveID: "move", stage: .leaving, peerName: "Remote", peerHostID: "remote")
        XCTAssertThrowsError(try f.delete([guide.id])) { XCTAssertTrue($0 is GoalMoving) }
        f.goal.move = nil
        XCTAssertThrowsError(try f.coordinator.deleteReviews(manager: f.lead, args: [
            "goal_id": f.goal.id, "guide_ids": [guide.id], "discard_user_comments": 1
        ]))
    }

    func testPartialSuccessKeepsUserWordsAndOverrideOnlyDiscardsComments() async throws {
        let f = try fixture(), now = Date()
        var kept = comment(); kept.held = true
        var adopted = comment(author: f.lead.id); adopted.adoptedAt = now
        var replied = comment(author: f.lead.id)
        replied.replies = [ReviewReply(authorID: "human", body: "My reply")]
        var agentAsked = comment(author: f.lead.id); agentAsked.kind = "question"
        agentAsked.replies = [ReviewReply(authorID: f.lead.id, body: "Can you confirm?", asksUser: true)]
        var posted = kept; posted.id = UUID().uuidString; posted.postedAt = now; posted.resolvedAt = now
        var answered = comment()
        answered.replies = [ReviewReply(authorID: f.lead.id, body: "Answered")]
        let toPost = f.guide("Kept", comments: [kept]), took = f.guide("Adopted", comments: [adopted])
        let unaddressed = f.guide("Comment", comments: [comment()]), userReply = f.guide("Reply", comments: [replied])
        let queued = f.guide("Pending", comments: [answered]), question = f.guide("Question", comments: [agentAsked])
        let action = f.guide("Open action"), viewed = f.guide("Page open"), draft = f.guide("Draft"), done = f.guide("Posted", comments: [posted])
        let protected = [toPost, took, unaddressed, userReply, queued, action, viewed, draft]
        f.goal.reviewGuides = protected + [question, done]
        f.goal.humanActions = ["Review [the guide](\(action.link))"]
        f.coordinator.reportViewing(client: "test", goals: [], reviews: [viewed.id])
        f.coordinator.reportReviewDraft(guideID: draft.id, hasText: true)
        f.coordinator.state.supervisorUpdates = [update(f, for: queued)]

        let result = try f.delete((protected + [question, done]).map(\.id) + ["missing", question.id])
        XCTAssertEqual(try ids(result, "deleted"), [question.id, done.id])
        XCTAssertEqual(try ids(result, "kept"), protected.map(\.id) + ["missing"])
        XCTAssertEqual(try rows(result, "deleted").map { string($0["name"]) }, [question.name, done.name])
        XCTAssertTrue(try reason(result, toPost.id).contains("waiting to be posted"))
        XCTAssertTrue(try reason(result, took.id).contains("waiting to be posted"))
        XCTAssertTrue(try reason(result, unaddressed.id).contains("not answered"))
        XCTAssertTrue(try reason(result, userReply.id).contains("not answered"))
        XCTAssertTrue(try reason(result, queued.id).contains("queued"))
        XCTAssertTrue(try reason(result, action.id).contains("human_actions"))
        XCTAssertTrue(try reason(result, viewed.id).contains("open"))
        XCTAssertTrue(try reason(result, draft.id).contains("unsent"))
        XCTAssertTrue(try reason(result, "missing").contains("no longer available"))
        XCTAssertTrue(try reason(f.delete([question.id]), question.id).contains("no longer available"))

        let override = try f.delete(protected.map(\.id), discard: true)
        XCTAssertEqual(try ids(override, "deleted"), Array(protected.prefix(5)).map(\.id))
        XCTAssertEqual(try ids(override, "kept"), [action.id, viewed.id, draft.id])
        XCTAssertEqual(f.coordinator.state.supervisorUpdates?.count, 0)
    }

    func testResolvedThreadsCanBeDeletedUnlessTheirReplyIsQueued() async throws {
        let f = try fixture()
        let now = Date()
        var thanked = comment()
        thanked.replies = [ReviewReply(authorID: f.lead.id, body: "Answered"),
                           ReviewReply(authorID: "human", body: "Thanks, fine")]
        thanked.resolvedAt = now
        var noReply = comment()
        noReply.resolvedAt = now
        var queuedThread = comment(author: f.lead.id)
        let queuedReply = ReviewReply(authorID: "human", body: "Please keep this answer")
        queuedThread.replies = [queuedReply]
        queuedThread.resolvedAt = now

        let resolvedAfterReply = f.guide("Resolved after a reply", comments: [thanked])
        let resolvedWithoutReply = f.guide("Resolved without a reply", comments: [noReply])
        let resolvedWithQueuedReply = f.guide("Resolved with a queued reply", comments: [queuedThread])
        f.goal.reviewGuides = [resolvedAfterReply, resolvedWithoutReply, resolvedWithQueuedReply]
        var pending = update(f, for: resolvedWithQueuedReply)
        pending.review = ReviewFeedbackRef(guideID: resolvedWithQueuedReply.id, commentID: queuedThread.id, replyID: queuedReply.id, location: "")
        f.coordinator.state.supervisorUpdates = [pending]

        let result = try f.delete([resolvedAfterReply.id, resolvedWithoutReply.id, resolvedWithQueuedReply.id])
        XCTAssertEqual(try ids(result, "deleted"), [resolvedAfterReply.id, resolvedWithoutReply.id])
        XCTAssertEqual(try ids(result, "kept"), [resolvedWithQueuedReply.id])
        XCTAssertTrue(try reason(result, resolvedWithQueuedReply.id).contains("queued"))
        XCTAssertEqual(f.coordinator.state.supervisorUpdates?.map(\.id), [pending.id])

        f.coordinator.state.supervisorUpdates?[0].delivery = "delivered"
        XCTAssertEqual(try ids(f.delete([resolvedWithQueuedReply.id]), "deleted"), [resolvedWithQueuedReply.id])
    }

    func testDeletionClearsOrderShownUnseenQueuedRequestsAndInboxAcrossReload() async throws {
        let f = try fixture(), c = f.coordinator
        let now = Date()
        var asked = comment(author: f.lead.id)
        asked.replies = [ReviewReply(authorID: f.lead.id, body: "Question?", asksUser: true, createdAt: now)]
        let first = f.guide("First", comments: [asked], unseenAt: now)
        let remaining = f.guide("Remaining", unseenAt: now.addingTimeInterval(10))
        var hidden = f.guide("Hidden", unseenAt: now.addingTimeInterval(-20)); hidden.hiddenAt = now
        f.goal.reviewGuides = [first, remaining, hidden]
        f.goal.reviewGuideOrder = [hidden.id, first.id, remaining.id]
        f.goal.shownReviewGuideID = first.id
        f.goal.unseenReplyAt = now
        let event = try XCTUnwrap(c.queueGoalReview(f.goal.id, reason: "Review update to discard", tracked: true))
        var gone = update(f, for: first, kind: "Review update request")
        gone.detail = "<review_update_request guide=\"\(first.id)\">"
        gone.reviewEventID = event
        c.state.supervisorUpdates = [gone, update(f, for: remaining, kind: "Review update request")]
        c.state.sessions[0].seenReview = SeenReview(threadID: f.lead.threadID, messages: [asked.id, asked.replies[0].id, "still-here"])
        let before = c.view.inboxItems()
        XCTAssertTrue(before.contains { $0.reviewGuideID == first.id })
        XCTAssertEqual(try ids(f.delete([first.id]), "deleted"), [first.id])
        XCTAssertEqual(f.goal.reviewGuideOrder, [hidden.id, remaining.id])
        XCTAssertNil(f.goal.shownReviewGuideID)
        XCTAssertEqual(f.goal.shownReviewGuide?.id, remaining.id)
        XCTAssertEqual(f.goal.unseenReplyAt, remaining.unseenAt)
        XCTAssertEqual(f.goal.reviewEvents?.count, 0)
        XCTAssertEqual(f.goal.reviewState, "pending", "The other guide's feedback still needs delivery")
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.targetReviewGuideID), [remaining.id])
        XCTAssertEqual(c.state.sessions[0].seenReview?.messages, ["still-here"])
        XCTAssertFalse(c.view.inboxItems().contains { $0.reviewGuideID == first.id })
        let saved = try StoreReadback.snapshot(f.directory.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(saved.goals?.first, f.goal)
        XCTAssertEqual(saved.supervisorUpdates?.map(\.id), c.state.supervisorUpdates?.map(\.id))
    }

    func testMediaReferencedByOtherVersionsCommentsAndRepliesIsKeptWhileUnusedMediaIsRemoved() async throws {
        let f = try fixture(), c = f.coordinator
        let oldVersion = try f.writeMedia("a"), reply = try f.writeMedia("b"), sole = try f.writeMedia("c")
        var doomed = f.guide("Doomed"), survivor = f.guide("Survivor")
        doomed.versions = [version(1, with: image(oldVersion) + image(reply)), version(2, with: image(sole))]
        var note = comment(author: f.lead.id)
        note.replies = [ReviewReply(authorID: f.lead.id, body: image(reply))]
        survivor.comments = [note]
        survivor.versions = [version(1, with: image(oldVersion)), version(2, with: "Updated")]
        f.goal.reviewGuides = [doomed, survivor]
        c.reviewMediaWrites[f.goal.id] = 1
        XCTAssertEqual(try ids(f.delete([doomed.id]), "deleted"), [doomed.id])
        XCTAssertTrue(f.hasMedia(sole), "A save may already be copying media it will reference")
        c.finishReviewMediaWrite(f.goal.id)
        XCTAssertTrue(f.hasMedia(oldVersion))
        XCTAssertTrue(f.hasMedia(reply))
        XCTAssertFalse(f.hasMedia(sole))
        XCTAssertEqual(try ids(f.delete([survivor.id]), "deleted"), [survivor.id])
        XCTAssertFalse(f.hasMedia(oldVersion))
        XCTAssertFalse(f.hasMedia(reply))
    }

    func testFailedSaveRestoresGuideInboxAndMedia() async throws {
        let f = try fixture(), c = f.coordinator
        let file = try f.writeMedia("d")
        var guide = f.guide("Doomed", unseenAt: Date())
        guide.versions = [version(1, with: image(file))]
        f.goal.reviewGuides = [guide]
        f.goal.reviewGuideOrder = [guide.id]
        f.goal.shownReviewGuideID = guide.id
        f.goal.unseenReplyAt = guide.unseenAt
        let queued = update(f, for: guide, kind: "Review update request")
        c.state.supervisorUpdates = [queued]
        try c.persist()
        let before = f.goal, database = f.directory.appendingPathComponent("ymux.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER fail_delete BEFORE UPDATE ON meta BEGIN SELECT RAISE(ABORT,'fixture'); END", nil, nil, nil), SQLITE_OK)
        let result = try f.delete([guide.id])
        XCTAssertEqual(try ids(result, "deleted"), [])
        XCTAssertTrue(try reason(result, guide.id).contains("Could not save"))
        XCTAssertEqual(f.goal, before)
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.id), [queued.id])
        XCTAssertEqual(try StoreReadback.snapshot(database).goals?.first, before)
        XCTAssertTrue(f.hasMedia(file))
    }

    func testDeletedCheckoutHasNoGuideAndSavesWithNewIdentityAtVersionOne() async throws {
        let f = try fixture(), c = f.coordinator
        let (repo, checkout, base, head) = try ReviewFixture.feature()
        defer { try? FileManager.default.removeItem(at: repo.root) }
        let units = try checkout.diff(base: base, head: head).units.map(\.label)
        let save: Object = ["goal_id": f.goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "Summary",
                            "steps": [["title": "All changes", "explanation": "Explanation", "units": units]]]
        let first = try await c.saveReviewGuideTool(manager: f.lead, args: save)
        let id = string(first["guide_id"])
        XCTAssertEqual(try ids(f.delete([id]), "deleted"), [id])
        let map = try await c.reviewDiffTool(manager: f.lead, args: ["goal_id": f.goal.id, "worktree": repo.root.path, "base": base])
        XCTAssertNil(map["latest_guide"])
        XCTAssertNotNil(map["writing_guide"])
        let fresh = try await c.saveReviewGuideTool(manager: f.lead, args: save)
        XCTAssertNotEqual(string(fresh["guide_id"]), id)
        XCTAssertEqual(fresh["version"] as? Int, 1)
        XCTAssertEqual(checkout.head(), head)
        XCTAssertEqual(try checkout.uncommitted().files.count, 0)
    }
}
