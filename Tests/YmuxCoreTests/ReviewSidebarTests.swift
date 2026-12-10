import XCTest
@testable import YmuxCore

/// Reviews as sidebar items under their goal (#309): which reviews are listed and where,
/// marking one done, the order dragging and ↑/↓ follow, and unread marks kept apart from
/// the goal's discussion.
final class ReviewSidebarTests: XCTestCase {
    @MainActor private func coordinator() throws -> Coordinator {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-sidebar-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return try Coordinator(directory: dir)
    }
    private func goal(_ id: String, parent: String? = nil, status: String = "active", guides: [ReviewGuide] = []) -> Goal {
        var g = Goal(managerID: "m", title: id); g.id = id; g.parentGoalID = parent; g.status = status
        if status == "done" { g.completedAt = Date() }
        g.reviewGuides = guides.isEmpty ? nil : guides
        return g
    }
    private func guide(_ id: String, goal: String, worktree: String, branch: String? = nil, done: Bool = false, unseen: Date? = nil) -> ReviewGuide {
        var g = ReviewGuide(goalID: goal, worktree: worktree); g.id = id
        g.versions = [ReviewGuideVersion(number: 1, base: "b", head: "h", branch: branch, summary: "s", leastCertain: "", notVerified: "", steps: [], authorID: "m")]
        if done { g.removedAt = Date() }
        g.unseenAt = unseen
        return g
    }
    @MainActor private func hosts(_ local: Coordinator, _ remotes: [(String, Coordinator)] = []) -> [MergedSidebar.Host] {
        for c in [local] + remotes.map(\.1) { c.projection.applyIfStale() }
        return [MergedSidebar.Host(local.projection, id: nil)] + remotes.map { MergedSidebar.Host($0.1.projection, id: $0.0) }
    }
    /// The outline items the sidebar lists for `nodes` (its `GoalOutline` takes the same).
    private func outline(_ nodes: [MergedSidebar.Node]) -> [OutlineItem<MergedSidebar.Node>] {
        OutlineItem.items(nodes, id: \.id, children: \.children, reviews: \.reviews)
    }
    /// The rows shown, top to bottom: a goal by its ID, with `▸`/`▾` when it has a caret, and a
    /// review as its guide's ID, indented. `expanded`: the goals whose subgoals show.
    private func rows(_ nodes: [MergedSidebar.Node], expanded: Set<String> = []) -> [String] {
        OutlineItem.rows(outline(nodes), expanded: { expanded.contains($0.id) }).map { item in
            switch item.kind {
            case .goal(let node): return (item.children == nil ? "" : expanded.contains(node.id) ? "▾ " : "▸ ") + node.id
            case .review(_, let review, _): return "  " + review.id
            }
        }
    }
    @MainActor private func idle(_ hosts: [MergedSidebar.Host]) -> [MergedSidebar.Node] {
        MergedSidebar.statusSections(hosts).first { $0.phase == .idle }?.nodes ?? []
    }

    /// Goals with no, one and two reviews, a subgoal with one, a review marked done and a done
    /// goal's review: each listed review is a row under its goal, before its subgoals, in the
    /// order the lead wrote them; done ones and a done goal's aren't.
    @MainActor func testReviewsAreRowsUnderTheirGoal() throws {
        let c = try coordinator()
        c.state.goals = [
            goal("None"),
            goal("One", guides: [guide("one-a", goal: "One", worktree: "/src/app", branch: "fix")]),
            goal("Two", guides: [guide("two-a", goal: "Two", worktree: "/src/app"), guide("two-done", goal: "Two", worktree: "/src/old", done: true),
                                 guide("two-b", goal: "Two", worktree: "/src/lib", branch: "feature")]),
            goal("Sub", parent: "Two", guides: [guide("sub-a", goal: "Sub", worktree: "/src/sub")]),
            goal("Finished", status: "done", guides: [guide("fin-a", goal: "Finished", worktree: "/src/fin")]),
        ]
        let h = hosts(c)
        XCTAssertEqual(c.projection.reviews["One"]?.map(\.title), ["app · fix"], "the checkout's folder and the guide's branch")
        XCTAssertEqual(c.projection.reviews["Two"]?.map(\.id), ["two-a", "two-b"], "the review marked done isn't listed")
        XCTAssertNil(c.projection.reviews["None"]); XCTAssertNil(c.projection.reviews["Finished"], "a done goal's reviews aren't listed")
        XCTAssertTrue(c.projection.matchesModel)

        // Reviews always show under their goal, which gets no caret for them (#312); Two's subgoal
        // is behind Two's caret, collapsed as a goal with subgoals starts.
        XCTAssertEqual(rows(idle(h)), ["None", "One", "  one-a", "▸ Two", "  two-a", "  two-b"])
        XCTAssertEqual(rows(idle(h), expanded: ["Two"]), ["None", "One", "  one-a", "▾ Two", "Sub", "  sub-a", "  two-a", "  two-b"])
        XCTAssertEqual(MergedSidebar.done(h).map(\.reviews), [[]], "Done lists goals without anything under them")
        XCTAssertEqual(MergedSidebar.search(h, query: "Two").first?.reviews, [], "so do search results")

        // Marking the goal's last reviews done leaves the goal a plain row.
        try c.setReviewGuideRemoved("one-a", true)
        XCTAssertEqual(rows(idle(hosts(c))).prefix(3), ["None", "One", "▸ Two"])
        try c.setReviewGuideRemoved("one-a", false)
        XCTAssertEqual(rows(idle(hosts(c))).prefix(3), ["None", "One", "  one-a"], "brought back, in its place")
    }

    /// ↑ and ↓ go through the rows in order (#309). Reviews have no caret and no expansion of their
    /// own (#312): only subgoals make one, a goal's reviews show whether or not its subgoals do, and
    /// they follow the subgoals, since an outline view lists a row's children right under it.
    @MainActor func testReviewsShowWhetherOrNotSubgoalsDo() throws {
        let c = try coordinator()
        c.state.goals = [
            goal("Parent", guides: [guide("p-a", goal: "Parent", worktree: "/p"), guide("p-b", goal: "Parent", worktree: "/p2")]),
            goal("Child", parent: "Parent", guides: [guide("child-a", goal: "Child", worktree: "/c")]),
            goal("Leaf", parent: "Parent"),
            goal("Reviewed", guides: [guide("r-a", goal: "Reviewed", worktree: "/r")]),
            goal("Plain"),
        ]
        let nodes = idle(hosts(c))
        let items = outline(nodes)
        XCTAssertEqual(items.map(\.id), ["Parent", "review:p-a", "review:p-b", "Reviewed", "review:r-a", "Plain"], "reviews are rows of their goal's level")
        func caret(_ id: String, in items: [OutlineItem<MergedSidebar.Node>]) -> Bool? {
            for item in items {
                if item.id == id { return item.children != nil }
                if let found = caret(id, in: item.children ?? []) { return found }
            }
            return nil
        }
        XCTAssertEqual(caret("Parent", in: items), true, "subgoals make a caret")
        XCTAssertEqual(caret("Reviewed", in: items), false, "reviews don't")
        XCTAssertEqual(caret("Child", in: items), false)
        for id in ["review:p-a", "review:p-b", "review:child-a", "review:r-a"] { XCTAssertEqual(caret(id, in: items), false, id) }
        let lasts = OutlineItem.rows(items, expanded: { _ in true }).compactMap { item -> String? in
            if case .review(_, let review, let last) = item.kind, last { return review.id }
            return nil
        }
        XCTAssertEqual(lasts, ["child-a", "p-b", "r-a"], "each goal's last review ends its rows, where a drop goes after it")

        XCTAssertEqual(rows(nodes), ["▸ Parent", "  p-a", "  p-b", "Reviewed", "  r-a", "Plain"], "collapsed: the parent's reviews stay")
        XCTAssertEqual(rows(nodes, expanded: ["Parent"]), ["▾ Parent", "Child", "  child-a", "Leaf", "  p-a", "  p-b", "Reviewed", "  r-a", "Plain"],
                       "expanded: the subgoals with their reviews, then the parent's")
    }

    /// Reordering reviews updates what each row represents without moving AppKit's rows.
    @MainActor func testReorderingReviewsKeepsOutlineRowsInPlace() throws {
        let c = try coordinator()
        var parent = goal("Parent", guides: [guide("a", goal: "Parent", worktree: "/a"), guide("b", goal: "Parent", worktree: "/b")])
        let child = goal("Child", parent: "Parent", guides: [guide("child", goal: "Child", worktree: "/child")])
        let other = goal("Other", guides: [guide("other", goal: "Other", worktree: "/other")])
        c.state.goals = [parent, child, other]
        let before = OutlineItem.rows(outline(idle(hosts(c))), expanded: { _ in true })
        parent.reviewGuideOrder = ["b", "a"]
        c.state.goals = [parent, child, other]
        let after = OutlineItem.rows(outline(idle(hosts(c))), expanded: { _ in true })

        XCTAssertEqual(before.map(\.rowID), after.map(\.rowID))
        XCTAssertEqual(Set(after.map(\.rowID)).count, after.count)
        XCTAssertEqual(before.map(\.id), ["Parent", "Child", "review:child", "review:a", "review:b", "Other", "review:other"])
        XCTAssertEqual(after.map(\.id), ["Parent", "Child", "review:child", "review:b", "review:a", "Other", "review:other"])
    }

    /// Moving a goal moves its reviews with it, on this Mac and for a remote host's goal,
    /// whose reviews come from that host's projection.
    @MainActor func testDraggingAGoalMovesItsReviews() throws {
        let c = try coordinator(), remote = try coordinator()
        c.state.goals = [goal("A", guides: [guide("a1", goal: "A", worktree: "/a")]), goal("B"), goal("C", guides: [guide("c1", goal: "C", worktree: "/c"), guide("c2", goal: "C", worktree: "/c2")])]
        remote.state.goals = [goal("R", guides: [guide("r1", goal: "R", worktree: "/srv/r")])]
        c.state.settings.remoteHosts = [RemoteHostConfig(id: "srv", name: "Server", command: "true")]
        c.remoteSidebarGoals = { [SidebarOrder.Remote(hostID: "srv", goalIDs: remote.orderedGoals.map(\.id))] }
        var h = hosts(c, [("srv", remote)])
        XCTAssertEqual(rows(idle(h)), ["A", "  a1", "B", "C", "  c1", "  c2", "R", "  r1"])
        if case .review(let node, _, _) = outline(idle(h)).last?.kind { XCTAssertEqual(node.host, 1, "the remote goal's review is on its host") }
        else { XCTFail("the remote goal's review is the last row") }

        let peers = idle(h).map(\.key)
        XCTAssertTrue(try c.placeGoal("C", relativeTo: "A", after: false, among: peers))
        h = hosts(c, [("srv", remote)])
        XCTAssertEqual(rows(idle(h)), ["C", "  c1", "  c2", "A", "  a1", "B", "R", "  r1"])
        let remoteKey = SidebarOrder.key(host: "srv", goal: "R")
        XCTAssertTrue(try c.placeGoal(remoteKey, relativeTo: "A", after: true, among: idle(h).map(\.key)))
        h = hosts(c, [("srv", remote)])
        XCTAssertEqual(rows(idle(h)), ["C", "  c1", "  c2", "A", "  a1", "R", "  r1", "B"])
    }

    /// The sidebar's rows have identities of their own in each grouping (#309): no goal, review or
    /// project section shares one, on this Mac or a remote host, so a list that goes wrong after a
    /// regroup (fixed by a new list per grouping) isn't two rows taken for one.
    @MainActor func testRowIdentitiesAreUniqueInEachGrouping() throws {
        let c = try coordinator(), remote = try coordinator()
        var withProject = goal("A", guides: [guide("a1", goal: "A", worktree: "/a"), guide("a2", goal: "A", worktree: "/a2")]); withProject.projectIDs = ["/alpha"]
        var sub = goal("Sub", parent: "A", guides: [guide("s1", goal: "Sub", worktree: "/s")]); sub.projectIDs = ["/alpha"]
        c.state.goals = [withProject, sub, goal("B", guides: [guide("b1", goal: "B", worktree: "/b")]), goal("C")]
        c.projects = [Project(name: "Alpha", path: "/alpha", workspaces: [])]
        var remoteGoal = goal("R", guides: [guide("r1", goal: "R", worktree: "/srv/r")]); remoteGoal.projectIDs = ["/srv"]
        remote.state.goals = [remoteGoal, goal("A")]
        remote.projects = [Project(name: "Server", path: "/srv", workspaces: [])]
        let h = hosts(c, [("srv", remote)])
        func ids(_ nodes: [MergedSidebar.Node]) -> [String] {
            OutlineItem.rows(outline(nodes), expanded: { _ in true }).map {
                switch $0.kind { case .goal(let node): "goal:" + node.id; case .review(_, let review, _): "review:" + review.id }
            }
        }
        let byStatus = MergedSidebar.statusSections(h).flatMap { ids($0.nodes) }
        let projects = MergedSidebar.projectSections(h)
        let byProject = projects.flatMap { ids($0.nodes) }
        for rows in [byStatus, byProject] {
            XCTAssertEqual(rows.count, Set(rows).count, "every row once: \(rows)")
            XCTAssertEqual(Set(rows), ["goal:A", "review:a1", "review:a2", "goal:Sub", "review:s1", "goal:B", "review:b1", "goal:C", "goal:R", "review:r1"],
                           "the remote host's copy of A is this Mac's row")
        }
        XCTAssertEqual(projects.map(\.id).count, Set(projects.map(\.id)).count)
    }

    /// The goal's row is marked for its discussion and each review's for its own replies and
    /// versions (#309); the goal's own mark for older clients is the earliest review mark.
    @MainActor func testUnreadIsKeptApartFromTheDiscussion() throws {
        let c = try coordinator()
        let early = Date(timeIntervalSince1970: 1_000), late = Date(timeIntervalSince1970: 2_000)
        var g = goal("G", guides: [guide("a", goal: "G", worktree: "/a", unseen: early), guide("b", goal: "G", worktree: "/b", unseen: late)])
        g.unseenReplyAt = early
        c.state.goals = [g]
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.goals["G"]?.unseenUpdate, false, "review replies don't mark the goal's row")
        XCTAssertEqual(c.projection.reviews["G"]?.map(\.unseen), [true, true])

        c.ui.viewedReviewGuideID = "a"
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.reviews["G"]?.map(\.unseen), [false, true], "looking at one review leaves the other's mark")
        XCTAssertEqual(c.state.goals![0].unseenReplyAt, late, "the goal's mark is now the other review's")
        c.ui.viewedReviewGuideID = nil

        c.state.goals![0].unseenUpdateAt = Date()
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.goals["G"]?.unseenUpdate, true)
        XCTAssertEqual(c.projection.reviews["G"]?.map(\.unseen), [false, true])
        c.ui.viewedGoalID = "G"
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.goals["G"]?.unseenUpdate, false)
        XCTAssertEqual(c.projection.reviews["G"]?.map(\.unseen), [false, true], "the discussion doesn't clear a review")
        XCTAssertTrue(c.projection.matchesModel)
    }

    /// A host before #309 marks only the goal, on an agent's reply: the reviews with an agent
    /// reply since then count as unread, and marking one seen leaves the others marked.
    @MainActor func testAGoalOnlyMarkFromBeforeCountsForTheRepliedReviews() throws {
        let c = try coordinator()
        let since = Date(timeIntervalSince1970: 5_000)
        func replied(_ id: String, at seconds: TimeInterval) -> ReviewGuide {
            var g = guide(id, goal: "G", worktree: "/" + id)
            var comment = ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: "human", body: "Why?")
            comment.replies = [ReviewReply(authorID: "lead", body: "Because", createdAt: Date(timeIntervalSince1970: seconds))]
            g.comments = [comment]
            return g
        }
        var g = goal("G", guides: [replied("old", at: 4_000), replied("new1", at: 5_000), replied("new2", at: 6_000)])
        g.unseenReplyAt = since
        c.state.goals = [g]
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.reviews["G"]?.map(\.unseen), [false, true, true], "only the reviews with a reply since the mark")
        c.markReviewGuideSeen("new1")
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.reviews["G"]?.map(\.unseen), [false, false, true], "the other review keeps its mark")
        XCTAssertEqual(c.state.goals![0].reviewGuides?.map(\.unseenAt), [nil, nil, since])
        XCTAssertEqual(c.state.goals![0].unseenReplyAt, since)
    }
}
