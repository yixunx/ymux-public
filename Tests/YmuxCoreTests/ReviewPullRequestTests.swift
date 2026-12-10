import XCTest
@testable import YmuxCore

/// #195: guided reviews of someone else's PR, with the lead's own comments,
/// and a Fetch that follows the PR's new and force-pushed commits.
final class ReviewPullRequestTests: XCTestCase {
    @MainActor private func coordinator() throws -> (Coordinator, URL, Session) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-pr-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        c.gitHubRunOverride = { _, _ in Data(#"{"state":"open","body":null}"#.utf8) }
        return (c, dir, lead)
    }

    @MainActor func testAgentCommentsJoinTheThreadsAndTheReviewerAdoptsOrDismissesThem() async throws {
        let (repo, review, _, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let (c, dir, lead) = try coordinator(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Review PR 7"])
        let listing = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]) as! Object
        XCTAssertTrue(string(listing["writing_guide"]).contains("Reviewing someone else's PR"))
        let base = string(listing["base"]), units = listing["units"] as! Int
        let edit = try review.diff(base: base, head: head).files.first { $0.path == "Sources/Store.swift" }!.units[0]
        let steps: [Object] = [["title": "Save the draft before Esc clears it", "explanation": "Store first.", "units": ["U\(edit)"]],
                               ["title": "Everything else", "explanation": "Rest.", "units": (1...units).filter { $0 != edit }.map { "U\($0)" }]]
        func save(_ comments: [Object], pr: String? = "https://GitHub.com/Owner/Repo/pull/7/files", revises: Int? = nil) async throws -> Object {
            var args: Object = ["goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "s", "least_certain": "l", "not_verified": "n",
                                "steps": revises == nil ? steps : [["previous_step": 1], ["previous_step": 2]], "comments": comments]
            if let pr { args["pull_request"] = pr }
            if let revises { args["revises"] = revises }
            return try await c.reviewTool("ymux_save_review_guide", manager: lead, args: args) as! Object
        }

        // Every bad comment is listed with the save's other problems, and nothing is saved.
        do {
            _ = try await save([["kind": "praise", "text": "Nice", "step": 1],
                                ["kind": "issue", "text": "x", "file": "README.md", "lines": "1"],
                                ["kind": "issue", "text": "x", "file": "Sources/Store.swift", "lines": "40-45"],
                                ["kind": "nit", "text": "x", "file": "Sources/Store.swift", "lines": "7", "side": "removed"],
                                ["kind": "question", "text": "x", "step": 9],
                                ["kind": "nit", "text": "x", "file": "Sources/Store.swift"]])
            XCTFail("bad comments must be rejected")
        } catch {
            let text = error.localizedDescription
            for expected in ["Comment 1: kind must be one of question, issue, nit", "Comment 2: README.md isn't changed in this diff", "Comment 3: Sources/Store.swift has no lines 40-45 at head",
                             "Comment 4: removed line 7 of Sources/Store.swift aren't all lines this diff removes", "Comment 5: there is no step 9", "Comment 6: a comment on a file needs lines"] {
                XCTAssertTrue(text.contains(expected), expected + " in: " + text)
            }
        }
        XCTAssertNil(c.state.goals?.first?.reviewGuides)
        do { _ = try await save([], pr: "https://example.com/not-a-pr"); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("pull_request must be the PR's link")) }

        let saved = try await save([["kind": "issue", "text": "A blank draft is saved too.", "file": "Sources/Store.swift", "lines": "5-6"],
                                    ["kind": "question", "text": "Why drop the old line?", "file": "Sources/Store.swift", "lines": "5", "side": "removed"],
                                    ["kind": "nit", "text": "The test names could say what they check.", "step": 2]])
        let id = string(saved["guide_id"])
        let guide = try XCTUnwrap(c.reviewGuide(id))
        XCTAssertEqual(guide.pullRequest, ReviewPullRequest(url: "https://github.com/owner/repo/pull/7", number: 7, remote: nil))
        XCTAssertTrue((saved["warnings"] as! [String]).contains { $0.contains("No remote of this checkout is the repository of https://github.com/owner/repo/pull/7") })
        XCTAssertEqual(guide.comments.count, 3)
        let (issue, question, nit) = (guide.comments[0], guide.comments[1], guide.comments[2])
        XCTAssertEqual(issue.authorID, lead.id); XCTAssertEqual(issue.kind, "issue"); XCTAssertEqual(issue.status, .agent)
        XCTAssertEqual(issue.anchor, ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 5, end: 6, head: head, lines: ["store 5 changed", "store inserted"]))
        let v1 = guide.latest!
        XCTAssertEqual(issue.stepID, v1.steps[0].id, "a line comment belongs to the step holding its lines")
        XCTAssertEqual(question.anchor?.side, "old"); XCTAssertEqual(question.anchor?.lines, ["store 5"]); XCTAssertEqual(question.stepID, v1.steps[0].id)
        XCTAssertNil(nit.anchor); XCTAssertEqual(nit.stepID, v1.steps[1].id)
        XCTAssertEqual(saved["comments"] as? [String], guide.comments.map(\.id))
        XCTAssertNil(c.state.supervisorUpdates?.last { $0.kind.hasPrefix("Review") }, "the lead's own comments aren't messages to it")

        // The page shows them with their kind, and the reviewer can adopt or dismiss them.
        let page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(page.steps[0].openComments, 2, "agent comments count as open on their step")
        let html = ReviewPage.comments(page)
        XCTAssertTrue(html.contains("<h3>From the agent · 3</h3>"), html)
        XCTAssertTrue(html.contains("<span class=\"pill kind issue\">Issue</span>") && html.contains("<span class=\"pill kind nit\">Nit</span>"))
        XCTAssertTrue(html.contains("ymux-review://adopt?") && html.contains("ymux-review://dismiss?"))
        try c.setReviewCommentAdopted(guideID: id, commentID: issue.id, adopted: true)
        XCTAssertNotNil(c.reviewGuide(id)?.comment(issue.id)?.adoptedAt); XCTAssertEqual(c.reviewGuide(id)?.comment(issue.id)?.status, .agent)
        try c.dismissReviewComment(guideID: id, commentID: nit.id)
        var dismissed = try XCTUnwrap(c.reviewGuide(id)?.comment(nit.id))
        XCTAssertEqual(dismissed.status, .resolved); XCTAssertNotNil(dismissed.dismissedAt)
        let after = ReviewPage.comments(ReviewPresentation(guide: c.reviewGuide(id)!, source: page.source))
        XCTAssertTrue(after.contains("<span class=\"pill adopted\">Adopted</span>") && after.contains(">Dismissed</span>") && after.contains("ymux-review://adopt?c=\(issue.id)&amp;on=0"), after)
        try c.setReviewCommentResolved(guideID: id, commentID: nit.id, resolved: false)
        dismissed = try XCTUnwrap(c.reviewGuide(id)?.comment(nit.id))
        XCTAssertNil(dismissed.dismissedAt); XCTAssertEqual(dismissed.status, .agent, "reopening takes the dismissal back")
        // The reviewer's own comments can't be adopted.
        let mine = try await c.postReviewComment(guideID: id, version: 1, stepID: nil, anchor: nil, text: "Overall fine")
        XCTAssertThrowsError(try c.setReviewCommentAdopted(guideID: id, commentID: mine.id, adopted: true))

        // The reviewer answers the lead's issue: its conversation has the comment, so only the reply arrives.
        try await c.replyToReviewComment(guideID: id, commentID: issue.id, text: "Agreed, ask them to trim first")
        XCTAssertEqual(c.reviewGuide(id)?.comment(issue.id)?.status, .open)
        let reply = try XCTUnwrap(c.state.supervisorUpdates?.last)
        let block = try XCTUnwrap(c.reviewBlocks([reply], reader: c.state.sessions[0])[reply.id]?.text)
        XCTAssertTrue(block.hasPrefix("<review_reply comment_id=\"\(issue.id)\" file=\"Sources/Store.swift\" lines=\"5-6\" original_comment=\"A blank draft is saved too.\">"), block)
        // A conversation without it gets the recap, the PR, and the comment as its own.
        let fresh = Coordinator.reviewCommentMessage(guide: c.reviewGuide(id)!, version: v1, comment: c.reviewGuide(id)!.comment(issue.id)!, reply: c.reviewGuide(id)!.comment(issue.id)!.replies.last,
                                                     location: "", recipient: lead.id).text
        XCTAssertTrue(fresh.contains("pull_request=\"https://github.com/owner/repo/pull/7\"") && fresh.contains("your_comment_kind=\"issue\""), fresh)
        XCTAssertTrue(fresh.contains("<thread>\nYou: A blank draft is saved too.\n</thread>"), fresh)
        // The lead answers in the thread.
        _ = try await c.reviewTool("ymux_reply_review_comment", manager: lead, args: ["comment_id": issue.id, "text": "I'll leave it to the author.", "asks_user": false])
        XCTAssertEqual(c.reviewGuide(id)?.comment(issue.id)?.status, .replied)

        // The next listing names the PR and the comments already there; a revision keeps the PR and adds new comments.
        let again = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]) as! Object
        let latest = try XCTUnwrap(again["latest_guide"] as? Object)
        XCTAssertEqual(latest["pull_request"] as? String, "https://github.com/owner/repo/pull/7")
        let listed = try XCTUnwrap(latest["agent_comments"] as? [Object])
        XCTAssertEqual(listed.map { string($0["comment_id"]) }, [issue.id, question.id, nit.id])
        XCTAssertEqual(listed.map { string($0["status"]) }, ["replied", "agent", "agent"])
        XCTAssertEqual(listed[0]["adopted"] as? Bool, true); XCTAssertEqual(listed[1]["side"] as? String, "removed")
        let v2 = try await save([["kind": "nit", "text": "Another one", "file": "Sources/Draft.swift", "lines": "2"]], pr: nil, revises: 1)
        XCTAssertEqual(v2["version"] as? Int, 2)
        XCTAssertEqual(c.reviewGuide(id)?.pullRequest?.number, 7)
        XCTAssertEqual(c.reviewGuide(id)?.comments.last?.version, 2)
        XCTAssertEqual(c.reviewGuide(id)?.comments.count, 5)

        // Everything survives a restart.
        c.flushSaves()
        let snapshot = try Store.readOnlySnapshot(dir.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(snapshot.goals?.first?.reviewGuides, c.state.goals?.first?.reviewGuides)
    }

    func testPullRequestLinksAndRemotes() throws {
        XCTAssertEqual(ReviewPullRequest.parse(" https://github.com/Owner/Repo/pull/12#discussion "), ReviewPullRequest(url: "https://github.com/owner/repo/pull/12", number: 12))
        XCTAssertNil(ReviewPullRequest.parse("http://github.com/o/r/pull/1"))
        XCTAssertNil(ReviewPullRequest.parse("https://github.com/o/r/issues/1"))
        let (repo, review, _, _) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        try repo.git(["remote", "add", "fork", "https://github.com/someone/other.git"])
        try repo.git(["remote", "add", "gh", "git@github.com:Owner/Repo.git"])
        XCTAssertEqual(review.remote(for: try XCTUnwrap(ReviewPullRequest.parse("https://github.com/owner/repo/pull/3")?.repository)), "gh")
        XCTAssertNil(review.remote(for: GitRepository(host: "github.com", owner: "nobody", name: "repo")))
    }

    /// A PR on a local "GitHub": the author pushes to refs/pull/7/head, and the
    /// reviewer's detached worktree follows it on Fetch, through a force-push and
    /// the commit the guide was written for being pruned.
    func testFetchFollowsThePullRequestThroughAForcePush() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-prfetch-" + UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let hub = ReviewFixture(root: root.appendingPathComponent("hub.git")), author = ReviewFixture(root: root.appendingPathComponent("author"))
        let reviewer = ReviewFixture(root: root.appendingPathComponent("reviewer")), tree = ReviewFixture(root: root.appendingPathComponent("pr-7"))
        for folder in [hub, author] { try FileManager.default.createDirectory(at: folder.root, withIntermediateDirectories: true) }
        try hub.git(["init", "-q", "--bare", "-b", "main"])
        try author.git(["init", "-q", "-b", "main"])
        try author.git(["remote", "add", "origin", hub.root.path])
        try author.write("App.swift", ReviewFixture.lines("app", 20))
        try author.commit("base")
        try author.git(["push", "-q", "origin", "main"])
        try author.git(["checkout", "-q", "-b", "feature"])
        try author.write("App.swift", ReviewFixture.lines("app", 20).replacingOccurrences(of: "app 3\n", with: "app 3 changed\n"))
        let head1 = try author.commit("first")
        try author.git(["push", "-q", "origin", "+feature:refs/pull/7/head"])

        // The lead's setup, as its instructions say.
        try ReviewFixture(root: root).git(["clone", "-q", hub.root.path, reviewer.root.path])
        try reviewer.git(["fetch", "-q", "origin", "pull/7/head"])
        try reviewer.git(["worktree", "add", "-q", "--detach", tree.root.path, "FETCH_HEAD"])
        let checkout = try ReviewRepository.open(tree.root.path)
        XCTAssertEqual(checkout.head(), head1)
        let base = try checkout.mergeBase(checkout.commit("origin/main"), head1), diff = try checkout.diff(base: base, head: head1)
        let saved = try ReviewGuides.resolve([ReviewStepInput(title: "Change app 3", explanation: "x", units: ["U1"])], diff: diff, previous: nil, summary: "s", leastCertain: "l", notVerified: "n", headLines: { _ in nil })
        var version = ReviewGuideVersion(number: 1, base: base, baseRef: "origin/main", head: head1, branch: nil, summary: "s", leastCertain: "l", notVerified: "n", steps: saved.steps, authorID: "lead")
        version.unitKeys = diff.units.map(\.key)
        var guide = ReviewGuide(goalID: "g", worktree: checkout.path)
        guide.versions = [version]
        guide.pullRequest = ReviewPullRequest(url: "https://github.com/owner/repo/pull/7", number: 7, remote: "origin")

        XCTAssertEqual(try guide.fetch(), "PR #7 has no commits that aren't in this checkout (head \(head1.prefix(7))).")
        // The author pushes a commit: Fetch moves the checkout, and the page counts it.
        try author.write("Other.swift", "other\n")
        let head2 = try author.commit("second")
        try author.git(["push", "-q", "origin", "+feature:refs/pull/7/head"])
        XCTAssertEqual(try guide.fetch(), "PR #7 has 1 new commit; the checkout moved from \(head1.prefix(7)) to \(head2.prefix(7)).")
        XCTAssertEqual(checkout.head(), head2)
        var page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(page.source.head, head1, "the page stays on the version's head (#194)")
        XCTAssertEqual(page.source.commitsSince, 1); XCTAssertFalse(page.source.rewritten)
        XCTAssertTrue(page.behindText?.hasPrefix("1 commit since guide v1") == true, page.behindText ?? "")

        // A force-push (amend) rewrites the PR. The checkout was at the PR head the last Fetch read, so it follows.
        try author.write("Other.swift", "other, amended\n")
        try author.git(["commit", "-q", "-a", "--amend", "-m", "second, amended"])
        let head3 = try author.git(["rev-parse", "HEAD"])
        try author.git(["push", "-q", "origin", "+feature:refs/pull/7/head"])
        XCTAssertEqual(try guide.fetch(), "PR #7 was force-pushed or rebased; the checkout moved from \(head2.prefix(7)) to \(head3.prefix(7)).")
        page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(page.source.head, head1); XCTAssertFalse(page.source.rewritten, "head1 is still an ancestor of the amended commit")
        XCTAssertEqual(page.source.commitsSince, 1)

        // The author rewrites the first commit too: the history no longer descends from v1's head.
        try author.git(["reset", "-q", "--hard", "main"])
        try author.write("App.swift", ReviewFixture.lines("app", 20).replacingOccurrences(of: "app 3\n", with: "app 3 changed\n").replacingOccurrences(of: "app 9\n", with: "app 9 new\n"))
        let head4 = try author.commit("squashed")
        try author.git(["push", "-q", "origin", "+feature:refs/pull/7/head"])
        XCTAssertTrue(try guide.fetch().hasPrefix("PR #7 was force-pushed or rebased; the checkout moved"))
        XCTAssertEqual(checkout.head(), head4)
        page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertTrue(page.source.rewritten)
        XCTAssertTrue(page.behindText?.contains("history changed since guide v1") == true, page.behindText ?? "")
        XCTAssertTrue(page.updateDetail.first?.contains("no longer descends from it") == true)

        // Once the old commits are pruned, the latest version shows HEAD: app 3's change keeps its step, app 9's is unassigned.
        try reviewer.git(["reflog", "expire", "--expire=now", "--all"])
        try reviewer.git(["gc", "-q", "--prune=now"])
        XCTAssertThrowsError(try checkout.commit(head1))
        page = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(page.source.head, head4)
        XCTAssertTrue(page.source.notes.contains { $0.contains("is no longer in the checkout") }, page.source.notes.joined())
        XCTAssertNil(page.source.error)
        XCTAssertEqual(page.steps[0].lost, 0)
        XCTAssertEqual(page.assignment.unassigned.count, 1, "the new change to app 9")

        // Nothing is lost: a checkout with uncommitted changes, on a branch, or ahead of the PR isn't moved.
        try author.write("Third.swift", "third\n")
        let head5 = try author.commit("third")
        try author.git(["push", "-q", "origin", "+feature:refs/pull/7/head"])
        try tree.write("App.swift", "edited\n")
        XCTAssertTrue(try guide.fetch().hasSuffix("The checkout has uncommitted changes, so ymux didn't move it."))
        try tree.git(["checkout", "-q", "--", "App.swift"])
        try tree.git(["switch", "-q", "-c", "local"])
        XCTAssertTrue(try guide.fetch().contains("The checkout is on branch local, so ymux didn't move it"))
        try tree.git(["switch", "-q", "--detach", head5])
        try tree.write("Mine.swift", "mine\n")
        try tree.commit("local work")
        XCTAssertTrue(try guide.fetch().hasPrefix("This checkout has commits that PR #7 doesn't"))
    }
}
