import XCTest
@testable import YmuxCore

/// One session of Inbox mode (#376): the current item, passing over, Done with its undo, and
/// what becomes of items. A fake host stands in for the coordinator and the remote hosts.
final class InboxSessionTests: XCTestCase {
    @MainActor private final class FakeHost {
        var items: [InboxItem]
        var outcomes: [String: InboxSession.Outcome] = [:]
        var edits: [String: String] = [:]
        var completed: [InboxSession.PendingDone] = []
        var failCompletion: String?
        var sending: Set<String> = []
        var timers: [(id: Int, run: @MainActor () -> Void)] = []
        var cancelled: Set<Int> = []
        private var nextTimer = 0
        var clock = Date(timeIntervalSince1970: 1000)
        init(_ items: [InboxItem]) { self.items = items }
        func isOpen(_ item: InboxItem, _ action: String) -> Bool { items.contains { $0.id == item.id && $0.doneAction == action } }
        func complete(_ done: InboxSession.PendingDone) throws {
            if let failCompletion { throw YmuxError.message(failCompletion) }
            completed.append(done)
            // A remote host's view keeps showing the action until it answers.
            if done.item.hostID != nil { return }
            items.removeAll { $0.id == done.item.id }
        }
        func fire() { let due = timers.filter { !cancelled.contains($0.id) }; timers = []; due.forEach { $0.run() } }
        var gone: Set<String> = []
        /// The goal whose page shows a question's agent.
        var questionGoals: [String: String] = [:]
        func pageGoal(_ item: InboxItem) -> String? {
            if case .attention(let session, _) = item.kind { return questionGoals[session] }
            return item.goalID
        }
        /// Items the user ended themselves (a reply, a completion).
        var ended: Set<String> = []
        func session(scope: InboxSession.Scope? = nil) -> InboxSession {
            InboxSession(host: .init(items: { self.items }, isOpen: { self.isOpen($0, $1) }, outcome: { item, _ in self.outcomes[item.id] ?? .closed },
                                     humanEntry: { _ in nil }, userEnded: { item, _ in self.ended.contains(item.id) }, held: { _, _ in nil }, reviewMark: { _, _ in "1" },
                                     edited: { self.edits[$0.id] }, complete: { try self.complete($0) }, isSending: { _, requestID in self.sending.contains(requestID) },
                                     isAvailable: { !self.gone.contains($0.id) }, pageGoal: { self.pageGoal($0) }, schedule: { _, body in let id = self.nextTimer; self.nextTimer += 1; self.timers.append((id, body)); return { self.cancelled.insert(id) } }),
                         scope: scope, now: { self.clock })
        }
    }
    private func action(_ goal: String, _ text: String, _ t: TimeInterval = 0, host: String? = nil) -> InboxItem {
        InboxItem(kind: .action(goalID: goal, action: text), date: Date(timeIntervalSince1970: t), hostID: host)
    }
    private func review(_ goal: String, _ guide: String, request: String?) -> InboxItem {
        InboxItem(kind: .review(goalID: goal, guideID: guide, request: request), date: Date(timeIntervalSince1970: 0))
    }

    @MainActor func testGroupScopeFiltersRequestsCountsAndGoalNavigation() {
        let outside = action("outside", "global"), local = action("shared", "local"), remote = action("shared", "remote", host: "mac")
        let date = Date(timeIntervalSince1970: 0)
        let question = InboxItem(kind: .attention(sessionID: "lead", attentionID: "question"), date: date, hostID: "mac")
        let standalone = InboxItem(kind: .attention(sessionID: "manager", attentionID: "question"), date: date)
        let nested = action("nested", "child")
        let h = FakeHost([standalone, outside, local, remote, question, nested])
        h.questionGoals["lead"] = "shared"
        let scope = InboxSession.Scope(id: "group:starred", title: "Starred", kind: .group, goalKeys: [SidebarOrder.key(host: "mac", goal: "shared"), "nested"])
        let s = h.session(scope: scope)

        XCTAssertEqual(s.remaining.map(\.id), [remote.id, question.id, nested.id])
        XCTAssertEqual(s.rows.map(\.item.id), [remote.id, question.id])
        XCTAssertEqual(s.progress?.position, 1)
        XCTAssertEqual(s.progress?.total, 2)
        XCTAssertEqual(s.waitingCount, 1)
        XCTAssertFalse(s.follow(outside))
        XCTAssertFalse(s.canRevisit(local))
        XCTAssertTrue(s.next())
        XCTAssertEqual(s.current?.id, nested.id)
        XCTAssertEqual(s.progress?.position, 2)
        XCTAssertEqual(s.progress?.total, 2)
        XCTAssertTrue(s.previous())
        XCTAssertEqual(s.current?.id, remote.id)
        XCTAssertEqual(s.progress?.position, 1)
        XCTAssertEqual(s.progress?.total, 2)
    }

    @MainActor func testScopedRequestsRefreshAndAllGoalsUsesTheUnfilteredQueue() {
        let outside = action("outside", "global"), inside = action("inside", "first"), new = action("inside", "new")
        let h = FakeHost([outside, inside])
        let global = h.session()
        XCTAssertTrue(global.next())
        global.exit()

        let scope = InboxSession.Scope(id: "status:needsYou", title: "Needs you", kind: .status, goalKeys: ["inside"])
        let scoped = h.session(scope: scope)
        XCTAssertEqual(scoped.current?.id, inside.id)
        h.items = [outside, new]
        scoped.refresh()
        _ = scoped.next()
        XCTAssertEqual(scoped.current?.id, new.id)
        h.items = [outside]
        scoped.refresh()
        _ = scoped.next()
        XCTAssertNil(scoped.current)
        XCTAssertEqual(scoped.waitingCount, 0)
        scoped.exit()

        global.reenter()
        XCTAssertNil(global.scope)
        XCTAssertEqual(global.current?.id, outside.id)
        XCTAssertEqual(global.remaining.map(\.id), [outside.id])
        let freshGlobal = h.session()
        XCTAssertEqual(freshGlobal.remaining.map(\.id), [outside.id])
    }

    @MainActor func testPageBackKeepsPendingDoneUntilInboxExit() {
        let a = action("a", "1"), b = action("b", "2")
        let h = FakeHost([a, b]), s = h.session()
        XCTAssertTrue(s.done())
        let pending = s.pending

        s.revisit(a, forward: false)
        XCTAssertEqual(s.current?.id, a.id)
        XCTAssertEqual(s.currentOutcome, .done)
        XCTAssertEqual(s.pending, pending)
        XCTAssertTrue(h.completed.isEmpty)
        s.revisit(b, forward: true)
        XCTAssertEqual(s.current?.id, b.id)
        XCTAssertEqual(s.pending, pending)

        s.exit()
        XCTAssertEqual(h.completed, [pending].compactMap { $0 })
        h.fire()
        XCTAssertEqual(h.completed.count, 1)
    }

    @MainActor func testPageBackAndForwardDoNotPassOrParkAReview() {
        let a = action("a", "1"), b = review("b", "guide", request: "review it"), c = action("c", "3")
        let h = FakeHost([a, b, c]), s = h.session()
        XCTAssertTrue(s.next())
        // The lead is now working on the visible review. Page Back still keeps it available.
        h.items[1] = InboxItem(kind: b.kind, date: b.date, waitsForLead: true)
        s.refresh()
        s.revisit(a, forward: false)
        XCTAssertEqual(s.remaining.map(\.id), [a.id, b.id, c.id])
        XCTAssertEqual(s.progress?.position, 1)

        s.revisit(b, forward: true)
        XCTAssertEqual(s.current?.id, b.id)
        XCTAssertEqual(s.remaining.map(\.id), [a.id, b.id, c.id])
        XCTAssertTrue(s.handledItems.isEmpty)
        XCTAssertTrue(h.completed.isEmpty)
        XCTAssertTrue(s.previous())
        XCTAssertEqual(s.current?.id, a.id)
        XCTAssertTrue(s.next())
        XCTAssertEqual(s.current?.id, b.id)
    }

    @MainActor func testPageHistoryCanRevisitAnOfflineHostButSkipsRemovedItems() {
        let a = action("a", "1"), b = action("b", "2", host: "remote")
        let h = FakeHost([a, b]), s = h.session()
        XCTAssertTrue(s.next())
        h.items = [a] // Last known goal still exists, but the offline host offers no fresh rows.
        s.revisit(a, forward: false)
        XCTAssertTrue(s.canRevisit(b))
        s.revisit(b, forward: true)
        XCTAssertEqual(s.current?.id, b.id)
        h.gone.insert(b.id)
        XCTAssertFalse(s.canRevisit(b))
    }

    @MainActor func testStartsOnTheFirstItemAndCountsProgress() {
        let h = FakeHost([action("a", "1"), action("b", "2"), action("c", "3")])
        let s = h.session()
        XCTAssertEqual(s.current?.goalID, "a")
        XCTAssertEqual(s.progress?.position, 1); XCTAssertEqual(s.progress?.total, 3)
        XCTAssertNil(FakeHost([]).session().current)
    }

    @MainActor func testNextPassesOverAnOpenItemToTheEnd() {
        let h = FakeHost([action("a", "1"), action("b", "2"), action("c", "3")])
        let s = h.session()
        XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.goalID, "b")
        XCTAssertEqual(s.progress?.position, 2)
        XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.goalID, "c")
        XCTAssertEqual(s.progress?.position, 3); XCTAssertEqual(s.progress?.total, 3)
        // Everything else was passed over: it comes around, oldest first.
        XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.goalID, "a")
        XCTAssertEqual(s.progress?.position, 1); XCTAssertEqual(s.progress?.total, 3)
        // Only this one left: nothing to go to, and it stays.
        h.items = [action("a", "1")]; s.refresh()
        XCTAssertFalse(s.next()); XCTAssertEqual(s.current?.goalID, "a")
    }

    @MainActor func testANewItemDoesNotTakeTheCurrentOnesPlace() {
        let h = FakeHost([action("b", "2")])
        let s = h.session()
        h.items = [action("a", "1"), action("b", "2")]; s.refresh()
        XCTAssertEqual(s.current?.goalID, "b")
        XCTAssertEqual(s.progress?.total, 2)
    }

    @MainActor func testAReplyRemovesTheItemAndItStaysCurrentAsRepliedUntilNext() {
        let h = FakeHost([action("a", "1"), action("b", "2")])
        let s = h.session()
        let a = s.current!
        h.outcomes[a.id] = .replied
        h.items.removeAll { $0.id == a.id }; s.refresh()
        XCTAssertEqual(s.current?.id, a.id)
        XCTAssertEqual(s.currentOutcome, .replied)
        XCTAssertEqual(s.waitingCount, 1)
        XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.goalID, "b")
        XCTAssertEqual(s.handledItems.map(\.outcome), [.replied])
        XCTAssertEqual(s.progress?.position, 2); XCTAssertEqual(s.progress?.total, 2)
    }

    @MainActor func testTheLeadAskingAgainBringsAnItemBack() {
        let h = FakeHost([action("a", "1"), action("b", "2")])
        let s = h.session()
        h.items.removeAll { $0.goalID == "a" }; s.refresh()
        XCTAssertEqual(s.currentOutcome, .closed)
        h.items.insert(action("a", "1"), at: 0); s.refresh()
        XCTAssertNil(s.currentOutcome)
        XCTAssertEqual(s.current?.goalID, "a")
        // It isn't counted as handled any more.
        XCTAssertTrue(s.handledItems.isEmpty)
    }

    @MainActor func testDoneWaitsForItsUndoAndThenCompletesOnce() {
        let h = FakeHost([action("a", "1"), action("b", "2")])
        let s = h.session()
        XCTAssertTrue(s.done())
        XCTAssertEqual(s.current?.goalID, "b", "Done goes on")
        XCTAssertTrue(h.completed.isEmpty, "not saved yet")
        XCTAssertEqual(s.progress?.position, 2)
        h.fire()
        XCTAssertEqual(h.completed.map(\.action), ["1"])
        XCTAssertNil(s.pending)
        h.fire(); s.flush()
        XCTAssertEqual(h.completed.count, 1, "once")
        XCTAssertEqual(s.handledItems.map(\.outcome), [.done])
    }

    @MainActor func testUndoBringsTheItemBackAndNothingIsSaved() {
        let h = FakeHost([action("a", "1"), action("b", "2")])
        let s = h.session()
        XCTAssertTrue(s.done())
        XCTAssertTrue(s.undo())
        XCTAssertEqual(s.current?.goalID, "a"); XCTAssertNil(s.currentOutcome)
        h.fire(); s.exit()
        XCTAssertTrue(h.completed.isEmpty)
        XCTAssertFalse(s.undo())
    }

    @MainActor func testTheLastDoneLeavesTheQueueEmptyAndUndoReturnsIt() {
        let h = FakeHost([action("a", "1")])
        let s = h.session()
        XCTAssertTrue(s.done())
        XCTAssertNil(s.current)
        XCTAssertTrue(s.undo())
        XCTAssertEqual(s.current?.goalID, "a")
    }

    @MainActor func testASecondDoneSavesTheFirstAtOnce() {
        let h = FakeHost([action("a", "1"), action("b", "2"), action("c", "3")])
        let s = h.session()
        s.done()
        s.done()
        XCTAssertEqual(h.completed.map(\.action), ["1"], "the first is saved; the second waits")
        XCTAssertEqual(s.pending?.action, "2")
        XCTAssertEqual(s.current?.goalID, "c")
    }

    @MainActor func testLeavingOrQuittingSavesTheWaitingDone() {
        let h = FakeHost([action("a", "1")])
        let s = h.session()
        s.done(); s.exit()
        XCTAssertEqual(h.completed.map(\.action), ["1"])
        s.exit()
        XCTAssertEqual(h.completed.count, 1)
        // The timer that was running doesn't save it again.
        h.fire()
        XCTAssertEqual(h.completed.count, 1)
    }

    @MainActor func testAReplyDuringTheDelayIsTheOnlyOutcome() {
        let h = FakeHost([action("a", "1"), action("b", "2")])
        let s = h.session()
        s.done()
        // The user replied to it from the discussion: it's closed.
        h.outcomes[action("a", "1").id] = .replied; h.ended = [action("a", "1").id]
        h.items.removeAll { $0.goalID == "a" }; s.refresh()
        XCTAssertNil(s.pending)
        h.fire(); s.exit()
        XCTAssertTrue(h.completed.isEmpty, "the Done isn't also saved")
        XCTAssertEqual(s.handledItems.first?.outcome, .replied)
        XCTAssertNil(s.notice)
    }

    @MainActor func testTheLeadChangingTheActionDuringTheDelayDropsTheDoneAndSaysSo() {
        let h = FakeHost([action("a", "1"), action("b", "2")])
        let s = h.session()
        s.done()
        // Reworded by the lead: a new request, and the old one is gone.
        h.items = [action("a", "1 and 2"), action("b", "2")]; s.refresh()
        XCTAssertNil(s.pending)
        XCTAssertTrue(h.completed.isEmpty)
        XCTAssertNotNil(s.notice)
        XCTAssertEqual(s.remaining.first?.goalID, "a", "the reworded request waits")
        h.fire()
        XCTAssertTrue(h.completed.isEmpty)
    }

    @MainActor func testAFailedSaveKeepsTheItemAndSaysWhy() {
        let h = FakeHost([action("a", "1"), action("b", "2")])
        let s = h.session()
        h.failCompletion = "Disk full"
        s.done(); h.fire()
        XCTAssertEqual(s.notice, "Couldn't mark it done: Disk full")
        XCTAssertEqual(s.remaining.map(\.goalID), ["a", "b"], "still waiting")
        XCTAssertNil(s.pending)
    }

    @MainActor func testARemoteDoneIsHiddenUntilItsHostAnswersAndReturnsIfRefused() {
        let h = FakeHost([action("a", "1", host: "h"), action("b", "2")])
        h.sending = []
        let s = h.session()
        let a = s.current!
        s.done()
        let requestID = s.pending!.requestID
        h.sending = [requestID]; h.completed.removeAll()
        // The remote host's view still shows the action until it answers.
        s.flush()
        XCTAssertFalse(s.remaining.contains { $0.id == a.id }, "sending: hidden")
        XCTAssertEqual(s.handledItems.map(\.outcome), [.done])
        // Refused: the command left the queue, and the action is still there after a while.
        h.sending = []
        s.refresh()
        XCTAssertFalse(s.remaining.contains { $0.id == a.id })
        h.clock = h.clock.addingTimeInterval(InboxSession.confirmGrace + 1)
        s.refresh()
        XCTAssertTrue(s.remaining.contains { $0.id == a.id }, "back in the queue")
        XCTAssertTrue(s.handledItems.isEmpty)
    }

    @MainActor func testARemoteDoneConfirmedByItsHostStaysHandled() {
        let h = FakeHost([action("a", "1", host: "h"), action("b", "2")])
        let s = h.session()
        s.done(); s.flush()
        h.items.removeAll { $0.goalID == "a" }; s.refresh()
        XCTAssertFalse(s.remaining.contains { $0.goalID == "a" })
        XCTAssertEqual(s.handledItems.map(\.outcome), [.done])
    }

    @MainActor func testReviewDoneCompletesItsRequestAndAThreadOnlyReviewHasNothingToComplete() {
        let h = FakeHost([review("g", "1", request: "Review [x]"), review("g", "2", request: nil)])
        let s = h.session()
        XCTAssertTrue(s.done()); h.fire()
        XCTAssertEqual(h.completed.map(\.action), ["Review [x]"])
        XCTAssertEqual(s.current?.reviewGuideID, "2")
        XCTAssertFalse(s.done(), "no request to complete")
        XCTAssertTrue(h.completed.count == 1)
    }

    @MainActor func testAnEditedActionStaysTheCurrentItem() {
        let h = FakeHost([action("a", "Old"), action("b", "2")])
        let s = h.session()
        let old = s.current!
        h.edits[old.id] = "New"
        h.items = [action("a", "New"), action("b", "2")]; s.refresh()
        XCTAssertEqual(s.current?.doneAction, "New")
        XCTAssertNil(s.currentOutcome)
        XCTAssertTrue(s.handledItems.isEmpty)
        XCTAssertEqual(s.progress?.position, 1)
    }

    @MainActor func testInboxSnoozesTheWholeGoalAndAdvancesBeforeSaving() {
        let a1 = action("a", "1"), a2 = action("a", "2"), sub = action("a-child", "3"), b = action("b", "4")
        let h = FakeHost([a1, a2, sub, b]), s = h.session()
        var saves = 0
        XCTAssertTrue(s.snooze(a1, descendantGoalIDs: ["a-child"], save: { complete in
            saves += 1
            h.items = [b]
            h.outcomes[a1.id] = .snoozed
            h.outcomes[a2.id] = .snoozed
            complete(.success(()))
        }))
        XCTAssertEqual(s.current?.id, b.id)
        XCTAssertEqual(s.remaining.map(\.id), [b.id])
        XCTAssertEqual(saves, 0)
        XCTAssertEqual(h.items.count, 4)
        h.fire()
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(s.current?.id, b.id)
        XCTAssertTrue(s.previous())
        XCTAssertEqual(s.currentOutcome, .snoozed)
    }

    @MainActor func testInboxSnoozeFailureRestoresTheGoalWithoutMovingBack() {
        let a1 = action("a", "1"), a2 = action("a", "2"), b = action("b", "3")
        let h = FakeHost([a1, a2, b]), s = h.session()
        var complete: InboxSession.SnoozeCompletion?
        XCTAssertTrue(s.snooze(a1, save: { complete = $0 }))
        h.fire()
        XCTAssertEqual(s.current?.id, b.id)
        XCTAssertEqual(s.remaining.map(\.id), [b.id], "the host has not answered yet")
        XCTAssertNil(s.notice)

        complete?(.failure(YmuxError.message("Disk full")))
        XCTAssertEqual(s.notice, "Couldn't snooze the goal: Disk full")
        XCTAssertEqual(s.current?.id, b.id)
        XCTAssertEqual(Set(s.remaining.map(\.id)), [a1.id, a2.id, b.id])
        XCTAssertTrue(s.previous())
        XCTAssertEqual(s.current?.id, a1.id)
        XCTAssertNil(s.currentOutcome)
        XCTAssertTrue(s.canDone)
    }

    @MainActor func testASnoozedOrAnsweredItemLeavesWithThatOutcome() {
        let h = FakeHost([action("a", "1"), action("b", "2")])
        let s = h.session()
        h.outcomes[action("a", "1").id] = .snoozed
        h.items.removeAll { $0.goalID == "a" }; s.refresh()
        XCTAssertEqual(s.currentOutcome, .snoozed)
        s.next()
        XCTAssertEqual(s.handledItems.map(\.outcome), [.snoozed])
    }

    // MARK: Previous (#380)

    @MainActor private func at(_ s: InboxSession, _ goal: String?, _ position: Int?, of total: Int?, _ line: UInt = #line) {
        XCTAssertEqual(s.current?.goalID, goal, line: line)
        XCTAssertEqual(s.progress?.position, position, line: line); XCTAssertEqual(s.progress?.total, total, line: line)
    }
    @MainActor private func four() -> FakeHost { FakeHost([action("a", "1"), action("b", "2"), action("c", "3"), action("d", "4")]) }

    @MainActor func testProgressOmitsAnUnvisitedGoalAnsweredOutsideInbox() throws {
        let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = InboxSession(host: .coordinator(f.c, schedule: { _, _ in {} }))
        XCTAssertEqual(s.current?.goalID, f.g)
        let other = try XCTUnwrap(f.c.state.goals?.first { $0.id != f.g })
        XCTAssertEqual(s.progress?.total, 2)

        s.exit()
        try f.c.replyToHumanAction(other.id, action: "Call", text: "I will call")
        s.reenter()
        at(s, f.g, 1, of: 1)
        XCTAssertFalse(s.canGoBack)
        XCTAssertFalse(s.previous())
    }

    @MainActor func testProgressAndPreviousOmitAVisitedGoalNoLongerOnItsHost() {
        let remote = action("a", "1", host: "remote")
        let b = action("b", "2"), c = action("c", "3")
        let h = FakeHost([remote, b, c]), s = h.session()
        XCTAssertTrue(s.next())
        at(s, "b", 2, of: 3)

        h.items.removeAll { $0.id == remote.id }
        h.gone.insert(remote.id)
        s.refresh()
        at(s, "b", 1, of: 2)
        XCTAssertFalse(s.canGoBack)
        XCTAssertFalse(s.previous())
        XCTAssertTrue(s.next())
        at(s, "c", 2, of: 2)
        XCTAssertTrue(s.previous())
        at(s, "b", 1, of: 2)
    }

    @MainActor func testProgressAndPreviousOmitAGoalThatWasMarkedDoneWhileInboxWasClosed() throws {
        let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = InboxSession(host: .coordinator(f.c, schedule: { _, _ in {} }))
        XCTAssertEqual(s.current?.goalID, f.g)

        s.exit()
        try f.c.setGoalStatus(f.g, status: "done")
        s.reenter()
        XCTAssertEqual(s.current?.doneAction, "Call")
        XCTAssertEqual(s.progress?.position, 1)
        XCTAssertEqual(s.progress?.total, 1)
        XCTAssertFalse(s.canGoBack)
    }

    @MainActor func testPreviousGoesBackStepByStepAndNextForwardAgain() {
        let h = four(), s = h.session()
        XCTAssertFalse(s.canGoBack); XCTAssertFalse(s.previous()); at(s, "a", 1, of: 4)
        s.next(); s.next(); at(s, "c", 3, of: 4)
        XCTAssertTrue(s.canGoBack)
        XCTAssertTrue(s.previous()); at(s, "b", 2, of: 4)
        XCTAssertNil(s.currentOutcome); XCTAssertFalse(s.currentIsRevisited)
        XCTAssertTrue(s.previous()); at(s, "a", 1, of: 4)
        XCTAssertFalse(s.canGoBack); XCTAssertFalse(s.previous()); at(s, "a", 1, of: 4)
        XCTAssertEqual(s.remaining.map(\.goalID), ["a", "b", "c", "d"], "nothing is passed over any more")
        s.next(); at(s, "b", 2, of: 4)
        s.next(); at(s, "c", 3, of: 4)
        s.next(); at(s, "d", 4, of: 4)
        // Around: each comes once more, and Previous goes on to the last ones looked at.
        s.next(); at(s, "a", 1, of: 4)
        // A is ahead after the wrap. Previous now walks D → C → B without counting A before them.
        XCTAssertTrue(s.previous()); at(s, "d", 3, of: 4)
        s.previous(); s.previous(); at(s, "b", 1, of: 4)
        XCTAssertFalse(s.canGoBack, "each item once: a is ahead now")
        s.next(); s.next(); s.next(); at(s, "a", 1, of: 4)
        XCTAssertTrue(h.completed.isEmpty); XCTAssertTrue(s.handledItems.isEmpty)
    }

    @MainActor func testASkippedItemCanBeHandledAfterGoingBackAndThenItGoesOnToWhereTheUserWas() {
        let h = four(), s = h.session()
        s.next(); s.next(); s.previous(); s.previous(); at(s, "a", 1, of: 4)
        XCTAssertTrue(s.done()); at(s, "b", 2, of: 4)
        h.fire()
        XCTAssertEqual(h.completed.map(\.action), ["1"])
        s.next(); at(s, "c", 3, of: 4)
        s.next(); at(s, "d", 4, of: 4)
        s.next(); at(s, "b", 2, of: 4)
    }

    @MainActor func testGoingBackToADoneShowsItReadOnlyAndUndoStillWorksThere() {
        let h = four(), s = h.session()
        s.done(); at(s, "b", 2, of: 4)
        XCTAssertTrue(s.previous()); at(s, "a", 1, of: 4)
        XCTAssertEqual(s.currentOutcome, .done); XCTAssertTrue(s.currentIsRevisited)
        XCTAssertNotNil(s.pending, "its undo is still running")
        XCTAssertFalse(s.done(), "not twice")
        XCTAssertTrue(s.undo()); at(s, "a", 1, of: 4)
        XCTAssertNil(s.currentOutcome); XCTAssertFalse(s.currentIsRevisited)
        h.fire(); XCTAssertTrue(h.completed.isEmpty)
        // It's an ordinary item again, and the one that was ahead still is.
        s.next(); at(s, "b", 2, of: 4)
        s.previous()
        s.done(); s.previous(); h.fire(); at(s, "a", 1, of: 4)
        XCTAssertEqual(h.completed.map(\.action), ["1"], "saved once while it's shown")
        XCTAssertEqual(s.currentOutcome, .closed, "what its host says (the fake's default)")
        XCTAssertFalse(s.done()); XCTAssertFalse(s.undo())
        s.next(); at(s, "b", 2, of: 4)
        h.fire(); XCTAssertEqual(h.completed.count, 1)
    }

    @MainActor func testUndoGoesBackToItsItemFromAnywhere() {
        let h = four(), s = h.session()
        s.next(); s.done(); s.next(); at(s, "d", 4, of: 4)
        XCTAssertTrue(s.undo()); at(s, "b", 2, of: 4)
        s.next(); at(s, "c", 3, of: 4); s.next(); at(s, "d", 4, of: 4)
        // From before it too.
        s.previous(); s.previous(); s.done(); s.previous(); s.previous(); at(s, "a", 1, of: 4)
        XCTAssertTrue(s.undo()); at(s, "b", 2, of: 4)
        XCTAssertEqual(h.completed.count, 0)
        s.next(); at(s, "c", 3, of: 4)
        // And from the empty window.
        let one = FakeHost([action("a", "1")]), t = one.session()
        t.done(); XCTAssertNil(t.current); XCTAssertTrue(t.canGoBack)
        t.undo(); XCTAssertEqual(t.current?.goalID, "a"); XCTAssertFalse(t.canGoBack)
    }

    @MainActor func testGoingBackToAHandledItemShowsItsOutcomeAndNextReturns() {
        for outcome in [InboxSession.Outcome.replied, .snoozed, .answered, .closed] {
            let h = four(), s = h.session(), a = s.current!
            h.outcomes[a.id] = outcome; h.items.removeFirst(); s.refresh()
            XCTAssertFalse(s.currentIsRevisited, "it just happened in front of the user")
            s.next(); at(s, "b", 2, of: 4)
            s.previous(); at(s, "a", 1, of: 4)
            XCTAssertEqual(s.currentOutcome, outcome); XCTAssertTrue(s.currentIsRevisited, "so nothing moves on by itself")
            XCTAssertFalse(s.done())
            s.refresh(); XCTAssertEqual(s.currentOutcome, outcome); XCTAssertTrue(s.currentIsRevisited)
            s.next(); at(s, "b", 2, of: 4)
            // The lead asks again while it's shown: it's open again.
            s.previous(); h.items.insert(a, at: 0); s.refresh()
            XCTAssertNil(s.currentOutcome); XCTAssertFalse(s.currentIsRevisited)
            at(s, "a", 1, of: 4)
            XCTAssertTrue(s.done()); at(s, "b", 2, of: 4)
        }
    }

    @MainActor func testDoneAndAnAnswerGoForwardToWhatIsStillOpen() {
        let h = four(), s = h.session()
        s.next(); s.done(); h.fire(); at(s, "c", 3, of: 4)
        s.previous(); s.previous(); at(s, "a", 1, of: 4)
        // Next goes through each step, also the handled one.
        s.next(); at(s, "b", 2, of: 4); XCTAssertNotNil(s.currentOutcome)
        s.previous()
        XCTAssertTrue(s.done()); at(s, "c", 3, of: 4)
        s.previous(); at(s, "b", 2, of: 4); s.previous(); at(s, "a", 1, of: 4)
        s.next(); s.next(); at(s, "c", 3, of: 4)
        // An answer (goOn) does the same.
        let k = four(), t = k.session()
        t.next(); t.done(); k.fire(); t.previous(); t.previous()
        k.outcomes[t.current!.id] = .answered; k.items.removeFirst(); t.refresh()
        t.goOn(); at(t, "c", 3, of: 4)
        // When all of them are over, it goes on through the queue, and they're behind.
        let l = FakeHost([action("a", "1"), action("b", "2"), action("c", "3")]), u = l.session()
        u.next(); l.outcomes[u.current!.id] = .replied; l.items.remove(at: 1); u.refresh()
        u.previous(); at(u, "a", 1, of: 3)
        u.done(); at(u, "c", 3, of: 3)
        u.previous(); at(u, "b", 2, of: 3); XCTAssertEqual(u.currentOutcome, .replied)
    }

    @MainActor func testGoingBackFromAnEmptyWindow() {
        let h = FakeHost([action("a", "1"), action("b", "2")]), s = h.session()
        s.done(); s.done(); h.fire(); XCTAssertNil(s.current)
        XCTAssertTrue(s.previous()); at(s, "b", 2, of: 2)
        XCTAssertTrue(s.previous()); at(s, "a", 1, of: 2)
        s.next(); at(s, "b", 2, of: 2)
        XCTAssertFalse(s.next()); XCTAssertNil(s.current); XCTAssertEqual(s.handledItems.count, 2)
        XCTAssertTrue(s.previous()); at(s, "b", 2, of: 2)
    }

    @MainActor func testAnItemWhoseGoalIsGoneIsSkippedBothWays() {
        let h = four(), s = h.session()
        s.next(); s.next(); let b = action("b", "2"), c = action("c", "3")
        // Deleted, or its host isn't there any more.
        h.items.removeAll { $0.id == b.id }; h.gone = [b.id]; s.refresh()
        s.previous(); XCTAssertEqual(s.current?.goalID, "a")
        s.next(); XCTAssertEqual(s.current?.goalID, "c")
        s.previous()
        h.items.removeAll { $0.id == c.id }; h.gone = [b.id, c.id]; s.refresh()
        s.next(); XCTAssertEqual(s.current?.goalID, "d", "not stuck")
        s.previous(); XCTAssertEqual(s.current?.goalID, "a")
        h.gone = Set(four().items.map(\.id)); h.items = []; s.refresh()
        XCTAssertFalse(s.canGoBack); XCTAssertFalse(s.previous())
        XCTAssertFalse(s.next()); XCTAssertNil(s.current)
        // Its host is back, with its items: they're all there to go back to.
        h.gone = []; h.items = four().items; s.refresh()
        XCTAssertTrue(s.canGoBack)
        XCTAssertTrue(s.previous()); XCTAssertNil(s.currentOutcome)
    }

    @MainActor func testARemoteItemWhoseHostIsOfflineCanBeGoneBackTo() {
        // An offline host's view stays as it was, and its Done waits to be sent.
        let h = FakeHost([action("a", "1", host: "h"), action("b", "2")]), s = h.session()
        s.done(); h.sending = [s.pending!.requestID]; s.flush()
        s.previous(); at(s, "a", 1, of: 2)
        XCTAssertEqual(s.currentOutcome, .done); XCTAssertFalse(s.done())
        s.next(); at(s, "b", 2, of: 2)
        // Refused: it's the user's again, also while they look at it.
        s.previous(); h.sending = []; s.refresh(); h.clock += InboxSession.confirmGrace + 1; s.refresh()
        at(s, "a", 1, of: 2); XCTAssertNil(s.currentOutcome); XCTAssertTrue(s.done())
    }

    @MainActor func testAnItemEditedWhileAheadOrBehindIsFoundOnceUnderItsNewText() {
        let h = four(), s = h.session(), a = s.current!
        s.next()
        h.edits[a.id] = "New"; h.items[0] = action("a", "New"); s.refresh()
        s.previous()
        XCTAssertEqual(s.current?.doneAction, "New"); XCTAssertNil(s.currentOutcome)
        XCTAssertTrue(s.handledItems.isEmpty); at(s, "a", 1, of: 4)
        s.next(); s.next(); s.next(); at(s, "d", 4, of: 4)
        s.next(); XCTAssertEqual(s.current?.doneAction, "New")
    }

    @MainActor func testAnyWalkLosesAndRepeatsNothing() {
        // A fixed pseudo-random walk over every way to move, with the lead closing and adding things.
        var seed: UInt64 = 380
        func random(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
        for round in 0..<60 {
            let h = FakeHost((0..<(2 + round % 5)).map { action("g\($0)", "\($0)") }), s = h.session()
            var added = 0
            for _ in 0..<60 {
                let before = s.current?.id
                switch random(9) {
                case 0, 1, 2: s.next()
                case 3, 4, 5:
                    let could = s.canGoBack
                    XCTAssertEqual(s.previous(), could)
                    if could, let before, h.items.contains(where: { $0.id == before }), !h.gone.contains(before) {
                        // Back and forward again is where the user was.
                        let back = s.current?.id
                        s.next(); XCTAssertEqual(s.current?.id, before)
                        s.previous(); XCTAssertEqual(s.current?.id, back)
                    }
                case 6: s.done()
                case 7: if random(2) == 0 { s.undo() } else { h.fire() }
                default:
                    if random(2) == 0, !h.items.isEmpty { h.items.remove(at: random(h.items.count)) }
                    else { added += 1; h.items.append(action("n\(added)", "n\(added)")) }
                    s.refresh()
                }
                if let p = s.progress { XCTAssertTrue(p.position >= 1 && p.position <= p.total, "\(p)") }
                XCTAssertEqual(h.completed.count, Set(h.completed.map(\.action)).count, "each once")
                XCTAssertEqual(s.currentOutcome == nil, s.current.map { c in h.items.contains { $0.id == c.id } && s.pending?.item.id != c.id } ?? true)
            }
            // Everything that's still open comes up by going on.
            s.flush()
            var met: Set<String> = []
            for _ in 0..<(2 * h.items.count + 40) { if let c = s.current, s.currentOutcome == nil { met.insert(c.id) }; s.next() }
            XCTAssertEqual(met, Set(h.items.map(\.id)))
        }
    }

    @MainActor func testNewItemsWhileBackComeAfterWhatTheUserCameFrom() {
        let h = FakeHost([action("a", "1"), action("b", "2")]), s = h.session()
        s.next(); s.previous()
        h.items.insert(action("z", "0"), at: 0); s.refresh(); at(s, "a", 1, of: 3)
        s.next(); at(s, "b", 2, of: 3)
        s.next(); at(s, "z", 3, of: 3)
    }

    // MARK: Going on by itself (#380)

    @MainActor func testOnlyWhatTheUserFinishedInFrontOfThemGoesOnByItself() {
        func finished(_ outcome: InboxSession.Outcome, _ item: InboxItem) -> Bool {
            let h = FakeHost([item, action("z", "9")]), s = h.session()
            XCTAssertFalse(s.currentIsFinished, "open")
            h.outcomes[item.id] = outcome; h.items.removeFirst(); s.refresh()
            let result = s.currentIsFinished
            // Gone back to, it stays.
            s.next(); s.previous()
            XCTAssertEqual(s.current?.id, item.id); XCTAssertFalse(s.currentIsFinished, "\(outcome)")
            return result
        }
        let plain = action("a", "1"), guide = review("a", "g", request: "Review")
        for outcome in [InboxSession.Outcome.done, .answered, .snoozed, .goalDone] { XCTAssertTrue(finished(outcome, plain), "\(outcome)") }
        for outcome in [InboxSession.Outcome.replied, .closed] { XCTAssertFalse(finished(outcome, plain), "\(outcome)") }
        for outcome in [InboxSession.Outcome.goalDone, .snoozed] { XCTAssertTrue(finished(outcome, guide), "\(outcome)") }
        for outcome in [InboxSession.Outcome.done, .replied, .parked, .read, .closed] { XCTAssertFalse(finished(outcome, guide), "\(outcome)") }
    }

    @MainActor func testGoingOnFromAFinishedItemAvoidsEverythingElseOfItsGoal() {
        // Two more requests of the goal: one in the queue, one the user came back from.
        let h = FakeHost([action("a", "1"), action("a", "2"), action("b", "3"), action("a", "4")]), s = h.session()
        s.next(); s.previous(); XCTAssertEqual(s.current?.doneAction, "1")
        for item in h.items where item.goalID == "a" { h.outcomes[item.id] = .goalDone }
        h.items.removeAll { $0.goalID == "a" }; s.refresh()
        XCTAssertTrue(s.currentIsFinished)
        s.goOn(); XCTAssertEqual(s.current?.goalID, "b"); XCTAssertNil(s.currentOutcome)
        XCTAssertEqual(s.handledItems.map(\.outcome), [.goalDone, .goalDone, .goalDone])
        s.done(); XCTAssertNil(s.current, "nothing else")
    }

    // MARK: Away from the item (#388)

    /// The app opens the current item's page after it moves.
    @MainActor private func open(_ s: InboxSession, _ guide: String? = nil) { s.show(.init(goalID: s.current?.goalID, reviewGuideID: guide)); s.opened() }
    @MainActor private func go(_ s: InboxSession, _ goal: String?) { s.show(.init(goalID: goal)) }
    private func question(_ session: String) -> InboxItem { InboxItem(kind: .attention(sessionID: session, attentionID: "q"), date: Date(timeIntervalSince1970: 0)) }

    @MainActor func testNothingActsOnAnItemThatIsNotOnThePage() throws {
        let h = four(), s = h.session(); open(s)
        XCTAssertFalse(s.isPaused); XCTAssertTrue(s.canDone)
        s.next(); open(s); at(s, "b", 2, of: 4)
        for page in ["d", "elsewhere", nil] as [String?] {
            go(s, page)
            XCTAssertTrue(s.isPaused, page ?? "no goal"); XCTAssertTrue(s.isAway)
            XCTAssertFalse(s.canDone); XCTAssertFalse(s.done()); XCTAssertNil(s.pending); XCTAssertFalse(s.goOn())
            // Next and Previous only go back to it: the app opens it again.
            XCTAssertTrue(s.canGoBack)
            XCTAssertTrue(s.next()); at(s, "b", 2, of: 4)
            XCTAssertTrue(s.previous()); at(s, "b", 2, of: 4)
            XCTAssertEqual(s.remaining.map(\.goalID), ["b", "c", "d", "a"], "not passed over"); XCTAssertTrue(s.handledItems.isEmpty)
            XCTAssertEqual(s.pageItem?.goalID, page == "d" ? "d" : nil)
        }
        open(s); XCTAssertFalse(s.isPaused); XCTAssertNil(s.currentOutcome)
        // Another tab, review or agent of the same goal isn't away.
        s.show(.init(goalID: "b", reviewGuideID: "r")); XCTAssertFalse(s.isAway)
        XCTAssertTrue(s.done()); open(s); at(s, "c", 3, of: 4)
        h.fire(); XCTAssertEqual(h.completed.map(\.action), ["2"])
    }

    @MainActor func testAQuestionIsShownByItsAgentsPageAndOneOutsideAnyGoalByEveryPage() {
        let h = FakeHost([question("s"), question("free"), action("a", "1")]); h.questionGoals = ["s": "g"]
        let s = h.session()
        s.show(.init(goalID: "g")); XCTAssertFalse(s.isAway)
        go(s, "a"); XCTAssertTrue(s.isPaused); XCTAssertEqual(s.pageItem?.goalID, "a")
        go(s, "g"); s.next()
        XCTAssertEqual(s.current?.id, question("free").id)
        for page in ["g", "a", nil] as [String?] { go(s, page); XCTAssertFalse(s.isAway) }
        // A page can hold a question too.
        s.next(); open(s); go(s, "g")
        XCTAssertEqual(s.pageItem?.id, question("s").id)
        XCTAssertTrue(s.follow(s.pageItem!)); XCTAssertEqual(s.current?.id, question("s").id)
    }

    @MainActor func testANotificationTakesTheUserToItsGoalsItemAndNextBack() {
        let h = four(), s = h.session(); s.next(); open(s); at(s, "b", 2, of: 4)
        XCTAssertTrue(s.follow(goalID: "d")); open(s)
        XCTAssertEqual(s.current?.goalID, "d"); XCTAssertNil(s.currentOutcome); XCTAssertFalse(s.isPaused); XCTAssertTrue(s.canDone)
        XCTAssertEqual(s.whereYouWere?.goalID, "b")
        XCTAssertTrue(s.handledItems.isEmpty); XCTAssertEqual(Set(s.remaining.map(\.goalID)), ["a", "b", "c", "d"])
        XCTAssertEqual(s.remaining.last?.goalID, "a", "b isn't passed over")
        XCTAssertTrue(s.next()); open(s)
        XCTAssertEqual(s.current?.goalID, "b"); XCTAssertNil(s.currentOutcome); XCTAssertNil(s.whereYouWere)
        s.next(); open(s); XCTAssertEqual(s.current?.goalID, "c")
        XCTAssertTrue(h.completed.isEmpty)
    }

    @MainActor func testDoneReturnsToWhereTheUserWas() {
        let h = four(), s = h.session(); s.next(); open(s)
        s.follow(goalID: "d"); open(s)
        XCTAssertTrue(s.done()); open(s)
        XCTAssertEqual(s.current?.goalID, "b")
        XCTAssertEqual(s.pending?.action, "4")
        h.fire(); XCTAssertEqual(h.completed.map(\.action), ["4"])
        // So does what goes on by itself, and Undo finds the right one.
        h.items.append(question("q")); h.questionGoals = ["q": "x"]; s.refresh()
        s.follow(goalID: "x"); s.show(.init(goalID: "x"))
        XCTAssertEqual(s.current?.id, question("q").id)
        h.outcomes[question("q").id] = .answered; h.items.removeLast(); s.refresh()
        XCTAssertTrue(s.currentIsFinished); XCTAssertTrue(s.goOn()); open(s); XCTAssertEqual(s.current?.goalID, "b")
    }

    @MainActor func testSeveralNotificationsReturnLatestFirst() {
        let h = four(), s = h.session(); open(s)
        s.follow(goalID: "c"); open(s); s.follow(goalID: "d"); open(s)
        XCTAssertEqual(s.whereYouWere?.goalID, "c")
        s.next(); open(s); XCTAssertEqual(s.current?.goalID, "c"); XCTAssertEqual(s.whereYouWere?.goalID, "a")
        // Back to one already waiting: it's only there once.
        s.follow(goalID: "a"); open(s); XCTAssertEqual(s.current?.goalID, "a"); XCTAssertEqual(s.whereYouWere?.goalID, "c")
        s.done(); open(s); XCTAssertEqual(s.current?.goalID, "c"); XCTAssertNil(s.whereYouWere)
        s.next(); open(s); XCTAssertEqual(s.current?.goalID, "b")
        s.next(); open(s); XCTAssertEqual(s.current?.goalID, "d", "passed over first")
    }

    @MainActor func testWhatLeftTheQueueMeanwhileIsNotReturnedTo() {
        for done in [false, true] {
            let h = four(), s = h.session(); open(s)
            s.follow(goalID: "c"); open(s); s.follow(goalID: "d"); open(s)
            h.items.removeAll { $0.goalID == "c" }; s.refresh()
            XCTAssertEqual(s.whereYouWere?.goalID, "a", "c is over")
            if done { s.done() } else { s.next() }
            open(s); XCTAssertEqual(s.current?.goalID, "a")
            // It can still be looked at.
            s.previous(); open(s); XCTAssertEqual(s.current?.goalID, "c")
            let k = four(), t = k.session(); open(t)
            t.follow(goalID: "c"); open(t)
            k.items.removeAll { $0.goalID == "a" }; t.refresh()
            XCTAssertNil(t.whereYouWere)
            if done { t.done() } else { t.next() }
            open(t); XCTAssertEqual(t.current?.goalID, "b", "the next in the queue")
        }
    }

    @MainActor func testTheSameItemStaysAndAnotherOfItsGoalTakesItsPlace() {
        let h = FakeHost([action("a", "1", 1), action("b", "2", 2), action("a", "3", 3), action("a", "4", 4)]), s = h.session(); open(s)
        XCTAssertTrue(s.follow(goalID: "a") { $0.first { $0.doneAction == "1" } })
        XCTAssertEqual(s.current?.doneAction, "1"); XCTAssertNil(s.whereYouWere)
        XCTAssertTrue(s.follow(goalID: "a") { $0.first { $0.doneAction == "4" } }); open(s)
        // Another row of the goal in front of the user is only chosen: nothing is set aside (#399).
        XCTAssertEqual(s.current?.doneAction, "4"); XCTAssertNil(s.whereYouWere)
        // Only a message, or an old notification: the one in front is the goal's too, so it stays.
        XCTAssertTrue(s.follow(goalID: "a")); XCTAssertEqual(s.current?.doneAction, "4")
        // From another goal it's the oldest.
        s.follow(goalID: "b"); open(s)
        XCTAssertTrue(s.follow(goalID: "a")); XCTAssertEqual(s.current?.doneAction, "1")
        // Also when it was passed over, which it isn't any more.
        let k = FakeHost([action("a", "1"), action("b", "2"), action("c", "3")]), t = k.session()
        t.next(); open(t); t.follow(goalID: "a"); open(t)
        XCTAssertEqual(t.remaining.map(\.goalID), ["a", "b", "c"]); XCTAssertEqual(t.progress?.position, 1)
    }

    @MainActor func testAGoalWithNothingForTheUserIsOnlyLookedAt() {
        let h = four(), s = h.session(); s.next(); open(s)
        h.items.removeAll { $0.goalID == "d" }  // handled, snoozed, or a message only
        for goal in ["d", "unknown"] {
            XCTAssertFalse(s.follow(goalID: goal)); go(s, goal)
            XCTAssertEqual(s.current?.goalID, "b"); XCTAssertTrue(s.isPaused); XCTAssertNil(s.pageItem); XCTAssertNil(s.whereYouWere)
        }
        // One whose Done can still be undone isn't waiting either; the Undo stays and is for it.
        open(s); s.done(); open(s); XCTAssertEqual(s.current?.goalID, "c")
        XCTAssertFalse(s.follow(goalID: "b")); go(s, "b")
        XCTAssertTrue(s.isPaused); XCTAssertNil(s.pageItem); XCTAssertEqual(s.pending?.action, "2")
        XCTAssertTrue(s.undo()); open(s); XCTAssertEqual(s.current?.goalID, "b"); XCTAssertNil(s.currentOutcome)
        h.fire(); XCTAssertTrue(h.completed.isEmpty)
        s.next(); open(s); XCTAssertEqual(s.current?.goalID, "c", "what was paused then is next")
    }

    @MainActor func testUndoAcrossFollowingIsForItsOwnItem() {
        let h = four(), s = h.session(); open(s)
        s.done(); open(s); s.follow(goalID: "d"); open(s)
        XCTAssertEqual(s.pending?.action, "1"); XCTAssertEqual(s.current?.goalID, "d")
        // Undo from there; and where the user was is still to be gone back to.
        XCTAssertTrue(s.undo()); open(s); XCTAssertEqual(s.current?.goalID, "a"); XCTAssertEqual(Set(s.remaining.map(\.goalID)), ["a", "b", "c", "d"])
        s.next(); open(s); XCTAssertEqual(s.current?.goalID, "d"); s.next(); open(s); XCTAssertEqual(s.current?.goalID, "b")
        // Saved at its time while the user is away.
        s.done(); open(s); go(s, "elsewhere"); h.fire()
        XCTAssertEqual(h.completed.map(\.action), ["2"]); XCTAssertNil(s.pending); XCTAssertTrue(s.isPaused)
    }

    @MainActor func testHandlingThePagesRequestIsTheSameAsFollowing() {
        let h = four(), s = h.session(); open(s); go(s, "c")
        XCTAssertEqual(s.pageItem?.goalID, "c")
        XCTAssertTrue(s.follow(s.pageItem!)); open(s)
        XCTAssertEqual(s.current?.goalID, "c"); XCTAssertEqual(s.whereYouWere?.goalID, "a"); XCTAssertFalse(s.isPaused)
        s.done(); open(s); XCTAssertEqual(s.current?.goalID, "a")
        // A goal's oldest, and not one that's over.
        let k = FakeHost([action("a", "1", 1), action("b", "2", 2), action("b", "3", 3)]), t = k.session(); open(t); go(t, "b")
        XCTAssertEqual(t.pageItem?.doneAction, "2")
        k.items.remove(at: 1); t.refresh(); XCTAssertEqual(t.pageItem?.doneAction, "3")
        XCTAssertFalse(t.follow(action("b", "2")))
    }

    @MainActor func testFromAnEmptyWindow() {
        let h = FakeHost([action("a", "1")]), s = h.session(); open(s)
        s.done(); h.fire(); XCTAssertNil(s.current)
        go(s, "x"); XCTAssertFalse(s.isPaused); XCTAssertFalse(s.follow(goalID: "x")); XCTAssertNil(s.current)
        // A notification for something new is taken up; ⇧⌘J isn't needed first.
        h.items = [action("x", "9")]; s.refresh(); XCTAssertNil(s.current)
        XCTAssertTrue(s.follow(goalID: "x")); open(s)
        XCTAssertEqual(s.current?.doneAction, "9"); XCTAssertNil(s.whereYouWere); XCTAssertEqual(s.progress?.position, 2); XCTAssertEqual(s.progress?.total, 2)
        s.previous(); XCTAssertEqual(s.current?.goalID, "a"); XCTAssertEqual(s.currentOutcome, .closed)
    }

    @MainActor func testOneThatIsOverIsBehindTheUserAfterFollowing() {
        let h = four(), s = h.session(), a = s.current!; open(s)
        h.outcomes[a.id] = .replied; h.items.removeFirst(); s.refresh(); XCTAssertEqual(s.currentOutcome, .replied)
        s.follow(goalID: "c"); open(s)
        XCTAssertNil(s.whereYouWere); XCTAssertEqual(s.handledItems.map(\.outcome), [.replied])
        s.next(); open(s); XCTAssertEqual(s.current?.goalID, "b")
        s.previous(); open(s); s.previous(); open(s); XCTAssertEqual(s.current?.id, a.id)
    }

    @MainActor func testAReviewTheUserIsTakenFromIsNotParked() {
        let h = FakeHost([review("r", "guide", request: "review it"), action("b", "2"), action("c", "3")]), s = h.session(); open(s, "guide")
        h.items[0] = InboxItem(kind: h.items[0].kind, date: h.items[0].date, waitsForLead: true); s.refresh()
        XCTAssertTrue(s.waitsForLead(s.current!))
        s.follow(goalID: "c"); open(s)
        XCTAssertTrue(s.handledItems.isEmpty); XCTAssertEqual(s.whereYouWere?.reviewGuideID, "guide"); XCTAssertEqual(s.progress?.total, 3)
        s.done(); open(s, "guide"); XCTAssertEqual(s.current?.reviewGuideID, "guide"); XCTAssertNil(s.currentOutcome); XCTAssertTrue(s.canDone)
        // Nor one that's paused.
        go(s, "b"); XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.reviewGuideID, "guide"); XCTAssertEqual(s.handledItems.map(\.outcome), [])
    }

    @MainActor func testPreviousAndPageHistoryGoBackToWhereTheUserWasTakenFrom() {
        let h = four(), s = h.session(), a = s.current!; s.next(); open(s); let b = s.current!
        s.follow(goalID: "d"); open(s); let d = s.current!
        XCTAssertTrue(s.canGoBack)
        s.previous(); open(s); XCTAssertEqual(s.current?.id, b.id); XCTAssertNil(s.currentOutcome)
        s.next(); open(s); XCTAssertEqual(s.current?.id, d.id)
        // Page Back and Forward restore each card, with the line that says what's next.
        let t = four().session(); t.next(); open(t); t.follow(d); open(t)
        t.revisit(b, forward: false); open(t); XCTAssertEqual(t.current?.id, b.id); XCTAssertNil(t.whereYouWere)
        t.revisit(d, forward: true); open(t); XCTAssertEqual(t.current?.id, d.id); XCTAssertEqual(t.whereYouWere?.id, b.id)
        t.revisit(b, forward: false); open(t); t.revisit(a, forward: false); open(t); XCTAssertEqual(t.current?.id, a.id)
        XCTAssertEqual(t.remaining.map(\.goalID), ["a", "b", "c", "d"])
        t.revisit(b, forward: true); t.revisit(d, forward: true); open(t); XCTAssertEqual(t.whereYouWere?.id, b.id)
        // A trip elsewhere is a visit with the same card.
        go(t, "x"); XCTAssertTrue(t.isPaused); t.revisit(d, forward: false); open(t); XCTAssertFalse(t.isPaused); XCTAssertEqual(t.current?.id, d.id)
        XCTAssertEqual(t.whereYouWere?.id, b.id)
    }

    @MainActor func testWhatEndsWhileTheUserIsAwayMovesNothingAndShowsWhenTheyReturn() {
        for outcome in [InboxSession.Outcome.done, .answered, .snoozed, .goalDone, .replied, .closed] {
            let h = four(), s = h.session(), a = s.current!; open(s); go(s, "elsewhere")
            h.outcomes[a.id] = outcome; h.items.removeFirst(); s.refresh()
            XCTAssertFalse(s.currentIsFinished, "\(outcome)"); XCTAssertFalse(s.goOn()); XCTAssertEqual(s.current?.id, a.id)
            XCTAssertTrue(s.isPaused)
            s.next(); open(s)
            XCTAssertEqual(s.current?.id, a.id); XCTAssertEqual(s.currentOutcome, outcome); XCTAssertFalse(s.currentIsFinished, "it stays to be read")
            s.next(); open(s); XCTAssertEqual(s.current?.goalID, "b")
            // Ended in front of them, then away before it went on: the same.
            let k = four(), t = k.session(); open(t)
            k.outcomes[a.id] = outcome; k.items.removeFirst(); t.refresh(); go(t, "elsewhere")
            XCTAssertFalse(t.currentIsFinished); open(t); t.refresh(); XCTAssertFalse(t.currentIsFinished); XCTAssertEqual(t.currentOutcome, outcome)
        }
        // It's open again: the lead asked again.
        let h = four(), s = h.session(), a = s.current!; open(s); go(s, nil)
        h.outcomes[a.id] = .answered; h.items.removeFirst(); s.refresh()
        h.items.insert(a, at: 0); s.refresh(); open(s)
        XCTAssertNil(s.currentOutcome); XCTAssertFalse(s.currentIsRevisited); XCTAssertTrue(s.canDone)
    }

    @MainActor func testAnItemThatCannotBeShownDoesNotHoldTheUserUp() {
        // Its goal was deleted, or its host removed, while the user was away.
        let h = four(), s = h.session(), a = s.current!; open(s); go(s, "x"); XCTAssertTrue(s.isPaused)
        h.items.removeFirst(); h.gone = [a.id]; s.refresh()
        XCTAssertFalse(s.isPaused); XCTAssertFalse(s.canDone)
        XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.goalID, "b")
        // The app couldn't open its page.
        go(s, "x"); s.opened(); XCTAssertFalse(s.isPaused); XCTAssertFalse(s.canDone); XCTAssertFalse(s.done())
        XCTAssertTrue(s.next()); open(s); XCTAssertEqual(s.current?.goalID, "c"); XCTAssertFalse(s.isAway)
        // One whose page came after all is paused like any other when the user leaves it.
        go(s, "x"); s.opened(); XCTAssertFalse(s.isPaused)
        go(s, "c"); go(s, "x"); XCTAssertTrue(s.isPaused)
    }

    @MainActor func testARemoteItemAndASubgoalsAreFollowedOnTheirOwnPages() {
        let h = FakeHost([action("a", "1"), action("sub", "2"), action("r", "3", host: "h")]), s = h.session(); open(s)
        s.follow(goalID: "r"); open(s); XCTAssertEqual(s.current?.hostID, "h")
        // Offline: its last state is still there.
        s.refresh(); XCTAssertNil(s.currentOutcome)
        s.follow(goalID: "sub"); open(s); XCTAssertEqual(s.current?.goalID, "sub"); XCTAssertEqual(s.whereYouWere?.goalID, "r")
        // Its parent's page is another goal's.
        go(s, "parent"); XCTAssertTrue(s.isPaused)
    }

    @MainActor func testAnEditedItemIsStillWhereTheUserWas() {
        let h = four(), s = h.session(), a = s.current!; open(s); s.follow(goalID: "c"); open(s)
        h.edits[a.id] = "New"; h.items[0] = action("a", "New"); s.refresh()
        XCTAssertEqual(s.whereYouWere?.doneAction, "New")
        s.next(); open(s); XCTAssertEqual(s.current?.doneAction, "New"); XCTAssertNil(s.currentOutcome)
    }

    @MainActor func testAnyWalkWithTripsActsOnlyOnWhatIsShown() {
        var seed: UInt64 = 388
        func random(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
        for round in 0..<60 {
            let h = FakeHost((0..<(2 + round % 5)).map { action("g\($0)", "\($0)") }), s = h.session(); open(s)
            var added = 0
            for _ in 0..<80 {
                let before = s.current?.id, paused = s.isPaused, open = s.currentOutcome == nil, completed = h.completed.count, undo = s.pending
                let passed = s.remaining.map(\.id), page = s.page
                switch random(11) {
                case 0, 1:
                    s.next()
                    if paused { XCTAssertEqual(s.current?.id, before); XCTAssertEqual(s.remaining.map(\.id), passed); XCTAssertEqual(s.pending, undo) }
                    self.open(s)
                case 2, 3:
                    s.previous()
                    if paused { XCTAssertEqual(s.current?.id, before); XCTAssertEqual(s.remaining.map(\.id), passed) }
                    self.open(s)
                case 4:
                    let did = s.done()
                    if paused { XCTAssertFalse(did); XCTAssertEqual(h.completed.count, completed) }
                    else if did { XCTAssertEqual(s.pending?.item.goalID, page?.goalID, "what's shown") ; self.open(s) }
                case 5: if s.undo() { self.open(s) }
                case 6: h.fire()
                case 7, 8:
                    let target = h.items.isEmpty ? "x" : h.items[random(h.items.count)].goalID!
                    if random(2) == 0 { go(s, random(3) == 0 ? nil : target) }
                    else if s.follow(goalID: target) {
                        XCTAssertEqual(s.current?.goalID, target); self.open(s)
                        if let before, before != s.current?.id, open, h.items.contains(where: { $0.id == before }) {
                            XCTAssertEqual(s.whereYouWere?.id, before)
                            s.next(); XCTAssertEqual(s.current?.id, before); self.open(s)
                        }
                    }
                default:
                    if random(2) == 0, !h.items.isEmpty { h.items.remove(at: random(h.items.count)) }
                    else { added += 1; h.items.append(action("n\(added)", "n\(added)")) }
                    s.refresh()
                    XCTAssertEqual(s.page, page); XCTAssertEqual(s.current?.id, before)
                    XCTAssertFalse(s.isAway && s.goOn())
                }
                if let p = s.progress { XCTAssertTrue(p.position >= 1 && p.position <= p.total, "\(p)") }
                XCTAssertEqual(h.completed.count, Set(h.completed.map(\.action)).count, "each once")
            }
            s.flush()
            var met: Set<String> = []
            for _ in 0..<(2 * h.items.count + 60) { if let c = s.current, s.currentOutcome == nil { met.insert(c.id) }; s.next(); self.open(s) }
            XCTAssertEqual(met, Set(h.items.map(\.id)))
        }
    }

    // MARK: With a real coordinator

    @MainActor private func two() throws -> (c: Coordinator, dir: URL, g: String, lead: Session) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-inbox-session-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "p", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead"
        var other = Session(projectID: "p", title: "Other", workspace: dir.path, manager: true); other.threadID = "other"
        c.state.sessions = [lead, other]
        let g = try c.updateGoal(managerID: lead.id, args: ["title": "G", "human_actions": ["Pick", "Sign"]]).id
        _ = try c.updateGoal(managerID: other.id, args: ["title": "H", "human_actions": ["Call"]])
        return (c, dir, g, lead)
    }

    @MainActor func testMarkingTheGoalDoneGoesOnAndReopeningBringsItBack() throws {
        let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = InboxSession(host: .coordinator(f.c, schedule: { _, _ in {} }))
        XCTAssertTrue(s.reach { $0.goalID == f.g })
        // Renaming it is the user's too, and ends nothing.
        try f.c.renameGoal(f.g, title: "G2", expectedRevision: f.c.state.goals!.first { $0.id == f.g }!.revision); s.refresh(); XCTAssertNil(s.currentOutcome)
        try f.c.setGoalStatus(f.g, status: "done"); s.refresh()
        XCTAssertEqual(s.currentOutcome, .goalDone); XCTAssertTrue(s.currentIsFinished)
        XCTAssertTrue(s.goOn())
        XCTAssertEqual(s.current?.doneAction, "Call", "not the goal's other request")
        XCTAssertEqual(Set(s.handledItems.map(\.outcome)), [.goalDone])
        XCTAssertFalse(s.canGoBack)
        XCTAssertFalse(s.previous())
        XCTAssertEqual(s.current?.doneAction, "Call")
        // Reopening restores its requests and lets the user navigate to it again.
        try f.c.setGoalStatus(f.g, status: "active"); s.refresh()
        XCTAssertTrue(s.next())
        XCTAssertEqual(s.current?.goalID, f.g)
        XCTAssertNil(s.currentOutcome); XCTAssertEqual(s.remaining.filter { $0.goalID == f.g }.count, 2)
        XCTAssertTrue(s.handledItems.isEmpty)
        // Closed again, and reopened from elsewhere: back in the queue, without moving the user.
        try f.c.setGoalStatus(f.g, status: "done"); s.refresh(); XCTAssertTrue(s.currentIsFinished); s.goOn()
        try f.c.setGoalStatus(f.g, status: "active"); s.refresh()
        XCTAssertEqual(s.current?.doneAction, "Call"); XCTAssertEqual(s.remaining.filter { $0.goalID == f.g }.count, 2)
    }

    @MainActor func testMarkingDoneWhileAgentsRunGoesOnOnlyOnceItsConfirmed() throws {
        for stop in [false, true] {
            let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
            f.c.state.sessions[0].coordinatorGoalID = f.g; f.c.state.sessions[0].activity = "Running"; f.c.state.sessions[0].activeTurn = "t"
            let s = InboxSession(host: .coordinator(f.c, schedule: { _, _ in {} }))
            XCTAssertTrue(s.reach { $0.goalID == f.g })
            let item = s.current!
            // The app asks first (`GoalActions.markDone`), which changes nothing: Cancel leaves it all as it is.
            XCTAssertFalse(f.c.agentsRunning(finishing: f.g).isEmpty)
            s.refresh(); XCTAssertNil(s.currentOutcome); XCTAssertFalse(s.currentIsFinished); XCTAssertEqual(s.current, item)
            try f.c.markGoalDone(f.g, stopAgents: stop); s.refresh()
            XCTAssertEqual(s.currentOutcome, .goalDone); XCTAssertTrue(s.currentIsFinished)
            s.goOn(); XCTAssertEqual(s.current?.doneAction, "Call")
        }
    }

    @MainActor func testClosingTheOnlyGoalLeavesTheWindowEmpty() throws {
        let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
        try f.c.setGoalStatus(f.c.state.goals!.first { $0.title == "H" }!.id, status: "done")
        let s = InboxSession(host: .coordinator(f.c, schedule: { _, _ in {} }))
        try f.c.setGoalStatus(f.g, status: "done"); s.refresh()
        XCTAssertTrue(s.currentIsFinished); XCTAssertFalse(s.goOn()); XCTAssertNil(s.current)
        XCTAssertFalse(s.canGoBack)
    }

    @MainActor func testMarkingTheGoalDoneWhileADoneCanBeUndone() throws {
        let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
        var timers: [@MainActor () -> Void] = []
        let s = InboxSession(host: .coordinator(f.c, schedule: { _, body in timers.append(body); return {} }))
        XCTAssertTrue(s.reach { $0.doneAction == "Pick" })
        s.done(); XCTAssertTrue(s.reach { $0.doneAction == "Sign" })
        // The same goal's: the Done is dropped without a word, since the user closed it, and the window goes on.
        try f.c.setGoalStatus(f.g, status: "done"); s.refresh()
        XCTAssertNil(s.pending); XCTAssertNil(s.notice); XCTAssertTrue(s.currentIsFinished)
        s.goOn(); XCTAssertEqual(s.current?.doneAction, "Call")
        timers.forEach { $0() }
        XCTAssertEqual(f.c.state.goals!.first { $0.id == f.g }!.ledgerEntries!.filter { $0.kind == "completion" }.count, 0)
        // Another goal's Done keeps its undo, and is saved.
        try f.c.setGoalStatus(f.g, status: "active"); s.refresh()
        s.done(); XCTAssertEqual(s.pending?.action, "Call"); XCTAssertEqual(s.current?.goalID, f.g)
        try f.c.setGoalStatus(f.g, status: "done"); s.refresh()
        XCTAssertEqual(s.pending?.action, "Call"); XCTAssertTrue(s.currentIsFinished); XCTAssertFalse(s.goOn())
        XCTAssertTrue(s.undo()); XCTAssertEqual(s.current?.doneAction, "Call"); s.done()
        timers.forEach { $0() }
        XCTAssertEqual(f.c.state.goals!.first { $0.title == "H" }!.ledgerEntries!.filter { $0.kind == "completion" }.count, 1)
    }

    @MainActor func testALeadClosingOrWithdrawingDoesNotGoOn() throws {
        let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
        // Agents close subgoals only; one with evidence and no open request.
        let sub = try f.c.updateGoal(managerID: f.lead.id, args: ["title": "Sub", "parent_goal_id": f.g, "human_actions": ["Look"]])
        let s = InboxSession(host: .coordinator(f.c, schedule: { _, _ in {} }))
        XCTAssertTrue(s.reach { $0.goalID == sub.id })
        func goal() -> Goal { f.c.state.goals!.first { $0.id == sub.id }! }
        try f.c.renameGoal(sub.id, title: "Sub 2", expectedRevision: goal().revision)  // a status entry of the user's
        _ = try f.c.updateGoal(managerID: f.lead.id, args: ["goal_id": sub.id, "expected_revision": goal().revision, "human_actions": [] as [String], "ledger_message": "Not needed any more"])
        s.refresh(); XCTAssertEqual(s.currentOutcome, .closed); XCTAssertFalse(s.currentIsFinished, "taken back")
        _ = try f.c.updateGoal(managerID: f.lead.id, args: ["goal_id": sub.id, "expected_revision": goal().revision, "completion_evidence": "Checked", "status": "done"])
        XCTAssertEqual(goal().status, "done")
        s.refresh(); XCTAssertEqual(s.currentOutcome, .closed); XCTAssertFalse(s.currentIsFinished, "closed by its lead")
        // With an earlier close and reopen of the user's, a later close by the lead is still the lead's.
        try f.c.setGoalStatus(sub.id, status: "active"); try f.c.setGoalStatus(sub.id, status: "done"); XCTAssertTrue(goal().wasClosedByUser)
        try f.c.setGoalStatus(sub.id, status: "active")
        Thread.sleep(forTimeInterval: 0.02)
        _ = try f.c.updateGoal(managerID: f.lead.id, args: ["goal_id": sub.id, "expected_revision": goal().revision, "completion_evidence": "Checked again", "status": "done"])
        XCTAssertFalse(goal().wasClosedByUser)
        s.refresh(); XCTAssertFalse(s.currentIsFinished)
    }

    @MainActor func testDoneOnTheGoalPageGoesOnAndAReplyStays() throws {
        let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = InboxSession(host: .coordinator(f.c, schedule: { _, _ in {} }))
        XCTAssertTrue(s.reach { $0.doneAction == "Pick" })
        try f.c.completeHumanAction(f.g, action: "Pick"); s.refresh()
        XCTAssertEqual(s.currentOutcome, .done); XCTAssertTrue(s.currentIsFinished); s.goOn()
        XCTAssertTrue(s.reach { $0.doneAction == "Sign" })
        try f.c.replyToHumanAction(f.g, action: "Sign", text: "Tomorrow"); s.refresh()
        XCTAssertEqual(s.currentOutcome, .replied); XCTAssertFalse(s.currentIsFinished)
    }

    @MainActor func testAQuestionOfAGoalTheUserClosesGoesOnToo() throws {
        let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
        f.c.state.sessions[0].coordinatorGoalID = f.g
        f.c.attention = [Attention(id: "q", wireID: 1, method: "item/tool/requestUserInput", params: [:], sessionID: f.lead.id, generation: 1)]
        let s = InboxSession(host: .coordinator(f.c, schedule: { _, _ in {} }))
        XCTAssertTrue(s.reach { if case .attention = $0.kind { return true }; return false })
        try f.c.setGoalStatus(f.g, status: "done"); s.refresh()
        XCTAssertEqual(s.currentOutcome, .goalDone); XCTAssertTrue(s.currentIsFinished)
        s.goOn(); XCTAssertEqual(s.current?.doneAction, "Call")
    }

    @MainActor func testDoneAgainstACoordinatorCompletesTheActionOnceThroughTheLedger() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-inbox-session-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "p", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "G", "human_actions": ["Pick", "Sign"]])
        var timers: [@MainActor () -> Void] = []
        let s = InboxSession(host: .coordinator(c, schedule: { _, body in timers.append(body); return {} }))
        s.done()
        XCTAssertEqual(c.state.goals![0].humanActions, ["Pick", "Sign"], "not yet")
        timers.forEach { $0() }
        XCTAssertEqual(c.state.goals![0].humanActions, ["Sign"])
        XCTAssertEqual(c.state.goals![0].ledgerEntries?.filter { $0.kind == "completion" }.count, 1)
        XCTAssertEqual(s.handledItems.map(\.outcome), [.done])
        // A reply is what becomes of the next one.
        XCTAssertEqual(s.current?.doneAction, "Sign")
        try c.replyToHumanAction(goal.id, action: "Sign", text: "Signed on paper")
        s.refresh()
        XCTAssertEqual(s.currentOutcome, .replied)
        // Done for something gone does nothing, whatever the current item says.
        XCTAssertFalse(s.done())
        XCTAssertEqual(c.state.goals![0].ledgerEntries?.filter { $0.kind == "completion" }.count, 1)
    }

    @MainActor func testEditingTheCurrentActionFollowsItOnACoordinator() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-inbox-session-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "p", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "G", "human_actions": ["Pick a date"]])
        let s = InboxSession(host: .coordinator(c, schedule: { _, _ in {} }))
        try c.editHumanAction(goal.id, action: "Pick a date", to: "Pick Saturday")
        s.refresh()
        XCTAssertEqual(s.current?.doneAction, "Pick Saturday")
        XCTAssertNil(s.currentOutcome)
    }
}

extension InboxSession.Host {
    /// A session on a real coordinator, as the app's `InboxController` connects one.
    @MainActor static func coordinator(_ c: Coordinator, schedule: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void) -> Self {
        Self(items: { InboxQueue.items(local: c.view, remotes: [], rows: []) }, isOpen: { c.view.inboxActionIsOpen($0, action: $1) },
             outcome: { c.view.inboxOutcome($0, baseline: $1) }, humanEntry: { c.view.inboxHumanEntry($0) }, userEnded: { c.view.inboxUserEnded($0, baseline: $1) },
             held: { c.view.inboxHeldReview($0, baseline: $1) }, reviewMark: { c.view.inboxReviewMark($0, guideID: $1) },
             reviewIsDone: { c.view.inboxReviewIsDone($0, guideID: $1) }, edited: { c.view.inboxEditedAction($0) },
             complete: { try c.completeHumanAction($0.goalID, action: $0.action, now: Date(), requestID: $0.requestID) },
             isAvailable: { c.view.inboxItemIsHere($0) }, isGoalDone: { c.view.inboxGoalIsDone($0) },
             pageGoal: { item in if case .attention(let session, _) = item.kind { return c.view.pageGoalID(ofSession: session) }; return item.goalID }, schedule: schedule)
    }
}

// MARK: Leaving and coming back (#398)

/// Leaving Inbox mode keeps the window's session; coming back goes on where the user left off.
extension InboxSessionTests {
    @MainActor func testComingBackSkipsTheGoalMarkedDoneAndPreviousCannotRestoreIt() throws {
        let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = InboxSession(host: .coordinator(f.c, schedule: { _, _ in {} }))
        XCTAssertTrue(s.reach { $0.goalID == f.g })
        XCTAssertTrue(s.done(), "handle one request and stay on the same goal")
        open(s)
        XCTAssertEqual(s.current?.doneAction, "Sign")

        s.exit()
        try f.c.setGoalStatus(f.g, status: "done")
        s.reenter()
        XCTAssertEqual(s.current?.doneAction, "Call")
        open(s)
        s.next()
        XCTAssertEqual(s.current?.doneAction, "Call", "Next never brings back the completed goal")
        XCTAssertFalse(s.canGoBack)
        XCTAssertFalse(s.previous())
        XCTAssertEqual(s.current?.doneAction, "Call")
    }

    @MainActor func testNextAndPreviousSkipACompletedGoalSetAsideByAFollow() throws {
        let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = InboxSession(host: .coordinator(f.c, schedule: { _, _ in {} }))
        XCTAssertTrue(s.reach { $0.goalID == f.g })
        let next = try XCTUnwrap(s.remaining.first { $0.doneAction == "Call" })
        XCTAssertTrue(s.follow(next))
        open(s)
        s.exit()
        try f.c.setGoalStatus(f.g, status: "done")
        s.reenter()
        open(s)
        XCTAssertEqual(s.current?.id, next.id)
        XCTAssertNil(s.whereYouWere)
        XCTAssertFalse(s.previous())
        XCTAssertFalse(s.next())
        XCTAssertEqual(s.current?.id, next.id)
    }

    @MainActor func testComingBackAfterTheLastGoalWasMarkedDoneShowsAnEmptyQueue() throws {
        let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
        let other = try XCTUnwrap(f.c.state.goals?.first { $0.id != f.g })
        try f.c.setGoalStatus(other.id, status: "done")
        let s = InboxSession(host: .coordinator(f.c, schedule: { _, _ in {} }))
        XCTAssertEqual(s.current?.goalID, f.g)

        s.exit()
        try f.c.setGoalStatus(f.g, status: "done")
        s.reenter()
        XCTAssertNil(s.current)
        XCTAssertEqual(s.waitingCount, 0)
        XCTAssertFalse(s.canGoBack)
        XCTAssertFalse(s.next())
    }

    @MainActor func testNextSkipsACompletedGoalInForwardHistory() throws {
        let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = InboxSession(host: .coordinator(f.c, schedule: { _, _ in {} }))
        XCTAssertTrue(s.reach { $0.goalID == f.g })
        XCTAssertTrue(s.next())
        open(s)
        let next = try XCTUnwrap(s.current?.goalID)
        XCTAssertTrue(s.previous())
        open(s)
        XCTAssertEqual(s.current?.goalID, f.g)

        s.exit()
        try f.c.setGoalStatus(next, status: "done")
        s.reenter()
        XCTAssertEqual(s.current?.goalID, f.g)
        XCTAssertFalse(s.next())
        XCTAssertEqual(s.current?.goalID, f.g)
    }

    @MainActor func testComingBackSkipsAGoalWhenTheLeadWithdrawsItsLastRequests() throws {
        let f = try two(); defer { try? FileManager.default.removeItem(at: f.dir) }
        let s = InboxSession(host: .coordinator(f.c, schedule: { _, _ in {} }))
        XCTAssertTrue(s.reach { $0.goalID == f.g })
        let goal = try XCTUnwrap(f.c.state.goals?.first { $0.id == f.g })

        s.exit()
        _ = try f.c.updateGoal(managerID: f.lead.id, args: ["goal_id": f.g, "expected_revision": goal.revision,
                                                          "human_actions": [] as [String], "ledger_message": "Requests withdrawn"])
        s.reenter()
        XCTAssertEqual(s.current?.doneAction, "Call")
    }

    @MainActor func testComingBackKeepsTheItemThePassedOverAndPrevious() {
        let items = ["a", "b", "c", "d", "e"].enumerated().map { action($1, "\($0)", TimeInterval($0)) }
        let h = FakeHost(items), s = h.session()
        XCTAssertFalse(s.keptFromLastVisit)
        s.next(); s.next()
        XCTAssertEqual(s.current?.goalID, "c")
        s.exit()
        s.reenter()
        XCTAssertEqual(s.current?.goalID, "c")
        XCTAssertEqual(s.progress?.position, 3); XCTAssertEqual(s.progress?.total, 5)
        XCTAssertTrue(s.keptFromLastVisit, "the card says it's where the user left off")
        XCTAssertTrue(s.previous()); XCTAssertEqual(s.current?.goalID, "b")
        XCTAssertFalse(s.keptFromLastVisit, "until they move")
        s.next(); s.next(); s.next(); s.next()
        XCTAssertEqual(s.current?.goalID, "a", "the ones passed over are still at the end")
    }

    @MainActor func testComingBackWithNothingKeptIsAFreshStart() {
        let h = FakeHost([action("a", "1"), action("b", "2")]), s = h.session()
        s.exit(); s.reenter()
        XCTAssertEqual(s.current?.goalID, "a")
        XCTAssertFalse(s.keptFromLastVisit)
    }

    @MainActor func testAnItemThatEndedWhileAwayShowsWhatBecameOfItAndWaits() {
        let h = FakeHost([action("a", "1"), action("b", "2"), action("c", "3")]), s = h.session()
        s.next()
        let b = s.current!
        s.exit()
        h.items.removeAll { $0.id == b.id }; h.outcomes[b.id] = .answered
        s.reenter()
        XCTAssertEqual(s.current?.goalID, "b")
        XCTAssertEqual(s.currentOutcome, .answered)
        XCTAssertFalse(s.currentIsFinished, "it doesn't go on by itself: the user wasn't there")
        XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.goalID, "c")
    }

    @MainActor func testAPassedOverItemHandledWhileAwayIsGoneAndNewOnesComeFirst() {
        let h = FakeHost([action("a", "1", 1), action("b", "2", 2), action("c", "3", 3)]), s = h.session()
        s.next(); s.next()
        XCTAssertEqual(s.current?.goalID, "c")
        s.exit()
        h.items.removeAll { $0.goalID == "a" }
        h.items.append(action("d", "4", 4))
        s.reenter()
        XCTAssertEqual(s.current?.goalID, "c")
        XCTAssertEqual(s.remaining.map(\.goalID), ["c", "d", "b"])
        s.next(); XCTAssertEqual(s.current?.goalID, "d")
        s.next(); XCTAssertEqual(s.current?.goalID, "b")
    }

    @MainActor func testComingBackToAnEmptyWindowTakesUpWhatCameMeanwhile() {
        let h = FakeHost([action("a", "1")]), s = h.session()
        XCTAssertTrue(s.done()); s.flush()
        XCTAssertNil(s.current)
        s.exit()
        h.items.append(action("b", "2", 2))
        s.reenter()
        XCTAssertEqual(s.current?.goalID, "b")
        XCTAssertEqual(s.handledItems.map(\.item.goalID), ["a"], "what was handled before is still listed")
    }

    @MainActor func testADeletedCurrentItemDoesNotHoldUpComingBack() {
        let h = FakeHost([action("a", "1"), action("b", "2"), action("c", "3")]), s = h.session()
        s.next()
        s.exit()
        let b = s.current!
        h.items.removeAll { $0.id == b.id }; h.gone.insert(b.id)
        s.reenter()
        XCTAssertEqual(s.current?.goalID, "c")
    }
}

// MARK: By goal (#399)

/// One Inbox item is a goal: the card lists everything the goal needs from the user, Done goes
/// through it one request at a time, and ⇧⌘J, Previous and the count go by goal.
extension InboxSessionTests {
    private func question(_ session: String, _ id: String, _ t: TimeInterval = 0) -> InboxItem {
        InboxItem(kind: .attention(sessionID: session, attentionID: id), date: Date(timeIntervalSince1970: t))
    }
    private func several(_ goal: String, _ request: String, _ guides: [String], _ t: TimeInterval = 0) -> InboxItem {
        InboxItem(kind: .reviews(goalID: goal, request: request), date: Date(timeIntervalSince1970: t), requestGuides: guides)
    }

    @MainActor func testTheCardListsTheGoalsRequestsInQueueOrder() {
        let a1 = action("a", "1", 1), a2 = action("a", "2", 2), a3 = action("a", "3", 3), b1 = action("b", "4", 4)
        let h = FakeHost([a1, a2, a3, b1]), s = h.session()
        XCTAssertEqual(s.current?.id, a1.id)
        XCTAssertEqual(s.rows.map(\.item.id), [a1.id, a2.id, a3.id])
        XCTAssertEqual(s.rows.map(\.state), [.open, .open, .open])
        XCTAssertEqual(s.progress?.position, 1); XCTAssertEqual(s.progress?.total, 2, "the count is goals, not requests")
        XCTAssertEqual(s.groupProgress?.done, 0); XCTAssertEqual(s.groupProgress?.total, 3)
        XCTAssertEqual(s.waitingCount, 1, "one other goal waits")
    }

    @MainActor func testAGoalWithOneRequestIsAsBefore() {
        let a = action("a", "1", 1), b = action("b", "2", 2)
        let h = FakeHost([a, b]), s = h.session()
        XCTAssertEqual(s.rows.map(\.item.id), [a.id])
        XCTAssertNil(s.groupProgress, "no list and no in-goal count for one request")
        XCTAssertEqual(s.progress?.position, 1); XCTAssertEqual(s.progress?.total, 2)
        XCTAssertTrue(s.done())
        XCTAssertEqual(s.current?.id, b.id, "Done goes on to the next goal")
        XCTAssertEqual(s.progress?.position, 2); XCTAssertEqual(s.progress?.total, 2)
    }

    @MainActor func testChoosingARowAndDoneGoesOnInsideTheGoal() {
        let a1 = action("a", "1", 1), a2 = action("a", "2", 2), a3 = action("a", "3", 3), b1 = action("b", "4", 4)
        let h = FakeHost([a1, a2, a3, b1]), s = h.session()
        XCTAssertTrue(s.choose(a2))
        XCTAssertEqual(s.current?.id, a2.id)
        XCTAssertFalse(s.choose(b1), "only the goal's own rows can be chosen")
        XCTAssertTrue(s.done())
        XCTAssertEqual(s.pending?.item.id, a2.id)
        XCTAssertEqual(s.current?.id, a3.id, "the next open request after it")
        XCTAssertEqual(s.rows.map(\.state), [.open, .pending, .open])
        XCTAssertEqual(s.groupProgress?.done, 1)
        XCTAssertEqual(s.progress?.position, 1, "still the first goal")
        XCTAssertTrue(s.done())
        XCTAssertEqual(h.completed.map(\.item.id), [a2.id], "the one before is saved")
        XCTAssertEqual(s.current?.id, a1.id, "then the first one that's still open")
        XCTAssertEqual(s.rows.map(\.state), [.open, .over(.done), .pending])
        XCTAssertTrue(s.done())
        XCTAssertEqual(s.current?.id, b1.id, "with nothing open left it goes on to the next goal")
        XCTAssertEqual(s.progress?.position, 2)
    }

    @MainActor func testUndoGoesBackToTheRowInsideTheGoal() {
        let a1 = action("a", "1", 1), a2 = action("a", "2", 2), b1 = action("b", "3", 3)
        let h = FakeHost([a1, a2, b1]), s = h.session()
        XCTAssertTrue(s.done())
        XCTAssertEqual(s.current?.id, a2.id)
        XCTAssertTrue(s.undo())
        XCTAssertEqual(s.current?.id, a1.id)
        XCTAssertEqual(s.rows.map(\.state), [.open, .open])
        XCTAssertFalse(s.canGoBack, "moving inside a goal isn't a step of Previous")
    }

    @MainActor func testNextPassesTheWholeGoalAndKeepsTheChosenRowAndApprovals() {
        let a1 = action("a", "1", 1), r = several("a", "Review [g1] and [g2]", ["g1", "g2"], 2), b1 = action("b", "3", 3)
        let h = FakeHost([a1, r, b1]), s = h.session()
        XCTAssertTrue(s.choose(r))
        s.show(.init(goalID: "a", reviewGuideID: "g1"))
        XCTAssertTrue(s.done(), "approves the review on the page")
        XCTAssertTrue(s.isApproved(r, "g1"))
        XCTAssertEqual(s.current?.id, r.id, "an approval stays on its request")
        s.show(.init(goalID: "a"))
        XCTAssertTrue(s.next())
        XCTAssertEqual(s.current?.id, b1.id, "⇧⌘J passes the whole goal")
        XCTAssertEqual(s.progress?.position, 2); XCTAssertEqual(s.progress?.total, 2)
        XCTAssertEqual(s.passedOverCount, 1, "one goal passed over")
        s.show(.init(goalID: "b"))
        XCTAssertTrue(s.next())
        XCTAssertEqual(s.current?.id, r.id, "back on the row that was chosen")
        XCTAssertTrue(s.isApproved(r, "g1"), "its approval is kept")
        XCTAssertEqual(s.rows.map(\.item.id), [a1.id, r.id])
    }

    @MainActor func testPreviousGoesBackByGoalToTheRowLeftOn() {
        let a1 = action("a", "1", 1), a2 = action("a", "2", 2), b1 = action("b", "3", 3), c1 = action("c", "4", 4)
        let h = FakeHost([a1, a2, b1, c1]), s = h.session()
        XCTAssertTrue(s.choose(a2))
        XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.id, b1.id)
        XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.id, c1.id)
        XCTAssertTrue(s.previous()); XCTAssertEqual(s.current?.id, b1.id)
        XCTAssertTrue(s.previous()); XCTAssertEqual(s.current?.id, a2.id)
        XCTAssertEqual(s.progress?.position, 1)
        XCTAssertFalse(s.previous())
        XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.id, b1.id, "forward again the way it came")
    }

    @MainActor func testANewRequestOnTheCurrentGoalJoinsItsListWithoutMovingTheChoice() {
        let a1 = action("a", "1", 1), a2 = action("a", "2", 2), b1 = action("b", "3", 3)
        let h = FakeHost([a1, a2, b1]), s = h.session()
        XCTAssertTrue(s.choose(a2))
        let a3 = action("a", "new", 5)
        h.items = [a1, a2, b1, a3]; s.refresh()
        XCTAssertEqual(s.current?.id, a2.id)
        XCTAssertEqual(s.rows.map(\.item.id), [a1.id, a2.id, a3.id])
        XCTAssertEqual(s.progress?.total, 2)
    }

    @MainActor func testANewRequestKeepsAGoalOnWhenItsLastOneWasAnswered() {
        let q = question("lead-a", "q1", 1), b1 = action("b", "2", 2)
        let h = FakeHost([q, b1]); h.questionGoals = ["lead-a": "a"]
        let s = h.session()
        // The user answers the question; before the window goes on, the lead asks something else.
        h.items = [b1]; h.outcomes[q.id] = .answered; s.refresh()
        XCTAssertTrue(s.currentIsFinished)
        let a2 = action("a", "next", 3)
        h.items = [a2, b1]; s.refresh()
        XCTAssertTrue(s.goOn())
        XCTAssertEqual(s.current?.id, a2.id, "the goal's new request, not the next goal")
    }

    @MainActor func testAPassedOverGoalStaysLaterWhenARequestArrives() {
        let a1 = action("a", "1", 1), b1 = action("b", "2", 2), c1 = action("c", "3", 3)
        let h = FakeHost([a1, b1, c1]), s = h.session()
        XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.id, b1.id)
        let a2 = action("a", "new", 4)
        h.items = [a1, a2, b1, c1]; s.refresh()
        XCTAssertTrue(s.next())
        XCTAssertEqual(s.current?.id, c1.id, "the goal passed over stays behind the others")
        XCTAssertTrue(s.next())
        XCTAssertEqual(s.current?.goalID, "a")
        XCTAssertEqual(s.rows.map(\.item.id), [a1.id, a2.id])
    }

    @MainActor func testANotificationChoosesItsRowOnItsGoal() {
        let a1 = action("a", "1", 1), a2 = action("a", "2", 2), b1 = action("b", "3", 3)
        let h = FakeHost([a1, a2, b1]), s = h.session()
        // On the same goal it only chooses the row: nothing is set aside.
        XCTAssertTrue(s.follow(goalID: "a", match: { $0.first { $0.id == a2.id } }))
        XCTAssertEqual(s.current?.id, a2.id)
        XCTAssertNil(s.whereYouWere)
        XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.id, b1.id)
        s.show(.init(goalID: "b"))
        XCTAssertTrue(s.follow(goalID: "a", match: { $0.first { $0.id == a1.id } }))
        XCTAssertEqual(s.current?.id, a1.id, "the row the notification is about")
        XCTAssertEqual(s.whereYouWere?.id, b1.id)
    }

    @MainActor func testComingBackRestoresTheGoalAndItsChosenRow() {
        let a1 = action("a", "1", 1), a2 = action("a", "2", 2), b1 = action("b", "3", 3), b2 = action("b", "4", 4)
        let h = FakeHost([a1, a2, b1, b2]), s = h.session()
        XCTAssertTrue(s.next())
        XCTAssertTrue(s.choose(b2))
        s.exit()
        s.reenter()
        XCTAssertEqual(s.current?.id, b2.id)
        XCTAssertTrue(s.keptFromLastVisit)
        XCTAssertEqual(s.progress?.position, 2)
    }

    @MainActor func testQuestionsOutsideAnyGoalAreGroupedByAgent() {
        let x1 = question("x", "1", 1), x2 = question("x", "2", 2), y1 = question("y", "3", 3), a1 = action("a", "4", 4)
        let h = FakeHost([x1, x2, y1, a1]), s = h.session()
        XCTAssertEqual(s.rows.map(\.item.id), [x1.id, x2.id], "one agent's questions are one item")
        XCTAssertEqual(s.progress?.total, 3)
        XCTAssertTrue(s.next()); XCTAssertEqual(s.current?.id, y1.id)
        XCTAssertEqual(s.rows.map(\.item.id), [y1.id])
    }

    @MainActor func testTheSameGoalOnTwoHostsIsTwoItems() {
        let local = action("a", "1", 1), remote = action("a", "2", 2, host: "r")
        let h = FakeHost([local, remote]), s = h.session()
        XCTAssertEqual(s.rows.map(\.item.id), [local.id])
        XCTAssertEqual(s.progress?.total, 2)
    }
}
