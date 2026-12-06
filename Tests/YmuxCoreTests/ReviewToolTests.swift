import XCTest
@testable import YmuxCore

/// The guided-review tools, comment delivery and storage (#188).
final class ReviewToolTests: XCTestCase {
    @MainActor private func coordinator() throws -> (Coordinator, URL, Session) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-data-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        return (c, dir, lead)
    }

    /// #246: rewording the request to review the same guide posts nothing new, while a
    /// request that asks something new, or links another guide, still reaches the discussion.
    @MainActor func testRewordedReviewRequestAddsNoDiscussionEntry() throws {
        let (c, dir, lead) = try coordinator(); defer { try? FileManager.default.removeItem(at: dir) }
        var goal = try c.updateGoal(managerID: lead.id, args: ["title": "Drafts", "human_actions": ["Review [the guide](ymux://review?guide=AAA-1) (v1)"]])
        func update(_ args: Object) throws -> Int {
            let before = c.goalLedger(goal.id).count
            var full = args; full["goal_id"] = goal.id; full["expected_revision"] = goal.revision
            goal = try c.updateGoal(managerID: lead.id, args: full)
            return c.goalLedger(goal.id).count - before
        }
        XCTAssertEqual(try update(["human_actions": ["Review [the guide](ymux://review?guide=AAA-1) (v2, head abc)"]]), 0, "same guide, new wording")
        XCTAssertEqual(goal.humanActions, ["Review [the guide](ymux://review?guide=AAA-1) (v2, head abc)"], "the panel shows the new text")
        XCTAssertEqual(try update(["human_actions": ["Review [the guide](ymux://review?guide=AAA-1) (v2, head abc)", "Then pick [a theme](ymux://review?guide=AAA-1)"]]), 1, "a second action beside the request asks something new")
        XCTAssertEqual(try update(["human_actions": ["Review [the other guide](ymux://review?guide=BBB-2)"]]), 1, "another guide")
        XCTAssertEqual(try update(["human_actions": ["Deploy it"]]), 1, "no guide at all")
        XCTAssertEqual(try update(["human_actions": ["Review [the other guide](ymux://review?guide=BBB-2)"]]), 1, "the guide returns after an action that didn't link it")
        // A message still posts, without listing the reworded action as new.
        XCTAssertEqual(try update(["human_actions": ["Review [the other guide](ymux://review?guide=BBB-2) again"], "ledger_message": "The plan changed."]), 1)
        XCTAssertEqual(c.goalLedger(goal.id).last?.actions, [], "the post doesn't present the reworded request as new")
    }

    /// #246: a saved version tells the lead to keep a review request that already links the guide.
    @MainActor func testSavingAVersionSaysWhetherTheRequestAlreadyLinksTheGuide() async throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let (c, dir, lead) = try coordinator(); defer { try? FileManager.default.removeItem(at: dir) }
        var goal = try c.updateGoal(managerID: lead.id, args: ["title": "Drafts"])
        _ = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"])
        let units = try review.diff(base: base, head: head).units.map(\.label)
        let args: Object = ["goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "s", "least_certain": "l", "not_verified": "n", "steps": [["title": "All", "explanation": "x", "units": units]]]
        let first = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: args) as! Object
        let link = string(first["review_link"])
        XCTAssertTrue(string(first["note"]).contains("Link the guide from the human action"), string(first["note"]))
        goal = try c.updateGoal(managerID: lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision, "work_state": "human", "human_actions": ["Review [the guide](\(link))"]])
        let second = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: args) as! Object
        XCTAssertFalse(string(second["note"]).contains("Link the guide from the human action"), string(second["note"]))
        XCTAssertTrue(string(second["note"]).contains("leave it as it is"), string(second["note"]))
    }

    /// A comment written in a step's context excerpt keeps that excerpt (#205); one that
    /// isn't in the excerpt it names is refused.
    @MainActor func testCommentOnContextExcerptKeepsIt() async throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let (c, dir, lead) = try coordinator(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Drafts"])
        _ = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"])
        let units = try review.diff(base: base, head: head).units.map(\.label)
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "s", "least_certain": "l", "not_verified": "n",
                                                                                            "steps": [["title": "All", "explanation": "x", "units": units, "context": [["file": "README.md", "start": 1, "end": 1]]]]]) as! Object
        let guideID = string(saved["guide_id"]), step = try XCTUnwrap(c.reviewGuide(guideID)?.latest?.steps.first?.id)
        let readme = ReviewAnchor(file: "README.md", side: "new", start: 1, end: 1, head: head, lines: ["# Readme"])
        let posted = try await c.postReviewComment(guideID: guideID, version: 1, stepID: step, anchor: readme, context: 0, text: "Is the title still right?")
        XCTAssertEqual(c.reviewGuide(guideID)?.comment(posted.id)?.context, 0)
        let p = ReviewPresentation(guide: try XCTUnwrap(c.reviewGuide(guideID)), source: ReviewSource.load(c.reviewGuide(guideID)!, version: nil))
        XCTAssertEqual(p.contextPlacements(step: step), [posted.id: 0])
        XCTAssertTrue(ReviewPage.html(p, view: .step(step), expansion: ReviewExpansion()).contains("id=\"comment-\(posted.id)\""), "the thread shows on the step's page")
        for (context, anchor, stepID) in [(1, readme, Optional(step)), (0, ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 1, end: 1, head: head, lines: ["store 1"]), step), (0, readme, nil)] {
            do { _ = try await c.postReviewComment(guideID: guideID, version: 1, stepID: stepID, anchor: anchor, context: context, text: "x"); XCTFail("\(context) \(anchor.file)") }
            catch { XCTAssertTrue(error.localizedDescription.contains("context excerpt"), error.localizedDescription) }
        }
        XCTAssertEqual(c.reviewGuide(guideID)?.comments.count, 1)
    }

    @MainActor func testToolsSaveGuidesDeliverCommentsAndPersist() async throws {
        let (repo, review, _, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let (c, dir, lead) = try coordinator(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Drafts"])
        let first = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]) as! Object
        XCTAssertEqual(first["head"] as? String, head)
        XCTAssertTrue(string(first["unit_map"]).contains("  -5,1 +5,2  (3 lines)"))
        XCTAssertTrue(string(first["writing_guide"]).contains("user prefers"))
        let units = (first["units"] as! Int)
        let base = string(first["base"])
        XCTAssertNotEqual(base, head)
        // Hard errors don't save.
        do {
            _ = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "s", "least_certain": "l", "not_verified": "n",
                                                                                     "steps": [["title": "Half", "explanation": "x", "units": ["U1"]]]])
            XCTFail("missing lines must be rejected")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Changed lines in no step")) }
        XCTAssertNil(c.state.goals?.first?.reviewGuides)
        let edit = try review.diff(base: base, head: head).files.first { $0.path == "Sources/Store.swift" }!.units[0]
        let steps: [Object] = [["title": "Save the draft before Esc clears it", "explanation": "Store first.", "units": ["U\(edit)"]],
                               ["title": "Everything else", "explanation": "Rest.", "units": (1...units).filter { $0 != edit }.map { "U\($0)" }, "context": [["file": "README.md", "start": 1, "end": 1]]]]
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head,
                                                                                            "summary": "Drafts survive Esc", "least_certain": "Unicode", "not_verified": "Nothing", "steps": steps]) as! Object
        XCTAssertEqual(saved["version"] as? Int, 1)
        let guideID = string(saved["guide_id"])
        XCTAssertEqual(string(saved["review_link"]), "ymux://review?guide=" + guideID)
        let guide = try XCTUnwrap(c.reviewGuide(guideID))
        XCTAssertEqual(guide.worktree, repo.root.path); XCTAssertEqual(guide.latest?.steps[1].context.first?.lines, ["# Readme"])
        // A comment goes to the lead's inbox and queues a review without steering it.
        let anchor = ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 5, end: 6, head: head, lines: ["store 5 changed", "store inserted"])
        let comment = try await c.postReviewComment(guideID: guideID, version: 1, stepID: guide.latest!.steps[0].id, anchor: anchor, text: "Is a blank draft saved?")
        let message = try XCTUnwrap(c.state.supervisorUpdates?.last)
        XCTAssertEqual(message.managerID, lead.id); XCTAssertEqual(message.kind, "Review comment"); XCTAssertTrue(message.isUserOrigin); XCTAssertFalse(message.isHumanFeedback)
        XCTAssertTrue(message.detail.hasPrefix("<review_comment comment_id=\"\(comment.id)\" guide=\"\(guideID)\" worktree=\"\(repo.root.path)\" version=\"1\""), message.detail)
        XCTAssertTrue(message.detail.contains("<user_text>\nIs a blank draft saved?\n</user_text>\n</review_comment>"))
        XCTAssertTrue(message.detail.contains("step=\"1\" step_title=\"Save the draft before Esc clears it\""))
        XCTAssertTrue(message.detail.contains("file=\"Sources/Store.swift\" lines=\"5-6\""))
        XCTAssertTrue(message.detail.contains("Read the commented lines in the checkout: lines 5-6 of \(repo.root.path)/Sources/Store.swift.\n<user_text>"), message.detail)
        XCTAssertFalse(message.detail.contains("diff_excerpt") || message.detail.contains("store inserted"), "the place, not the code")
        XCTAssertEqual(c.state.goals?.first?.reviewState, "pending")
        let inbox = c.inboxResult(lead.id)["messages"] as! [Object]
        XCTAssertEqual(inbox.first?["origin"] as? String, "user"); XCTAssertEqual(inbox.first?["sender"] as? String, "You")
        // The lead's reply with a commit.
        let reply = try await c.reviewTool("ymux_reply_review_comment", manager: lead, args: ["comment_id": comment.id, "text": "Yes; fixed.", "commit": "HEAD"]) as! Object
        XCTAssertEqual(reply["commit"] as? String, head)
        XCTAssertEqual(c.reviewGuide(guideID)?.comments.first?.status, .replied)
        try await c.replyToReviewComment(guideID: guideID, commentID: comment.id, text: "Thanks, one more thing")
        XCTAssertEqual(c.reviewGuide(guideID)?.comments.first?.status, .open)
        let thread = c.state.supervisorUpdates!.last!.detail
        XCTAssertTrue(thread.hasPrefix("<review_reply comment_id=\"\(comment.id)\"") && thread.contains("<thread>\nUser: Is a blank draft saved?\n---\nYou: Yes; fixed.\n</thread>"), thread)
        XCTAssertTrue(thread.contains("<user_text>\nThanks, one more thing\n</user_text>"))
        try c.setReviewCommentResolved(guideID: guideID, commentID: comment.id, resolved: true)
        XCTAssertEqual(c.reviewGuide(guideID)?.comments.first?.status, .resolved)
        try c.setReviewStepViewed(guideID: guideID, stepID: "summary", fingerprint: "abc")
        try await c.requestReviewGuideUpdate(guideID: guideID, detail: "The code changed.")
        XCTAssertEqual(c.state.supervisorUpdates?.last?.kind, "Review update request")
        XCTAssertNotNil(c.reviewGuide(guideID)?.updateRequestedAt)
        // A revision must name the latest version.
        do {
            _ = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "s", "least_certain": "l", "not_verified": "n", "revises": 3, "steps": steps])
            XCTFail("stale revises must be rejected")
        } catch { XCTAssertTrue(error.localizedDescription.contains("latest guide for this checkout is version 1")) }
        let second = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "s", "least_certain": "l", "not_verified": "n", "revises": 1,
                                                                                             "steps": [["previous_step": 1], ["previous_step": 2, "revision_note": "Same"]]]) as! Object
        XCTAssertEqual(second["version"] as? Int, 2)
        XCTAssertEqual(c.reviewGuide(guideID)?.latest?.steps.map(\.id), guide.latest?.steps.map(\.id))
        XCTAssertNil(c.reviewGuide(guideID)?.updateRequestedAt, "a new version answers the update request")
        // Another manager can't reply.
        let other = Session(projectID: "meta", title: "Other", workspace: dir.path, manager: true)
        c.state.sessions.append(other)
        do { _ = try await c.reviewTool("ymux_reply_review_comment", manager: other, args: ["comment_id": comment.id, "text": "x"]); XCTFail() } catch {}
        // Everything survives a restart.
        let saved1 = c.state.goals!.first!.reviewGuides!
        _ = review
        let reopenedDir = dir
        c.flushSaves()
        let reopened = try await reopen(reopenedDir, after: c)
        XCTAssertEqual(reopened, saved1)
    }

    @MainActor private func reopen(_ dir: URL, after c: Coordinator) async throws -> [ReviewGuide] {
        var owner: Coordinator? = c
        owner = nil; _ = owner
        // The test's `c` is still referenced by the caller; read the store without a lock instead.
        let snapshot = try Store.readOnlySnapshot(dir.appendingPathComponent("ymux.sqlite"))
        return snapshot.goals?.first?.reviewGuides ?? []
    }

    /// The reviewer can comment on the summary, the change as a whole (#203).
    @MainActor func testSummaryCommentsReachTheLeadAndShowOnTheSummary() async throws {
        let (repo, _, _, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let (c, dir, lead) = try coordinator(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Drafts"])
        let diff = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]) as! Object
        let units = (1...(diff["units"] as! Int)).map { "U\($0)" }
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": string(diff["base"]), "head": head,
                                                                                            "summary": "Drafts survive Esc", "least_certain": "Unicode", "not_verified": "Nothing",
                                                                                            "steps": [["title": "All of it", "explanation": "x", "units": units]]]) as! Object
        let guideID = string(saved["guide_id"])
        let comment = try await c.postReviewComment(guideID: guideID, version: 1, stepID: nil, anchor: nil, text: "Why a store and not the view model?")
        XCTAssertTrue(comment.isOnSummary)
        // The lead is told it's about the summary, without a step or lines.
        let message = try XCTUnwrap(c.state.supervisorUpdates?.last).detail
        XCTAssertTrue(message.contains(" on=\"summary\""), message)
        XCTAssertFalse(message.contains("step=") || message.contains("lines="))
        XCTAssertTrue(message.contains("The comment is on the guide's summary of version 1, so it's about the change as a whole"), message)
        let read = try await c.reviewTool("ymux_read_review_comment", manager: lead, args: ["comment_id": comment.id]) as! Object
        XCTAssertEqual(read["on"] as? String, "summary")
        _ = try await c.reviewTool("ymux_reply_review_comment", manager: lead, args: ["comment_id": comment.id, "text": "The store outlives the view."])
        try await c.replyToReviewComment(guideID: guideID, commentID: comment.id, text: "Makes sense")
        XCTAssertTrue(c.state.supervisorUpdates?.last?.detail.contains("on=\"summary\"") == true, "a reply names the thread as the summary's too")
        // The summary page shows the thread and the way to add another; Comments says where it is.
        let guide = try XCTUnwrap(c.reviewGuide(guideID))
        let p = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(p.summaryOpenComments, 1)
        XCTAssertEqual(p.steps[0].openComments, 0, "it isn't the step's")
        let summary = ReviewPage.html(p, view: .summary, expansion: ReviewExpansion())
        XCTAssertTrue(summary.contains("id=\"comment-\(comment.id)\"") && summary.contains("The store outlives the view."))
        XCTAssertTrue(summary.contains("href=\"ymux-review://summarycomment\">Comment on the summary</a>"), summary)
        let step = ReviewPage.html(p, view: .step(p.steps[0].step.id), expansion: ReviewExpansion())
        XCTAssertFalse(step.contains("id=\"comment-\(comment.id)\""))
        let comments = ReviewPage.html(p, view: .comments, expansion: ReviewExpansion())
        XCTAssertTrue(comments.contains("href=\"ymux-review://thread?c=\(comment.id)\" title=\"Show this thread in its place\">Summary</a>"), comments)
        // A box being written replaces the button.
        let draft = ReviewDraft(guideID: guideID, target: .summary, version: 1, title: "Comment on the summary", excerpt: "")
        let writing = ReviewPage.html(p, view: .summary, expansion: ReviewExpansion(), drafts: [draft])
        XCTAssertTrue(writing.contains("id=\"composer-\(draft.id)\"")); XCTAssertFalse(writing.contains(">Comment on the summary</a>"))
    }

    func testListingMarksStepsAndPages() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("All", diff.units.map(\.label))]), diff)
        let version = ReviewGuideVersion(number: 2, base: base, head: head, summary: "", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead")
        let listing = ReviewGuides.listing(diff, version: version, assignment: ReviewGuides.assign(version, to: diff))
        XCTAssertNil(listing.next)
        XCTAssertTrue(listing.text.contains("[v2 step 1]"))
        XCTAssertTrue(listing.text.contains("### Sources/Moved.swift → Sources/Renamed.swift (renamed"))
        let paged = ReviewGuides.listing(diff, version: nil, assignment: nil, after: 0, limit: 200)
        XCTAssertNotNil(paged.next)
        let rest = ReviewGuides.listing(diff, version: nil, assignment: nil, after: paged.next! - 1, limit: 100000)
        XCTAssertTrue(rest.text.contains("U\(paged.next!)  "))
    }

    /// #243: the response carries a map of the units, git shows the same hunks, and
    /// line numbers come only on request.
    @MainActor func testDiffToolSendsAMapAndLinesOnlyOnRequest() async throws {
        let (repo, _, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let (c, dir, lead) = try coordinator(); defer { try? FileManager.default.removeItem(at: dir) }
        // A reader's own git settings must not change the hunks.
        try repo.git(["config", "diff.algorithm", "minimal"]); try repo.git(["config", "diff.noprefix", "true"]); try repo.git(["config", "diff.context", "9"])
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Map"])
        func tool(_ extra: Object = [:]) async throws -> Object {
            try await c.reviewTool("ymux_review_diff", manager: lead, args: extra.merging(["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]) { a, _ in a }) as! Object
        }
        let first = try await tool()
        let map = string(first["unit_map"])
        XCTAssertNil(first["diff"]); XCTAssertFalse(map.contains("store 5"), "the map has no code")
        XCTAssertTrue(string(first["writing_guide"]).contains("user prefers"))
        XCTAssertTrue(string(first["unit_map_note"]).contains("files"))
        // read_diff runs as given, and its hunks are the map's, in order.
        let shell = Process(); let pipe = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh"); shell.arguments = ["-c", string(first["read_diff"])]; shell.standardOutput = pipe
        try shell.run(); let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); shell.waitUntilExit()
        XCTAssertEqual(shell.terminationStatus, 0)
        func normal(_ a: String, _ b: String) -> String { [a.split(separator: ",").count == 1 ? a + ",1" : a, b.split(separator: ",").count == 1 ? b + ",1" : b].filter { !$0.hasSuffix(",0") }.joined(separator: " ") }
        let hunks = output.components(separatedBy: "\n").filter { $0.hasPrefix("@@ ") }.map { line -> String in let parts = line.split(separator: " "); return normal(String(parts[1]), String(parts[2])) }
        XCTAssertFalse(hunks.isEmpty)
        let mapped = map.components(separatedBy: "\n").compactMap { line -> String? in
            guard line.hasPrefix("U"), let range = line.range(of: #"(-\d+,\d+ ?)?(\+\d+,\d+)?(?=  \()"#, options: .regularExpression), !line[range].isEmpty else { return nil }
            return String(line[range])
        }
        XCTAssertEqual(mapped, hunks, output)
        XCTAssertTrue(output.contains("-store 5"), output)
        // Numbered lines, for the files asked about only.
        let lines = try await tool(["files": ["Sources/Store.swift", "not/changed.swift"]])
        XCTAssertNil(lines["unit_map"]); XCTAssertNil(lines["writing_guide"])
        XCTAssertTrue(string(lines["diff"]).contains("1 - store 5"))
        XCTAssertFalse(string(lines["diff"]).contains("### README"), string(lines["diff"]))
        XCTAssertEqual(lines["unknown_files"] as? [String], ["not/changed.swift"])
        let none = try await tool(["files": ["not/changed.swift"]])
        XCTAssertEqual(string(none["diff"]), "(none of these files has changes)")
        let unfiltered = try await tool(["files": []])
        XCTAssertNotNil(unfiltered["unit_map"], "an empty list means no filter")
        // Once a guide exists the writing guide isn't repeated, unless the lead asks.
        let units = (1...(first["units"] as! Int)).map { "U\($0)" }
        _ = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head, "summary": "s", "least_certain": "l", "not_verified": "n", "steps": [["title": "All", "explanation": "e", "units": units]]])
        let again = try await tool()
        XCTAssertNil(again["writing_guide"]); XCTAssertTrue(string(again["writing_guide_note"]).contains("writing_guide: true"))
        XCTAssertTrue(string(again["unit_map"]).contains("[v1 step 1]")); XCTAssertNotNil(again["latest_guide"])
        let asked = try await tool(["writing_guide": true])
        XCTAssertTrue(string(asked["writing_guide"]).contains("user prefers")); XCTAssertNil(asked["writing_guide_note"])
    }

    func testReviewLinksOpenOnlyGuides() {
        XCTAssertEqual(LedgerMarkdown.reviewGuideID(URL(string: "ymux://review?guide=ABC-123")!), "ABC-123")
        XCTAssertNotNil(LedgerMarkdown.linkURL("ymux://review?guide=ABC-123"))
        for bad in ["ymux://review?guide=a&x=1", "ymux://other?guide=a", "ymux://review?guide=../x", "ymux://review", "ymux://user@review?guide=a"] {
            XCTAssertNil(LedgerMarkdown.linkURL(bad), bad)
        }
        #if os(macOS)  // Linux: no Markdown parser (LinuxGap.markdown)
        XCTAssertTrue(LedgerMarkdown.attributedInline("Review [the guide](ymux://review?guide=abc)").runs.contains { $0.link != nil })
        #endif
    }


    /// F10: a manager-owned subgoal can't be closed with an unread review comment.
    @MainActor func testUnreadReviewCommentsBlockCompletion() async throws {
        let (c, dir, lead) = try coordinator(); defer { try? FileManager.default.removeItem(at: dir) }
        let parent = try c.updateGoal(managerID: lead.id, args: ["title": "Parent"])
        let child = try c.updateGoal(managerID: lead.id, args: ["title": "Child", "parent_goal_id": parent.id])
        XCTAssertNil(child.coordinatorGeneration)
        var guide = ReviewGuide(goalID: child.id, worktree: dir.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: "base", head: "head", summary: "s", leastCertain: "l", notVerified: "n", steps: [], authorID: lead.id)]
        let index = c.state.goals!.firstIndex { $0.id == child.id }!
        c.state.goals?[index].reviewGuides = [guide]
        try await c.postReviewComment(guideID: guide.id, version: 1, stepID: nil, anchor: nil, text: "Please fix this first")
        func finish() throws -> Goal {
            try c.updateGoal(managerID: lead.id, args: ["goal_id": child.id, "expected_revision": c.state.goals![index].revision, "status": "done", "completion_evidence": "complete", "human_actions": [], "external_checks": []])
        }
        XCTAssertThrowsError(try finish()) { error in XCTAssertTrue(error.localizedDescription.contains("pending user feedback"), error.localizedDescription) }
        XCTAssertEqual(c.state.goals![index].status, "active")
        try c.acknowledgeInbox(lead.id, ids: (c.state.supervisorUpdates ?? []).map(\.id))
        XCTAssertEqual(try finish().status, "done", "once read, the goal can close")
    }

    /// F11: viewed and resolve save in the background; comments save off the main
    /// thread and are taken back, with their message, if the save fails.
    @MainActor func testReviewChangesSaveOffTheMainThreadAndRollBackOnFailure() async throws {
        let (c, dir, lead) = try coordinator(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Saves"])
        var guide = ReviewGuide(goalID: goal.id, worktree: dir.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: "base", head: "head", summary: "s", leastCertain: "l", notVerified: "n", steps: [], authorID: lead.id)]
        let index = c.state.goals!.firstIndex { $0.id == goal.id }!
        c.state.goals?[index].reviewGuides = [guide]
        try c.persist("seed")
        let comment = try await c.postReviewComment(guideID: guide.id, version: 1, stepID: nil, anchor: nil, text: "Kept")
        try c.setReviewStepViewed(guideID: guide.id, stepID: "summary", fingerprint: "fp")
        try c.setReviewCommentResolved(guideID: guide.id, commentID: comment.id, resolved: true)
        c.flushSaves()
        let saved = try Store.readOnlySnapshot(dir.appendingPathComponent("ymux.sqlite")).goals?.first { $0.id == goal.id }?.reviewGuides?.first
        XCTAssertEqual(saved?.comments.map(\.body), ["Kept"]); XCTAssertEqual(saved?.viewed["summary"], "fp"); XCTAssertNotNil(saved?.comments.first?.resolvedAt)
        // A save that fails takes back the comment and its inbox message.
        let messages = c.state.supervisorUpdates?.count ?? 0
        c.state.storageVersion = 999
        do { _ = try await c.postReviewComment(guideID: guide.id, version: 1, stepID: nil, anchor: nil, text: "Lost"); XCTFail("the save must fail") } catch {}
        do { try await c.replyToReviewComment(guideID: guide.id, commentID: comment.id, text: "Lost too"); XCTFail("the save must fail") } catch {}
        c.state.storageVersion = SnapshotFormat.version
        let current = try XCTUnwrap(c.reviewGuide(guide.id))
        XCTAssertEqual(current.comments.map(\.body), ["Kept"]); XCTAssertTrue(current.comments[0].replies.isEmpty)
        XCTAssertNotNil(current.comments[0].resolvedAt, "the failed reply's reopening is taken back too")
        XCTAssertEqual(c.state.supervisorUpdates?.count ?? 0, messages)
    }

    /// R2: a failed save for one guide leaves the goal's other guides alone, in memory and on disk.
    @MainActor func testAFailedSaveRollsBackOnlyItsOwnGuide() async throws {
        let (c, dir, lead) = try coordinator(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Two checkouts"])
        func guide(_ folder: String) -> ReviewGuide {
            var guide = ReviewGuide(goalID: goal.id, worktree: dir.appendingPathComponent(folder).path)
            guide.versions = [ReviewGuideVersion(number: 1, base: "base", head: "head", summary: "s", leastCertain: "l", notVerified: "n", steps: [], authorID: lead.id)]
            return guide
        }
        var a = guide("a"), b = guide("b")
        b.updateRequestedAt = Date(timeIntervalSince1970: 1234)
        let comment = ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: "human", body: "On B")
        var resolved = comment; resolved.resolvedAt = Date(timeIntervalSince1970: 99)
        b.comments = [resolved]
        a.comments = [comment]
        let index = c.state.goals!.firstIndex { $0.id == goal.id }!
        c.state.goals?[index].reviewGuides = [a, b]
        try c.persist("seed")
        c.state.storageVersion = 999
        do { try await c.requestReviewGuideUpdate(guideID: a.id, detail: "x"); XCTFail("the save must fail") } catch {}
        do { try await c.replyToReviewComment(guideID: a.id, commentID: comment.id, text: "x"); XCTFail("the save must fail") } catch {}
        c.state.storageVersion = SnapshotFormat.version
        XCTAssertNil(c.reviewGuide(a.id)?.updateRequestedAt)
        XCTAssertEqual(c.reviewGuide(b.id)?.updateRequestedAt, Date(timeIntervalSince1970: 1234), "B keeps its own request")
        XCTAssertEqual(c.reviewGuide(b.id)?.comments.first?.resolvedAt, Date(timeIntervalSince1970: 99), "and its resolved thread with the same comment ID")
        XCTAssertNil(c.reviewGuide(a.id)?.comments.first?.resolvedAt)
        try c.persist("later")
        let saved = try Store.readOnlySnapshot(dir.appendingPathComponent("ymux.sqlite")).goals?.first { $0.id == goal.id }?.reviewGuides
        XCTAssertEqual(saved?.first { $0.id == b.id }?.updateRequestedAt, Date(timeIntervalSince1970: 1234))
    }
}
