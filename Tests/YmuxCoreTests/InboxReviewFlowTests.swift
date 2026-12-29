import XCTest
@testable import YmuxCore

/// Reviews in Inbox mode (#376), on a real coordinator: the reviewer decides when to leave one,
/// a request that links several reviews is one item (#389), done only when each is approved, and
/// an approval that wasn't saved is never silent.
final class InboxReviewFlowTests: XCTestCase {
    @MainActor private final class Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-inbox-flow-" + UUID().uuidString)
        let c: Coordinator
        let goalID: String
        let action: String
        var timers: [@MainActor () -> Void] = []
        /// A goal whose lead asked for reviews of `names`, in one request, and `others`, plain requests on another goal.
        init(_ names: [String], others: [String] = ["Pick a date"]) throws {
            c = try Coordinator(directory: dir)
            var lead = Session(projectID: "p", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead"
            var other = Session(projectID: "p", title: "Other", workspace: dir.path, manager: true); other.threadID = "other"
            c.state.sessions = [lead, other]
            let id = try c.updateGoal(managerID: lead.id, args: ["title": "Fix", "human_actions": []]).id
            goalID = id
            if !others.isEmpty { _ = try c.updateGoal(managerID: other.id, args: ["title": "Other", "human_actions": others]) }
            c.state.sessions[0].coordinatorGoalID = id
            let i = c.state.goals!.firstIndex { $0.id == id }!, at = Date().addingTimeInterval(-600)
            c.state.goals![i].automaticOwner = true
            let guides = names.map { name in
                var g = ReviewGuide(goalID: id, worktree: "/tmp/" + name); g.createdAt = at
                g.versions = [ReviewGuideVersion(number: 1, base: "a", head: "b", summary: "", leastCertain: "", notVerified: "", steps: [], warnings: [], authorID: lead.id, authorName: "Lead", createdAt: at)]
                return g
            }
            action = "Review " + zip(names, guides).map { "[\($0)](\($1.link))" }.joined(separator: " and ")
            c.state.goals![i].reviewGuides = guides
            c.state.goals![i].humanActions = [action]
            c.state.goals![i].ledgerEntries = [GoalLedgerEntry(author: "Lead", authorID: lead.id, kind: "message", body: "Ready", actions: [action], createdAt: at)]
        }
        deinit { try? FileManager.default.removeItem(at: dir) }
        var index: Int { c.state.goals!.firstIndex { $0.id == goalID }! }
        var goal: Goal { c.state.goals![index] }
        func edit(_ change: (inout Goal) -> Void) { change(&c.state.goals![index]) }
        func guide(_ n: Int) -> String { goal.reviewGuides![n].id }
        func session() -> InboxSession { InboxSession(host: .coordinator(c) { _, body in self.timers.append(body); return {} }) }
        /// The window shows the goal's discussion, or one of its reviews.
        func look(_ s: InboxSession, _ n: Int?) { s.show(.init(goalID: goalID, reviewGuideID: n.map(guide))) }
        /// The app shows the current item's page, as it does after every move (#388).
        func open(_ s: InboxSession) {
            guard let item = s.current else { return }
            s.show(.init(goalID: item.goalID, reviewGuideID: item.reviewGuideID ?? s.lastViewedReview(item)))
        }
        @discardableResult func next(_ s: InboxSession) -> Bool { open(s); let did = s.next(); open(s); return did }
        @discardableResult func previous(_ s: InboxSession) -> Bool { open(s); let did = s.previous(); open(s); return did }
        func busy() { c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "t" }
        func idle() { c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil }
        func comment(_ text: String = "Hm", on n: Int = 0) { edit { $0.reviewGuides![n].comments.append(ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: "human", body: text)) } }
        func leadReplies(asks: Bool = false, on n: Int = 0) {
            edit { $0.reviewGuides![n].comments[0].replies.append(ReviewReply(authorID: "lead", body: "Done", asksUser: asks ? true : nil)) }
        }
        func newVersion(_ n: Int = 0) {
            edit { g in var v = g.reviewGuides![n].latest!; v.number += 1; v.createdAt = Date(); g.reviewGuides![n].versions.append(v) }
        }
        var completions: Int { goal.ledgerEntries?.filter { $0.kind == "completion" }.count ?? 0 }
    }

    // MARK: Only ⇧⌘J and ⌘D leave a review

    @MainActor func testCommentingWhileTheLeadWorksKeepsTheReviewCurrent() throws {
        let f = try Fixture(["one"]); let s = f.session()
        let before = s.progress
        for text in ["First", "Second"] {
            f.comment(text); f.busy(); s.refresh()
            XCTAssertEqual(s.current?.reviewGuideID, f.guide(0))
            XCTAssertEqual(s.current?.waitsForLead, true, "the lead has something to act on")
            XCTAssertNil(s.currentOutcome, "still the user's")
            XCTAssertEqual(s.progress?.position, before?.position); XCTAssertEqual(s.progress?.total, before?.total)
            XCTAssertTrue(s.handledItems.isEmpty)
        }
        XCTAssertTrue(s.done(), "it can be approved"); s.flush()
        XCTAssertFalse(f.goal.humanActions.contains(f.action))
        XCTAssertEqual(f.completions, 1)
    }

    @MainActor func testGoingOnParksItAndTheLeadsReplyBringsItBack() throws {
        let f = try Fixture(["one"]); let s = f.session()
        f.comment(); f.busy(); s.refresh()
        XCTAssertTrue(s.next())
        XCTAssertEqual(s.current?.doneAction, "Pick a date")
        XCTAssertEqual(s.handledItems.map(\.outcome), [.parked])
        XCTAssertFalse(s.remaining.contains { $0.reviewGuideID != nil })
        // The same for a new session, from the same data.
        XCTAssertNil(f.session().remaining.first { $0.reviewGuideID != nil })
        f.leadReplies(); s.refresh()
        XCTAssertTrue(s.remaining.contains { $0.reviewGuideID == f.guide(0) }, "back")
        XCTAssertTrue(s.handledItems.isEmpty)
        XCTAssertEqual(s.current?.doneAction, "Pick a date", "without taking the current one's place")
        XCTAssertTrue(f.goal.humanActions.contains(f.action))
    }

    @MainActor func testAParkedReviewReturnsOnANewVersionARepostOrWhenTheLeadStops() throws {
        for back in ["version", "repost", "stops"] {
            let f = try Fixture(["one"]); let s = f.session()
            f.comment(); f.busy(); s.refresh(); s.next()
            XCTAssertFalse(s.remaining.contains { $0.reviewGuideID != nil }, back)
            switch back {
            case "version": f.newVersion()
            case "repost": f.edit { $0.ledgerEntries!.append(GoalLedgerEntry(author: "Lead", authorID: "lead", kind: "message", body: "Again", actions: [f.action])) }
            default: f.idle()
            }
            s.refresh()
            XCTAssertTrue(s.remaining.contains { $0.reviewGuideID == f.guide(0) }, back)
        }
    }

    @MainActor func testTheLeadsReplyOrNewVersionDoesNotMoveTheUserAway() throws {
        let f = try Fixture(["one"]); let s = f.session()
        f.comment(); f.busy(); s.refresh()
        f.leadReplies(); s.refresh()
        XCTAssertEqual(s.current?.reviewGuideID, f.guide(0)); XCTAssertNil(s.currentOutcome)
        f.newVersion(); s.refresh()
        XCTAssertEqual(s.current?.reviewGuideID, f.guide(0)); XCTAssertNil(s.currentOutcome)
        f.idle(); s.refresh()
        XCTAssertEqual(s.current?.reviewGuideID, f.guide(0)); XCTAssertNil(s.currentOutcome)
        XCTAssertTrue(s.done())
    }

    @MainActor func testAReviewWithOnlyRepliesStaysAfterItIsSeenAndAnswered() throws {
        let f = try Fixture(["one"])
        f.comment(); f.leadReplies(asks: true)
        f.edit { $0.humanActions = []; $0.reviewGuides![0].unseenAt = Date() }
        let s = f.session()
        XCTAssertTrue(s.reach { $0.reviewGuideID != nil })
        // Opening it marks it seen; answering ends the question.
        f.edit { $0.reviewGuides![0].unseenAt = nil; $0.reviewGuides![0].comments[0].replies.append(ReviewReply(authorID: "human", body: "Keep it")) }
        s.refresh()
        XCTAssertEqual(s.current?.reviewGuideID, f.guide(0)); XCTAssertNil(s.currentOutcome, "until the user goes on")
        XCTAssertTrue(s.handledItems.isEmpty)
        XCTAssertFalse(s.done(), "no request to approve")
        s.next()
        XCTAssertEqual(s.handledItems.map(\.outcome), [.read])
    }

    @MainActor func testParkingTheOnlyItemEmptiesTheWindowAndANewOneCanBeOpened() throws {
        let f = try Fixture(["one"], others: []); let s = f.session()
        f.comment(); f.busy(); s.refresh()
        XCTAssertFalse(s.next())
        XCTAssertNil(s.current)
        XCTAssertEqual(s.handledItems.map(\.outcome), [.parked])
        f.leadReplies(); s.refresh()
        XCTAssertNil(s.current, "it doesn't take the user anywhere by itself")
        XCTAssertEqual(s.waitingCount, 1)
        XCTAssertTrue(s.next())
        XCTAssertEqual(s.current?.reviewGuideID, f.guide(0))
    }

    // MARK: A request that links several reviews is one item (#389)

    @MainActor func testARequestWithSeveralReviewsCountsOnceAndOpensOnItsDiscussion() throws {
        let f = try Fixture(["one", "two", "three"]); let s = f.session()
        XCTAssertEqual(s.current?.hasSeveralReviews, true)
        XCTAssertEqual(s.current?.requestGuides, [f.guide(0), f.guide(1), f.guide(2)])
        XCTAssertEqual(s.progress?.total, 2)
        XCTAssertNil(s.lastViewedReview(s.current!), "nothing says which to start with")
        // On the discussion there's nothing to approve.
        f.look(s, nil)
        XCTAssertFalse(s.canDone); XCTAssertFalse(s.done())
        XCTAssertNil(s.viewedReview(s.current!)); XCTAssertEqual(f.completions, 0); XCTAssertNil(s.pending)
        XCTAssertEqual(f.goal.reviewGuides!.map { $0.unseenAt }, [nil, nil, nil])
        // Choosing one passes over nothing.
        f.look(s, 2)
        XCTAssertEqual(s.viewedReview(s.current!), f.guide(2)); XCTAssertTrue(s.canDone)
        XCTAssertEqual(s.progress?.position, 1); XCTAssertEqual(s.progress?.total, 2)
        f.look(s, 0)
        XCTAssertEqual(s.lastViewedReview(s.current!), f.guide(0))
        XCTAssertTrue(s.handledItems.isEmpty)
        // Another review of the goal, or another goal's page, isn't one of its reviews.
        f.edit { $0.reviewGuides!.append(ReviewGuide(goalID: f.goalID, worktree: "/tmp/other")) }
        f.look(s, 3); XCTAssertNil(s.viewedReview(s.current!)); XCTAssertFalse(s.canDone)
        XCTAssertEqual(s.lastViewedReview(s.current!), f.guide(0))
    }

    @MainActor func testItComesBackOnTheReviewLookedAtLast() throws {
        let f = try Fixture(["one", "two"]); let s = f.session(), item = s.current!
        f.look(s, 1); f.look(s, nil)
        XCTAssertTrue(f.next(s)); XCTAssertEqual(s.current?.doneAction, "Pick a date")
        // What's on the page while another item is current isn't remembered for it.
        f.look(s, 0)
        XCTAssertTrue(f.previous(s)); XCTAssertEqual(s.current?.id, item.id)
        XCTAssertEqual(s.lastViewedReview(s.current!), f.guide(1))
        // A review that's gone can't be come back to.
        f.edit { $0.reviewGuides!.remove(at: 1) }; s.refresh()
        XCTAssertNil(s.lastViewedReview(s.current!))
    }

    @MainActor func testApprovingStaysAndTheLastApprovalCompletesTheRequestOnce() throws {
        let f = try Fixture(["one", "two"]); let s = f.session(), item = s.current!
        XCTAssertEqual(s.approval(item)?.approved, 0); XCTAssertEqual(s.approval(item)?.total, 2)
        f.look(s, 1)
        XCTAssertTrue(s.done())
        XCTAssertEqual(s.current?.id, item.id, "it stays"); XCTAssertNil(s.currentOutcome)
        XCTAssertEqual(s.progress?.position, 1); XCTAssertEqual(s.progress?.total, 2)
        XCTAssertTrue(s.isApproved(item, f.guide(1))); XCTAssertFalse(s.isApproved(item, f.guide(0)))
        XCTAssertEqual(s.approval(item)?.approved, 1)
        XCTAssertEqual(s.pending?.completes, false); XCTAssertEqual(s.pending?.guideID, f.guide(1))
        XCTAssertFalse(s.canDone, "this one is approved"); XCTAssertFalse(s.done())
        f.timers.forEach { $0() }
        XCTAssertNil(s.pending); XCTAssertTrue(s.isApproved(item, f.guide(1)))
        XCTAssertTrue(f.goal.humanActions.contains(f.action)); XCTAssertEqual(f.completions, 0)
        XCTAssertTrue(s.handledItems.isEmpty); XCTAssertEqual(s.remaining.first?.id, item.id)
        f.look(s, nil); XCTAssertFalse(s.canDone)
        f.look(s, 0); XCTAssertTrue(s.done())
        XCTAssertEqual(s.current?.doneAction, "Pick a date", "the last one goes on")
        XCTAssertEqual(s.pending?.completes, true)
        f.previous(s); XCTAssertEqual(s.current?.id, item.id); XCTAssertEqual(s.currentOutcome, .done); XCTAssertFalse(s.done())
        f.next(s)
        f.timers.forEach { $0() }
        XCTAssertFalse(f.goal.humanActions.contains(f.action)); XCTAssertEqual(f.completions, 1, "once")
        XCTAssertEqual(s.handledItems.map(\.outcome), [.done], "one request"); XCTAssertNil(s.notice)
        XCTAssertEqual(s.progress?.position, 2); XCTAssertEqual(s.progress?.total, 2)
    }

    @MainActor func testMarkingALinkedReviewDoneCountsWithoutInboxApproval() throws {
        let f = try Fixture(["one", "two"]); let s = f.session(), item = s.current!
        let first = f.guide(0), second = f.guide(1)
        try f.c.setReviewGuideHidden(second, true)
        s.refresh()
        XCTAssertEqual(s.approval(item)?.approved, 0, "hiding a review doesn't approve it")

        try f.c.setReviewGuideRemoved(first, true)
        s.refresh()
        XCTAssertEqual(s.current?.id, item.id)
        XCTAssertEqual(f.c.view.inboxReviewRows(item).map(\.id), [first, second])
        XCTAssertTrue(s.isApproved(item, first))
        XCTAssertFalse(s.isApproved(item, second))
        XCTAssertEqual(s.approval(item)?.approved, 1)
        XCTAssertEqual(s.approval(item)?.total, 2)
        XCTAssertEqual(f.session().approval(item)?.approved, 1, "Done belongs to the guide")
        XCTAssertNil(s.pending)
        XCTAssertEqual(f.completions, 0)

        f.look(s, 0)
        XCTAssertFalse(s.canDone, "the marked review already counts")
        try f.c.setReviewGuideRemoved(first, false)
        s.refresh()
        XCTAssertEqual(s.approval(item)?.approved, 0)
        XCTAssertTrue(s.canDone)
    }

    @MainActor func testInboxApprovalCanFinishARequestWithAReviewMarkedDone() throws {
        let f = try Fixture(["one", "two"]); let s = f.session()
        let first = f.guide(0)
        try f.c.setReviewGuideRemoved(first, true)
        s.refresh()
        f.look(s, 1)
        XCTAssertTrue(s.done())
        XCTAssertEqual(s.pending?.completes, true)

        // Bringing the first guide back during the Undo delay makes the request incomplete again.
        try f.c.setReviewGuideRemoved(first, false)
        s.flush()
        XCTAssertEqual(f.completions, 0)
        XCTAssertNotNil(s.notice)
        XCTAssertEqual(s.remaining.first(where: \.hasSeveralReviews).flatMap(s.approval)?.approved, 1)

        f.previous(s); f.look(s, 0)
        XCTAssertTrue(s.done())
        s.flush()
        XCTAssertEqual(f.completions, 1)
    }

    @MainActor func testASecondApprovalSettlesTheFirst() throws {
        let f = try Fixture(["one", "two", "three"]); let s = f.session(), item = s.current!
        f.look(s, 0); s.done(); f.look(s, 1); s.done()
        XCTAssertEqual(s.pending?.guideID, f.guide(1)); XCTAssertEqual(s.approval(item)?.approved, 2)
        s.undo()
        XCTAssertEqual(s.approval(item)?.approved, 1); XCTAssertTrue(s.isApproved(item, f.guide(0)))
        f.timers.forEach { $0() }
        XCTAssertEqual(f.completions, 0)
    }

    @MainActor func testLeavingAfterOneApprovalKeepsTheRequestOpen() throws {
        let f = try Fixture(["one", "two"]); let s = f.session()
        f.look(s, 0); s.done(); s.exit()
        XCTAssertTrue(f.goal.humanActions.contains(f.action))
        XCTAssertEqual(f.completions, 0)
        // An approval counts in the session it was given.
        let again = f.session()
        XCTAssertEqual(again.approval(again.current!)?.approved, 0)
    }

    @MainActor func testComingBackSkipsAReviewWhoseLastRequestWasWithdrawn() throws {
        for guides in [["one"], ["one", "two"]] {
            let f = try Fixture(guides)
            let s = f.session()
            XCTAssertTrue(s.reach { $0.goalID == f.goalID })
            XCTAssertEqual(s.current?.doneAction, f.action)

            s.exit()
            f.edit { $0.humanActions = [] }
            s.reenter()
            XCTAssertEqual(s.current?.doneAction, "Pick a date")
        }
    }

    @MainActor func testComingBackKeepsApprovalsThatStillHold() throws {
        // #398: leaving Inbox mode keeps the window's session, approvals too, as long as they're valid.
        let f = try Fixture(["one", "two"]); let s = f.session()
        f.look(s, 0); s.done(); s.exit()
        s.reenter()
        let item = s.current!
        XCTAssertEqual(item.goalID, f.goalID)
        XCTAssertEqual(s.approval(item)?.approved, 1)
        XCTAssertEqual(f.completions, 0)
        s.exit(); f.newVersion(0); s.reenter()
        XCTAssertEqual(s.approval(s.current!)?.approved, 0, "a new version takes the check off")
    }

    @MainActor func testUndoingAnApproval() throws {
        let f = try Fixture(["one", "two"]); let s = f.session(), item = s.current!
        // In front of the user it takes the mark back and moves nothing, whichever review is shown.
        f.look(s, 0); s.done(); f.look(s, 1)
        XCTAssertTrue(s.undo())
        XCTAssertEqual(s.current?.id, item.id); XCTAssertEqual(s.approval(item)?.approved, 0)
        XCTAssertEqual(s.lastViewedReview(item), f.guide(1))
        // From another item it goes back to the review it was for.
        f.look(s, 0); s.done(); f.look(s, 1); f.next(s); XCTAssertEqual(s.current?.doneAction, "Pick a date")
        XCTAssertTrue(s.undo()); XCTAssertEqual(s.current?.id, item.id)
        XCTAssertEqual(s.approval(item)?.approved, 0); XCTAssertEqual(s.lastViewedReview(item), f.guide(0))
        // The last approval too: the request stays open and the first one's approval stands.
        f.look(s, 0); s.done(); f.look(s, 1); s.done(); XCTAssertEqual(s.current?.doneAction, "Pick a date")
        XCTAssertTrue(s.undo()); XCTAssertEqual(s.current?.id, item.id); XCTAssertNil(s.currentOutcome)
        XCTAssertEqual(s.approval(item)?.approved, 1); XCTAssertEqual(s.lastViewedReview(item), f.guide(1))
        f.timers.forEach { $0() }
        XCTAssertEqual(f.completions, 0)
    }

    @MainActor func testTheLeadRewritingTheRequestAfterOneApprovalVoidsItAndSaysSo() throws {
        for pending in [false, true] {
            let f = try Fixture(["one", "two"]); let s = f.session()
            f.look(s, 0); s.done()
            if !pending { s.flush() }
            let reworded = f.action + " (rebased)"
            f.edit { $0.humanActions = [reworded] }
            s.refresh()
            XCTAssertNotNil(s.notice); XCTAssertNil(s.pending)
            XCTAssertEqual(s.remaining.filter(\.hasSeveralReviews).map(\.doneAction), [reworded])
            s.notice = nil
            // The old one stays in front, over, until the user goes on.
            while s.current?.doneAction != reworded { f.next(s) }
            XCTAssertEqual(s.approval(s.current!)?.approved, 0)
            f.look(s, 1); s.done(); s.flush()
            XCTAssertTrue(f.goal.humanActions.contains(reworded), "one approval isn't two")
            XCTAssertEqual(f.completions, 0)
        }
    }

    @MainActor func testTheUserRewordingItKeepsItInFrontWithItsPlace() throws {
        let f = try Fixture(["one", "two"]); let s = f.session(), old = s.current!
        f.look(s, 1); s.done(); s.flush()
        let text = f.action + " today"
        try f.c.editHumanAction(f.goalID, action: f.action, to: text); s.refresh()
        XCTAssertEqual(s.current?.doneAction, text); XCTAssertNil(s.currentOutcome)
        XCTAssertEqual(s.lastViewedReview(s.current!), f.guide(1))
        XCTAssertEqual(s.approval(s.current!)?.approved, 0, "an approval is for the request as it was"); XCTAssertNotNil(s.notice)
        XCTAssertTrue(s.handledItems.isEmpty); XCTAssertEqual(s.progress?.total, 2)
        // Page history's entry from before shows it too.
        f.next(s); s.revisit(old, forward: false)
        XCTAssertEqual(s.current?.doneAction, text); XCTAssertNil(s.currentOutcome)
        // And when the new text links only one of them, or none, it's still that request.
        let one = "Review [one](\(f.goal.reviewGuides![0].link))"
        try f.c.editHumanAction(f.goalID, action: text, to: one); s.refresh()
        XCTAssertEqual(s.current?.kind, .review(goalID: f.goalID, guideID: f.guide(0), request: one)); XCTAssertNil(s.currentOutcome)
    }

    @MainActor func testAReviewThatChangedAfterItsApprovalIsNotApprovedUnseen() throws {
        let f = try Fixture(["one", "two"]); let s = f.session(), item = s.current!
        f.look(s, 0); s.done(); s.flush()
        f.newVersion(0); s.refresh()
        XCTAssertFalse(s.isApproved(item, f.guide(0)), "its new version needs a look"); XCTAssertNil(s.notice)
        f.look(s, 1); s.done(); s.flush()
        XCTAssertEqual(f.completions, 0); XCTAssertEqual(s.current?.id, item.id)
        // So does an agent's message. Within the undo delay the user is told.
        f.comment(on: 1); f.look(s, 0); s.done()
        XCTAssertEqual(s.pending?.completes, true, "the user's own comment changes nothing")
        f.leadReplies(on: 1); s.flush()
        XCTAssertEqual(f.completions, 0); XCTAssertNotNil(s.notice)
        XCTAssertTrue(s.isApproved(item, f.guide(0))); XCTAssertFalse(s.isApproved(item, f.guide(1)))
        s.notice = nil
        while s.current?.id != item.id { f.next(s) }
        f.look(s, 1); XCTAssertTrue(s.done()); s.flush()
        XCTAssertEqual(f.completions, 1)
        // One that changes while its own approval can still be undone.
        let h = try Fixture(["one", "two"]), u = h.session()
        h.look(u, 0); u.done(); h.newVersion(0); u.flush()
        XCTAssertNotNil(u.notice); XCTAssertEqual(u.approval(u.current!)?.approved, 0); XCTAssertNil(u.currentOutcome)
        // A single review's new version during the undo delay isn't approved unseen either.
        let g = try Fixture(["one"]), t = g.session()
        t.done(); g.newVersion(); t.flush()
        XCTAssertTrue(g.goal.humanActions.contains(g.action)); XCTAssertEqual(g.completions, 0)
        XCTAssertNotNil(t.notice)
        XCTAssertTrue(t.remaining.contains { $0.reviewGuideID == g.guide(0) })
    }

    @MainActor func testNextPassesTheWholeRequestAndKeepsItsApprovals() throws {
        let f = try Fixture(["one", "two", "three"]); let s = f.session(), item = s.current!
        f.look(s, 0); s.done(); s.flush()
        f.comment(on: 1); f.busy(); s.refresh()
        // One waits for the lead, another doesn't: it's passed over, not parked.
        XCTAssertFalse(s.waitsForLead(s.current!))
        XCTAssertTrue(f.next(s)); XCTAssertEqual(s.current?.doneAction, "Pick a date")
        XCTAssertTrue(s.handledItems.isEmpty); XCTAssertEqual(s.remaining.map(\.id).last, item.id)
        XCTAssertTrue(f.next(s)); XCTAssertEqual(s.current?.id, item.id)
        XCTAssertEqual(s.approval(s.current!)?.approved, 1)
    }

    @MainActor func testItIsParkedOnlyWhenEveryReviewNotApprovedWaitsForTheLead() throws {
        let f = try Fixture(["one", "two", "three"]); let s = f.session(), item = s.current!
        f.comment(on: 1); f.busy(); s.refresh(); XCTAssertFalse(s.waitsForLead(s.current!))
        f.comment(on: 2); s.refresh(); XCTAssertFalse(s.waitsForLead(s.current!), "the first is the user's")
        f.look(s, 0); s.done(); s.flush()
        XCTAssertTrue(s.waitsForLead(s.current!)); XCTAssertNil(s.currentOutcome, "it stays in front")
        XCTAssertTrue(f.next(s)); XCTAssertEqual(s.current?.doneAction, "Pick a date")
        XCTAssertEqual(s.handledItems.map(\.outcome), [.parked]); XCTAssertFalse(s.remaining.contains { $0.id == item.id })
        f.previous(s); XCTAssertEqual(s.currentOutcome, .parked); XCTAssertFalse(s.canDone); f.next(s)
        // An answer in either one brings the request back, with its approval.
        f.leadReplies(on: 2); s.refresh()
        XCTAssertTrue(s.remaining.contains { $0.id == item.id }); XCTAssertTrue(s.handledItems.isEmpty)
        XCTAssertEqual(s.approval(item)?.approved, 1)
        XCTAssertEqual(s.current?.doneAction, "Pick a date", "without taking the current one's place")
        // All of them wait, with nothing approved: a new session doesn't offer it, from the same data.
        f.comment(on: 0); f.comment("More", on: 2); s.refresh()
        XCTAssertFalse(f.session().remaining.contains { $0.hasSeveralReviews })
        f.idle()
        XCTAssertTrue(f.session().remaining.contains { $0.hasSeveralReviews }, "never hidden for good")
    }

    @MainActor func testTheLeadTakingItBackOrWorkingLeavesItInFront() throws {
        let f = try Fixture(["one", "two"]); let s = f.session(), item = s.current!
        f.look(s, 0); s.done(); s.flush()
        f.comment(on: 1); f.busy(); s.refresh(); f.leadReplies(on: 1); s.refresh(); f.newVersion(1); s.refresh(); f.idle(); s.refresh()
        XCTAssertEqual(s.current?.id, item.id); XCTAssertNil(s.currentOutcome)
        f.edit { $0.humanActions = [] }; s.refresh()
        XCTAssertEqual(s.current?.id, item.id); XCTAssertNil(s.currentOutcome, "theirs to read until they go on")
        XCTAssertNotNil(s.notice, "what was approved isn't counted")
        f.look(s, 1); XCTAssertFalse(s.canDone, "no request to approve")
        // Its reviews' own threads aren't listed beside it twice.
        f.next(s)
        XCTAssertEqual(s.handledItems.map(\.outcome), [.closed])
    }

    @MainActor func testAReplyToTheRequestEndsItAsOne() throws {
        let f = try Fixture(["one", "two"]); let s = f.session()
        f.look(s, 0); s.done()
        try f.c.replyToHumanAction(f.goalID, action: f.action, text: "Not yet"); s.refresh()
        XCTAssertEqual(s.currentOutcome, .replied); XCTAssertNil(s.notice); XCTAssertNil(s.pending)
        f.timers.forEach { $0() }; XCTAssertEqual(f.completions, 0)
        f.next(s); XCTAssertEqual(s.handledItems.map(\.outcome), [.replied])
        f.previous(s); XCTAssertEqual(s.currentOutcome, .replied); XCTAssertFalse(s.canDone)
    }

    @MainActor func testADeletedReviewDoesNotLeaveTheRequestStuck() throws {
        let f = try Fixture(["one", "two", "three"]); let s = f.session()
        f.look(s, 0); s.done(); f.look(s, 1); s.done(); s.flush()
        f.edit { $0.reviewGuides!.remove(at: 2) }; s.refresh()
        XCTAssertEqual(s.approval(s.current!)?.approved, 2); XCTAssertEqual(s.approval(s.current!)?.total, 2)
        XCTAssertTrue(s.canDone, "the one on the page completes it"); s.done(); s.flush()
        XCTAssertEqual(f.completions, 1)
        // Down to one review it's that review's item, where the user was.
        let g = try Fixture(["one", "two"]), t = g.session()
        g.look(t, 0)
        g.edit { $0.reviewGuides!.remove(at: 1) }; t.refresh()
        XCTAssertEqual(t.current?.reviewGuideID, g.guide(0)); XCTAssertNil(t.currentOutcome)
        XCTAssertTrue(t.done()); t.flush(); XCTAssertEqual(g.completions, 1)
    }

    @MainActor func testARefusedCompletionCanBeApprovedAgain() throws {
        let f = try Fixture(["one", "two"])
        var fail = true
        var hooks = InboxSession.Host.coordinator(f.c) { _, body in f.timers.append(body); return {} }
        let complete = hooks.complete
        hooks.complete = { if fail { throw YmuxError.message("Disk full") }; try complete($0) }
        let s = InboxSession(host: hooks), item = s.current!
        f.look(s, 0); s.done(); f.look(s, 1); s.done(); s.flush()
        XCTAssertEqual(s.notice, "Couldn't mark it done: Disk full")
        XCTAssertTrue(s.remaining.contains { $0.id == item.id }); XCTAssertTrue(s.handledItems.isEmpty)
        fail = false
        while s.current?.id != item.id { f.next(s) }
        f.look(s, 0); XCTAssertFalse(s.canDone, "this approval stands")
        f.look(s, 1); XCTAssertTrue(s.done()); s.flush(); XCTAssertEqual(f.completions, 1)
    }

    // MARK: Previous (#380)

    @MainActor func testGoingBackToAParkedReviewShowsItReadOnlyAndTheLeadsReplyOpensItAgain() throws {
        let f = try Fixture(["one"]); let s = f.session()
        f.comment(); f.busy(); s.refresh(); s.next()
        XCTAssertTrue(s.previous())
        XCTAssertEqual(s.current?.reviewGuideID, f.guide(0))
        XCTAssertEqual(s.currentOutcome, .parked); XCTAssertFalse(s.done(), "no approval while it's parked")
        XCTAssertFalse(s.remaining.contains { $0.reviewGuideID != nil }, "still the lead's")
        s.refresh(); XCTAssertEqual(s.currentOutcome, .parked)
        XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.doneAction, "Pick a date")
        XCTAssertEqual(s.handledItems.map(\.outcome), [.parked])
        s.previous(); f.leadReplies(); s.refresh()
        XCTAssertEqual(s.current?.reviewGuideID, f.guide(0)); XCTAssertNil(s.currentOutcome)
        XCTAssertTrue(s.done()); s.flush(); XCTAssertEqual(f.completions, 1)
    }

    @MainActor func testGoingBackFromAReviewNeitherParksNorPassesIt() throws {
        // The review is second: the user goes back from it after commenting, with the lead at work.
        let f = try Fixture(["one"], others: ["Pick a date"]); let s = f.session()
        XCTAssertTrue(s.reach { $0.reviewGuideID == nil })
        s.next(); XCTAssertEqual(s.current?.reviewGuideID, f.guide(0))
        f.comment(); f.busy(); s.refresh()
        let before = s.progress
        XCTAssertTrue(s.previous()); XCTAssertEqual(s.current?.doneAction, "Pick a date")
        XCTAssertTrue(s.handledItems.isEmpty, "not parked")
        XCTAssertEqual(s.progress?.total, before?.total)
        s.refresh(); f.leadReplies(); s.refresh(); XCTAssertTrue(s.handledItems.isEmpty)
        s.next()
        XCTAssertEqual(s.current?.reviewGuideID, f.guide(0)); XCTAssertNil(s.currentOutcome)
        XCTAssertEqual(s.progress?.position, before?.position)
        XCTAssertTrue(s.done(), "approved as if the user had never left it")
    }

    @MainActor func testGoingBackFromAThreadOnlyReviewKeepsItTheUsers() throws {
        let f = try Fixture(["one"])
        f.comment(); f.leadReplies(asks: true)
        f.edit { $0.humanActions = []; $0.reviewGuides![0].unseenAt = Date() }
        let s = f.session()
        XCTAssertTrue(s.reach { $0.reviewGuideID == nil })
        s.next(); XCTAssertEqual(s.current?.reviewGuideID, f.guide(0))
        f.edit { $0.reviewGuides![0].unseenAt = nil; $0.reviewGuides![0].comments[0].replies.append(ReviewReply(authorID: "human", body: "Keep it")) }
        s.refresh()
        s.previous()
        XCTAssertTrue(s.handledItems.isEmpty); XCTAssertEqual(s.progress?.total, 2)
        s.next(); XCTAssertEqual(s.current?.reviewGuideID, f.guide(0)); XCTAssertNil(s.currentOutcome)
        // Left with Next it's read, and going back shows that.
        s.next(); XCTAssertEqual(s.handledItems.map(\.outcome), [.read])
        s.previous(); XCTAssertEqual(s.current?.reviewGuideID, f.guide(0)); XCTAssertEqual(s.currentOutcome, .read)
        XCTAssertTrue(s.currentIsRevisited)
    }

    @MainActor func testGoingBackAndForthKeepsARequestsApprovalsAndUndo() throws {
        let f = try Fixture(["one", "two"]); let s = f.session(), item = s.current!
        f.next(s); XCTAssertEqual(s.current?.doneAction, "Pick a date")
        f.previous(s); XCTAssertEqual(s.current?.id, item.id); XCTAssertNil(s.currentOutcome)
        f.look(s, 0); s.done()
        f.next(s); f.previous(s)
        XCTAssertEqual(s.approval(s.current!)?.approved, 1); XCTAssertNotNil(s.pending, "still undoable")
        XCTAssertNil(s.currentOutcome); XCTAssertFalse(s.currentIsRevisited)
        s.revisit(item, forward: false)
        XCTAssertNotNil(s.pending)
        s.flush(); XCTAssertEqual(s.approval(s.current!)?.approved, 1)
        f.look(s, 1); s.done(); s.flush()
        XCTAssertEqual(f.completions, 1)
        f.previous(s); XCTAssertEqual(s.current?.id, item.id); XCTAssertEqual(s.currentOutcome, .done); XCTAssertTrue(s.currentIsRevisited)
        XCTAssertFalse(s.done()); XCTAssertEqual(f.completions, 1)
        XCTAssertFalse(s.currentIsFinished)
    }

    @MainActor func testARequestWithSeveralReviewsPausedOrTakenFromKeepsItsPlaceAndApprovals() throws {
        let f = try Fixture(["one", "two"]); let s = f.session(), item = s.current!, other = f.c.state.goals!.first { $0.title == "Other" }!
        f.look(s, 1); s.done()
        s.show(.init(goalID: other.id)); XCTAssertTrue(s.isPaused); XCTAssertFalse(s.canDone); XCTAssertEqual(s.pageItem?.doneAction, "Pick a date")
        XCTAssertNil(s.viewedReview(item), "another goal's page")
        // Undo there is for that approval only, and stays.
        XCTAssertTrue(s.undo()); XCTAssertEqual(s.current?.id, item.id); XCTAssertEqual(s.approval(item)?.approved, 0); XCTAssertTrue(s.isPaused)
        XCTAssertTrue(s.next()); XCTAssertEqual(s.lastViewedReview(item), f.guide(1))
        f.look(s, 1); s.done()
        let entry = GoalLedgerEntry(author: "Lead", authorID: "lead", kind: "message", body: "Which?", actions: ["Pick a date"])
        func taken(_ goal: String, _ entry: GoalLedgerEntry) -> Bool { s.follow(goalID: goal) { f.c.view.inboxItem(notifiedBy: entry, goalID: goal, among: $0) } }
        XCTAssertTrue(taken(other.id, entry)); s.show(.init(goalID: other.id))
        XCTAssertEqual(s.current?.doneAction, "Pick a date"); XCTAssertEqual(s.whereYouWere?.id, item.id)
        XCTAssertEqual(s.approval(item)?.approved, 1); XCTAssertNotNil(s.pending)
        // Undo from there goes back to the review it was for.
        XCTAssertTrue(s.undo()); XCTAssertEqual(s.current?.id, item.id); XCTAssertEqual(s.lastViewedReview(item), f.guide(1))
        // A thread's notification takes the user to its request; it's the same one when it's in front.
        XCTAssertTrue(taken(f.goalID, GoalLedgerEntry(author: "Lead", authorID: "lead", kind: "message", body: "Replied in [two](\(f.goal.reviewGuides![1].link))")))
        XCTAssertEqual(s.current?.id, item.id)
        f.look(s, 0); s.done(); f.look(s, 1); s.done(); s.flush(); XCTAssertEqual(f.completions, 1)
    }

    @MainActor func testAnApprovalVoidedWhileTheUserIsElsewhereShowsWhenTheyReturn() throws {
        let f = try Fixture(["one", "two"]); let s = f.session()
        f.look(s, 0); s.done(); s.flush(); f.next(s)
        f.newVersion(0); s.refresh(); f.previous(s)
        XCTAssertEqual(s.approval(s.current!)?.approved, 0); XCTAssertNil(s.currentOutcome)
        f.look(s, 0); XCTAssertTrue(s.done())
    }

    @MainActor func testGoingBackToAReviewOfAGoalThatClosedSnoozedOrWasDeletedIsNeverStuck() throws {
        for change in ["done", "snoozed", "deleted", "review gone"] {
            let f = try Fixture(["one"], others: ["Pick a date", "Sign"]); let s = f.session()
            XCTAssertTrue(s.reach { $0.reviewGuideID != nil })
            s.next()
            switch change {
            case "done": f.edit { $0.status = "done" }
            case "snoozed": try f.c.setGoalStatus(f.goalID, status: "snoozed", until: Date().addingTimeInterval(600))
            case "deleted": f.c.state.goals!.remove(at: f.index)
            default: f.edit { $0.reviewGuides = []; $0.humanActions = [] }
            }
            s.refresh()
            let here = s.current?.id
            let back = s.previous()
            if change == "snoozed" {
                XCTAssertTrue(back, change)
                XCTAssertEqual(s.currentOutcome, .snoozed, change)
                XCTAssertFalse(s.done(), change)
            } else if back { XCTAssertNil(s.current?.reviewGuideID, change) }
            if back { XCTAssertTrue(s.next(), change); XCTAssertEqual(s.current?.id, here, change) }
        }
    }

    @MainActor func testMarkingTheGoalDoneLeavesAReviewButItsRequestsDoneOrReplyDoesNot() throws {
        for end in ["goal", "request", "reply", "lead"] {
            let f = try Fixture(["one", "two"]); let s = f.session()
            XCTAssertTrue(s.reach { $0.hasSeveralReviews })
            let item = s.current!
            if end == "goal" { f.comment(); f.comment(on: 1); f.busy(); s.refresh() }  // also while the lead works on comments
            switch end {
            case "goal": try f.c.setGoalStatus(f.goalID, status: "done")
            case "request": try f.c.completeHumanAction(f.goalID, action: f.action)
            case "reply": try f.c.replyToHumanAction(f.goalID, action: f.action, text: "Not yet")
            default: f.edit { $0.humanActions = [] }
            }
            s.refresh()
            XCTAssertEqual(s.currentIsFinished, end == "goal", end)
            guard end == "goal" else { XCTAssertEqual(s.current?.id, item.id, end); continue }
            XCTAssertEqual(s.currentOutcome, .goalDone)
            s.goOn(); XCTAssertEqual(s.current?.doneAction, "Pick a date", "nothing else of the goal's")
            XCTAssertFalse(s.previous(), "the completed goal is skipped")
            try f.c.setGoalStatus(f.goalID, status: "active"); s.refresh()
            XCTAssertTrue(s.previous(), "the reopened goal is available again")
            XCTAssertEqual(s.current?.id, item.id)
            XCTAssertEqual(s.currentOutcome, .parked, "the lead still works on the comments")
            f.idle(); s.refresh()
            XCTAssertNil(s.currentOutcome)
            XCTAssertTrue(s.remaining.contains { $0.id == item.id }, "back")
        }
    }

    // MARK: A Done that wasn't saved is never silent

    @MainActor func testALeadTakingBackOrRewordingAReviewRequestDuringTheUndoTellsTheUser() throws {
        for change in ["removed", "reworded", "reworded while the lead works on a comment"] {
            let f = try Fixture(["one"]); let s = f.session()
            if change.contains("comment") { f.comment(); f.busy(); s.refresh() }
            s.done()
            f.edit { $0.humanActions = change == "removed" ? [] : [f.action + " again"] }
            s.refresh()
            XCTAssertNil(s.pending, change)
            XCTAssertNotNil(s.notice, change)
            f.timers.forEach { $0() }
            XCTAssertEqual(f.completions, 0, change)
        }
    }

    @MainActor func testTheUsersOwnReplyOrCompletionDuringTheUndoIsNotANotice() throws {
        let f = try Fixture(["one"]); let s = f.session()
        s.done()
        try f.c.replyToHumanAction(f.goalID, action: f.action, text: "Not yet"); s.refresh()
        XCTAssertNil(s.pending); XCTAssertNil(s.notice)
        XCTAssertEqual(s.handledItems.map(\.outcome), [.replied])
        XCTAssertEqual(f.completions, 0)
        let g = try Fixture(["one"]), t = g.session()
        t.done()
        try g.c.completeHumanAction(g.goalID, action: g.action); t.refresh()
        XCTAssertNil(t.notice); XCTAssertEqual(g.completions, 1, "not twice")
    }

    @MainActor func testAnEarlierReplyToTheSameWordsDoesNotHideANotice() throws {
        let f = try Fixture(["one"])
        try f.c.replyToHumanAction(f.goalID, action: f.action, text: "Later")
        f.edit { $0.humanActions = [f.action] }
        let s = f.session()
        XCTAssertTrue(s.reach { $0.reviewGuideID != nil })
        s.done()
        f.edit { $0.humanActions = [] }; s.refresh()
        XCTAssertNotNil(s.notice, "the old reply isn't an answer to this one")
    }

    @MainActor func testLeavingWithADoneThatNoLongerAppliesKeepsTheNotice() throws {
        let f = try Fixture(["one"]); let s = f.session()
        s.done()
        f.edit { $0.humanActions = [] }
        s.exit()
        XCTAssertNotNil(s.notice); XCTAssertEqual(f.completions, 0)
    }

    @MainActor func testSnoozingTheGoalDuringTheUndoDoesNotWakeIt() throws {
        let f = try Fixture(["one"]); let s = f.session()
        s.done()
        try f.c.setGoalStatus(f.goalID, status: "snoozed", until: Date().addingTimeInterval(600)); s.refresh()
        f.timers.forEach { $0() }
        XCTAssertEqual(f.goal.status, "snoozed"); XCTAssertEqual(f.completions, 0)
        XCTAssertNotNil(s.notice)
    }
}

// MARK: A goal's requests together (#399)

extension InboxReviewFlowTests {
    /// On a real coordinator: a goal with a plain request and a request that links two reviews is
    /// one Inbox item listing both; Done on the plain one chooses the review request, and the last
    /// approval completes it and goes on to the next goal.
    @MainActor func testAGoalsActionAndItsReviewsRequestAreOneItem() throws {
        let f = try Fixture(["one", "two"])
        let earlier = Date().addingTimeInterval(-900)
        f.edit { goal in
            goal.humanActions.insert("Approve the notes", at: 0)
            goal.ledgerEntries!.insert(GoalLedgerEntry(author: "Lead", authorID: f.c.state.sessions[0].id, kind: "message", body: "Notes", actions: ["Approve the notes"], createdAt: earlier), at: 0)
        }
        let s = f.session()
        XCTAssertEqual(s.current?.doneAction, "Approve the notes")
        XCTAssertEqual(s.rows.map { $0.item.doneAction }, ["Approve the notes", f.action])
        XCTAssertEqual(s.progress?.total, 2, "this goal and the other one")
        f.open(s)
        XCTAssertTrue(s.done()); f.open(s)
        XCTAssertEqual(s.current?.doneAction, f.action, "the goal's other request is next")
        XCTAssertEqual(s.progress?.position, 1)
        s.flush()
        XCTAssertFalse(f.goal.humanActions.contains("Approve the notes"))
        XCTAssertEqual(s.rows.first?.state, .over(.done))
        f.look(s, 0); XCTAssertTrue(s.done())
        f.look(s, 1); XCTAssertTrue(s.done())
        f.open(s)
        XCTAssertEqual(s.current?.doneAction, "Pick a date", "nothing of the goal is open: the next goal")
        XCTAssertEqual(s.progress?.position, 2)
        s.flush()
        XCTAssertTrue(f.goal.humanActions.isEmpty)
    }
}
