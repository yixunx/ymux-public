import XCTest
@testable import YmuxCore

/// Finding an agent's reply to a review comment (#247): the review's sidebar item is marked
/// (#309; the goal's row before), and Comments puts replied threads first, newest reply first,
/// with a way to their place in the code.
final class ReviewRepliesTests: XCTestCase {
    private struct Setup {
        let c: Coordinator, lead: Session, goal: Goal, guide: ReviewGuide, repo: ReviewFixture, head: String, dir: URL
        var firstStep: String { guide.latest!.steps[0].id }
        var secondStep: String { guide.latest!.steps[1].id }
        func cleanUp() { try? FileManager.default.removeItem(at: repo.root); try? FileManager.default.removeItem(at: dir) }
        func page(_ comments: [ReviewComment]) -> ReviewPresentation {
            var shown = guide; shown.comments = comments
            return ReviewPresentation(guide: shown, source: ReviewSource.load(shown, version: nil))
        }
    }

    /// A guide of two steps: Sources/Store.swift first, everything else second.
    @MainActor private func setup() async throws -> Setup {
        let (repo, review, base, head) = try ReviewFixture.feature()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-data-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Replies"])
        _ = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"])
        let diff = try review.diff(base: base, head: head)
        let inStore = Set(diff.files.filter { $0.path == "Sources/Store.swift" }.flatMap(\.units))
        let store = diff.units.filter { inStore.contains($0.number) }.map(\.label), others = diff.units.filter { !inStore.contains($0.number) }.map(\.label)
        let result = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: [
            "goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "s",
            "steps": [["title": "Store", "explanation": "x", "units": store], ["title": "Others", "explanation": "y", "units": others]],
        ])
        let saved = try XCTUnwrap(result as? Object)
        c.state.goals?[0].unseenUpdateAt = nil; c.state.goals?[0].unseenReplyAt = nil; c.state.goals?[0].reviewGuides?[0].unseenAt = nil
        return Setup(c: c, lead: lead, goal: goal, guide: try XCTUnwrap(c.reviewGuide(string(saved["guide_id"]))), repo: repo, head: head, dir: dir)
    }

    private func thread(_ id: String, step: String? = nil, anchor: ReviewAnchor? = nil, at seconds: TimeInterval = 0, replies: [(author: String, seconds: TimeInterval)] = []) -> ReviewComment {
        var comment = ReviewComment(version: 1, stepID: step, anchor: anchor, authorID: "human", body: "Comment " + id, createdAt: Date(timeIntervalSince1970: seconds))
        comment.id = id
        comment.replies = replies.map { ReviewReply(authorID: $0.author, body: "Reply", createdAt: Date(timeIntervalSince1970: $0.seconds)) }
        return comment
    }
    private func storeLine(_ head: String) -> ReviewAnchor { ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 5, end: 6, head: head, lines: ["store 5 changed", "store inserted"]) }

    // MARK: Telling the reviewer a reply arrived

    @MainActor func testAnAgentReplyMarksTheReviewUntilItIsSeen() async throws {
        let s = try await setup(); defer { s.cleanUp() }
        func goal() -> Goal { s.c.state.goals![0] }
        func review() -> SidebarReview? { s.c.projection.applyIfStale(); return s.c.projection.reviews[s.goal.id]?.first }
        func unseen() -> Bool { review()?.unseen == true }
        func goalUnseen() -> Bool { s.c.projection.applyIfStale(); return s.c.projection.goals[s.goal.id]?.unseenUpdate == true }
        func reply(_ id: String, asks: Bool = false) async throws { _ = try await s.c.reviewTool("ymux_reply_review_comment", manager: s.lead, args: ["comment_id": id, "text": "Because.", "asks_user": asks]) }
        let first = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: s.firstStep, anchor: nil, text: "Why?")
        XCTAssertFalse(unseen(), "the reviewer's own comment marks nothing")
        let revision = goal().revision

        try await reply(first.id)
        XCTAssertNotNil(goal().reviewGuides?[0].unseenAt); XCTAssertTrue(unseen(), "the review's row reads it")
        XCTAssertFalse(goalUnseen(), "the goal's row is for its discussion (#309)")
        XCTAssertEqual(goal().unseenReplyAt, goal().reviewGuides?[0].unseenAt, "the goal's mark, for the phone and older Macs, follows the review's")
        XCTAssertTrue(s.c.projection.matchesModel)
        XCTAssertEqual(goal().revision, revision, "only the reading position changed, so agents see nothing new")
        XCTAssertEqual(goal().ledgerEntries?.contains { $0.body.contains("Because.") }, false, "the reply isn't copied into the discussion")

        // The goal's discussion on screen, where the reply isn't, leaves the mark.
        s.c.ui.viewedGoalID = s.goal.id
        XCTAssertTrue(unseen(), "the reply isn't in the discussion")
        s.c.ui.viewedGoalID = nil
        // Coming to the review clears it, and replies then arrive seen.
        s.c.ui.viewedReviewGuideID = s.guide.id
        XCTAssertFalse(unseen(), "looking at the review clears it")
        XCTAssertNil(goal().unseenReplyAt)
        try await s.c.replyToReviewComment(guideID: s.guide.id, commentID: first.id, text: "And then?")
        XCTAssertFalse(unseen(), "the reviewer's own reply marks nothing")
        try await reply(first.id)
        XCTAssertFalse(unseen(), "a reply to the review on screen marks nothing")

        // Another review in view, then a question: marked.
        s.c.ui.viewedReviewGuideID = "another-guide"
        try await s.c.replyToReviewComment(guideID: s.guide.id, commentID: first.id, text: "Next?")
        try await reply(first.id, asks: true)
        XCTAssertTrue(unseen(), "a question marks it too")
        s.c.markReviewGuideSeen(s.guide.id)
        XCTAssertFalse(unseen(), "Mark as Read clears it from the row's menu")
        try await s.c.replyToReviewComment(guideID: s.guide.id, commentID: first.id, text: "Last?")
        try await reply(first.id)
        XCTAssertTrue(unseen())
        s.c.markGoalRepliesSeen(s.goal.id)
        XCTAssertFalse(unseen(), "a Mac before #309 marks all of the goal's reviews seen at once")
        XCTAssertNil(goal().unseenReplyAt)
    }

    /// A post is read in the discussion and a reply on the review's page: looking at one leaves the other's mark.
    @MainActor func testPostAndReplyMarksClearOnTheirOwnItems() async throws {
        let s = try await setup(); defer { s.cleanUp() }
        func goalUnseen() -> Bool { s.c.projection.applyIfStale(); return s.c.projection.goals[s.goal.id]?.unseenUpdate == true }
        func reviewUnseen() -> Bool { s.c.projection.applyIfStale(); return s.c.projection.reviews[s.goal.id]?.first?.unseen == true }
        let comment = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: s.firstStep, anchor: nil, text: "Why?")
        let revision = s.c.state.goals![0].revision
        _ = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": s.goal.id, "expected_revision": revision, "ledger_message": "A post"])
        XCTAssertNotNil(s.c.state.goals![0].unseenUpdateAt)
        XCTAssertTrue(goalUnseen()); XCTAssertFalse(reviewUnseen(), "a post marks the goal's row only")
        s.c.ui.viewedReviewGuideID = s.guide.id
        XCTAssertTrue(goalUnseen(), "the review doesn't show the post")
        s.c.ui.viewedGoalID = s.goal.id
        XCTAssertFalse(goalUnseen(), "the discussion does")
        s.c.ui.viewedGoalID = nil; s.c.ui.viewedReviewGuideID = nil
        _ = try await s.c.reviewTool("ymux_reply_review_comment", manager: s.lead, args: ["comment_id": comment.id, "text": "Because.", "asks_user": false])
        s.c.ui.viewedGoalID = s.goal.id
        XCTAssertTrue(reviewUnseen(), "the discussion doesn't show the reply")
        XCTAssertFalse(goalUnseen())
    }

    @MainActor func testTheRowCountsRepliedThreads() async throws {
        let s = try await setup(); defer { s.cleanUp() }
        XCTAssertEqual(s.page([]).commentsRowTitle(unsent: 0), "Comments (0)")
        var asked = thread("asked", replies: [("lead", 1)]); asked.replies[0].asksUser = true
        var resolved = thread("resolved", replies: [("lead", 1)]); resolved.resolvedAt = Date()
        let page = s.page([asked, thread("a", replies: [("lead", 1)]), thread("b", replies: [("lead", 2)]), thread("waiting"), thread("answered", replies: [("lead", 1), ("human", 2)]), resolved])
        XCTAssertEqual(page.commentsRowTitle(unsent: 1), "Comments (6) · 1 for you · 2 replied · 2 waiting · 1 not sent", "a thread leaves the count once answered or resolved")
    }

    // MARK: The Comments page

    @MainActor func testRepliedThreadsComeAfterQuestionsWithTheLatestReplyFirst() async throws {
        let s = try await setup(); defer { s.cleanUp() }
        var asked = thread("asked", replies: [("lead", 5)]); asked.replies[0].asksUser = true
        var agent = thread("agent"); agent.authorID = "lead"
        var resolved = thread("resolved", replies: [("lead", 9)]); resolved.resolvedAt = Date()
        // Written first but answered last, so creation order would put it second.
        let html = ReviewPage.comments(s.page([resolved, thread("waiting"), agent, thread("written-second", at: 2, replies: [("lead", 3)]), thread("written-first", at: 1, replies: [("lead", 7)]), asked]))
        let order = ["Questions for you", "comment-asked", "Replied · 2", "comment-written-first", "comment-written-second", "From the agent", "comment-agent", "Waiting for the agent", "comment-waiting", "Resolved", "comment-resolved"]
        let positions = try order.map { try XCTUnwrap(html.range(of: $0)?.lowerBound, $0) }
        XCTAssertEqual(positions, positions.sorted(), "groups and threads in the order the reviewer needs them")
    }

    @MainActor func testAThreadMovesWhenAnsweredAndComesBackOnTheNextReply() async throws {
        let s = try await setup(); defer { s.cleanUp() }
        let older = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: s.firstStep, anchor: nil, text: "Older", now: Date(timeIntervalSince1970: 100))
        let newer = try await s.c.postReviewComment(guideID: s.guide.id, version: 1, stepID: s.secondStep, anchor: nil, text: "Newer", now: Date(timeIntervalSince1970: 101))
        func reply(_ id: String, _ seconds: TimeInterval) async throws { _ = try await s.c.replyReviewCommentTool(manager: s.lead, args: ["comment_id": id, "text": "Reply", "asks_user": false], now: Date(timeIntervalSince1970: seconds)) }
        func replied() throws -> [String] {
            let guide = try XCTUnwrap(s.c.reviewGuide(s.guide.id))
            let html = ReviewPage.comments(ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil)))
            guard let start = html.range(of: "Replied ·") else { return [] }
            let group = html[start.upperBound...], end = group.range(of: "<h3>")?.lowerBound ?? group.endIndex
            return [older.id, newer.id].compactMap { id in group[..<end].range(of: "comment-" + id).map { (id, $0.lowerBound) } }.sorted { $0.1 < $1.1 }.map(\.0)
        }
        try await reply(older.id, 200); try await reply(newer.id, 201)
        XCTAssertEqual(try replied(), [newer.id, older.id])
        try await s.c.replyToReviewComment(guideID: s.guide.id, commentID: newer.id, text: "More", now: Date(timeIntervalSince1970: 202))
        XCTAssertEqual(try replied(), [older.id], "answered, it waits for the agent")
        try await reply(newer.id, 203)
        XCTAssertEqual(try replied(), [newer.id, older.id])
        try await reply(older.id, 204)
        XCTAssertEqual(try replied(), [older.id, newer.id], "the next reply brings it back to the top")
        try s.c.setReviewCommentResolved(guideID: s.guide.id, commentID: older.id, resolved: true)
        XCTAssertEqual(try replied(), [newer.id], "resolved, it leaves")
    }

    @MainActor func testEachLineThreadShowsItsLinesInComments() async throws {
        let s = try await setup(); defer { s.cleanUp() }
        let removed = ReviewAnchor(file: "Sources/Store.swift", side: "old", start: 5, end: 5, head: s.head, lines: ["store 5"])
        var folded = thread("folded", step: s.firstStep, anchor: ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 1, end: 1, head: s.head, lines: ["store 1 folded line"]), replies: [("lead", 1)])
        folded.resolvedAt = Date()
        let html = ReviewPage.comments(s.page([thread("line", step: s.firstStep, anchor: storeLine(s.head), replies: [("lead", 1)]), thread("removed", step: s.firstStep, anchor: removed), thread("step", step: s.firstStep), folded]))
        XCTAssertTrue(html.contains("<pre class=\"quoted\">store 5 changed\nstore inserted</pre>"), html)
        XCTAssertTrue(html.contains("<pre class=\"quoted\">store 5</pre>"), "removed lines too")
        XCTAssertEqual(html.components(separatedBy: "<pre class=\"quoted\">").count - 1, 2, "a step comment has no lines, and a folded thread stays one line")
        XCTAssertFalse(html.contains("store 1 folded line"))
    }

    // MARK: From Comments to the thread's place

    /// Every link goes to a page that really has the thread.
    @MainActor func testAPlaceLinksToAPageThatShowsTheThread() async throws {
        let s = try await setup(); defer { s.cleanUp() }
        let gone = ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 5, end: 5, head: s.head, lines: ["a line no version has"])
        let onlyAnother = thread("removed-step", step: "no-such-step", anchor: storeLine(s.head))
        let comments = [thread("summary"), thread("whole", step: s.secondStep), thread("line", step: s.firstStep, anchor: storeLine(s.head)), thread("no-step", anchor: storeLine(s.head)),
                        thread("outdated", step: s.firstStep, anchor: gone), thread("lost", anchor: gone), thread("gone-step", step: "no-such-step"), onlyAnother]
        let page = s.page(comments)
        var views: [String: ReviewView?] = [:]
        for placed in page.comments { views[placed.comment.id] = page.view(showing: placed) }
        XCTAssertEqual(views["summary"], .summary)
        XCTAssertEqual(views["whole"], .step(s.secondStep))
        XCTAssertEqual(views["line"], .step(s.firstStep))
        XCTAssertEqual(views["no-step"], .step(s.firstStep), "a line comment on no step shows on the step changing its file")
        XCTAssertEqual(views["outdated"], .step(s.firstStep), "in the step's folded section")
        XCTAssertEqual(views["lost"], .some(nil), "an outdated comment on no step has no other page")
        XCTAssertEqual(views["gone-step"], .some(nil))
        XCTAssertEqual(views["removed-step"], .all, "its step is gone, but All files still shows the lines")

        let list = ReviewPage.comments(page)
        for placed in page.comments {
            let link = "ymux-review://thread?c=\(placed.comment.id)"
            guard let view = page.view(showing: placed) else {
                XCTAssertFalse(list.contains(link), placed.comment.id); continue
            }
            XCTAssertTrue(list.contains(link), placed.comment.id)
            var expansion = ReviewExpansion()
            if let path = placed.path, !placed.outdated { expansion.expanded.insert("file:" + path) }
            XCTAssertTrue(ReviewPage.html(page, view: view, expansion: expansion).contains("id=\"comment-\(placed.comment.id)\""), "\(placed.comment.id) isn't on \(view)")
        }
    }
}
