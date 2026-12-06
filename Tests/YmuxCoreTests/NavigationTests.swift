import XCTest
@testable import YmuxCore

final class NavigationTests: XCTestCase {
    private func target(_ title: String, _ context: String = "", id: String? = nil) -> NavigationTarget {
        NavigationTarget(kind: .goal, targetID: id ?? title, title: title, subtitle: context)
    }
    func testRankingFuzzyTokensUnicodeAndNoMatch() {
        let index = NavigationSearchIndex([target("Other", "ymux"), target("My ymux notes"), target("ymux archive"), target("ymux"), target("Café launches", "Alpha project"), target("项目计划")])
        XCTAssertEqual(index.search("YMUX").targets.map(\.title), ["ymux", "ymux archive", "My ymux notes", "Other"])
        XCTAssertEqual(index.search("  cafe alpha  ").targets.map(\.title), ["Café launches"])
        XCTAssertEqual(index.search("ymx").targets.first?.title, "ymux")
        XCTAssertEqual(index.search("项目").targets.first?.title, "项目计划")
        XCTAssertTrue(index.search("zzzzzz").targets.isEmpty)
        XCTAssertEqual(index.search("   ", limit: 2).total, 6)
        XCTAssertEqual(index.search("", limit: 2).targets.count, 2)
        XCTAssertTrue(index.search("", limit: -1).targets.isEmpty)
    }
    func testProjectParentPathsDoNotProduceUnrelatedFuzzyMatches() {
        let index = NavigationSearchIndex([NavigationTarget(kind: .project, targetID: "/cafe-beta/Alpha", title: "Alpha", subtitle: "/cafe-beta/Alpha")])
        XCTAssertTrue(index.search("cafe beta").targets.isEmpty)
        XCTAssertEqual(index.search("alpha").targets.first?.title, "Alpha")
    }
    func testProjectSubstringOutranksScatteredFuzzyMatches() {
        let names = ["0_meta", "6_Story_Map", "7_yarn_reader", "26_Weekly_Review", "32_budget_analysis", "48_ymux"]
        let index = NavigationSearchIndex(names.map { NavigationTarget(kind: .project, targetID: "/active/" + $0, title: $0, subtitle: "/Users/me/Documents/active/" + $0) })
        XCTAssertEqual(index.search("ym").targets.map(\.title), ["48_ymux", "6_Story_Map"])
        XCTAssertEqual(index.search("ymux").targets.map(\.title), ["48_ymux"])
    }
    func testStableDuplicateNamesAndResultLimit() {
        let targets = (0..<120).map { target("Repeated title", id: "\($0)") }
        let index = NavigationSearchIndex(targets)
        XCTAssertEqual(index.search("repeated").total, 120)
        XCTAssertEqual(index.search("repeated").targets.map(\.targetID), (0..<80).map(String.init))
        XCTAssertEqual(index.search("title", limit: 120).targets, targets)
    }
    @MainActor func testAllGoalStatusesAndExplicitSecondaryProjects() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        c.projects = [Project(name: "Alpha", path: "/alpha", workspaces: []), Project(name: "Beta", path: "/beta", workspaces: [])]
        let manager = Session(projectID: "/alpha", title: "Manager", workspace: dir.path, manager: true)
        var done = Goal(managerID: manager.id, title: "Shipped release"); done.status = "done"; done.projectIDs = ["/alpha", "/beta"]
        var child = Goal(managerID: manager.id, title: "Child task"); child.parentGoalID = done.id
        var snoozed = Goal(managerID: manager.id, title: "Later task"); snoozed.status = "snoozed"
        var legacy = Goal(managerID: manager.id, title: "Legacy task")
        let active = Goal(managerID: manager.id, title: "Active task")
        var worker = Session(projectID: "/beta", title: "Archived", workspace: dir.path); worker.goalID = legacy.id; worker.archived = true
        legacy.projectIDs = ["/beta"]
        c.state.sessions = [manager, worker]; c.state.goals = [done, child, snoozed, legacy, active]
        let targets = c.navigationTargets(), index = NavigationSearchIndex(targets)
        XCTAssertEqual(targets.count, 7)
        XCTAssertEqual(targets.last?.targetID, done.id)
        XCTAssertTrue(index.search("shipped beta").targets.contains { $0.targetID == done.id })
        XCTAssertEqual(index.search("legacy beta").targets.first?.targetID, legacy.id)
        XCTAssertTrue(targets.first(where: { $0.targetID == child.id })!.subtitle.hasPrefix("Snoozed"))
        XCTAssertEqual(Set(c.goals(inProject: "/beta").map(\.id)), [done.id, legacy.id])
        c.ui.openGoalDiscussion(done.id)
        XCTAssertEqual(c.ui.selectedGoalID, done.id); XCTAssertEqual(c.ui.selectedProjectPath, "/alpha")
        c.ui.openGoalDiscussion(child.id); XCTAssertEqual(c.ui.selectedGoalID, child.id)
        XCTAssertTrue(c.state.receipts.isEmpty)
    }
    @MainActor func testProjectNavigationWithNoSessionsAndArchivedSessionsDoesNotDispatch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        c.projects = [Project(name: "Empty", path: "/empty", workspaces: []), Project(name: "Work", path: "/work", workspaces: [])]
        var archived = Session(projectID: "/work", title: "Archived", workspace: dir.path); archived.archived = true
        let live = Session(projectID: "/work", title: "Live", workspace: dir.path)
        c.state.sessions = [archived, live]; c.ui.selectedID = archived.id
        XCTAssertTrue(c.ui.selectProject("/work")); XCTAssertEqual(c.ui.selectedID, live.id)
        c.ui.selectedID = archived.id; XCTAssertTrue(c.ui.selectProject("/work", includeArchived: true)); XCTAssertEqual(c.ui.selectedID, archived.id)
        XCTAssertTrue(c.ui.selectProject("/empty")); XCTAssertNil(c.ui.selectedID); XCTAssertNil(c.ui.selectedGoalID); XCTAssertEqual(c.ui.selectedProjectPath, "/empty")
        XCTAssertFalse(c.ui.selectProject("/missing")); XCTAssertEqual(c.ui.selectedProjectPath, "/empty")
        XCTAssertTrue(c.state.receipts.isEmpty); XCTAssertFalse(c.client.connected)
    }
    @MainActor func testHistoricalGoalWithoutManagerStillOpensItsDiscussion() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var goal = Goal(managerID: "missing", title: "Historical goal"); goal.status = "done"; goal.projectIDs = ["/missing-project"]
        c.state.goals = [goal]
        c.ui.openGoalDiscussion(goal.id)
        XCTAssertEqual(c.ui.selectedGoalID, goal.id); XCTAssertEqual(c.ui.selectedProjectPath, "/missing-project")
        XCTAssertEqual(c.ui.goalDiscussionRequest, 1); XCTAssertTrue(c.state.receipts.isEmpty)
    }
    @MainActor func testGoalRevealPreservesMatchingFiltersAndTreeAncestors() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        let owner = Session(projectID: "/p", title: "Owner", workspace: "/p", manager: true)
        let root = Goal(managerID: owner.id, title: "Current project")
        var child = Goal(managerID: "other", title: "Nested task"); child.parentGoalID = root.id
        var done = Goal(managerID: owner.id, title: "Finished project"); done.status = "done"
        var later = Goal(managerID: owner.id, title: "Later project"); later.status = "snoozed"
        c.state.sessions = [owner]; c.state.goals = [root, child, done, later]
        XCTAssertTrue(c.sidebarCanRevealGoal(root.id, status: "active", owner: owner.id, query: "project", hierarchy: "top"))
        XCTAssertTrue(c.sidebarCanRevealGoal(child.id, status: "active", owner: owner.id, query: "", hierarchy: "top"))
        XCTAssertTrue(c.sidebarCanRevealGoal(child.id, status: "active", owner: "", query: "nested", hierarchy: "top"))
        XCTAssertTrue(c.sidebarCanRevealGoal(done.id, status: "done", owner: owner.id, query: "", hierarchy: "top"))
        XCTAssertTrue(c.sidebarCanRevealGoal(later.id, status: "snoozed", owner: "", query: "", hierarchy: "all"))
        XCTAssertFalse(c.sidebarCanRevealGoal(done.id, status: "active", owner: "", query: "", hierarchy: "top"))
        XCTAssertFalse(c.sidebarCanRevealGoal(root.id, status: "active", owner: "unrelated", query: "", hierarchy: "all"))
        XCTAssertFalse(c.sidebarCanRevealGoal(child.id, status: "active", owner: "", query: "project", hierarchy: "all"))
        XCTAssertFalse(c.sidebarCanRevealGoal("missing", status: "all", owner: "", query: "", hierarchy: "all"))
        XCTAssertEqual(c.sidebarGoals(status: "active", owner: "", query: "", hierarchy: "top").map(\.id), [root.id])
    }
    func testLargeLocalIndexTypingPerformance() {
        let index = NavigationSearchIndex((0..<10_000).map { target("Project \($0) launch planning", "Active · Workspace \($0)") })
        let start = Date()
        for query in ["p", "pr", "pro", "proj", "project", "project 9999", "w9999", "nonexistent"] { _ = index.search(query) }
        let elapsed = Date().timeIntervalSince(start)
        print("Navigation search: 8 queries over 10,000 entries in \(elapsed)s")
        XCTAssertEqual(index.search("project 9999").targets.first?.targetID, "Project 9999 launch planning")
        XCTAssertLessThan(elapsed, 5, "Cached search must not perform expensive work per keystroke")
    }
}
