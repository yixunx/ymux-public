import XCTest
@testable import YmuxCore

/// Remote hosts' goals in the same sidebar sections as this Mac's (#274), in an order this
/// Mac keeps for every host's goals (#278).
final class MergedSidebarTests: XCTestCase {
    @MainActor private func coordinator(_ dir: URL? = nil) throws -> Coordinator {
        let dir = dir ?? FileManager.default.temporaryDirectory.appendingPathComponent("ymux-merged-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return try Coordinator(directory: dir)
    }
    private func goal(_ id: String, needsYou: Bool = false, workState: String = "agent", status: String = "active", starred: Bool = false,
                      parent: String? = nil, project: String? = nil, finished: TimeInterval? = nil) -> Goal {
        var g = Goal(managerID: "m", title: id); g.id = id
        g.workState = needsYou ? "human" : workState
        if needsYou { g.humanActions = ["Answer " + id] }
        g.status = status; g.parentGoalID = parent
        if starred { g.starred = true }
        if let project { g.projectIDs = [project] }
        if let finished { g.completedAt = Date(timeIntervalSince1970: finished); g.updatedAt = g.completedAt! }
        if status == "snoozed" { g.snoozedUntil = Date().addingTimeInterval(86400) }
        return g
    }
    private func flat(_ nodes: [MergedSidebar.Node]) -> [String] { nodes.flatMap { [$0.id] + flat($0.children ?? []) } }
    /// The merged sidebar's hosts, as the app passes them: this Mac, then each remote host by ID.
    @MainActor private func sidebar(_ local: Coordinator, _ remotes: [(String, Coordinator)]) -> [MergedSidebar.Host] {
        // This Mac's groups hold the remote hosts' goals too (#373), as `RemoteHosts` tells their projections.
        for (id, c) in remotes { c.projection.groupedIDs = { [weak local] in local?.groupedGoalIDs(host: id) ?? [] } }
        for c in [local] + remotes.map(\.1) { c.projection.applyIfStale() }
        return [MergedSidebar.Host(local.projection, id: nil)] + remotes.map { MergedSidebar.Host($0.1.projection, id: $0.0) }
    }
    /// What a status section shows, as goal IDs.
    @MainActor private func section(_ hosts: [MergedSidebar.Host], _ phase: GoalPhase?) -> [String] {
        MergedSidebar.statusSections(hosts).first { $0.phase == phase }.map { $0.nodes.map(\.id) } ?? []
    }
    /// Makes `local` see the other coordinators as its remote hosts, as the app's `RemoteHosts` does.
    @MainActor private func connect(_ local: Coordinator, _ remotes: [(String, Coordinator)]) {
        local.state.settings.remoteHosts = remotes.map { RemoteHostConfig(id: $0.0, name: "Server " + $0.0, command: "true") }
        local.remoteSidebarGoals = { remotes.map { SidebarOrder.Remote(hostID: $0.0, goalIDs: $0.1.orderedGoals.map(\.id)) } }
    }

    @MainActor private func hosts() throws -> (Coordinator, Coordinator, Coordinator) {
        let local = try coordinator(), a = try coordinator(), b = try coordinator()
        local.state.goals = [
            goal("L1", needsYou: true, project: "/alpha"), goal("L1c", needsYou: true, parent: "L1"), goal("L2", project: "/alpha"),
            goal("L3", starred: true), goal("L4", status: "done", finished: 2000), goal("L5", status: "snoozed"),
        ]
        local.projects = [Project(name: "Alpha", path: "/alpha", workspaces: [])]
        a.state.goals = [
            goal("A1", needsYou: true, project: "/srv"), goal("A1c", needsYou: true, parent: "A1"), goal("A2", needsYou: true, starred: true),
            goal("A3", status: "done", finished: 3000), goal("A4", workState: "external"),
            // A copy of this Mac's goal is this Mac's.
            goal("L1", needsYou: true),
        ]
        a.projects = [Project(name: "Server", path: "/srv", workspaces: [])]
        b.state.goals = [goal("B1", needsYou: true)]
        // The stars as an upgrade made them into the Starred group (#373).
        local.state.goalGroups = [GoalGroup(id: GoalGroups.starredID, name: "Starred", goals: ["L3", "remote/A/A2"])]
        return (local, a, b)
    }

    /// With no place saved for them, each section lists this Mac's goals, then each remote
    /// host's, with subgoals under their parent on the same host; Done is newest first
    /// across hosts.
    @MainActor func testSectionsMergeHostsInOrder() throws {
        let (local, a, b) = try hosts()
        let projections = sidebar(local, [("A", a), ("B", b)])
        XCTAssertEqual(MergedSidebar.owned(projections), [["L1", "L1c", "L2", "L3", "L4", "L5"], ["A1", "A1c", "A2", "A3", "A4"], ["B1"]])
        let sections = MergedSidebar.statusSections(projections)
        XCTAssertEqual(sections.map(\.phase), [nil, .needsYou, .waiting, .idle])
        XCTAssertEqual(sections[0].nodes.map(\.id), ["L3", "A2"], "Starred: this Mac's, then the remote host's")
        XCTAssertEqual(sections[0].nodes.map(\.host), [0, 1])
        XCTAssertEqual(sections[1].nodes.map(\.id), ["L1", "A1", "B1"])
        XCTAssertEqual(sections[1].nodes.map(\.key), ["L1", "remote/A/A1", "remote/B/B1"], "a remote goal's key names its host")
        XCTAssertEqual(sections[1].nodes.map(\.host), [0, 1, 2])
        XCTAssertEqual(sections[1].nodes.map { $0.children?.map(\.id) }, [["L1c"], ["A1c"], nil], "a subgoal stays under its parent on its own host")
        XCTAssertEqual(sections[1].nodes[1].children?.first?.host, 1)
        XCTAssertEqual(sections[2].nodes.map(\.id), ["A4"])
        XCTAssertEqual(sections[3].nodes.map(\.id), ["L2"])
        XCTAssertEqual(MergedSidebar.snoozed(projections).map(\.id), ["L5"])
        XCTAssertEqual(MergedSidebar.done(projections).map(\.id), ["A3", "L4"], "most recently finished first, whichever host")
        XCTAssertEqual(MergedSidebar.search(projections, query: "1").map(\.id), ["L1", "L1c", "A1", "A1c", "B1"])

        let byProject = MergedSidebar.projectSections(projections)
        XCTAssertEqual(byProject.map(\.projectID), ["/alpha", "/srv", nil])
        XCTAssertEqual(byProject.map(\.host), [0, 1, 0])
        XCTAssertEqual(byProject.map { flat($0.nodes) }, [["L1", "L2"], ["A1"], ["L1c", "L3", "L5", "A1c", "A2", "A4", "B1"]])
        XCTAssertEqual(Set(byProject.map(\.id)).count, byProject.count)
    }

    @MainActor func testInboxScopesUseBothSidebarGroupingsAndStableHostKeys() throws {
        let (local, a, b) = try hosts()
        let scopes = MergedSidebar.inboxScopes(sidebar(local, [("A", a), ("B", b)]), remoteNames: ["A": "Remote Mac"])
        let byID = Dictionary(uniqueKeysWithValues: scopes.map { ($0.id, $0) })
        XCTAssertEqual(byID["group:starred"]?.goalKeys, ["L3", "remote/A/A2"])
        XCTAssertEqual(byID["status:needsYou"]?.goalKeys, ["L1", "L1c", "remote/A/A1", "remote/A/A1c", "remote/B/B1"])
        XCTAssertEqual(byID["status:waiting"]?.goalKeys, ["remote/A/A4"])
        XCTAssertEqual(byID["project:/alpha"]?.goalKeys, ["L1", "L2"])
        XCTAssertEqual(byID["project:remote/A//srv"]?.goalKeys, ["remote/A/A1"])
        XCTAssertEqual(byID["project:remote/A//srv"]?.title, "Server (Remote Mac)")
        XCTAssertEqual(byID["project:none"]?.kind, .project)

        local.state.goalGroups = []
        let updated = MergedSidebar.inboxScopes(sidebar(local, [("B", b), ("A", a)]))
        XCTAssertFalse(updated.contains { $0.id == "group:starred" })
        XCTAssertEqual(updated.first { $0.id == "project:remote/A//srv" }?.goalKeys, ["remote/A/A1"])
    }

    /// ⌘J goes down Starred on every host, then Needs you on every host, as the
    /// sidebar shows them, and opens each goal on its own host.
    @MainActor func testNeedsYouRowsAndStopsFollowTheMergedSidebar() throws {
        let (local, a, b) = try hosts()
        let projections = sidebar(local, [("A", a), ("B", b)])
        let rows = MergedSidebar.needsYouRows(projections)
        XCTAssertEqual(rows, ["A2", "L1", "L1c", "A1", "A1c", "B1"])

        let stops = HostNavigation.needsYouStops(local: local.view, remotes: [
            .init(hostID: "A", name: "Server A", view: a.view), .init(hostID: "B", name: "Server B", view: b.view),
        ], rows: rows)
        XCTAssertEqual(stops.map(\.key), rows)
        XCTAssertEqual(stops.map(\.item.hostID), ["A", nil, nil, "A", "A", "B"])

        // With this Mac alone, it's the projection's own list.
        for c in [local, a, b] { XCTAssertEqual(MergedSidebar.needsYouRows([MergedSidebar.Host(c.projection, id: nil)]), c.projection.needsYouRows) }
    }

    /// #278: this Mac's saved order places remote goals among local ones in every section,
    /// orders a remote parent's subgoals, and ⌘J and Move Up/Down follow it. The remote
    /// host's own order doesn't matter.
    @MainActor func testThisMacsOrderInterleavesRemoteGoals() throws {
        let (local, a, b) = try hosts()
        a.state.goals!.append(goal("A1d", needsYou: true, parent: "A1"))
        local.state.goalOrder = ["remote/B/B1", "L1", "remote/A/A2", "remote/A/A1d", "L3", "remote/A/A1", "remote/A/A1c", "L2", "remote/A/A4"]
        let projections = sidebar(local, [("A", a), ("B", b)])
        XCTAssertEqual(section(projections, nil), ["A2", "L3"], "Starred mixes hosts too")
        XCTAssertEqual(section(projections, .needsYou), ["B1", "L1", "A1"])
        let a1 = MergedSidebar.statusSections(projections)[1].nodes[2]
        XCTAssertEqual(a1.children?.map(\.id), ["A1d", "A1c"], "a remote parent's subgoals in this Mac's order")
        XCTAssertEqual(MergedSidebar.needsYouRows(projections), ["A2", "B1", "L1", "L1c", "A1", "A1d", "A1c"])
        XCTAssertEqual(MergedSidebar.search(projections, query: "1").map(\.id), ["B1", "L1", "A1d", "A1", "A1c", "L1c"],
                       "search too; a goal with no saved place (L1c) is at the bottom")
        XCTAssertEqual(flat(MergedSidebar.projectSections(projections).last!.nodes), ["B1", "A2", "A1d", "L3", "A1c", "A4", "L1c", "L5"])

        // Move Up/Down: the top-level goals of the status on any host; a subgoal's on its host.
        XCTAssertEqual(MergedSidebar.peers(projections, host: 1, goal: "A1"), ["remote/B/B1", "L1", "remote/A/A1"])
        XCTAssertEqual(MergedSidebar.peers(projections, host: 0, goal: "L1"), ["remote/B/B1", "L1", "remote/A/A1"])
        XCTAssertEqual(MergedSidebar.peers(projections, host: 1, goal: "A1c"), ["remote/A/A1d", "remote/A/A1c"])
        XCTAssertEqual(MergedSidebar.peers(projections, host: 0, goal: "L3"), ["remote/A/A2", "L3"], "a starred goal moves in Starred")
        XCTAssertEqual(MergedSidebar.peers(projections, host: 1, goal: "A3"), [], "a done goal doesn't move")

        // The remote host reordering its own goals changes nothing here.
        a.state.goalOrder = ["A4", "A1c", "A1d", "A1", "A2"]
        let after = sidebar(local, [("A", a), ("B", b)])
        XCTAssertEqual(section(after, .needsYou), ["B1", "L1", "A1"])
        XCTAssertEqual(MergedSidebar.needsYouRows(after), ["A2", "B1", "L1", "L1c", "A1", "A1d", "A1c"])
    }

    /// #278: dragging and Move Up/Down place a remote goal among local ones; this Mac saves
    /// it with its own goal order, keeps it across a relaunch, and the host API (the phone)
    /// still gets only this Mac's goal IDs.
    @MainActor func testMovingARemoteGoalIsSavedOnThisMac() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-merged-" + UUID().uuidString)
        var local: Coordinator! = try coordinator(dir)
        let a = try coordinator()
        local.state.goals = [goal("L1", needsYou: true), goal("L2", needsYou: true)]
        for i in local.state.goals!.indices { local.initializeLedger(&local.state.goals![i]) }
        a.state.goals = [goal("A1", needsYou: true), goal("A2", needsYou: true)]
        connect(local, [("A", a)])
        try local.persist("fixture")
        XCTAssertEqual(section(sidebar(local, [("A", a)]), .needsYou), ["L1", "L2", "A1", "A2"])

        // Seeing the host's goals saves their place at the bottom.
        local.recordSidebarOrder()
        XCTAssertEqual(local.state.goalOrder, ["L1", "L2", "remote/A/A1", "remote/A/A2"])

        // Drag A2 above L1.
        let peers = MergedSidebar.peers(sidebar(local, [("A", a)]), host: 1, goal: "A2")
        XCTAssertEqual(peers, ["L1", "L2", "remote/A/A1", "remote/A/A2"])
        XCTAssertTrue(local.canPlaceGoal("remote/A/A2", relativeTo: "L1", after: false, among: peers))
        XCTAssertFalse(local.canPlaceGoal("remote/A/A2", relativeTo: "remote/A/A1", after: true, among: peers), "where it already is")
        XCTAssertTrue(try local.placeGoal("remote/A/A2", relativeTo: "L1", after: false, among: peers))
        XCTAssertEqual(section(sidebar(local, [("A", a)]), .needsYou), ["A2", "L1", "L2", "A1"])
        // Move Up A1 twice: past L2, then L1.
        for _ in 0..<2 { try local.moveGoal("remote/A/A1", direction: -1, among: MergedSidebar.peers(sidebar(local, [("A", a)]), host: 1, goal: "A1")) }
        XCTAssertEqual(section(sidebar(local, [("A", a)]), .needsYou), ["A2", "A1", "L1", "L2"])
        // A local move keeps the remote goals' places.
        try local.moveGoal("L2", direction: -1, among: MergedSidebar.peers(sidebar(local, [("A", a)]), host: 0, goal: "L2"))
        XCTAssertEqual(section(sidebar(local, [("A", a)]), .needsYou), ["A2", "A1", "L2", "L1"])
        XCTAssertEqual(local.orderedGoals.map(\.id), ["L2", "L1"], "this Mac's own goals keep their order")
        XCTAssertEqual(HostWorkspaceFeed(model: local).workspace().goalOrder, ["L2", "L1"], "the host API gets this Mac's goal IDs only")

        local = nil
        let restored = try Coordinator(directory: dir)
        connect(restored, [("A", a)])
        XCTAssertEqual(section(sidebar(restored, [("A", a)]), .needsYou), ["A2", "A1", "L2", "L1"], "the order survives a relaunch")
    }

    /// #278: goals with no saved place go to the bottom in the order this Mac first saw
    /// them, and a remote goal that starts needing you goes to the bottom, as a local one does.
    @MainActor func testNewAndNeedsYouRemoteGoalsGoToTheBottom() throws {
        let local = try coordinator(), a = try coordinator()
        local.state.goals = [goal("L1", needsYou: true)]
        a.state.goals = [goal("A1", needsYou: true), goal("A2")]
        connect(local, [("A", a)])
        local.recordSidebarOrder()
        local.state.goals!.append(goal("L2", needsYou: true))
        XCTAssertEqual(section(sidebar(local, [("A", a)]), .needsYou), ["L1", "A1", "L2"], "a new local goal is below the remote goals already seen")
        a.state.goals!.append(goal("A3", needsYou: true))
        local.recordSidebarOrder()
        XCTAssertEqual(section(sidebar(local, [("A", a)]), .needsYou), ["L1", "A1", "L2", "A3"], "a new remote goal is below that")

        // A2 starts needing you; the app sends its key to the bottom (`RemoteHost.onEnteredNeedsYou`).
        a.state.goals![1].workState = "human"; a.state.goals![1].humanActions = ["Check"]
        XCTAssertTrue(local.sendToBottom(["remote/A/A2"]))
        XCTAssertEqual(section(sidebar(local, [("A", a)]), .needsYou), ["L1", "A1", "L2", "A3", "A2"])
        XCTAssertTrue(local.sendToBottom(["remote/A/A1"]))
        XCTAssertEqual(section(sidebar(local, [("A", a)]), .needsYou), ["L1", "L2", "A3", "A2", "A1"])
        XCTAssertFalse(local.sendToBottom(["remote/A/A1"]), "already last")
    }

    /// #278: a remote goal no host shows right now (the host's copy hasn't loaded, or it's
    /// offline without it) keeps its saved place while the host is in Settings, and isn't
    /// shown or placed; removing the host drops its goals' places.
    @MainActor func testStaleRemoteEntriesKeepTheirPlaceUntilTheHostIsRemoved() throws {
        let local = try coordinator(), a = try coordinator()
        local.state.goals = [goal("L1", needsYou: true), goal("L2", needsYou: true)]
        a.state.goals = [goal("A1", needsYou: true)]
        connect(local, [("A", a)])
        local.state.goalOrder = ["remote/A/A1", "L1", "remote/A/gone", "L2"]

        // The host's goals aren't there yet (the app hasn't added it): a local move keeps their places.
        local.remoteSidebarGoals = { [] }
        try local.moveGoal("L2", direction: -1, among: ["L1", "L2"])
        XCTAssertEqual(local.state.goalOrder, ["remote/A/A1", "L2", "L1", "remote/A/gone"])
        XCTAssertEqual(MergedSidebar.order(sidebar(local, [])), ["L2", "L1"], "nothing shows for them")

        // Back: A1 shows where it was; the goal the host no longer has doesn't show or move.
        connect(local, [("A", a)])
        XCTAssertEqual(section(sidebar(local, [("A", a)]), .needsYou), ["A1", "L2", "L1"])
        XCTAssertFalse(local.canPlaceGoal("remote/A/gone", relativeTo: "L1", after: false, among: ["L1", "remote/A/gone"]))

        // Removing the host from Settings drops its places at the next change.
        local.state.settings.remoteHosts = nil; local.remoteSidebarGoals = { [] }
        try local.moveGoal("L1", direction: -1, among: ["L2", "L1"])
        XCTAssertEqual(local.state.goalOrder, ["L1", "L2"])
    }

    /// #278: the goal manager's `ymux_reorder_goals` reorders this Mac's goals in the
    /// places they had, leaving remote goals where they are.
    @MainActor func testManagerReorderKeepsRemoteGoalsInPlace() throws {
        let local = try coordinator(), a = try coordinator()
        let manager = Session(projectID: "/m", title: "Goal manager", workspace: "/m", manager: true)
        local.state.sessions = [manager]
        local.state.goals = ["L1", "L2", "L3"].map { var g = goal($0, needsYou: true); g.managerID = "owner"; return g }
        for i in local.state.goals!.indices { local.initializeLedger(&local.state.goals![i]) }
        a.state.goals = [goal("A1", needsYou: true)]
        connect(local, [("A", a)])
        local.state.goalOrder = ["L1", "remote/A/A1", "L2", "L3"]
        _ = try local.goalTool("ymux_reorder_goals", managerID: manager.id, args: ["goal_ids": ["L3", "L2", "L1"], "expected_order": ["L1", "L2", "L3"]])
        XCTAssertEqual(local.state.goalOrder, ["L3", "remote/A/A1", "L2", "L1"])
    }
}
