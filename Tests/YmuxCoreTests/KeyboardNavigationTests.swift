import XCTest
@testable import YmuxCore

final class KeyboardNavigationTests: XCTestCase {
    // MARK: Back / forward gestures (#190)

    func testCommandArrowsAndMouseButtonsGoBackAndForward() {
        XCTAssertEqual(BackForwardGesture.key(code: 123, command: true, otherModifiers: false), false)
        XCTAssertEqual(BackForwardGesture.key(code: 124, command: true, otherModifiers: false), true)
        // Plain arrows, ⌥⌘/⇧⌘ arrows (select to line start, …) and other ⌘ keys aren't navigation.
        XCTAssertNil(BackForwardGesture.key(code: 123, command: false, otherModifiers: false))
        XCTAssertNil(BackForwardGesture.key(code: 124, command: true, otherModifiers: true))
        XCTAssertNil(BackForwardGesture.key(code: 126, command: true, otherModifiers: false))
        XCTAssertNil(BackForwardGesture.key(code: 33, command: true, otherModifiers: false))
        XCTAssertEqual(BackForwardGesture.mouseButton(3), false)
        XCTAssertEqual(BackForwardGesture.mouseButton(4), true)
        XCTAssertNil(BackForwardGesture.mouseButton(2))
    }

    func testNavigationSwipesGoBackAndForwardOncePerPress() {
        // Logi Options+ back: began (deltaX 0), then ended with deltaX 1 (#231).
        XCTAssertEqual([0.0, 1.0].compactMap(BackForwardGesture.swipe(deltaX:)), [false])
        // Forward: began (0), then ended with deltaX -1.
        XCTAssertEqual([0.0, -1.0].compactMap(BackForwardGesture.swipe(deltaX:)), [true])
        XCTAssertNil(BackForwardGesture.swipe(deltaX: 0))
    }

    // MARK: ⌘J

    private func item(_ key: String, _ seconds: TimeInterval) -> NeedsYouItem {
        NeedsYouItem(kind: .action(goalID: key, action: "act"), date: Date(timeIntervalSince1970: seconds))
    }

    /// ⌘J goes down the sidebar's rows, one goal at a time, at each goal's oldest
    /// request; questions outside any goal first, goals not in the rows last.
    func testNeedsYouStopsFollowTheSidebarRows() {
        let question = NeedsYouItem(kind: .attention(sessionID: "loose", attentionID: "1"), date: Date(timeIntervalSince1970: 50))
        let items = [item("a", 10), item("c", 5), NeedsYouItem(kind: .action(goalID: "c", action: "older"), date: Date(timeIntervalSince1970: 1)),
                     item("b", 20), item("x", 0), question]
        let stops = NeedsYouCycle.stops(items, rows: ["b", "c", "a"]) { item in
            if case .action(let goal, _) = item.kind { return goal }
            return nil
        }
        XCTAssertEqual(stops.map(\.key), [question.key, "b", "c", "a", "x"])
        XCTAssertEqual(stops[2].item.key, "action:c:older", "a goal opens at its oldest request")
    }

    func testNeedsYouStepsWrapAround() {
        let keys = ["a", "b", "c"]
        XCTAssertEqual(NeedsYouCycle.step(keys, anchor: nil), 0)
        XCTAssertEqual(NeedsYouCycle.step(keys, anchor: nil, forward: false), 2)
        XCTAssertEqual(NeedsYouCycle.step(keys, anchor: "a"), 1)
        XCTAssertEqual(NeedsYouCycle.step(keys, anchor: "c"), 0)
        XCTAssertEqual(NeedsYouCycle.step(keys, anchor: "a", forward: false), 2)
        XCTAssertEqual(NeedsYouCycle.step(["a"], anchor: "a"), 0, "a single stop cycles to itself")
        XCTAssertNil(NeedsYouCycle.step([], anchor: "a"))
        XCTAssertEqual(NeedsYouCycle.step(keys, anchor: "elsewhere"), 0, "from a goal that doesn't need you, start at the top")
    }

    func testAnsweredGoalStillMovesToTheNextOne() {
        // You answered b, so it left the list; ⌘J continues below where it was.
        let before = ["a", "b", "c", "d"]
        XCTAssertEqual(NeedsYouCycle.step(["a", "c", "d"], anchor: "b", previous: before), 1)
        XCTAssertEqual(NeedsYouCycle.step(["a", "c", "d"], anchor: "b", previous: before, forward: false), 0)
        // c also left meanwhile: skip to the next one still there.
        XCTAssertEqual(NeedsYouCycle.step(["a", "d"], anchor: "b", previous: before), 1)
        // Nothing after it left: wrap to the top.
        XCTAssertEqual(NeedsYouCycle.step(["a"], anchor: "d", previous: before), 0)
    }

    func testSameTimeOrdersByKey() {
        let items = [NeedsYouItem(kind: .attention(sessionID: "s", attentionID: "1"), date: Date(timeIntervalSince1970: 5)), item("z", 5), item("b", 5)]
        XCTAssertEqual(NeedsYouCycle.ordered(items).map(\.key), ["action:b:act", "action:z:act", "attention:s:1"])
    }

    @MainActor func testNeedsYouItemsIncludeSubgoalActionsAndLiveQuestionsButNotSnoozedOrDone() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        let manager = Session(projectID: "/alpha", title: "Manager", workspace: dir.path, manager: true)
        let worker = Session(projectID: "/alpha", title: "Worker", workspace: dir.path)
        var archived = Session(projectID: "/alpha", title: "Old", workspace: dir.path); archived.archived = true
        let t0 = Date(timeIntervalSince1970: 1000)
        var parent = Goal(managerID: manager.id, title: "Parent"); parent.humanActions = ["Approve the plan"]
        parent.ledgerEntries = [GoalLedgerEntry(author: "Lead", authorID: manager.id, kind: "actions", body: "", actions: ["Approve the plan"], createdAt: t0.addingTimeInterval(300))]
        var child = Goal(managerID: manager.id, title: "Child"); child.parentGoalID = parent.id; child.humanActions = ["Pick a name"]
        child.ledgerEntries = [GoalLedgerEntry(author: "Lead", authorID: manager.id, kind: "actions", body: "", actions: ["Pick a name"], createdAt: t0.addingTimeInterval(100))]
        var snoozed = Goal(managerID: manager.id, title: "Later"); snoozed.status = "snoozed"; snoozed.humanActions = ["Ignore me"]
        var underSnoozed = Goal(managerID: manager.id, title: "Paused child"); underSnoozed.parentGoalID = snoozed.id; underSnoozed.humanActions = ["Paused"]
        var done = Goal(managerID: manager.id, title: "Done"); done.status = "done"; done.humanActions = ["Stale"]
        c.state.sessions = [manager, worker, archived]
        c.state.goals = [parent, child, snoozed, underSnoozed, done]
        c.attention = [
            Attention(id: "q1", wireID: 1, method: "item/tool/requestUserInput", params: [:], sessionID: worker.id, generation: 0, receivedAt: t0.addingTimeInterval(200)),
            Attention(id: "q2", wireID: 2, method: "approval", params: [:], sessionID: archived.id, generation: 0, receivedAt: t0),
        ]
        let items = c.needsYouItems()
        XCTAssertEqual(items.map(\.kind), [
            .action(goalID: child.id, action: "Pick a name"),
            .attention(sessionID: worker.id, attentionID: "q1"),
            .action(goalID: parent.id, action: "Approve the plan"),
        ])
        XCTAssertTrue(c.view.hasNeedsYouItems())
    }

    /// The Go menu asks on every keystroke whether anything needs you (#432): the quick
    /// answer must match the full list, and the list is made once per workspace version.
    @MainActor func testHasNeedsYouItemsMatchesTheListAndTheListIsMadeOncePerVersion() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        let manager = Session(projectID: "/alpha", title: "Manager", workspace: dir.path, manager: true)
        var archived = Session(projectID: "/alpha", title: "Old", workspace: dir.path); archived.archived = true
        var snoozed = Goal(managerID: manager.id, title: "Later"); snoozed.status = "snoozed"
        var underSnoozed = Goal(managerID: manager.id, title: "Paused child"); underSnoozed.parentGoalID = snoozed.id; underSnoozed.humanActions = ["Paused"]
        var done = Goal(managerID: manager.id, title: "Done"); done.status = "done"; done.humanActions = ["Stale"]
        c.state.sessions = [manager, archived]
        c.state.goals = [snoozed, underSnoozed, done]
        c.attention = [Attention(id: "q", wireID: 1, method: "approval", params: [:], sessionID: archived.id, generation: 0, receivedAt: Date())]
        XCTAssertFalse(c.view.hasNeedsYouItems())
        XCTAssertTrue(c.view.needsYouItems().isEmpty)

        c.attention = [Attention(id: "q", wireID: 1, method: "approval", params: [:], sessionID: manager.id, generation: 0, receivedAt: Date())]
        XCTAssertTrue(c.view.hasNeedsYouItems())
        c.attention = []
        var open = Goal(managerID: manager.id, title: "Open"); open.humanActions = ["Sign in"]
        c.state.goals?.append(open)
        XCTAssertTrue(c.view.hasNeedsYouItems())
        let view = c.view
        XCTAssertEqual(view.needsYouItems().map(\.kind), [.action(goalID: open.id, action: "Sign in")])
        XCTAssertEqual(view.needsYouItems(), c.view.needsYouItems())
        // A change makes a new view, which works the list out again.
        c.state.goals?.removeLast()
        XCTAssertFalse(c.view.hasNeedsYouItems())
        XCTAssertTrue(c.view.needsYouItems().isEmpty)
        XCTAssertFalse(view.needsYouItems().isEmpty)
    }

    // MARK: Back and forward

    func testHistoryBackForwardAndBranching() {
        var history = NavigationHistory<String>()
        XCTAssertFalse(history.canGoBack)
        for page in ["a", "b", "b", "c"] { history.visit(page) }
        XCTAssertEqual(history.back, ["a", "b"])
        XCTAssertEqual(history.goBack(), "b")
        XCTAssertEqual(history.goBack(), "a")
        XCTAssertNil(history.goBack())
        XCTAssertEqual(history.current, "a")
        XCTAssertEqual(history.goForward(), "b")
        // Visiting what back/forward just moved to is a no-op (the view reports it).
        history.visit("b")
        XCTAssertTrue(history.canGoForward)
        // A new visit drops the forward list.
        history.visit("d")
        XCTAssertFalse(history.canGoForward)
        XCTAssertEqual(history.back, ["a", "b"])
    }

    func testHistorySkipsDestinationsThatNoLongerExist() {
        var history = NavigationHistory<String>()
        for page in ["a", "deleted", "a", "c"] { history.visit(page) }
        XCTAssertEqual(history.goBack { $0 != "deleted" }, "a")
        // The deleted goal and the duplicate of the current page are discarded.
        XCTAssertNil(history.goBack { $0 != "deleted" })
        XCTAssertEqual(history.back, [])
        XCTAssertEqual(history.current, "a")
        XCTAssertEqual(history.goForward(), "c")
    }

    func testHistoryLimit() {
        var history = NavigationHistory<Int>(limit: 3)
        for page in 0..<10 { history.visit(page) }
        XCTAssertEqual(history.back, [6, 7, 8])
    }

    // MARK: ⌘P recents

    func testRecentsComeFirstMostRecentFirstWithoutTheCurrentPage() {
        var recent = RecentList(limit: 3)
        for id in ["goal:a", "goal:b", "goal:a", "page:overview", "goal:c"] { recent.visit(id) }
        XCTAssertEqual(recent.items, ["goal:c", "page:overview", "goal:a"])
        let targets = [NavigationTarget(kind: .project, targetID: "p", title: "P", subtitle: "")]
            + ["a", "b", "c"].map { NavigationTarget(kind: .goal, targetID: $0, title: $0.uppercased(), subtitle: "") }
            + [NavigationTarget(kind: .page, targetID: "overview", title: "Overview", subtitle: "")]
        let ordered = NavigationRecents.order(targets, recent: recent.items, current: "goal:c")
        XCTAssertEqual(ordered.map(\.id), ["page:overview", "goal:a", "project:p", "goal:b", "goal:c"])
        // Unknown recents (a deleted goal) are skipped; nothing is lost or duplicated.
        XCTAssertEqual(NavigationRecents.order(targets, recent: ["goal:gone", "goal:b", "goal:b"]).map(\.id), ["goal:b", "project:p", "goal:a", "goal:c", "page:overview"])
        // The empty query keeps that order.
        XCTAssertEqual(NavigationSearchIndex(ordered).search("").targets.first?.id, "page:overview")
    }

    @MainActor func testSwitcherListsStatusesPagesAndAgents() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        c.projects = [Project(name: "Alpha", path: "/alpha", workspaces: [])]
        let manager = Session(projectID: "/alpha", title: "Goal manager", workspace: dir.path, manager: true)
        var worker = Session(projectID: "/alpha", title: "Fix the bug", workspace: dir.path)
        var asking = Goal(managerID: manager.id, title: "Asking"); asking.humanActions = ["Answer"]; asking.projectIDs = ["/alpha"]
        var snoozed = Goal(managerID: manager.id, title: "Sleeping"); snoozed.status = "snoozed"
        var done = Goal(managerID: manager.id, title: "Finished"); done.status = "done"
        let idle = Goal(managerID: manager.id, title: "Quiet")
        worker.goalID = asking.id
        var gone = Session(projectID: "/alpha", title: "Archived", workspace: dir.path); gone.archived = true
        c.state.sessions = [manager, worker, gone]; c.state.goals = [asking, snoozed, done, idle]
        let targets = c.switcherTargets(recent: ["goal:" + idle.id], current: nil)
        XCTAssertEqual(targets.first?.targetID, idle.id)
        func status(_ goal: Goal) -> String? { targets.first { $0.targetID == goal.id }?.status }
        XCTAssertEqual(status(asking), "Needs you"); XCTAssertEqual(status(snoozed), "Snoozed")
        XCTAssertEqual(status(done), "Done"); XCTAssertEqual(status(idle), "Idle")
        XCTAssertEqual(targets.first { $0.targetID == asking.id }?.kindLabel, "Needs you")
        XCTAssertEqual(Set(targets.filter { $0.kind == .page }.map(\.targetID)), ["overview", "manager", "quickChat", "scheduledGoals"])
        let agents = targets.filter { $0.kind == .session }
        XCTAssertEqual(Set(agents.map(\.targetID)), [manager.id, worker.id], "archived agents are left out")
        XCTAssertTrue(agents.first { $0.targetID == worker.id }!.subtitle.hasSuffix("Asking"))
        let index = NavigationSearchIndex(targets)
        XCTAssertEqual(index.search("fix bug").targets.first?.targetID, worker.id)
        XCTAssertEqual(index.search("overview").targets.first?.id, "page:overview")
        XCTAssertEqual(index.search("quick chat").targets.first?.id, "page:quickChat")
        // Without a goal manager there's no manager page.
        c.state.sessions = [worker]
        XCTAssertFalse(c.switcherTargets().contains { $0.id == "page:manager" })
    }
}
