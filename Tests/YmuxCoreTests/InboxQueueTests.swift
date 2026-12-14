import XCTest
@testable import YmuxCore

/// What Inbox mode's queue holds and in what order (#376).
final class InboxQueueTests: XCTestCase {
    @MainActor private final class Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-inbox-" + UUID().uuidString)
        let c: Coordinator
        var lead: Session
        init() throws {
            c = try Coordinator(directory: dir)
            lead = Session(projectID: "p", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead"
            c.state.sessions = [lead]
        }
        deinit { try? FileManager.default.removeItem(at: dir) }
        func goal(_ title: String, actions: [String] = []) throws -> Goal {
            let goal = try c.updateGoal(managerID: lead.id, args: ["title": title, "human_actions": actions])
            return goal
        }
        func edit(_ id: String, _ change: (inout Goal) -> Void) {
            let i = c.state.goals!.firstIndex { $0.id == id }!
            change(&c.state.goals![i])
        }
        var view: WorkspaceView { c.view }
        /// The items offered: not the reviews that wait for their lead.
        func items() -> [InboxItem] { InboxQueue.items(local: view, remotes: [], rows: c.view.needsYouRowsForTests(c)).filter { !$0.waitsForLead } }
    }
    @MainActor private func guide(_ f: Fixture, _ goalID: String, name: String = "one", at: Date = Date(timeIntervalSince1970: 100)) -> ReviewGuide {
        var guide = ReviewGuide(goalID: goalID, worktree: "/tmp/" + name)
        guide.createdAt = at
        guide.versions = [ReviewGuideVersion(number: 1, base: "a", head: "b", summary: "", leastCertain: "", notVerified: "", steps: [], warnings: [], authorID: "lead", authorName: "Lead", createdAt: at)]
        f.edit(goalID) { $0.reviewGuides = ($0.reviewGuides ?? []) + [guide] }
        return guide
    }
    /// The lead works on its goal, as a real lead does (one session per goal).
    @MainActor private func busy(_ f: Fixture, _ goalID: String) {
        f.edit(goalID) { $0.automaticOwner = true }
        f.c.state.sessions[0].coordinatorGoalID = goalID
        f.c.state.sessions[0].activity = "Running"; f.c.state.sessions[0].activeTurn = "t1"
    }

    @MainActor func testActionsQuestionsLocalTasksAndProblemsAreItemsAndUnreadPostsAreNot() throws {
        let f = try Fixture()
        let a = try f.goal("Action", actions: ["Pick a date"])
        let quiet = try f.goal("Only unread posts")
        f.edit(quiet.id) { $0.unseenUpdateAt = Date() }
        let items = f.view.inboxItems()
        XCTAssertEqual(items.map(\.kind), [.action(goalID: a.id, action: "Pick a date")])
        // A question from an agent outside any goal is one too.
        f.c.attention = [Attention(id: "q1", wireID: 1, method: "item/tool/requestUserInput", params: [:], sessionID: f.lead.id, generation: 1)]
        XCTAssertTrue(f.view.inboxItems().contains { if case .attention(_, "q1") = $0.kind { return true }; return false })
    }

    @MainActor func testBackgroundProblemsAreItemsUntilResolved() throws {
        let f = try Fixture()
        let a = try f.goal("Standing")
        f.edit(a.id) { $0.background = true; $0.backgroundProblems = [BackgroundProblem(kind: BackgroundProblem.ownerSetup, key: "k", reason: "Broken", since: Date(timeIntervalSince1970: 5))] }
        XCTAssertEqual(f.view.inboxItems().map(\.kind), [.problem(goalID: a.id, key: "k")])
        f.edit(a.id) { $0.backgroundProblems = nil }
        XCTAssertTrue(f.view.inboxItems().isEmpty)
    }

    @MainActor func testSnoozedAndDoneGoalsHaveNoItems() throws {
        let f = try Fixture()
        let a = try f.goal("Later", actions: ["Do it"])
        XCTAssertEqual(f.items().count, 1)
        try f.c.setGoalStatus(a.id, status: "snoozed", until: Date().addingTimeInterval(600))
        XCTAssertTrue(f.items().isEmpty)
        try f.c.setGoalStatus(a.id, status: "active")
        XCTAssertEqual(f.items().count, 1)
    }

    @MainActor func testAReviewRequestAndItsThreadsAreOneItemPerReview() throws {
        let f = try Fixture()
        let goal = try f.goal("Fix", actions: [])
        let one = guide(f, goal.id, name: "one"), two = guide(f, goal.id, name: "two")
        f.edit(goal.id) { $0.humanActions = ["Review [one](\(one.link))", "Pick a day"] }
        // The review the request links isn't also an action; the other request is its own item.
        XCTAssertEqual(Set(f.view.inboxItems().map(\.kind)), [.review(goalID: goal.id, guideID: one.id, request: "Review [one](\(one.link))"), .action(goalID: goal.id, action: "Pick a day")])
        // A second review with an agent reply the user hasn't seen: its own item, without a request.
        f.edit(goal.id) { g in
            let i = g.reviewGuides!.firstIndex { $0.id == two.id }!
            g.reviewGuides![i].unseenAt = Date()
        }
        XCTAssertTrue(f.view.inboxItems().contains { $0.kind == .review(goalID: goal.id, guideID: two.id, request: nil) })
    }

    @MainActor func testARequestLinkingSeveralReviewsIsOneItem() throws {
        let f = try Fixture()
        let goal = try f.goal("Fix")
        let one = guide(f, goal.id, name: "one"), two = guide(f, goal.id, name: "two")
        // Its text names them the other way round: they're listed in the goal's order.
        let action = "Review [two](\(two.link)) and [one](\(one.link))"
        f.edit(goal.id) { $0.humanActions = [action] }
        let items = f.view.inboxItems()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.doneAction, action)
        XCTAssertEqual(items.first?.requestGuides, [one.id, two.id])
    }

    @MainActor func testLeadOrderControlsGroupedRowsAndReviewQueueSlots() async throws {
        let f = try Fixture()
        let goal = try f.goal("Stacked")
        let first = guide(f, goal.id, name: "first"), second = guide(f, goal.id, name: "second")
        let third = guide(f, goal.id, name: "third"), fourth = guide(f, goal.id, name: "fourth")
        let grouped = "Review [first](\(first.link)) and [second](\(second.link))"
        let single = "Review [third](\(third.link))"
        let action = "Pick a day"
        f.edit(goal.id) { g in
            g.humanActions = [grouped, action, single]
            g.ledgerEntries = g.humanActions.enumerated().map { index, action in
                GoalLedgerEntry(author: "Lead", authorID: f.lead.id, kind: "message", body: "", actions: [action], createdAt: Date(timeIntervalSince1970: 200 + Double(index)))
            }
            g.reviewGuides![3].unseenAt = Date(timeIntervalSince1970: 600)
        }
        XCTAssertEqual(f.items().map(\.reviewGuides), [[first.id, second.id], [], [third.id], [fourth.id]])
        let order = [fourth.id, third.id, second.id, first.id]
        _ = try await f.c.reviewTool("ymux_reorder_reviews", manager: f.lead, args: [
            "goal_id": goal.id, "guide_ids": order, "expected_order": [first.id, second.id, third.id, fourth.id]
        ])
        let items = f.items()
        XCTAssertEqual(items.map(\.reviewGuides), [[fourth.id], [], [third.id], [second.id, first.id]])
        XCTAssertEqual(items[1].doneAction, action, "the non-review keeps its slot")
        let group = try XCTUnwrap(items.last)
        XCTAssertEqual(f.view.inboxReviewRows(group).map(\.id), [second.id, first.id])
        let updated = try XCTUnwrap(f.c.state.goals?.first)
        XCTAssertEqual(updated.reviewsLinked(by: grouped), [second.id, first.id])

        // The reviewer's API writes the same order used by Inbox, including inside a request.
        let reviewerOrder = [first.id, fourth.id, third.id, second.id]
        try f.c.setReviewGuideOrder(goalID: goal.id, guideIDs: reviewerOrder, expectedOrder: order)
        let reordered = f.items()
        XCTAssertEqual(reordered.map(\.reviewGuides), [[first.id, second.id], [], [fourth.id], [third.id]])
        XCTAssertEqual(f.view.inboxReviewRows(try XCTUnwrap(reordered.first)).map(\.id), [first.id, second.id])
    }

    @MainActor func testItsReviewsOwnThreadsArePartOfItAndOthersAreNot() throws {
        let f = try Fixture()
        let goal = try f.goal("Fix")
        let one = guide(f, goal.id, name: "one"), two = guide(f, goal.id, name: "two"), three = guide(f, goal.id, name: "three")
        let action = "Review [one](\(one.link)) and [two](\(two.link))"
        f.edit(goal.id) { g in
            g.humanActions = [action]
            g.ledgerEntries = [GoalLedgerEntry(author: "Lead", authorID: "lead", kind: "message", body: "Ready", actions: [action], createdAt: Date(timeIntervalSince1970: 500))]
            var comment = ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: "human", body: "Why?")
            comment.replies = [ReviewReply(authorID: "lead", body: "Keep?", asksUser: true, createdAt: Date(timeIntervalSince1970: 200))]
            g.reviewGuides![1].comments = [comment]
            g.reviewGuides![2].unseenAt = Date(timeIntervalSince1970: 300)
        }
        XCTAssertEqual(Set(f.view.inboxItems().map(\.kind)), [.reviews(goalID: goal.id, request: action), .review(goalID: goal.id, guideID: three.id, request: nil)])
        XCTAssertEqual(f.view.inboxItems().first?.date, Date(timeIntervalSince1970: 200), "since the question")
        // Without the request, the thread waits by itself.
        f.edit(goal.id) { $0.humanActions = [] }
        XCTAssertEqual(Set(f.view.inboxItems().map(\.kind)), [.review(goalID: goal.id, guideID: two.id, request: nil), .review(goalID: goal.id, guideID: three.id, request: nil)])
    }

    @MainActor func testAReviewTwoRequestsLinkBelongsToTheOldest() throws {
        let f = try Fixture()
        let goal = try f.goal("Fix")
        let one = guide(f, goal.id, name: "one"), two = guide(f, goal.id, name: "two"), three = guide(f, goal.id, name: "three")
        let both = "Review [one](\(one.link)) and [two](\(two.link))", first = "Look at [one](\(one.link))", other = "Check [two](\(two.link)) with [three](\(three.link))"
        func entry(_ text: String, _ t: TimeInterval) -> GoalLedgerEntry { GoalLedgerEntry(author: "Lead", authorID: "lead", kind: "message", body: text, actions: [text], createdAt: Date(timeIntervalSince1970: t)) }
        func ask(_ order: [String]) {
            f.edit(goal.id) { $0.humanActions = [first, both, other]; $0.ledgerEntries = order.enumerated().map { entry($1, Double(200 + $0)) } }
        }
        // The one for all of `first`'s reviews is older: `first` comes up when that's done.
        ask([both, first, other])
        XCTAssertEqual(f.view.inboxItems().map(\.kind).filter { if case .action = $0 { return false }; return true },
                       [.reviews(goalID: goal.id, request: both), .reviews(goalID: goal.id, request: other)])
        // A request with a review nobody asked for before lists all its reviews, since it's done with them.
        XCTAssertEqual(f.view.inboxItems().last?.requestGuides, [two.id, three.id])
        // The other way round, each review's oldest request has it.
        ask([first, other, both])
        XCTAssertEqual(Set(f.view.inboxItems().map(\.kind)), [.review(goalID: goal.id, guideID: one.id, request: first), .reviews(goalID: goal.id, request: other)])
        XCTAssertEqual(Set(f.view.inboxItems().map(\.id)).count, 2)
    }

    @MainActor func testItWaitsForTheLeadWhenAllItsReviewsDoAndSaysWhichDo() throws {
        let f = try Fixture()
        let goal = try f.goal("Fix")
        let one = guide(f, goal.id, name: "one"), two = guide(f, goal.id, name: "two")
        f.edit(goal.id) { $0.humanActions = ["Review [one](\(one.link)) and [two](\(two.link))"]; $0.reviewGuides![1].hiddenAt = Date() }
        busy(f, goal.id)
        func item() -> InboxItem { f.view.inboxItems().first { $0.hasSeveralReviews }! }
        XCTAssertFalse(item().waitsForLead); XCTAssertEqual(item().waitingGuides, [])
        let comment = ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: "human", body: "Hm")
        f.edit(goal.id) { $0.reviewGuides![1].comments = [comment] }
        XCTAssertFalse(item().waitsForLead); XCTAssertEqual(item().waitingGuides, [two.id])
        XCTAssertEqual(f.view.inboxReviewRows(item()).map(\.waitsForLead), [false, true])
        f.edit(goal.id) { $0.reviewGuides![0].comments = [comment] }
        XCTAssertTrue(item().waitsForLead)
        XCTAssertFalse(f.items().contains { $0.hasSeveralReviews })
        XCTAssertEqual(item().with(hostID: "h").waitingGuides, [one.id, two.id])
        // A remote goal's is the same one, on its host.
        let g = try Fixture()
        let remote = InboxQueue.items(local: g.view, remotes: [HostNavigation.Remote(hostID: "h1", name: "box", view: f.view)], rows: [])
        XCTAssertEqual(remote.first { $0.hasSeveralReviews }.map { [$0.hostID, $0.goalID] }, ["h1", goal.id])
    }

    @MainActor func testTheReviewRowsSayWhatIsThereForTheUser() throws {
        let f = try Fixture()
        let goal = try f.goal("Fix")
        let one = guide(f, goal.id, name: "one"), two = guide(f, goal.id, name: "two")
        f.edit(goal.id) { g in
            g.humanActions = ["Review [two](\(two.link)) and [one](\(one.link))"]
            var comment = ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: "human", body: "Why?", createdAt: Date(timeIntervalSince1970: 100))
            comment.replies = [ReviewReply(authorID: "lead", body: "Keep?", asksUser: true, createdAt: Date(timeIntervalSince1970: 200))]
            g.reviewGuides![0].comments = [comment]; g.reviewGuides![0].unseenAt = Date(timeIntervalSince1970: 150)
            g.reviewGuides![1].versions[0].steps = []
        }
        func rows() -> [InboxReviewRow] { f.view.inboxReviewRows(f.view.inboxItems()[0]) }
        XCTAssertEqual(rows().map(\.id), [one.id, two.id], "the goal's order")
        XCTAssertEqual(rows()[0].detail(approved: false), "Asks you · New reply · Viewed 0 of 0 steps · 1 comment sent")
        XCTAssertEqual(rows()[1].detail(approved: false), "Viewed 0 of 0 steps")
        XCTAssertEqual(rows()[1].detail(approved: true), "Approved")
        // A version saved since the user looked; the first one isn't news.
        f.edit(goal.id) { g in
            g.reviewGuides![1].unseenAt = Date()
            XCTAssertEqual(g.reviewGuides![1].versions.count, 1)
        }
        XCTAssertFalse(rows()[1].newVersion)
        f.edit(goal.id) { g in var v = g.reviewGuides![1].latest!; v.number = 2; g.reviewGuides![1].versions.append(v) }
        XCTAssertEqual(rows()[1].detail(approved: false), "New version · Viewed 0 of 0 steps")
        busy(f, goal.id)
        f.edit(goal.id) { $0.reviewGuides![1].unseenAt = nil; $0.reviewGuides![1].comments = [ReviewComment(version: 2, stepID: nil, anchor: nil, authorID: "human", body: "Hm")] }
        XCTAssertEqual(rows()[1].detail(approved: false), "Waiting for the lead · Viewed 0 of 0 steps · 1 comment sent")
        XCTAssertEqual(rows()[1].detail(approved: true), "Approved · 1 comment sent")
    }

    @MainActor func testAskedThreadIsAnItemAndGoesWhenAnswered() throws {
        let f = try Fixture()
        let goal = try f.goal("Fix")
        let one = guide(f, goal.id)
        f.edit(goal.id) { g in
            var comment = ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: "human", body: "Why?")
            comment.replies = [ReviewReply(authorID: "lead", body: "Keep or drop?", asksUser: true, createdAt: Date(timeIntervalSince1970: 200))]
            g.reviewGuides![0].comments = [comment]
        }
        XCTAssertEqual(f.view.inboxItems().map(\.kind), [.review(goalID: goal.id, guideID: one.id, request: nil)])
        f.edit(goal.id) { $0.reviewGuides![0].comments[0].replies.append(ReviewReply(authorID: "human", body: "Keep", createdAt: Date(timeIntervalSince1970: 300))) }
        XCTAssertTrue(f.view.inboxItems().isEmpty, "answered, and nothing unseen")
    }

    @MainActor func testHiddenAndDoneReviewsAreItemsOnlyWhenARequestLinksThem() throws {
        let f = try Fixture()
        let goal = try f.goal("Fix")
        let one = guide(f, goal.id)
        f.edit(goal.id) { $0.reviewGuides![0].hiddenAt = Date(); $0.reviewGuides![0].unseenAt = Date() }
        XCTAssertTrue(f.view.inboxItems().isEmpty)
        f.edit(goal.id) { $0.humanActions = ["Review [x](\(one.link))"] }
        XCTAssertEqual(f.view.inboxItems().count, 1)
    }

    @MainActor func testAReviewTheUserCommentedOnWaitsForTheLeadWhileItWorksAndReturnsAfter() throws {
        let f = try Fixture()
        let goal = try f.goal("Fix")
        let one = guide(f, goal.id, at: Date(timeIntervalSince1970: 100))
        let request = "Review [one](\(one.link))"
        f.edit(goal.id) { $0.humanActions = [request]; $0.ledgerEntries = [GoalLedgerEntry(author: "Lead", authorID: "lead", kind: "message", body: "Ready", actions: [request], createdAt: Date(timeIntervalSince1970: 150))] }
        XCTAssertEqual(f.items().count, 1)
        // The user comments: with the lead at work, the review is the lead's to act on.
        f.edit(goal.id) { $0.reviewGuides![0].comments = [ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: "human", body: "Hm", createdAt: Date(timeIntervalSince1970: 200))] }
        XCTAssertEqual(f.items().count, 1, "an idle lead can't be waited for")
        busy(f, goal.id)
        XCTAssertTrue(f.items().isEmpty)
        // A comment kept to post later hasn't reached the lead.
        f.edit(goal.id) { $0.reviewGuides![0].comments[0].held = true }
        XCTAssertEqual(f.items().count, 1)
        f.edit(goal.id) { $0.reviewGuides![0].comments[0].held = nil }
        // The lead answers in the thread: back, even while it works on.
        f.edit(goal.id) { $0.reviewGuides![0].comments[0].replies = [ReviewReply(authorID: "lead", body: "Done", createdAt: Date(timeIntervalSince1970: 300))] }
        XCTAssertEqual(f.items().count, 1)
        // The user answers again, then the lead saves a version or rewords the request.
        f.edit(goal.id) { $0.reviewGuides![0].comments[0].replies.append(ReviewReply(authorID: "human", body: "And?", createdAt: Date(timeIntervalSince1970: 400))) }
        XCTAssertTrue(f.items().isEmpty)
        f.edit(goal.id) { $0.reviewGuides![0].versions[0].createdAt = Date(timeIntervalSince1970: 500) }
        XCTAssertEqual(f.items().count, 1, "a new version")
    }

    @MainActor func testAReviewNeverStaysHiddenAfterTheLeadStopsWorking() throws {
        let f = try Fixture()
        let goal = try f.goal("Fix")
        let one = guide(f, goal.id)
        f.edit(goal.id) { $0.humanActions = ["Review [one](\(one.link))"]
            $0.reviewGuides![0].comments = [ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: "human", body: "Hm", createdAt: Date(timeIntervalSince1970: 200))] }
        busy(f, goal.id)
        XCTAssertTrue(f.items().isEmpty)
        // The lead stops without answering (or fails): the request is back.
        f.c.state.sessions[0].activity = "Idle"; f.c.state.sessions[0].activeTurn = nil
        XCTAssertEqual(f.items().count, 1)
    }

    @MainActor func testReplyingToTheReviewRequestRemovesItAndLeavesThreadsThatWait() throws {
        let f = try Fixture()
        let goal = try f.goal("Fix")
        let one = guide(f, goal.id)
        let request = "Review [one](\(one.link))"
        f.edit(goal.id) { $0.humanActions = [request] }
        try f.c.replyToHumanAction(goal.id, action: request, text: "Not now")
        XCTAssertTrue(f.items().isEmpty, "the reply takes the request off the list")
        f.edit(goal.id) { $0.reviewGuides![0].unseenAt = Date() }
        XCTAssertEqual(f.items().map(\.kind), [.review(goalID: goal.id, guideID: one.id, request: nil)])
        _ = one
    }

    @MainActor func testARequestlessReplyKeepsTheAction() throws {
        let f = try Fixture()
        let goal = try f.goal("Fix", actions: ["Pick a date"])
        try f.c.sendGoalMessage(goal.id, text: "Just a question first")
        XCTAssertEqual(f.items().map(\.kind), [.action(goalID: goal.id, action: "Pick a date")])
    }

    @MainActor func testOrderFollowsTheSidebarRowsThenGoalsWithoutOneOldestFirst() throws {
        let f = try Fixture()
        let a = try f.goal("A", actions: ["a1"]), b = try f.goal("B", actions: ["b1", "b2"]), c = try f.goal("C", actions: ["c1"])
        func entry(_ text: String, _ t: TimeInterval) -> GoalLedgerEntry {
            GoalLedgerEntry(author: "Lead", authorID: "lead", kind: "message", body: text, actions: [text], createdAt: Date(timeIntervalSince1970: t))
        }
        f.edit(a.id) { $0.ledgerEntries = [entry("a1", 10)] }
        f.edit(b.id) { $0.ledgerEntries = [entry("b2", 5), entry("b1", 50)] }
        f.edit(c.id) { $0.ledgerEntries = [entry("c1", 1)] }
        let items = InboxQueue.items(local: f.view, remotes: [], rows: [b.id, a.id])
        XCTAssertEqual(items.map { $0.doneAction ?? "?" }, ["b2", "b1", "a1", "c1"])
        XCTAssertEqual(items.map(\.goalID), [b.id, b.id, a.id, c.id])
        // A reply in a review with no row (no request) still follows, at the end.
        let d = try f.goal("D")
        let guide = guide(f, d.id)
        f.edit(d.id) { $0.reviewGuides![0].unseenAt = Date() }
        XCTAssertEqual(InboxQueue.items(local: f.view, remotes: [], rows: [b.id, a.id]).last?.kind, .review(goalID: d.id, guideID: guide.id, request: nil))
    }

    @MainActor func testQuestionsOutsideAnyGoalAreKeptTogetherByAgent() throws {
        let f = try Fixture()
        var other = Session(projectID: "p", title: "Quick chat", workspace: f.dir.path); other.threadID = "chat"
        f.c.state.sessions.append(other)
        func ask(_ id: String, _ session: String, _ t: TimeInterval) -> Attention {
            var a = Attention(id: id, wireID: 1, method: "item/tool/requestUserInput", params: [:], sessionID: session, generation: 1)
            a.receivedAt = Date(timeIntervalSince1970: t)
            return a
        }
        f.c.attention = [ask("q1", f.lead.id, 1), ask("q2", other.id, 2), ask("q3", f.lead.id, 3)]
        let ids = f.items().compactMap { item -> String? in if case .attention(_, let id) = item.kind { return id }; return nil }
        XCTAssertEqual(ids, ["q1", "q3", "q2"], "one agent's questions stay together, by its first")
    }

    @MainActor func testRemoteGoalsItemsCarryTheirHostAndACopyOfALocalGoalIsLeftOut() throws {
        let f = try Fixture(), g = try Fixture()
        let mine = try f.goal("Mine", actions: ["m"])
        let theirs = try g.goal("Theirs", actions: ["t"])
        let remote = HostNavigation.Remote(hostID: "h1", name: "box", view: g.view)
        let items = InboxQueue.items(local: f.view, remotes: [remote], rows: [])
        XCTAssertEqual(Set(items.map(\.hostID)), [nil, "h1"])
        XCTAssertEqual(items.first { $0.hostID == "h1" }?.kind, .action(goalID: theirs.id, action: "t"))
        XCTAssertNotEqual(items.first { $0.hostID == "h1" }?.id, items.first { $0.hostID == nil }?.id)
        // This Mac's goal wins over a remote host with the same ID.
        g.c.state.goals![0].id = mine.id
        XCTAssertEqual(InboxQueue.items(local: f.view, remotes: [HostNavigation.Remote(hostID: "h1", name: "box", view: g.view)], rows: []).count, 1)
    }

    /// The sidebar's Inbox count adds up each host's tally (`InboxTally`) and comes to as
    /// many items as Inbox mode offers: a remote host's only on the goals it shows, and a
    /// review that waits for its lead nowhere.
    @MainActor func testTheTalliesAddUpToTheItemsTheInboxOffers() throws {
        let f = try Fixture(), g = try Fixture()
        let mine = try f.goal("Mine", actions: ["a", "b"])
        _ = try f.goal("Other", actions: ["c"])
        _ = try g.goal("Theirs", actions: ["t"])
        let copy = try g.goal("Copy", actions: ["x", "y"])
        let waiting = try f.goal("Waiting")
        let one = guide(f, waiting.id, name: "one")
        f.edit(waiting.id) { $0.humanActions = ["Review [one](\(one.link))"] }
        busy(f, waiting.id)
        f.edit(waiting.id) { $0.reviewGuides![0].comments = [ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: "human", body: "Hm")] }
        // A question outside any goal counts on this Mac; a remote host's has no page here.
        for fixture in [f, g] {
            var chat = Session(projectID: "p", title: "Quick chat", workspace: fixture.dir.path); chat.threadID = "chat"
            fixture.c.state.sessions.append(chat)
            fixture.c.attention = [Attention(id: "q", wireID: 1, method: "item/tool/requestUserInput", params: [:], sessionID: chat.id, generation: 1)]
        }
        func check(_ expected: Int, _ message: String) {
            // The same host listed twice counts once.
            let remotes = [HostNavigation.Remote(hostID: "h1", name: "box", view: g.view), HostNavigation.Remote(hostID: "h1", name: "box", view: g.view)]
            let offered = InboxQueue.items(local: f.view, remotes: remotes, rows: []).filter { !$0.waitsForLead }.count
            let counted = InboxQueue.count(local: f.view.inboxTally(), remotes: remotes.map { (hostID: $0.hostID, tally: $0.view.inboxTally()) },
                                           owned: HostNavigation.ownedGoalIDs(local: f.view, remotes: remotes))
            XCTAssertEqual(offered, expected, message)
            XCTAssertEqual(counted, offered, message)
        }
        XCTAssertTrue(f.view.inboxItems().contains { $0.waitsForLead }, "the review waits for its lead")
        check(7, "a, b, c and this Mac's question; t, x and y")
        // This Mac's goal wins over a remote copy with the same ID.
        g.edit(copy.id) { $0.id = mine.id }
        check(5, "the copy's x and y are left out")
    }

    @MainActor func testQuestionsOnGoalsCarryTheHostOfTheirSession() throws {
        let local = try Fixture(), remote = try Fixture()
        let localGoal = try local.goal("On this Mac")
        let remoteGoal = try remote.goal("On the test host")
        local.c.state.sessions[0].coordinatorGoalID = localGoal.id
        remote.c.state.sessions[0].coordinatorGoalID = remoteGoal.id
        local.c.attention = [Attention(id: "local-question", wireID: 1, method: "item/tool/requestUserInput",
                                       params: [:], sessionID: local.lead.id, generation: 1)]
        remote.c.attention = [Attention(id: "remote-question", wireID: 1, method: "item/tool/requestUserInput",
                                        params: [:], sessionID: remote.lead.id, generation: 1)]

        let items = InboxQueue.items(local: local.view, remotes: [.init(hostID: "test-host", name: "Test Host", view: remote.view)], rows: [])
        let localItem = try XCTUnwrap(items.first { $0.kind == .attention(sessionID: local.lead.id, attentionID: "local-question") })
        let remoteItem = try XCTUnwrap(items.first { $0.kind == .attention(sessionID: remote.lead.id, attentionID: "remote-question") })
        XCTAssertNil(localItem.hostID)
        XCTAssertEqual(remoteItem.hostID, "test-host")
    }

    // MARK: What a notification is about (#388)

    @MainActor func testANotificationsEntryFindsItsItem() throws {
        let f = try Fixture()
        let goal = try f.goal("Fix", actions: ["Old one", "Pick a date"])
        let one = guide(f, goal.id, name: "one"), two = guide(f, goal.id, name: "two"), three = guide(f, goal.id, name: "three")
        let several = "Review [two](\(two.link)) and [three](\(three.link))"
        let at = Date(timeIntervalSince1970: 400)
        func entry(_ body: String, actions: [String] = [], kind: String = "message", author: String = "lead") -> GoalLedgerEntry {
            GoalLedgerEntry(author: "Lead", authorID: author, kind: kind, body: body, actions: actions, createdAt: at)
        }
        let task = LocalTask(id: "t1", goalID: goal.id, sessionID: f.lead.id, requester: "Lead", title: "Download", brief: "b", why: "w", state: .pending, createdAt: at, updatedAt: at)
        f.edit(goal.id) { g in
            g.humanActions = ["Old one", "Pick a date", several]
            g.reviewGuides![0].unseenAt = Date()
            g.localTasks = [task]
            g.backgroundProblems = [BackgroundProblem(kind: BackgroundProblem.ownerSetup, key: "k", reason: "Broken", since: at), BackgroundProblem(kind: BackgroundProblem.ownerSetup, key: "l", reason: "Stuck", since: at)]
        }
        func found(_ e: GoalLedgerEntry) -> InboxItem.Kind? { f.view.inboxItem(notifiedBy: e, goalID: goal.id, among: f.view.inboxItems())?.kind }
        XCTAssertEqual(found(entry("Two dates", actions: ["Pick a date"])), .action(goalID: goal.id, action: "Pick a date"))
        XCTAssertEqual(found(entry("All of it", actions: [several])), .reviews(goalID: goal.id, request: several))
        XCTAssertEqual(found(entry("See [one](\(one.link))")), .review(goalID: goal.id, guideID: one.id, request: nil))
        XCTAssertEqual(found(entry("See [three](\(three.link))")), .reviews(goalID: goal.id, request: several), "one of its reviews")
        XCTAssertEqual(found(entry("Asked the Mac for a local task: “Download”.", kind: GoalNotification.localTaskKind)), .localTask(goalID: goal.id, taskID: "t1"))
        XCTAssertEqual(found(entry("Out of Background: Stuck", kind: BackgroundProblem.entryKind, author: "ymux")), .problem(goalID: goal.id, key: "l"))
        // Only a message, or about something that's over.
        XCTAssertNil(found(entry("Working on it")))
        XCTAssertNil(found(entry("Two dates", actions: ["Done already"])))
        XCTAssertNil(f.view.inboxItem(notifiedBy: entry("x", actions: ["Pick a date"]), goalID: "gone", among: f.view.inboxItems()))
        // The user reworded it since.
        try f.c.editHumanAction(goal.id, action: "Pick a date", to: "Pick Saturday")
        XCTAssertEqual(found(entry("Two dates", actions: ["Pick a date"])), .action(goalID: goal.id, action: "Pick Saturday"))
    }

    @MainActor func testPendingLocalTasksAreItems() throws {
        let f = try Fixture()
        let goal = try f.goal("Remote goal")
        let task = LocalTask(id: "t1", goalID: goal.id, sessionID: f.lead.id, requester: "Lead", title: "Download", brief: "b", why: "w", state: .pending, createdAt: Date(timeIntervalSince1970: 7), updatedAt: Date(timeIntervalSince1970: 7))
        f.edit(goal.id) { $0.localTasks = [task] }
        XCTAssertEqual(f.view.inboxItems().map(\.kind), [.localTask(goalID: goal.id, taskID: "t1")])
    }
}

private extension WorkspaceView {
    /// The local rows that need you, as the sidebar lists them.
    @MainActor func needsYouRowsForTests(_ c: Coordinator) -> [String] { c.projection.needsYouRows }
}

/// What the goal page leaves out while the card shows it, and how a review opens (#376).
final class InboxPanelTests: XCTestCase {
    private let action = InboxItem(kind: .action(goalID: "g", action: "Pick"), date: .distantPast)

    func testTheCardHidesEveryRowItLists() {
        let other = InboxItem(kind: .action(goalID: "g", action: "Other"), date: .distantPast)
        let hidden = InboxPanel.hidden(.card, rows: [action, other])
        XCTAssertEqual(hidden?.items, [action, other])
        XCTAssertTrue(hidden?.coversAction(goalID: "g", action: "Other") ?? false, "the goal's other requests are on the card too (#399)")
        XCTAssertNil(InboxPanel.hidden(.bar, rows: [action, other]))
        XCTAssertNil(InboxPanel.hidden(.card, rows: [action, other], paused: true))
        XCTAssertNil(InboxPanel.hidden(.card, rows: []))
        let q1 = InboxItem(kind: .attention(sessionID: "s", attentionID: "1"), date: .distantPast)
        let q2 = InboxItem(kind: .attention(sessionID: "s", attentionID: "2"), date: .distantPast)
        XCTAssertTrue(InboxPanel.hidden(.card, rows: [q1, q2])!.coversSession("s", requests: ["1", "2"]), "both its questions are on the card")
        XCTAssertFalse(InboxPanel.hidden(.card, rows: [q1])!.coversSession("s", requests: ["1", "2"]))
    }

    func testOnlyTheCardHidesTheCurrentItem() {
        XCTAssertEqual(InboxPanel.hidden(.card, rows: [action])?.items, [action])
        XCTAssertNil(InboxPanel.hidden(.bar, rows: [action]))
        XCTAssertNil(InboxPanel.hidden(.off, rows: [action]))
        XCTAssertNil(InboxPanel.hidden(.card, rows: []))
        XCTAssertNil(InboxPanel.hidden(.card, rows: [action], paused: true), "a paused item's card isn't shown (#388)")
    }

    func testItCoversOnlyItsOwnRow() {
        XCTAssertTrue(action.coversAction(goalID: "g", action: "Pick"))
        XCTAssertFalse(action.coversAction(goalID: "g", action: "Other"), "the goal's other requests stay in its panel")
        XCTAssertFalse(action.coversAction(goalID: "h", action: "Pick"))
        let review = InboxItem(kind: .review(goalID: "g", guideID: "1", request: "Review [1]"), date: .distantPast)
        XCTAssertTrue(review.coversAction(goalID: "g", action: "Review [1]"))
        let several = InboxItem(kind: .reviews(goalID: "g", request: "Review [1] and [2]"), date: .distantPast, requestGuides: ["1", "2"])
        XCTAssertTrue(several.coversAction(goalID: "g", action: "Review [1] and [2]"))
        XCTAssertFalse(several.coversAction(goalID: "g", action: "Review [1]"))
        XCTAssertFalse(several.coversAction(goalID: "h", action: "Review [1] and [2]"))
        let threads = InboxItem(kind: .review(goalID: "g", guideID: "1", request: nil), date: .distantPast)
        XCTAssertFalse(threads.coversAction(goalID: "g", action: "Review [1]"))
        let question = InboxItem(kind: .attention(sessionID: "s", attentionID: "1"), date: .distantPast)
        XCTAssertTrue(question.coversSession("s", requests: ["1"]))
        XCTAssertFalse(question.coversSession("s", requests: ["1", "2"]), "the session's other request still needs its row")
        XCTAssertFalse(question.coversSession("t", requests: ["1"]))
        let task = InboxItem(kind: .localTask(goalID: "g", taskID: "t"), date: .distantPast)
        XCTAssertTrue(task.coversTask("t")); XCTAssertFalse(task.coversTask("u"))
        let problem = InboxItem(kind: .problem(goalID: "g", key: "k"), date: .distantPast)
        XCTAssertTrue(problem.coversProblem("k")); XCTAssertFalse(problem.coversProblem("l"))
    }

    @MainActor func testAReviewOpensOnItsCommentsWhenTheLeadAsksOrReplied() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-inbox-open-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var goal = Goal(managerID: "m", title: "G")
        var guide = ReviewGuide(goalID: goal.id, worktree: "/tmp/x")
        guide.createdAt = Date(timeIntervalSince1970: 50)
        func opens() -> Bool { var g = goal; g.reviewGuides = [guide]; return c.view.reviewOpensOnComments(g, guide) }
        XCTAssertFalse(opens())
        // A new version the user hasn't seen: it opens where it was.
        guide.unseenAt = Date(timeIntervalSince1970: 100)
        XCTAssertFalse(opens())
        var comment = ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: "human", body: "?", createdAt: Date(timeIntervalSince1970: 120))
        comment.replies = [ReviewReply(authorID: "lead", body: "!", createdAt: Date(timeIntervalSince1970: 150))]
        guide.comments = [comment]
        XCTAssertTrue(opens(), "a reply since it was last seen")
        guide.unseenAt = Date(timeIntervalSince1970: 200)
        XCTAssertFalse(opens(), "the reply was seen already")
        guide.comments[0].replies[0].asksUser = true
        XCTAssertTrue(opens(), "a question stays until it's answered")
        goal.reviewGuides = [guide]
        // Comments sent and the lead's answer.
        XCTAssertEqual(c.view.reviewCommentsSent(guide), 1)
        guide.comments[0].replies.append(ReviewReply(authorID: "human", body: "ok", createdAt: Date(timeIntervalSince1970: 300)))
        XCTAssertEqual(c.view.reviewCommentsSent(guide), 2)
    }
}
