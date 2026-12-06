import XCTest
@testable import YmuxCore

/// Fixes from the independent review of rounds 2–3 (#188 review R23-…).
final class ReviewRoundThreeFixTests: XCTestCase {
    private struct Setup {
        let c: Coordinator, root: URL, owner: Session, goalID: String, a: ReviewGuide, b: ReviewGuide
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }
    /// The reviewer's fixture: one goal led by a dedicated owner, with guides of two checkouts, A and B, both at version 1.
    @MainActor private func fixture() throws -> Setup {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-r23-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/alpha")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        var owner = Session(projectID: project.path, title: "Owner", workspace: project.path, manager: true)
        owner.threadID = "owner-thread"; owner.activity = "Idle"; owner.coordinatorGeneration = 1
        var goal = Goal(managerID: owner.id, title: "Private review fixture")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.coordinatorGeneration = 1; goal.workState = "human"; goal.humanActions = ["Review guide"]
        owner.coordinatorGoalID = goal.id
        c.state.sessions = [owner]; c.state.goals = [goal]
        try c.ensureGoalLedger(goal.id)
        func guide(_ name: String) -> ReviewGuide {
            var g = ReviewGuide(goalID: goal.id, worktree: root.appendingPathComponent(name).path)
            g.versions = [ReviewGuideVersion(number: 1, base: "base", head: "head", summary: "s", leastCertain: "l", notVerified: "n", steps: [ReviewStep(title: name, explanation: "explanation " + name, refs: [])], authorID: owner.id)]
            return g
        }
        let a = guide("A"), b = guide("B")
        c.state.goals?[0].reviewGuides = [a, b]
        return Setup(c: c, root: root, owner: owner, goalID: goal.id, a: a, b: b)
    }

    /// R23-2: a draft started on guide A is neither shown on B nor accepted for B.
    @MainActor func testADraftStaysWithTheGuideItWasStartedOn() async throws {
        let s = try fixture(); defer { s.cleanup() }
        let stepA = s.a.latest!.steps[0]
        let anchor = ReviewAnchor(file: "file.txt", side: "new", start: 1, end: 1, head: "head-A", lines: ["A code"])
        let draft = ReviewDraft(guideID: s.a.id, target: .lines(path: "file.txt", side: "new", start: 1, end: 1), stepID: stepA.id, version: 1, anchor: anchor, title: "For A", excerpt: "A code")
        let reply = ReviewDraft(guideID: s.a.id, target: .reply("not-on-B"), version: 1, title: "Reply", excerpt: "")
        let texts = [draft.id: "DRAFT INTENDED FOR A", reply.id: "REPLY FOR A"]
        func page(_ guide: ReviewGuide) -> String {
            let source = ReviewSource(guideID: guide.id, version: 1, isLatest: true, worktree: guide.worktree, head: "head")
            return ReviewPage.html(ReviewPresentation(guide: guide, source: source), view: .comments, expansion: ReviewExpansion(), drafts: [draft, reply], texts: texts)
        }
        XCTAssertFalse(page(s.b).contains("DRAFT INTENDED FOR A"), "B's Comments doesn't list A's draft")
        XCTAssertTrue(page(s.a).contains("DRAFT INTENDED FOR A"))
        XCTAssertFalse(page(s.a).contains("REPLY FOR A"), "a reply draft shows only where its thread is")
        XCTAssertTrue(draft.belongs(to: s.a, version: 1)); XCTAssertFalse(draft.belongs(to: s.b, version: 1)); XCTAssertFalse(draft.belongs(to: s.a, version: 2))
        // The service refuses a step or version that isn't the given guide's.
        do { _ = try await s.c.postReviewComment(guideID: s.b.id, version: 1, stepID: stepA.id, anchor: anchor, text: "DRAFT INTENDED FOR A"); XCTFail("A's step on B") }
        catch { XCTAssertTrue(error.localizedDescription.contains("That step isn't in version 1 of this guide"), error.localizedDescription) }
        do { _ = try await s.c.postReviewComment(guideID: s.a.id, version: 7, stepID: nil, anchor: nil, text: "x"); XCTFail("unknown version") }
        catch { XCTAssertTrue(error.localizedDescription.contains("no version 7"), error.localizedDescription) }
        XCTAssertTrue(s.c.reviewGuide(s.b.id)!.comments.isEmpty && s.c.reviewGuide(s.a.id)!.comments.isEmpty)
        // Sent with its own identity it lands on A.
        _ = try await s.c.postReviewComment(guideID: draft.guideID, version: draft.version, stepID: draft.stepID, anchor: draft.anchor, text: "DRAFT INTENDED FOR A")
        XCTAssertEqual(s.c.reviewGuide(s.a.id)?.comments.first?.stepID, stepA.id)
        // A reply to a comment of another guide is refused.
        let commentA = s.c.reviewGuide(s.a.id)!.comments[0]
        do { try await s.c.replyToReviewComment(guideID: s.b.id, commentID: commentA.id, text: "x"); XCTFail("A's thread on B") } catch {}
    }

    /// R23-4: three ~20k comments; the prompt has room for two. The third stays
    /// pending, the prompt says it comes next, and the next turn carries it.
    @MainActor func testFeedbackThatDidNotFitComesInTheNextPrompt() async throws {
        let s = try fixture(); defer { s.c.client.disconnect(); s.cleanup() }
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        for n in 0..<3 { _ = try await s.c.postReviewComment(guideID: s.a.id, version: 1, stepID: nil, anchor: nil, text: "BUDGET-\(n) " + String(repeating: "x", count: 20000)) }
        let revision = s.c.state.goals![0].revision
        try await s.c.client.connect(endpoint: peer.endpoint, token: "fixture")
        func idle() { s.c.state.sessions[0].activity = "Idle"; s.c.state.sessions[0].activeTurn = nil }
        idle(); try await s.c.deliverGoalReviews(to: s.c.state.sessions[0])
        var prompt = s.c.state.sessions[0].intent
        XCTAssertTrue(prompt.contains("BUDGET-0") && prompt.contains("BUDGET-1") && !prompt.contains("BUDGET-2"))
        XCTAssertTrue(prompt.contains("1 more guided-review item didn't fit in this prompt; it comes in your next one."), String(prompt.suffix(400)))
        XCTAssertTrue(prompt.contains("revision \(revision))"), "nothing to read first, so the prompt gives the revision")
        XCTAssertFalse(prompt.contains("unacknowledged inbox"))
        let left = try XCTUnwrap(s.c.state.supervisorUpdates)
        XCTAssertEqual(left.count, 1); XCTAssertEqual(left.first?.delivery, "pending", "not carried, so not delivered")
        XCTAssertEqual(s.c.state.goals![0].revision, revision, "no new review event")
        // Even after compaction it's still a candidate, and the next idle turn carries it alone.
        s.c.forgetDeliveredContext(threadID: s.owner.threadID)
        XCTAssertEqual(s.c.directReplyMessages(s.c.state.goals![0], owner: s.c.state.sessions[0])?.count, 1)
        idle(); try await s.c.deliverGoalReviews(to: s.c.state.sessions[0])
        prompt = s.c.state.sessions[0].intent
        XCTAssertTrue(prompt.contains("BUDGET-2") && !prompt.contains("BUDGET-0") && !prompt.contains("didn't fit"), String(prompt.prefix(300)))
        XCTAssertTrue(s.c.state.supervisorUpdates!.isEmpty)
        XCTAssertEqual(s.c.state.receipts.filter { $0.operation == "turn/start" }.count, 2)
        // Nothing left: no further turn.
        idle(); try await s.c.deliverGoalReviews(to: s.c.state.sessions[0])
        XCTAssertEqual(s.c.state.receipts.filter { $0.operation == "turn/start" }.count, 2)
    }

    /// R23-4: review feedback becomes delivered only when a read actually returns it.
    @MainActor func testOnlyFeedbackAReadReturnsIsMarkedDelivered() async throws {
        let s = try fixture(); defer { s.cleanup() }
        _ = try await s.c.postReviewComment(guideID: s.a.id, version: 1, stepID: nil, anchor: nil, text: "Read me")
        var other = SupervisorUpdate(sourceID: "worker", managerID: s.owner.id, kind: "Worker result", detail: "done"); other.goalID = s.goalID
        s.c.state.supervisorUpdates?.append(other)
        // A read filtered to another source doesn't return it.
        s.c.noteLedgerRead("ymux_read_inbox", value: ["messages": [["id": other.id]]], session: s.owner)
        XCTAssertEqual(s.c.state.supervisorUpdates?.first { $0.isReviewFeedback }?.delivery, "pending")
        let result = s.c.inboxResult(s.owner.id)
        s.c.noteLedgerRead("ymux_read_inbox", value: result, session: s.owner)
        XCTAssertEqual(s.c.state.supervisorUpdates?.first { $0.isReviewFeedback }?.delivery, "delivered")
        XCTAssertNil(s.c.directReplyMessages(s.c.state.goals![0], owner: s.owner), "a later prompt doesn't carry what the read returned")
    }

    /// R23-7: the reviewer's thread of a comment and 55 replies. The original
    /// comment is always there, and pages reach every reply exactly once.
    @MainActor func testTheReadToolPagesThroughTheWholeThread() async throws {
        let s = try fixture(); defer { s.cleanup() }
        let comment = try await s.c.postReviewComment(guideID: s.a.id, version: 1, stepID: nil, anchor: nil, text: "ORIGINAL QUESTION")
        let p = s.c.reviewCommentPosition(comment.id)!
        for n in 0..<55 { s.c.state.goals![p.goal].reviewGuides![p.guide].comments[p.comment].replies.append(ReviewReply(authorID: s.owner.id, body: "reply-\(n)")) }
        func read(_ after: Int?) async throws -> Object {
            var args: Object = ["comment_id": comment.id]; if let after { args["after"] = after }
            return try await s.c.reviewTool("ymux_read_review_comment", manager: s.owner, args: args) as! Object
        }
        var first = try await read(nil)
        XCTAssertTrue(string((first["comment"] as? Object)?["text"]).contains("ORIGINAL QUESTION"), "the original comment is always included")
        XCTAssertEqual((first["replies"] as? [Object])?.count, 55); XCTAssertEqual(first["has_more"] as? Bool, false); XCTAssertNil(first["note"])
        // Long replies take several pages.
        for n in 0..<55 { s.c.state.goals![p.goal].reviewGuides![p.guide].comments[p.comment].replies[n].body = "reply-\(n) " + String(repeating: "z", count: 1500) }
        var seen: [String] = [], after: Int? = nil, pages = 0
        repeat {
            first = try await read(after)
            XCTAssertTrue(string((first["comment"] as? Object)?["text"]).contains("ORIGINAL QUESTION"))
            seen += (first["replies"] as? [Object] ?? []).map { string($0["text"]).components(separatedBy: " ").first ?? "" }
            after = first["next_after"] as? Int; pages += 1
        } while first["has_more"] as? Bool == true && pages < 20
        XCTAssertGreaterThan(pages, 1)
        XCTAssertEqual(seen, (0..<55).map { "reply-\($0)" })
        do { _ = try await s.c.reviewTool("ymux_read_review_comment", manager: s.owner, args: ["comment_id": comment.id, "after": "x"]); XCTFail() } catch {}
    }

    /// R23-8: the reviewer's repro (a question without asks_user) is refused for a
    /// conversation whose tools require it, with an error the lead can act on.
    @MainActor func testAsksUserIsRequiredWhereTheToolListRequiresIt() async throws {
        let s = try fixture(); defer { s.cleanup() }
        let comment = try await s.c.postReviewComment(guideID: s.a.id, version: 1, stepID: nil, anchor: nil, text: "Which one?")
        var lead = s.c.state.sessions[0]
        lead.reviewToolRevision = Coordinator.reviewToolRevision; s.c.state.sessions[0] = lead
        do { _ = try await s.c.reviewTool("ymux_reply_review_comment", manager: lead, args: ["comment_id": comment.id, "text": "Which option should I use?"]); XCTFail("missing asks_user") }
        catch { XCTAssertTrue(error.localizedDescription.contains("asks_user is required") && error.localizedDescription.contains("call ymux_reply_review_comment again"), error.localizedDescription) }
        XCTAssertTrue(s.c.reviewGuide(s.a.id)!.comments[0].replies.isEmpty, "nothing posted")
        let asked = try await s.c.reviewTool("ymux_reply_review_comment", manager: lead, args: ["comment_id": comment.id, "text": "Which option should I use?", "asks_user": true]) as! Object
        XCTAssertEqual(asked["status"] as? String, "asked")
        // A conversation started before the requirement (no asks_user in its tool list) keeps working.
        lead.reviewToolRevision = nil
        let old = try await s.c.reviewTool("ymux_reply_review_comment", manager: lead, args: ["comment_id": comment.id, "text": "Done."]) as! Object
        XCTAssertEqual(old["status"] as? String, "replied")
        let schema = try XCTUnwrap(Coordinator.goalTools.first { $0["name"] as? String == "ymux_reply_review_comment" }?["inputSchema"] as? Object)
        XCTAssertTrue((schema["required"] as? [String])?.contains("asks_user") == true)
    }
}
