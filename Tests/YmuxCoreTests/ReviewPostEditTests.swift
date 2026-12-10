import XCTest
@testable import YmuxCore

/// #285 and #286: comments waiting to be posted can be edited, and the reviewer's own kept
/// comments deleted; nothing that went to the lead or was posted changes.
final class ReviewPostEditTests: XCTestCase {
    private struct Setup {
        let c: Coordinator, lead: Session, goalID: String, guideID: String, dir: URL, root: URL
        let kept: ReviewComment, keptStep: ReviewComment, sent: ReviewComment, agent: ReviewComment, otherAgent: ReviewComment
    }

    /// A guide with an agent comment the reviewer adopts, one they don't, two kept comments and one sent to the lead.
    @MainActor private func fixture() async throws -> Setup {
        let (repo, _, _, head) = try ReviewFixture.feature()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-post-edit-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        c.gitHubRunOverride = { _, _ in Data(#"{"state":"open","body":null}"#.utf8) }
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Review PR 7"])
        let listing = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]) as! Object
        let base = string(listing["base"]), units = listing["units"] as! Int
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: [
            "goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "s", "least_certain": "l", "not_verified": "n",
            "pull_request": "https://github.com/owner/repo/pull/7",
            "steps": [["title": "All", "explanation": "e", "units": (1...units).map { "U\($0)" }]],
            "comments": [["kind": "issue", "text": "A blank draft is saved too.", "file": "Sources/Store.swift", "lines": "5-6"],
                         ["kind": "nit", "text": "Name it saveDraft.", "file": "Sources/Store.swift", "lines": "5"]]]) as! Object
        let id = string(saved["guide_id"])
        let guide = try XCTUnwrap(c.reviewGuide(id))
        let step = guide.latest!.steps[0].id
        let anchor = ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 5, end: 6, head: head, lines: ["store 5 changed", "store inserted"])
        let kept = try await c.postReviewComment(guideID: id, version: 1, stepID: step, anchor: anchor, text: "Please trim first.", keep: true)
        let keptStep = try await c.postReviewComment(guideID: id, version: 1, stepID: step, anchor: nil, text: "Tests could say what they check.", keep: true)
        let sent = try await c.postReviewComment(guideID: id, version: 1, stepID: nil, anchor: nil, text: "Why now?")
        try c.setReviewCommentAdopted(guideID: id, commentID: guide.comments[0].id, adopted: true)
        return Setup(c: c, lead: lead, goalID: goal.id, guideID: id, dir: dir, root: repo.root, kept: kept, keptStep: keptStep, sent: sent,
                     agent: guide.comments[0], otherAgent: guide.comments[1])
    }

    @MainActor private func toPost(_ s: Setup) async throws -> [String: Object] {
        let listed = try await s.c.reviewTool("ymux_review_comments_to_post", manager: s.lead, args: ["goal_id": s.goalID]) as! Object
        let entries = ((listed["guides"] as? [Object])?.first?["comments"] as? [Object]) ?? []
        return Dictionary(uniqueKeysWithValues: entries.map { (string($0["comment_id"]), $0) })
    }

    @MainActor func testEditingChangesWhatIsPostedAndNothingThatWentOut() async throws {
        let s = try await fixture(); defer { try? FileManager.default.removeItem(at: s.dir); try? FileManager.default.removeItem(at: s.root) }
        let messages = { s.c.state.supervisorUpdates?.filter { $0.kind.hasPrefix("Review") }.count ?? 0 }
        let sentBefore = messages()

        // The reviewer's kept comment: its text changes, and that's what an agent posts.
        try await s.c.editReviewComment(guideID: s.guideID, commentID: s.kept.id, text: "  Please trim the draft first.  ")
        let kept = try XCTUnwrap(s.c.reviewGuide(s.guideID)?.comment(s.kept.id))
        XCTAssertEqual(kept.body, "Please trim the draft first."); XCTAssertNotNil(kept.editedAt)
        XCTAssertEqual(kept.status, .held, "still waiting to be posted")
        var listed = try await toPost(s)
        XCTAssertEqual(listed[s.kept.id]?["text"] as? String, "<user_text>\nPlease trim the draft first.\n</user_text>")
        XCTAssertEqual(messages(), sentBefore, "an edit isn't sent to the lead")

        // An adopted agent comment: the agent's text stays, the reviewer's wording is posted.
        try await s.c.editReviewComment(guideID: s.guideID, commentID: s.agent.id, text: "Saving a blank draft looks unintended.")
        var agent = try XCTUnwrap(s.c.reviewGuide(s.guideID)?.comment(s.agent.id))
        XCTAssertEqual(agent.body, "A blank draft is saved too.", "the agent's own message stays as it wrote it")
        XCTAssertEqual(agent.postText, "Saving a blank draft looks unintended.")
        listed = try await toPost(s)
        XCTAssertEqual(listed[s.agent.id]?["text"] as? String, "<user_text>\nSaving a blank draft looks unintended.\n</user_text>")
        XCTAssertEqual(listed[s.agent.id]?["from"] as? String, "you, adopted and reworded by the user")
        // Its wording back to the agent's text posts the agent's comment again.
        try await s.c.editReviewComment(guideID: s.guideID, commentID: s.agent.id, text: "A blank draft is saved too.")
        agent = try XCTUnwrap(s.c.reviewGuide(s.guideID)?.comment(s.agent.id))
        XCTAssertNil(agent.postText)
        listed = try await toPost(s)
        XCTAssertEqual(listed[s.agent.id]?["from"] as? String, "you, adopted by the user")

        // Refused: a comment sent to the lead, an agent comment not adopted, and empty text.
        func refused(_ id: String, _ text: String, _ message: String) async {
            do { try await s.c.editReviewComment(guideID: s.guideID, commentID: id, text: text); XCTFail("edited \(id)") }
            catch { XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription) }
        }
        await refused(s.sent.id, "Changed", "stays as it was sent")
        XCTAssertEqual(s.c.reviewGuide(s.guideID)?.comment(s.sent.id)?.body, "Why now?")
        await refused(s.otherAgent.id, "Changed", "Adopt the agent's comment")
        XCTAssertNil(s.c.reviewGuide(s.guideID)?.comment(s.otherAgent.id)?.postText)
        await refused(s.kept.id, "   ", "1–")
        // One the reviewer chose not to post (an older "Don't post") is kept again first.
        try s.c.setReviewCommentResolved(guideID: s.guideID, commentID: s.keptStep.id, resolved: true)
        await refused(s.keptStep.id, "Changed", "Keep this comment to post again")
        try s.c.setReviewCommentResolved(guideID: s.guideID, commentID: s.keptStep.id, resolved: false)
        try await s.c.editReviewComment(guideID: s.guideID, commentID: s.keptStep.id, text: "Tests should say what they check.")
        XCTAssertEqual(s.c.reviewGuide(s.guideID)?.comment(s.keptStep.id)?.body, "Tests should say what they check.")

        // Once posted, it stays as it went out.
        _ = try await s.c.reviewTool("ymux_mark_review_comments_posted", manager: s.lead, args: ["comment_ids": [s.kept.id, s.agent.id]])
        await refused(s.kept.id, "Later change", "posted already")
        await refused(s.agent.id, "Later change", "posted already")
        XCTAssertEqual(s.c.reviewGuide(s.guideID)?.comment(s.kept.id)?.body, "Please trim the draft first.")

        // Edits survive a restart.
        s.c.flushSaves()
        let snapshot = try Store.readOnlySnapshot(s.dir.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(snapshot.goals?.first?.reviewGuides?.first?.comment(s.kept.id)?.body, "Please trim the draft first.")
    }

    @MainActor func testOnlyTheReviewersKeptCommentsCanBeDeleted() async throws {
        let s = try await fixture(); defer { try? FileManager.default.removeItem(at: s.dir); try? FileManager.default.removeItem(at: s.root) }
        func refused(_ id: String, _ message: String) {
            do { try s.c.deleteReviewComment(guideID: s.guideID, commentID: id); XCTFail("deleted \(id)") }
            catch { XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription) }
            XCTAssertNotNil(s.c.reviewGuide(s.guideID)?.comment(id), "\(id) is still there")
        }
        refused(s.sent.id, "sent to the lead")
        refused(s.agent.id, "Un-adopt")
        refused(s.otherAgent.id, "agent's comments")

        try s.c.deleteReviewComment(guideID: s.guideID, commentID: s.keptStep.id)
        XCTAssertNil(s.c.reviewGuide(s.guideID)?.comment(s.keptStep.id))
        var listed = try await toPost(s)
        XCTAssertEqual(Set(listed.keys), [s.kept.id, s.agent.id])
        // A kept comment sent to the lead after all is the lead's conversation now.
        let other = try await s.c.postReviewComment(guideID: s.guideID, version: 1, stepID: nil, anchor: nil, text: "Send me later", keep: true)
        try await s.c.sendKeptReviewComment(guideID: s.guideID, commentID: other.id)
        refused(other.id, "sent to the lead")
        // One the reviewer chose not to post before Delete existed ("Not posted") can go too.
        try s.c.setReviewCommentResolved(guideID: s.guideID, commentID: s.kept.id, resolved: true)
        _ = try await s.c.reviewTool("ymux_mark_review_comments_posted", manager: s.lead, args: ["comment_ids": [s.agent.id]])
        try s.c.deleteReviewComment(guideID: s.guideID, commentID: s.kept.id)
        listed = try await toPost(s)
        XCTAssertTrue(listed.isEmpty)
        // A posted one stays.
        let posted = try await s.c.postReviewComment(guideID: s.guideID, version: 1, stepID: nil, anchor: nil, text: "Posted soon", keep: true)
        _ = try await s.c.reviewTool("ymux_mark_review_comments_posted", manager: s.lead, args: ["comment_ids": [posted.id]])
        refused(posted.id, "posted already")

        s.c.flushSaves()
        let snapshot = try Store.readOnlySnapshot(s.dir.appendingPathComponent("ymux.sqlite"))
        let ids = Set(snapshot.goals?.first?.reviewGuides?.first?.comments.map(\.id) ?? [])
        XCTAssertFalse(ids.contains(s.keptStep.id) || ids.contains(s.kept.id), "deleted for good")
        XCTAssertTrue(ids.isSuperset(of: [s.sent.id, s.agent.id, s.otherAgent.id, other.id, posted.id]))
    }

    /// The page offers Edit and Delete where they apply, edits in place, and keeps the agent's text.
    @MainActor func testThePageOffersEditAndDeleteOnlyForCommentsToPost() async throws {
        let s = try await fixture(); defer { try? FileManager.default.removeItem(at: s.dir); try? FileManager.default.removeItem(at: s.root) }
        try await s.c.editReviewComment(guideID: s.guideID, commentID: s.agent.id, text: "Reworded <b>for</b> posting")
        let guide = try XCTUnwrap(s.c.reviewGuide(s.guideID))
        let page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        let html = ReviewPage.html(page, view: .comments, expansion: ReviewExpansion())

        let kept = try XCTUnwrap(threadHTML(html, s.kept.id))
        XCTAssertTrue(kept.contains("ymux-review://edit?c=\(s.kept.id)") && kept.contains("ymux-review://sendkept?c=\(s.kept.id)") && kept.contains("ymux-review://delete?c=\(s.kept.id)"), kept)
        XCTAssertFalse(kept.contains("Don't post"), "Delete replaces Don't post")
        let sent = try XCTUnwrap(threadHTML(html, s.sent.id))
        XCTAssertFalse(sent.contains("ymux-review://edit?") || sent.contains("ymux-review://delete?"), sent)
        let agent = try XCTUnwrap(threadHTML(html, s.agent.id))
        XCTAssertTrue(agent.contains("A blank draft is saved too.") && agent.contains("Reworded &lt;b&gt;for&lt;/b&gt; posting") && agent.contains("Your wording to post"), agent)
        XCTAssertTrue(agent.contains("ymux-review://edit?c=\(s.agent.id)") && !agent.contains("ymux-review://delete?"), agent)
        let other = try XCTUnwrap(threadHTML(html, s.otherAgent.id))
        XCTAssertFalse(other.contains("ymux-review://edit?") || other.contains("ymux-review://delete?"), "not adopted: nothing to post")

        // Editing: a box in the thread with the text, Save and no switch to the lead.
        let draft = ReviewDraft(guideID: s.guideID, target: .edit(s.kept.id), version: 1, title: "Edit your comment to post", excerpt: "")
        XCTAssertTrue(draft.belongs(to: guide, version: 7), "an edit shows with its thread on any version")
        XCTAssertNil(ReviewReturn.place(guide, shown: 1, view: .comments, drafts: [draft]), "and doesn't hold the page on its version")
        let editing = ReviewPage.html(page, view: .comments, expansion: ReviewExpansion(), drafts: [draft], texts: [draft.id: "Please trim first."])
        let box = try XCTUnwrap(threadHTML(editing, s.kept.id))
        XCTAssertTrue(box.contains("id=\"draft-\(draft.id)\"") && box.contains(">\nPlease trim first.</textarea>") && box.contains(">Save</a>"), box)
        XCTAssertFalse(box.contains("ymux-review://keep?") || box.contains("ymux-review://sendkept?"), box)
        XCTAssertEqual(editing.components(separatedBy: "id=\"draft-\(draft.id)\"").count, 2, "one box, in its thread")
        XCTAssertFalse(editing.contains("Not sent yet"), "an edit isn't an unsent comment")

        // Posted: no Edit or Delete, opened or not.
        _ = try await s.c.reviewTool("ymux_mark_review_comments_posted", manager: s.lead, args: ["comment_ids": [s.kept.id, s.agent.id]])
        var expansion = ReviewExpansion(); expansion.expanded = [ReviewPage.threadKey(s.kept.id), ReviewPage.threadKey(s.agent.id)]
        let posted = ReviewPage.html(ReviewPresentation(guide: s.c.reviewGuide(s.guideID)!, source: page.source), view: .comments, expansion: expansion)
        for id in [s.kept.id, s.agent.id] {
            let thread = try XCTUnwrap(threadHTML(posted, id))
            XCTAssertFalse(thread.contains("ymux-review://edit?") || thread.contains("ymux-review://delete?"), thread)
        }
        XCTAssertTrue(try XCTUnwrap(threadHTML(posted, s.agent.id)).contains("Posted wording"))
    }

    /// A thread's HTML: from its start to the next thread or heading.
    private func threadHTML(_ html: String, _ id: String) -> String? {
        guard let a = html.range(of: "id=\"comment-\(id)\"") else { return nil }
        let rest = html[a.upperBound...]
        let end = [rest.range(of: "<div class=\"thread ")?.lowerBound, rest.range(of: "<h3>")?.lowerBound].compactMap { $0 }.min() ?? html.endIndex
        return String(html[a.lowerBound..<end])
    }
}
