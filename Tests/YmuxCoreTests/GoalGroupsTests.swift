import XCTest
@testable import YmuxCore
import YmuxProtocol

/// The user's sidebar groups (#373), which replaced Starred: making and arranging them,
/// putting every host's goals in them, the move from stars, what happens to done and
/// deleted goals, saving, and the phone's view of them.
@MainActor final class GoalGroupsTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    private func directory() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-groups-" + UUID().uuidString)
        roots.append(root)
        return root
    }
    private func coordinator(_ dir: URL? = nil) throws -> Coordinator { try Coordinator(directory: dir ?? directory()) }
    private func goal(_ id: String, needsYou: Bool = false, status: String = "active", starred: Bool = false, parent: String? = nil) -> Goal {
        var g = Goal(managerID: "m", title: id); g.id = id
        g.workState = needsYou ? "human" : "agent"
        if needsYou { g.humanActions = ["Answer " + id] }
        g.status = status; g.parentGoalID = parent
        if starred { g.starred = true }
        if status == "snoozed" { g.snoozedUntil = Date().addingTimeInterval(86400) }
        return g
    }
    /// The merged sidebar's hosts, wired as the app's `RemoteHosts` does: this Mac's groups
    /// tell each remote host's projection which of its goals are in a group.
    private func sidebar(_ local: Coordinator, _ remotes: [(String, Coordinator)] = []) -> [MergedSidebar.Host] {
        for (id, c) in remotes { c.projection.groupedIDs = { [weak local] in local?.groupedGoalIDs(host: id) ?? [] } }
        for c in [local] + remotes.map(\.1) { c.projection.setNeedsRebuild(); c.projection.applyIfStale() }
        return [MergedSidebar.Host(local.projection, id: nil)] + remotes.map { MergedSidebar.Host($0.1.projection, id: $0.0) }
    }
    private func connect(_ local: Coordinator, _ remotes: [(String, Coordinator)], loaded: Set<String>? = nil) {
        local.state.settings.remoteHosts = remotes.map { RemoteHostConfig(id: $0.0, name: "Server " + $0.0, command: "true") }
        local.remoteSidebarGoals = {
            remotes.map { id, c in
                SidebarOrder.Remote(hostID: id, goalIDs: c.orderedGoals.map(\.id),
                                    starredIDs: loaded.map { $0.contains(id) } ?? true ? (c.state.goals ?? []).filter { $0.starred == true }.map(\.id) : nil,
                                    sideGoals: Dictionary((c.state.goals ?? []).compactMap { g in g.spunOffFrom.map { (g.id, $0) } }, uniquingKeysWith: { a, _ in a }))
            }
        }
    }
    /// Each section's name (a group's, or the status) and its goals, as IDs with subgoals indented.
    private func sections(_ hosts: [MergedSidebar.Host]) -> [String] {
        func flat(_ nodes: [MergedSidebar.Node], _ depth: Int) -> [String] { nodes.flatMap { [String(repeating: ">", count: depth) + $0.id] + flat($0.children ?? [], depth + 1) } }
        return MergedSidebar.statusSections(hosts).map { ($0.group?.name ?? $0.phase.map { "\($0)" } ?? "?") + ": " + flat($0.nodes, 0).joined(separator: " ") }
    }

    // MARK: Groups

    func testGroupsAreMadeRenamedMovedAndDeleted() throws {
        let c = try coordinator()
        c.state.goals = [goal("A"), goal("B", needsYou: true)]
        let work = try c.createGoalGroup(named: "  Work  ")
        XCTAssertEqual(work.name, "Work", "the name is trimmed")
        let home = try c.createGoalGroup(named: "Home")
        XCTAssertThrowsError(try c.createGoalGroup(named: "home"), "a name another group has")
        XCTAssertThrowsError(try c.createGoalGroup(named: "   "), "an empty name")
        XCTAssertThrowsError(try c.createGoalGroup(named: String(repeating: "x", count: GoalGroups.maximumNameLength + 1)))
        let first = try c.createGoalGroup(named: "First", at: 0)
        XCTAssertEqual(c.goalGroups.map(\.name), ["First", "Work", "Home"])

        try c.renameGoalGroup(work.id, to: "Job")
        XCTAssertThrowsError(try c.renameGoalGroup(work.id, to: "HOME"))
        XCTAssertNoThrow(try c.renameGoalGroup(work.id, to: "job"), "its own name in other letters")
        XCTAssertThrowsError(try c.renameGoalGroup("gone", to: "X"))

        // Dragging a header onto another's top or bottom half, and Move Group Up/Down.
        XCTAssertTrue(c.canMoveGoalGroup(home.id, relativeTo: first.id, after: false))
        XCTAssertFalse(c.canMoveGoalGroup(home.id, relativeTo: work.id, after: true), "already there")
        c.moveGoalGroup(home.id, relativeTo: first.id, after: false)
        XCTAssertEqual(c.goalGroups.map(\.id), [home.id, first.id, work.id])
        XCTAssertFalse(c.canMoveGoalGroup(home.id, by: -1)); XCTAssertTrue(c.canMoveGoalGroup(home.id, by: 1))
        c.moveGoalGroup(work.id, by: -1)
        XCTAssertEqual(c.goalGroups.map(\.id), [home.id, work.id, first.id])

        // Groups come first, in their order, even when empty; a deleted group's goals go back to their status.
        try c.setGoalGroup("B", to: work.id)
        XCTAssertEqual(sections(sidebar(c)), ["Home: ", "job: B", "First: ", "idle: A"])
        c.deleteGoalGroup(work.id)
        XCTAssertEqual(sections(sidebar(c)), ["Home: ", "First: ", "needsYou: B", "idle: A"])
        c.deleteGoalGroup(home.id); c.deleteGoalGroup(first.id)
        XCTAssertNil(c.state.goalGroups)
        XCTAssertEqual(sections(sidebar(c)), ["needsYou: B", "idle: A"])
    }

    /// A goal is in at most one group; a group lists its goals in the sidebar's order, they
    /// move among each other there, and they keep showing their own status.
    func testAGoalIsInOneGroupAndGroupsFollowTheSidebarOrder() throws {
        let c = try coordinator()
        c.state.goals = [goal("A"), goal("B", needsYou: true), goal("C"), goal("Ac", needsYou: true, parent: "A"), goal("D")]
        let g1 = try c.createGoalGroup(named: "One"), g2 = try c.createGoalGroup(named: "Two")
        for id in ["C", "A"] { try c.setGoalGroup(id, to: g1.id) }
        try c.setGoalGroup("B", to: g2.id)
        try c.setGoalGroup("B", to: g1.id)
        XCTAssertEqual(c.goalGroups.map(\.goals), [["C", "A", "B"], []], "moving takes it out of the other group")
        XCTAssertEqual(sections(sidebar(c)), ["One: A >Ac B C", "Two: ", "idle: D"], "sidebar order, a subgoal under its parent")
        XCTAssertEqual(c.projection.goals["B"]?.phase, .needsYou, "its own status still shows")
        XCTAssertEqual(MergedSidebar.needsYouRows(sidebar(c)), ["A", "Ac", "B"], "⇧⌘J goes down the groups first (A needs you for its subgoal)")
        XCTAssertEqual(MergedSidebar.peers(sidebar(c), host: 0, goal: "C"), ["A", "B", "C"], "Move Up/Down within the group")
        XCTAssertTrue(try c.placeGoal("C", relativeTo: "A", after: false, among: ["A", "B", "C"]))
        XCTAssertEqual(sections(sidebar(c)).first, "One: C A >Ac B")

        // Dropping: on a header it joins after the group's goals; on a row, before or after it.
        XCTAssertTrue(c.canDropGoal("D", intoGroup: g2.id, relativeTo: nil, after: true, among: []))
        XCTAssertTrue(try c.dropGoal("D", intoGroup: g1.id, relativeTo: "C", after: false, among: ["C", "A", "B"]))
        XCTAssertEqual(sections(sidebar(c)).first, "One: D C A >Ac B")
        XCTAssertTrue(try c.dropGoal("D", intoGroup: g2.id, relativeTo: nil, after: true, among: []))
        XCTAssertEqual(sections(sidebar(c)), ["One: C A >Ac B", "Two: D"])
        XCTAssertFalse(c.canDropGoal("D", intoGroup: g2.id, relativeTo: nil, after: true, among: ["D"]), "already in it")
        XCTAssertTrue(c.canDropGoal("D", intoGroup: g1.id, relativeTo: "B", after: true, among: ["C", "A", "B"]))
        try c.setGoalGroup("D", to: nil); try c.setGoalGroup("D", to: nil)
        XCTAssertEqual(c.goalGroups.map(\.goals), [["C", "A", "B"], []])
        XCTAssertThrowsError(try c.setGoalGroup("D", to: "gone"))
    }

    func testDraggingWithinGroupReordersOnlyVisiblePeers() throws {
        let c = try coordinator()
        c.state.goals = [goal("A"), goal("Loose"), goal("B", needsYou: true), goal("C", parent: "A")]
        let group = try c.createGoalGroup(named: "Group")
        for id in ["A", "B"] { try c.setGoalGroup(id, to: group.id) }
        let peers = ["A", "B"]
        XCTAssertFalse(c.canDropGoal("B", intoGroup: group.id, relativeTo: "A", after: true, among: peers))
        XCTAssertTrue(try c.dropGoal("B", intoGroup: group.id, relativeTo: "A", after: false, among: peers))
        XCTAssertEqual(sections(sidebar(c)), ["Group: B A >C", "idle: Loose"])
        XCTAssertEqual(c.goalGroups.first?.goals, ["A", "B"])
    }

    func testDraggingAcrossGroupsInsertsAtTargetEdge() throws {
        let c = try coordinator()
        c.state.goals = [goal("A"), goal("B"), goal("C"), goal("D")]
        let first = try c.createGoalGroup(named: "First"), second = try c.createGoalGroup(named: "Second")
        for id in ["A", "D"] { try c.setGoalGroup(id, to: first.id) }
        for id in ["B", "C"] { try c.setGoalGroup(id, to: second.id) }
        XCTAssertFalse(c.canDropGoal("A", intoGroup: second.id, relativeTo: "D", after: true, among: ["B", "C"]))
        XCTAssertTrue(try c.dropGoal("A", intoGroup: second.id, relativeTo: "B", after: true, among: ["B", "C"]))
        XCTAssertEqual(sections(sidebar(c)), ["First: D", "Second: B A C"])
    }

    func testDraggingOutOfGroupReturnsToStatusAndUsesItsSiblingOrder() throws {
        let c = try coordinator()
        c.state.goals = [goal("A"), goal("B", needsYou: true), goal("C"), goal("D"), goal("E", parent: "C")]
        let group = try c.createGoalGroup(named: "Group")
        for id in ["A", "B", "E"] { try c.setGoalGroup(id, to: group.id) }
        var hosts = sidebar(c)
        XCTAssertTrue(MergedSidebar.areStatusPeersAfterUngrouping("A", "C", in: hosts))
        XCTAssertFalse(MergedSidebar.areStatusPeersAfterUngrouping("B", "C", in: hosts))
        XCTAssertFalse(MergedSidebar.areStatusPeersAfterUngrouping("E", "D", in: hosts), "E returns under C")

        XCTAssertTrue(try c.dropGoal("A", intoGroup: nil, relativeTo: "C", after: true, among: ["C", "D"]))
        hosts = sidebar(c)
        XCTAssertEqual(sections(hosts), ["Group: B E", "idle: C A D"])
        let before = c.state.goalOrder
        XCTAssertTrue(try c.dropGoal("B", intoGroup: nil, relativeTo: nil, after: false, among: []))
        XCTAssertTrue(try c.dropGoal("E", intoGroup: nil, relativeTo: nil, after: false, among: []))
        XCTAssertFalse(try c.dropGoal("B", intoGroup: nil, relativeTo: nil, after: false, among: []))
        XCTAssertEqual(c.state.goalOrder, before)
        XCTAssertEqual(sections(sidebar(c)), ["Group: ", "needsYou: B", "idle: C >E A D"])
    }

    func testDraggingUngroupedGoalIntoGroupInsertsAtTargetEdge() throws {
        let c = try coordinator()
        c.state.goals = [goal("A"), goal("B"), goal("C")]
        let group = try c.createGoalGroup(named: "Group")
        for id in ["A", "C"] { try c.setGoalGroup(id, to: group.id) }
        XCTAssertTrue(try c.dropGoal("B", intoGroup: group.id, relativeTo: "A", after: false, among: ["A", "C"]))
        XCTAssertEqual(sections(sidebar(c)), ["Group: B A C"])
    }

    func testDraggingRemoteGoalMovesBetweenGroupsAndOutWithoutChangingHostOrder() throws {
        let c = try coordinator(), remote = try coordinator()
        c.state.goals = [goal("A"), goal("B"), goal("C")]
        remote.state.goals = [goal("R"), goal("S")]
        connect(c, [("Host", remote)])
        let first = try c.createGoalGroup(named: "First"), second = try c.createGoalGroup(named: "Second")
        let key = SidebarOrder.key(host: "Host", goal: "R")
        try c.setGoalGroup(key, to: first.id)
        for id in ["A", "B"] { try c.setGoalGroup(id, to: second.id) }
        XCTAssertTrue(try c.dropGoal(key, intoGroup: second.id, relativeTo: "B", after: false, among: ["A", "B"]))
        var hosts = sidebar(c, [("Host", remote)])
        XCTAssertEqual(sections(hosts), ["First: ", "Second: A R B", "idle: C S"])
        XCTAssertTrue(MergedSidebar.areStatusPeersAfterUngrouping(key, "C", in: hosts))

        XCTAssertTrue(try c.dropGoal(key, intoGroup: nil, relativeTo: "C", after: false, among: ["C", "remote/Host/S"]))
        hosts = sidebar(c, [("Host", remote)])
        XCTAssertEqual(sections(hosts), ["First: ", "Second: A B", "idle: R C S"])
        XCTAssertEqual(remote.orderedGoals.map(\.id), ["R", "S"])
        XCTAssertNil(remote.state.goalOrder)
        XCTAssertNil(remote.state.goalGroups)
    }

    func testGroupedDragMembershipAndOrderSurviveReopening() throws {
        let root = directory()
        var c: Coordinator? = try coordinator(root)
        let a = try XCTUnwrap(c).createGoal(title: "A", detail: "", projectIDs: [], workState: .human, humanAction: "Decide A")
        let b = try XCTUnwrap(c).createGoal(title: "B", detail: "", projectIDs: [], workState: .human, humanAction: "Decide B")
        let one = try XCTUnwrap(c).createGoalGroup(named: "One")
        let two = try XCTUnwrap(c).createGoalGroup(named: "Two")
        try c?.setGoalGroup(a.id, to: one.id)
        try c?.setGoalGroup(b.id, to: two.id)
        XCTAssertTrue(try XCTUnwrap(c).dropGoal(a.id, intoGroup: two.id, relativeTo: b.id, after: true, among: [b.id]))

        let disk = try StoreReadback.snapshot(root.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(disk.goalGroups?.map(\.goals), [[], [b.id, a.id]])
        XCTAssertEqual(disk.goalOrder, [b.id, a.id])
        c = nil

        let reopened = try coordinator(root)
        XCTAssertEqual(reopened.goalGroupID(ofKey: a.id), two.id)
        let group = MergedSidebar.statusSections(sidebar(reopened)).first { $0.group?.id == two.id }
        XCTAssertEqual(group?.nodes.map(\.key), [b.id, a.id])
    }

    func testMoveUpAndDownFollowVisibleGroupSiblingsForAnExplicitlyGroupedSubgoal() throws {
        let c = try coordinator()
        c.state.goals = [goal("Parent"), goal("Sibling"), goal("Child", parent: "Parent"), goal("Grandchild", parent: "Child")]
        let group = try c.createGoalGroup(named: "Group")
        for id in ["Sibling", "Child"] { try c.setGoalGroup(id, to: group.id) }

        var peers = MergedSidebar.peers(sidebar(c), host: 0, goal: "Child")
        XCTAssertEqual(peers, ["Sibling", "Child"])
        try c.moveGoal("Child", direction: -1, among: peers)
        XCTAssertEqual(sections(sidebar(c)).first, "Group: Child >Grandchild Sibling")
        peers = MergedSidebar.peers(sidebar(c), host: 0, goal: "Child")
        try c.moveGoal("Child", direction: 1, among: peers)
        XCTAssertEqual(sections(sidebar(c)).first, "Group: Sibling Child >Grandchild")
    }

    /// For a goal started from another one (#373 part 1): the new goal goes in the group the
    /// source shows in, its own or its parent's.
    func testANewGoalJoinsItsSourcesGroup() throws {
        let c = try coordinator()
        c.state.goals = [goal("A"), goal("Ac", parent: "A"), goal("New"), goal("Other"), goal("Loose")]
        let g = try c.createGoalGroup(named: "Project")
        try c.setGoalGroup("A", to: g.id)
        XCTAssertTrue(c.addGoal("New", toGroupOf: "Ac"), "a subgoal shows in its parent's group")
        XCTAssertEqual(c.goalGroupID(ofKey: "New"), g.id)
        XCTAssertFalse(c.addGoal("Other", toGroupOf: "Loose"), "a source in no group")
        XCTAssertNil(c.goalGroupID(ofKey: "Other"))
        let h = try c.createGoalGroup(named: "Else"); try c.setGoalGroup("Other", to: h.id)
        XCTAssertFalse(c.addGoal("Other", toGroupOf: "A"), "a goal already in a group stays there")
        XCTAssertEqual(c.goalGroupID(ofKey: "Other"), h.id)
    }

    /// A side goal (#373 part 1) joins its source's group, right after it: this Mac's when it's
    /// created (by a lead's tool or the composer, which share `createGoal`), a remote host's
    /// when this Mac first sees it, wherever it was opened. Taking it out sticks.
    func testASideGoalJoinsItsSourcesGroupAfterIt() throws {
        let c = try coordinator()
        var lead = Session(projectID: "/p", title: "Lead", workspace: "/p", manager: true); lead.threadID = "lead"
        c.state.sessions = [lead]
        let a = try c.updateGoal(managerID: lead.id, args: ["title": "A"]).id, b = try c.updateGoal(managerID: lead.id, args: ["title": "B"]).id
        let loose = try c.updateGoal(managerID: lead.id, args: ["title": "Loose"]).id
        let g = try c.createGoalGroup(named: "G")
        try c.setGoalGroup(a, to: g.id); try c.setGoalGroup(b, to: g.id)
        let side = try c.createGoal(title: "Side", detail: "", projectIDs: [], background: false, spunOffFrom: a)
        XCTAssertEqual(c.goalGroupID(ofKey: side.id), g.id)
        let names = Dictionary(uniqueKeysWithValues: (c.state.goals ?? []).map { ($0.id, $0.title) })
        func group() -> [String] { MergedSidebar.statusSections(sidebar(c)).first?.nodes.map { names[$0.id] ?? $0.id } ?? [] }
        XCTAssertEqual(group(), ["A", "Side", "B"], "right after its source")
        let other = try c.createGoal(title: "Other", detail: "", projectIDs: [], background: false, spunOffFrom: loose)
        XCTAssertNil(c.goalGroupID(ofKey: other.id), "its source is in no group")
        XCTAssertNil(c.goalGroupID(ofKey: (try c.createGoal(title: "Plain", detail: "", projectIDs: [], background: false)).id))

        // A remote host's side goal, opened there by its lead, when this Mac first sees it.
        let r = try coordinator()
        r.state.goals = [goal("R1"), goal("R2")]
        connect(c, [("R", r)])
        c.recordSidebarOrder()
        try c.setGoalGroup("remote/R/R1", to: g.id)
        var spun = goal("RS"); spun.spunOffFrom = "R1"
        r.state.goals!.append(spun)
        c.recordSidebarOrder()
        XCTAssertEqual(c.goalGroupID(ofKey: "remote/R/RS"), g.id)
        let order = c.sidebarOrder
        XCTAssertEqual(order.firstIndex(of: "remote/R/RS"), order.firstIndex(of: "remote/R/R1")! + 1, "after its source")
        XCTAssertNil(c.goalGroupID(ofKey: "RS"))
        try c.setGoalGroup("remote/R/RS", to: nil)
        c.recordSidebarOrder()
        XCTAssertNil(c.goalGroupID(ofKey: "remote/R/RS"), "taking it out sticks")
    }

    /// Done and snoozed goals leave the group for Done and Snoozed but keep their place in
    /// it for when they're back; a deleted goal's place goes.
    func testDoneSnoozedAndDeletedGoals() throws {
        let c = try coordinator()
        c.state.goals = [goal("A"), goal("B"), goal("C")]
        let g = try c.createGoalGroup(named: "G")
        for id in ["A", "B", "C"] { try c.setGoalGroup(id, to: g.id) }
        try c.setGoalStatus("A", status: "done")
        try c.setGoalStatus("B", status: "snoozed", until: Date().addingTimeInterval(3600))
        XCTAssertEqual(sections(sidebar(c)), ["G: C"])
        XCTAssertEqual(MergedSidebar.done(sidebar(c)).map(\.id), ["A"]); XCTAssertEqual(MergedSidebar.snoozed(sidebar(c)).map(\.id), ["B"])
        XCTAssertFalse(c.canDropGoal("A", intoGroup: try c.createGoalGroup(named: "H").id, relativeTo: nil, after: true, among: []), "a done goal doesn't move")
        try c.setGoalStatus("A", status: "active"); try c.setGoalStatus("B", status: "active")
        XCTAssertEqual(sections(sidebar(c)).first, "G: A B C", "back in the group, in its place")

        c.state.goals!.removeAll { $0.id == "B" }
        XCTAssertEqual(sections(sidebar(c)).first, "G: A C")
        try c.setGoalGroup("A", to: nil)
        XCTAssertEqual(c.goalGroups.first?.goals, ["C"], "the next change drops the deleted goal")
    }

    // MARK: Remote hosts

    /// A remote host's goal is in a group by its host and ID: it leaves its status section on
    /// this Mac, mixes with local goals in the group's order, and stays while its host is
    /// offline, until the host is out of Settings.
    func testRemoteGoalsInGroups() throws {
        let local = try coordinator(), a = try coordinator()
        local.state.goals = [goal("L1"), goal("L2", needsYou: true)]
        a.state.goals = [goal("A1", needsYou: true), goal("A1c", parent: "A1"), goal("A2"), goal("L2", needsYou: true)]
        connect(local, [("A", a)])
        let g = try local.createGoalGroup(named: "Server work")
        XCTAssertTrue(local.canDropGoal("remote/A/A1", intoGroup: g.id, relativeTo: nil, after: true, among: []))
        XCTAssertTrue(try local.dropGoal("remote/A/A1", intoGroup: g.id, relativeTo: nil, after: true, among: []))
        try local.setGoalGroup("L1", to: g.id)
        XCTAssertEqual(local.goalGroupID(ofKey: "remote/A/A1"), g.id)
        XCTAssertEqual(local.groupedGoalIDs(host: "A"), ["A1"])
        XCTAssertNil(local.goalGroupID(ofKey: "A1"), "by host and ID: the same ID on this Mac isn't in it")
        let hosts = sidebar(local, [("A", a)])
        XCTAssertEqual(sections(hosts), ["Server work: L1 A1 >A1c", "needsYou: L2", "idle: A2"], "this Mac's L2 owns that ID")
        XCTAssertEqual(MergedSidebar.statusSections(hosts)[0].nodes.map(\.key), ["L1", "remote/A/A1"])
        XCTAssertEqual(MergedSidebar.needsYouRows(hosts), ["A1", "L2"])
        XCTAssertEqual(MergedSidebar.peers(hosts, host: 1, goal: "A1"), ["L1", "remote/A/A1"])
        XCTAssertEqual(MergedSidebar.shownGroup(hosts, host: 1, goal: "A1c"), g.id, "its subgoal shows under it")
        XCTAssertEqual(local.shownGoalGroupID(ofKey: "remote/A/A1"), g.id)
        // It moves among the group's goals like a local one.
        XCTAssertTrue(try local.placeGoal("remote/A/A1", relativeTo: "L1", after: false, among: ["L1", "remote/A/A1"]))
        XCTAssertEqual(sections(sidebar(local, [("A", a)])).first, "Server work: A1 >A1c L1")

        // Offline: the host shows nothing now, and its goal keeps its group.
        local.remoteSidebarGoals = { [] }
        try local.setGoalGroup("L2", to: g.id)
        XCTAssertEqual(local.goalGroups.first?.goals.contains("remote/A/A1"), true)
        // Out of Settings: the next change drops it.
        local.state.settings.remoteHosts = []
        try local.setGoalGroup("L2", to: nil)
        XCTAssertEqual(local.goalGroups.first?.goals, ["L1"])
        _ = sidebar(local, [("A", a)])
        XCTAssertFalse(a.projection.inGroup("A1"))
    }

    /// A goal that moves between hosts (#307) keeps its group under its new key.
    func testAMovedGoalKeepsItsGroup() throws {
        let c = try coordinator()
        c.state.goals = [goal("A")]
        let g = try c.createGoalGroup(named: "G")
        try c.setGoalGroup("A", to: g.id)
        c.renameGroupedGoalKey(from: "A", to: "remote/H/A")
        XCTAssertEqual(c.goalGroups.first?.goals, ["remote/H/A"])
        c.renameGroupedGoalKey(from: "remote/H/A", to: "A")
        XCTAssertEqual(c.goalGroups.first?.goals, ["A"])
    }

    // MARK: From stars

    /// Starred becomes a group named Starred, in the order the goals had, once: this Mac's
    /// stars at once, each remote host's once its data is here. A goal already in a group
    /// stays there; the stars themselves stay for an older ymux.
    func testStarredBecomesAGroupInItsOrder() throws {
        let local = try coordinator(), a = try coordinator(), b = try coordinator()
        local.state.goals = [goal("L1", starred: true), goal("L2"), goal("L3", starred: true), goal("L4", status: "done", starred: true)]
        a.state.goals = [goal("A1", starred: true), goal("A2", starred: true)]
        b.state.goals = [goal("B1", starred: true)]
        local.state.goalOrder = ["L3", "remote/A/A2", "L2", "L1", "remote/A/A1"]
        connect(local, [("A", a), ("B", b)], loaded: ["A"])
        local.migrateStarredGoalsToGroups()
        XCTAssertEqual(local.goalGroups.map(\.name), ["Starred"])
        XCTAssertEqual(local.goalGroups.first?.id, GoalGroups.starredID)
        XCTAssertEqual(local.goalGroups.first?.goals, ["L3", "remote/A/A2", "L1", "remote/A/A1", "L4"], "the sidebar order; a done goal keeps its star's place too")
        XCTAssertEqual(local.state.starredGroupMigration, [GoalGroups.localMark, "A"], "B's data isn't here yet")
        XCTAssertEqual(local.state.goals?.filter { $0.starred == true }.count, 3, "stars stay for an older ymux")
        XCTAssertEqual(sections(sidebar(local, [("A", a), ("B", b)])), ["Starred: L3 A2 L1 A1", "idle: L2 B1"])

        // Once: taking a goal out isn't undone, and a renamed Starred takes B's stars later.
        try local.setGoalGroup("L1", to: nil)
        try local.renameGoalGroup(GoalGroups.starredID, to: "Following")
        let other = try local.createGoalGroup(named: "Other")
        try local.setGoalGroup("remote/B/B1", to: other.id)
        b.state.goals!.append(goal("B2", starred: true))
        connect(local, [("A", a), ("B", b)])
        local.migrateStarredGoalsToGroups()
        XCTAssertEqual(local.goalGroups.map(\.goals), [["L3", "remote/A/A2", "remote/A/A1", "L4", "remote/B/B2"], ["remote/B/B1"]])
        XCTAssertEqual(local.goalGroups.first?.name, "Following")
        local.migrateStarredGoalsToGroups()
        XCTAssertEqual(local.goalGroups.first?.goals.count, 5)

        // No stars: nothing to make, and it's done.
        let fresh = try coordinator()
        fresh.state.goals = [goal("X")]
        fresh.migrateStarredGoalsToGroups()
        XCTAssertNil(fresh.state.goalGroups)
        XCTAssertEqual(fresh.state.starredGroupMigration, [GoalGroups.localMark])
        // A host's stars after the user deleted Starred make it again, named so it doesn't clash.
        _ = try fresh.createGoalGroup(named: "Starred")
        let c = try coordinator(); c.state.goals = [goal("C1", starred: true)]
        connect(fresh, [("C", c)])
        fresh.migrateStarredGoalsToGroups()
        XCTAssertEqual(fresh.goalGroups.map(\.name), ["Starred 2", "Starred"])
        XCTAssertEqual(fresh.goalGroups.first?.goals, ["remote/C/C1"])
    }

    // MARK: Saving

    /// Groups, their goals and the move from stars are saved and come back after a restart;
    /// data from before groups, and fields this version doesn't know, decode.
    func testGroupsAreSavedAndOldDataDecodes() throws {
        let dir = directory()
        var c: Coordinator! = try coordinator(dir)
        var lead = Session(projectID: "/p", title: "Lead", workspace: "/p", manager: true); lead.threadID = "lead"
        c.state.sessions = [lead]
        let a = try c.updateGoal(managerID: lead.id, args: ["title": "A"]).id, b = try c.updateGoal(managerID: lead.id, args: ["title": "B"]).id
        c.state.goals![0].starred = true
        c.migrateStarredGoalsToGroups()
        let g = try c.createGoalGroup(named: "Later")
        try c.setGoalGroup(b, to: g.id)
        try c.setGoalGroup("remote/H/R", to: g.id)
        c.flushSaves(); c = nil
        c = try coordinator(dir)
        XCTAssertEqual(c.goalGroups.map(\.name), ["Starred", "Later"])
        XCTAssertEqual(c.goalGroups.map(\.goals), [[a], [b]], "a goal of a host that isn't in Settings isn't kept")
        XCTAssertEqual(c.state.starredGroupMigration, [GoalGroups.localMark])
        c.migrateStarredGoalsToGroups()
        XCTAssertEqual(c.goalGroups.first?.goals, [a])
        c.projection.applyIfStale()
        XCTAssertEqual(sections([MergedSidebar.Host(c.projection, id: nil)]).first, "Starred: " + a)

        // Snapshot JSON from before groups, and a group with a field from a later version.
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        var old = try JSONSerialization.jsonObject(with: try encoder.encode(c.state)) as! [String: Any]
        old["goalGroups"] = nil; old["starredGroupMigration"] = nil
        let before = try decoder.decode(Snapshot.self, from: try JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(before.goalGroups); XCTAssertNil(before.starredGroupMigration)
        old["goalGroups"] = [["id": "g", "name": "N", "goals": [a], "color": "blue", "collapsed": true]]
        old["somethingNew"] = 1
        let later = try decoder.decode(Snapshot.self, from: try JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(later.goalGroups, [GoalGroup(id: "g", name: "N", goals: [a])])
    }

    // MARK: The phone

    private func service(_ c: Coordinator) async throws -> (HostService, HostClient) {
        let root = directory()
        let project = root.appendingPathComponent("projects/Alpha")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let service = HostService(model: c, hostName: "test-host", ymuxVersion: "9.9.9")
        let pipe = MemoryPipe(); pipes.append(pipe)
        service.serve(pipe.host, caller: .human(via: "test"))
        let client = HostClient(timeout: 5)
        try await client.connect(pipe.client)
        return (service, client)
    }
    private func eventually(_ what: String, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline { if await condition() { return }; try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("Timed out waiting: " + what)
    }

    /// The phone gets the groups, each goal's group (a subgoal its parent's) and, for an
    /// older phone, `starred` for a goal in any group; Move to Group goes through
    /// `goal.setGroup`; renaming a group reaches it as an event.
    func testThePhoneSeesAndMovesGoalsBetweenGroups() async throws {
        let c = try coordinator()
        var lead = Session(projectID: "/p", title: "Lead", workspace: "/p", manager: true); lead.threadID = "lead"
        c.state.sessions = [lead]
        let a = try c.updateGoal(managerID: lead.id, args: ["title": "A"])
        let sub = try c.updateGoal(managerID: lead.id, args: ["title": "Sub", "parent_goal_id": a.id])
        let b = try c.updateGoal(managerID: lead.id, args: ["title": "B"])
        let g = try c.createGoalGroup(named: "Starred"), h = try c.createGoalGroup(named: "Home")
        try c.setGoalGroup(a.id, to: g.id)
        try c.persist()
        // The service answers only while something holds it.
        let (service, client) = try await service(c)
        defer { withExtendedLifetime(service) {} }
        let hello = await client.hello
        XCTAssertTrue(hello?.supports(.goalGroups) == true)
        let groups = await client.groups
        XCTAssertEqual(groups, [HostAPI.GoalGroupInfo(id: g.id, name: "Starred"), HostAPI.GoalGroupInfo(id: h.id, name: "Home")])
        var goals = await client.goals
        XCTAssertEqual(goals[a.id]?.groupID, g.id); XCTAssertEqual(goals[sub.id]?.groupID, g.id, "a subgoal shows in its parent's group")
        XCTAssertNil(goals[b.id]?.groupID)
        XCTAssertEqual(goals[a.id]?.starred, true, "an older phone shows it in Starred"); XCTAssertEqual(goals[b.id]?.starred, false)

        let move = UUID().uuidString
        await client.send(.setGroup(HostAPI.GoalGroupChange(goalID: b.id, groupID: h.id, requestID: move)))
        guard case .done(let result)? = await client.outcomes[move] else { return XCTFail("no outcome") }
        XCTAssertEqual(result.outcome, "updated"); XCTAssertFalse(result.duplicate)
        XCTAssertEqual(c.goalGroupID(ofKey: b.id), h.id)
        await eventually("the move reaches the phone") { await client.goals[b.id]?.groupID == h.id }
        let again = UUID().uuidString
        await client.send(.setGroup(HostAPI.GoalGroupChange(goalID: b.id, groupID: h.id, requestID: again)))
        guard case .done(let repeated)? = await client.outcomes[again] else { return XCTFail("no outcome") }
        XCTAssertTrue(repeated.duplicate)
        let gone = UUID().uuidString
        await client.send(.setGroup(HostAPI.GoalGroupChange(goalID: b.id, groupID: "no-such-group", requestID: gone)))
        guard case .failed(let failure)? = await client.outcomes[gone] else { return XCTFail("expected a failure") }
        XCTAssertEqual(failure.code, HostAPI.ErrorCode.notFound.rawValue)
        let out = UUID().uuidString
        await client.send(.setGroup(HostAPI.GoalGroupChange(goalID: b.id, groupID: nil, requestID: out)))
        XCTAssertNil(c.goalGroupID(ofKey: b.id))

        // Renaming, adding and deleting groups on the Mac.
        try c.renameGoalGroup(h.id, to: "House")
        await eventually("the rename reaches the phone") { await client.groups?.last?.name == "House" }
        c.deleteGoalGroup(g.id)
        await eventually("the delete reaches the phone") { await client.groups?.map(\.id) == [h.id] }
        await eventually("its goals leave it") { await client.goals[a.id]?.groupID == nil }
        goals = await client.goals
        XCTAssertEqual(goals[sub.id]?.groupID, nil); XCTAssertEqual(goals[a.id]?.starred, false)
    }

    /// Old and new on the wire: a list or event from an older Mac has no groups, a summary no
    /// group, and a new one with them decodes; a phone's cache from before groups restores.
    func testGroupsOnTheWireAreOptional() throws {
        let decoder = HostJSON.decoder(), encoder = HostJSON.encoder()
        let oldList = try decoder.decode(HostAPI.GoalsList.self, from: Data(#"{"revision":3,"goals":[]}"#.utf8))
        XCTAssertNil(oldList.groups)
        let oldChange = try decoder.decode(HostAPI.GoalsChanged.self, from: Data(#"{"revision":4,"changed":[],"removed":["x"]}"#.utf8))
        XCTAssertNil(oldChange.groups)
        let summary = HostAPI.GoalSummary(id: "g", title: "t", status: "active", viewStatus: "active", phase: "idle", phaseTitle: "Idle", needsYouCount: 0, humanActions: [],
                                          unseen: false, unseenUpdates: false, unseenReviewReplies: false, running: false, starred: false, projectIDs: [], order: 0, updatedAt: Date(timeIntervalSince1970: 0))
        var json = try JSONSerialization.jsonObject(with: try encoder.encode(summary)) as! [String: Any]
        XCTAssertNil(json["groupID"], "no group, no field")
        json["groupID"] = "starred"
        XCTAssertEqual(try decoder.decode(HostAPI.GoalSummary.self, from: try JSONSerialization.data(withJSONObject: json)).groupID, "starred")
        let list = HostAPI.GoalsList(revision: 1, goals: [summary], groups: [HostAPI.GoalGroupInfo(id: "starred", name: "Starred")])
        XCTAssertEqual(try decoder.decode(HostAPI.GoalsList.self, from: try encoder.encode(list)), list)

        let snapshot = HostClient.Snapshot(hello: nil, goals: [:], details: [:], discussions: [:], watched: [], queue: [], outcomes: [:], updatedAt: nil, projects: [], models: [])
        var cached = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(snapshot)) as! [String: Any]
        cached["groups"] = nil
        XCTAssertNil(try JSONDecoder().decode(HostClient.Snapshot.self, from: try JSONSerialization.data(withJSONObject: cached)).groups)
        let queued = HostClient.Command.setGroup(HostAPI.GoalGroupChange(goalID: "g", groupID: nil, requestID: "r"))
        XCTAssertEqual(try JSONDecoder().decode(HostClient.Command.self, from: try JSONEncoder().encode(queued)), queued)
    }
}
