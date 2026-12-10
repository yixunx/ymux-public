import XCTest
@testable import YmuxCore

/// #212: the reviewer keeps comments to post later (for example on GitHub)
/// instead of sending them to the lead; an agent lists them, posts them its
/// own way, and marks them posted.
final class ReviewKeptCommentTests: XCTestCase {
    @MainActor func testKeptCommentsSkipTheLeadAndAnAgentListsAndMarksThemPosted() async throws {
        let (repo, review, _, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-kept-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        c.gitHubRunOverride = { _, _ in Data(#"{"state":"open","body":null}"#.utf8) }
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Review PR 7"])
        let listing = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]) as! Object
        let base = string(listing["base"]), units = listing["units"] as! Int
        let edit = try review.diff(base: base, head: head).files.first { $0.path == "Sources/Store.swift" }!.units[0]
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: [
            "goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "s", "least_certain": "l", "not_verified": "n",
            "pull_request": "https://github.com/owner/repo/pull/7",
            "steps": [["title": "Save first", "explanation": "e", "units": ["U\(edit)"]],
                      ["title": "Rest", "explanation": "e", "units": (1...units).filter { $0 != edit }.map { "U\($0)" }]],
            "comments": [["kind": "issue", "text": "A blank draft is saved too.", "file": "Sources/Store.swift", "lines": "5-6"]]]) as! Object
        let id = string(saved["guide_id"])
        var guide = try XCTUnwrap(c.reviewGuide(id))
        let v1 = guide.latest!, agentComment = guide.comments[0]
        let reviewMessages = { c.state.supervisorUpdates?.filter { $0.kind.hasPrefix("Review") }.count ?? 0 }

        // Kept comments are saved without a message to the lead; a sent one still goes.
        let anchor = ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 5, end: 6, head: head, lines: ["store 5 changed", "store inserted"])
        let line = try await c.postReviewComment(guideID: id, version: 1, stepID: v1.steps[0].id, anchor: anchor, text: "Please trim first.", keep: true)
        let step = try await c.postReviewComment(guideID: id, version: 1, stepID: v1.steps[1].id, anchor: nil, text: "Tests could say what they check.", keep: true)
        XCTAssertEqual(reviewMessages(), 0, "kept comments aren't sent to the lead")
        _ = try await c.postReviewComment(guideID: id, version: 1, stepID: nil, anchor: nil, text: "Why now?")
        XCTAssertEqual(reviewMessages(), 1)
        guide = try XCTUnwrap(c.reviewGuide(id))
        XCTAssertEqual(guide.comment(line.id)?.status, .held); XCTAssertEqual(guide.comment(line.id)?.held, true)
        XCTAssertEqual(guide.comment(step.id)?.status, .held)
        // They aren't open threads on their steps, and can't be replied to until sent.
        let page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(page.steps[0].openComments, 1, "only the agent's comment is open on step 1")
        XCTAssertEqual(page.steps[1].openComments, 0)
        do { try await c.replyToReviewComment(guideID: id, commentID: line.id, text: "more"); XCTFail("a kept comment takes no replies") }
        catch { XCTAssertTrue(error.localizedDescription.contains("send it to the agent first"), error.localizedDescription) }

        // The page: a "To post" thread with Edit, Send to agent and Delete (#285, #286), no Reply; a box with the switch on Keep.
        var keptDraft = ReviewDraft(guideID: id, target: .step(v1.steps[1].id), stepID: v1.steps[1].id, version: 1, title: "Comment on step 2", excerpt: "")
        keptDraft.keep = true
        let sentDraft = ReviewDraft(guideID: id, target: .summary, version: 1, title: "Comment on the summary", excerpt: "")
        let html = ReviewPage.html(page, view: .comments, expansion: ReviewExpansion(), drafts: [keptDraft, sentDraft])
        let thread = try XCTUnwrap(threadHTML(html, line.id))
        XCTAssertTrue(thread.contains("<span class=\"pill held\">To post</span>"), thread)
        XCTAssertTrue(thread.contains("ymux-review://sendkept?c=\(line.id)") && thread.contains("ymux-review://edit?c=\(line.id)") && thread.contains("ymux-review://delete?c=\(line.id)"), thread)
        XCTAssertFalse(thread.contains("ymux-review://reply?"), thread)
        XCTAssertTrue(html.contains("<h3>Kept to post · 2</h3>"), html)
        let keptBox = try XCTUnwrap(slice(html, from: "id=\"composer-\(keptDraft.id)\"", to: "</div></div>"))
        XCTAssertTrue(keptBox.contains("<span class=\"on\" aria-current=\"true\">Keep to post</span>") && keptBox.contains("ymux-review://keep?d=\(keptDraft.id)&amp;on=0"), keptBox)
        XCTAssertTrue(keptBox.contains(">Save</a>") && keptBox.contains("not sent to the lead"), keptBox)
        let sentBox = try XCTUnwrap(slice(html, from: "id=\"composer-\(sentDraft.id)\"", to: "</div></div>"))
        XCTAssertTrue(sentBox.contains("<span class=\"on\" aria-current=\"true\">Send to agent</span>") && sentBox.contains(">Comment</a>"), sentBox)

        // The agent lists what to post: the kept comments and the adopted agent comment.
        try c.setReviewCommentAdopted(guideID: id, commentID: agentComment.id, adopted: true)
        let toPost = try await c.reviewTool("ymux_review_comments_to_post", manager: lead, args: ["goal_id": goal.id]) as! Object
        XCTAssertEqual(toPost["count"] as? Int, 3)
        let listed = try XCTUnwrap((toPost["guides"] as? [Object])?.first)
        XCTAssertEqual(listed["pull_request"] as? String, "https://github.com/owner/repo/pull/7")
        XCTAssertEqual(listed["worktree"] as? String, repo.root.path)
        let entries = try XCTUnwrap(listed["comments"] as? [Object])
        XCTAssertEqual(Set(entries.map { string($0["comment_id"]) }), [agentComment.id, line.id, step.id])
        let lineEntry = try XCTUnwrap(entries.first { string($0["comment_id"]) == line.id })
        XCTAssertEqual(lineEntry["from"] as? String, "user")
        XCTAssertEqual(lineEntry["text"] as? String, "<user_text>\nPlease trim first.\n</user_text>")
        XCTAssertEqual(lineEntry["file"] as? String, "Sources/Store.swift"); XCTAssertEqual(lineEntry["side"] as? String, "new")
        XCTAssertEqual(lineEntry["start_line"] as? Int, 5); XCTAssertEqual(lineEntry["end_line"] as? Int, 6)
        XCTAssertEqual(lineEntry["commit"] as? String, head); XCTAssertEqual(lineEntry["quoted_lines"] as? [String], anchor.lines)
        let stepEntry = try XCTUnwrap(entries.first { string($0["comment_id"]) == step.id })
        XCTAssertEqual(stepEntry["step"] as? Int, 2); XCTAssertNil(stepEntry["file"])
        XCTAssertEqual(entries.first { string($0["comment_id"]) == agentComment.id }?["from"] as? String, "you, adopted by the user")
        // A worktree that isn't one of the goal's reviews is an error, not an empty list.
        do { _ = try await c.reviewTool("ymux_review_comments_to_post", manager: lead, args: ["goal_id": goal.id, "worktree": "/nowhere"]); XCTFail() } catch {}

        // Dropping a kept comment takes it off the list; reopening puts it back.
        try c.setReviewCommentResolved(guideID: id, commentID: step.id, resolved: true)
        let afterDrop = try await c.reviewTool("ymux_review_comments_to_post", manager: lead, args: ["goal_id": goal.id]) as! Object
        XCTAssertEqual(afterDrop["count"] as? Int, 2)
        let dropped = ReviewPage.html(ReviewPresentation(guide: c.reviewGuide(id)!, source: page.source), view: .comments, expansion: ReviewExpansion())
        XCTAssertTrue(dropped.contains("<span class=\"pill resolved\">Not posted</span>"), dropped)
        try c.setReviewCommentResolved(guideID: id, commentID: step.id, resolved: false)
        XCTAssertEqual(c.reviewGuide(id)?.comment(step.id)?.status, .held)

        // Marking is all or nothing: one bad ID marks none.
        do {
            _ = try await c.reviewTool("ymux_mark_review_comments_posted", manager: lead, args: ["comment_ids": [line.id, "missing"]])
            XCTFail("an unknown ID must reject the call")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Nothing was marked"), error.localizedDescription) }
        XCTAssertNil(c.reviewGuide(id)?.comment(line.id)?.postedAt)
        let sentID = try XCTUnwrap(c.reviewGuide(id)?.comments.first { $0.held == nil && !$0.isAgent }?.id)
        do { _ = try await c.reviewTool("ymux_mark_review_comments_posted", manager: lead, args: ["comment_ids": [sentID]]); XCTFail("a sent comment isn't one to post") } catch {}
        do { _ = try await c.reviewTool("ymux_mark_review_comments_posted", manager: lead, args: ["comment_ids": [line.id], "url": "javascript:alert(1)"]); XCTFail() } catch {}

        let review7 = "https://github.com/owner/repo/pull/7#pullrequestreview-1"
        let marked = try await c.reviewTool("ymux_mark_review_comments_posted", manager: lead, args: ["comment_ids": [line.id, step.id, agentComment.id], "url": review7]) as! Object
        XCTAssertEqual(marked["marked"] as? Int, 3)
        let again = try await c.reviewTool("ymux_mark_review_comments_posted", manager: lead, args: ["comment_ids": [line.id]]) as! Object
        XCTAssertEqual(again["marked"] as? Int, 0); XCTAssertEqual(again["already_posted"] as? Int, 1)
        let none = try await c.reviewTool("ymux_review_comments_to_post", manager: lead, args: ["goal_id": goal.id]) as! Object
        XCTAssertEqual(none["count"] as? Int, 0)
        let history = try await c.reviewTool("ymux_review_comments_to_post", manager: lead, args: ["goal_id": goal.id, "include_posted": true]) as! Object
        XCTAssertEqual(history["count"] as? Int, 3)
        XCTAssertEqual(((history["guides"] as? [Object])?.first?["comments"] as? [Object])?.first { string($0["comment_id"]) == line.id }?["posted_url"] as? String, review7)
        let posted = try XCTUnwrap(c.reviewGuide(id)?.comment(line.id))
        XCTAssertEqual(posted.status, .resolved); XCTAssertNotNil(posted.postedAt)
        let postedPage = ReviewPresentation(guide: c.reviewGuide(id)!, source: page.source)
        let folded = ReviewPage.html(postedPage, view: .comments, expansion: ReviewExpansion())
        XCTAssertTrue(try XCTUnwrap(threadHTML(folded, line.id)).contains("<span class=\"pill resolved\">Posted</span>"), folded)
        var expansion = ReviewExpansion(); expansion.expanded = [ReviewPage.threadKey(line.id)]
        let opened = ReviewPage.html(postedPage, view: .comments, expansion: expansion)
        XCTAssertTrue(opened.contains("<a class=\"pill posted\" href=\"\(review7)\""), opened)
        let openedThread = try XCTUnwrap(threadHTML(opened, line.id))
        XCTAssertFalse(openedThread.contains("ymux-review://reply?") || openedThread.contains("ymux-review://resolve?"), "a posted kept comment only folds again")

        // Everything survives a restart.
        c.flushSaves()
        let snapshot = try Store.readOnlySnapshot(dir.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(snapshot.goals?.first?.reviewGuides, c.state.goals?.first?.reviewGuides)
    }

    @MainActor func testSendingAKeptCommentToTheLeadAfterAll() async throws {
        let (repo, review, _, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-kept-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Own change"])
        let listing = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]) as! Object
        let base = string(listing["base"]), units = listing["units"] as! Int
        _ = review
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: [
            "goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "s", "least_certain": "l", "not_verified": "n",
            "steps": [["title": "All", "explanation": "e", "units": (1...units).map { "U\($0)" }]]]) as! Object
        let id = string(saved["guide_id"])
        let kept = try await c.postReviewComment(guideID: id, version: 1, stepID: nil, anchor: nil, text: "Post this later", keep: true)
        XCTAssertNil(c.state.supervisorUpdates?.last { $0.kind == "Review comment" })

        try await c.sendKeptReviewComment(guideID: id, commentID: kept.id)
        let comment = try XCTUnwrap(c.reviewGuide(id)?.comment(kept.id))
        XCTAssertNil(comment.held); XCTAssertEqual(comment.status, .open)
        let message = try XCTUnwrap(c.state.supervisorUpdates?.last { $0.kind == "Review comment" })
        XCTAssertEqual(message.review?.commentID, kept.id)
        XCTAssertTrue(message.detail.contains("Post this later"), message.detail)
        // It's an ordinary comment now: not on the list to post, and it can't be sent twice.
        let listed = try await c.reviewTool("ymux_review_comments_to_post", manager: lead, args: ["goal_id": goal.id]) as! Object
        XCTAssertEqual(listed["count"] as? Int, 0)
        do { try await c.sendKeptReviewComment(guideID: id, commentID: kept.id); XCTFail() } catch {}
    }

    /// The text from `start` to the first `end` after it.
    private func slice(_ html: String, from start: String, to end: String) -> String? {
        guard let a = html.range(of: start), let b = html.range(of: end, range: a.upperBound..<html.endIndex) else { return nil }
        return String(html[a.lowerBound..<b.upperBound])
    }

    /// A thread's HTML: from its start to the next thread or heading.
    private func threadHTML(_ html: String, _ id: String) -> String? {
        guard let a = html.range(of: "id=\"comment-\(id)\"") else { return nil }
        let rest = html[a.upperBound...]
        let end = [rest.range(of: "<div class=\"thread ")?.lowerBound, rest.range(of: "<h3>")?.lowerBound].compactMap { $0 }.min() ?? html.endIndex
        return String(html[a.lowerBound..<end])
    }

    @MainActor func testToolsAreInTheLeadCatalog() {
        let names = Set(Coordinator.tools.compactMap { $0["name"] as? String })
        XCTAssertTrue(names.isSuperset(of: ["ymux_review_comments_to_post", "ymux_mark_review_comments_posted"]))
    }
}
