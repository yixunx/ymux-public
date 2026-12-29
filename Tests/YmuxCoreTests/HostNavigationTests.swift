import XCTest
@testable import YmuxCore

/// ⇧⌘J, ⌘P and back/forward across this Mac and its remote hosts (step 6c).
final class HostNavigationTests: XCTestCase {
    @MainActor private func coordinator() throws -> Coordinator {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return try Coordinator(directory: dir)
    }
    private let t0 = Date(timeIntervalSince1970: 1000)
    private func goal(_ id: String, _ title: String, manager: Session, action: String? = nil, at seconds: TimeInterval = 0) -> Goal {
        var goal = Goal(managerID: manager.id, title: title); goal.id = id
        if let action {
            goal.humanActions = [action]
            goal.ledgerEntries = [GoalLedgerEntry(author: "Lead", authorID: manager.id, kind: "actions", body: "", actions: [action], createdAt: t0.addingTimeInterval(seconds))]
        }
        return goal
    }
    private func question(_ id: String, _ session: Session, at seconds: TimeInterval) -> Attention {
        Attention(id: id, wireID: 1, method: "item/tool/requestUserInput", params: [:], sessionID: session.id, generation: 0, receivedAt: t0.addingTimeInterval(seconds))
    }

    @MainActor func testNeedsYouMergesHostsOldestFirstAndLocalGoalsWin() throws {
        let local = try coordinator(), a = try coordinator(), b = try coordinator()
        let lead = Session(projectID: "/alpha", title: "Lead", workspace: "/tmp", manager: true)
        local.state.sessions = [lead]
        local.state.goals = [goal("shared", "Local copy", manager: lead, action: "Local answer", at: 500)]

        let remoteLead = Session(projectID: "/srv", title: "Lead", workspace: "/srv", manager: true)
        var worker = Session(projectID: "/srv", title: "Worker", workspace: "/srv"); worker.goalID = "deploy"
        var onShared = Session(projectID: "/srv", title: "On the copy", workspace: "/srv"); onShared.goalID = "shared"
        let loose = Session(projectID: "/srv", title: "No goal", workspace: "/srv")
        a.state.sessions = [remoteLead, worker, onShared, loose]
        a.state.goals = [goal("shared", "Remote copy", manager: remoteLead, action: "Remote answer", at: 50),
                         goal("deploy", "Deploy", manager: remoteLead, action: "Approve deploy", at: 300)]
        a.attention = [question("q1", worker, at: 100), question("q2", onShared, at: 10), question("q3", loose, at: 20)]

        // A later host's copy of host A's goal is left out; its own goal stays.
        b.state.sessions = [remoteLead]
        b.state.goals = [goal("deploy", "Deploy (B)", manager: remoteLead, action: "B's copy", at: 1),
                         goal("docs", "Docs", manager: remoteLead, action: "Review docs", at: 400)]

        let items = HostNavigation.needsYouItems(local: local.view, remotes: [
            .init(hostID: "A", name: "Server A", view: a.view), .init(hostID: "B", name: "Server B", view: b.view),
        ])
        XCTAssertEqual(items.map(\.kind), [
            .attention(sessionID: worker.id, attentionID: "q1"),
            .action(goalID: "deploy", action: "Approve deploy"),
            .action(goalID: "docs", action: "Review docs"),
            .action(goalID: "shared", action: "Local answer"),
        ])
        XCTAssertEqual(items.map(\.hostID), ["A", "A", "B", nil])
        // Keys stay distinct across hosts; this Mac's are unchanged.
        XCTAssertEqual(items.last?.key, "action:shared:Local answer")
        XCTAssertEqual(items.first?.key, "host:A:attention:" + worker.id + ":q1")
        XCTAssertEqual(Set(items.map(\.key)).count, items.count)

        // ⇧⌘J's stops follow the merged sidebar's rows (#274).
        let stops = HostNavigation.needsYouStops(local: local.view, remotes: [
            .init(hostID: "A", name: "Server A", view: a.view), .init(hostID: "B", name: "Server B", view: b.view),
        ], rows: ["shared", "deploy", "docs"])
        // One stop per goal: Deploy opens at its older request, the worker's question.
        XCTAssertEqual(stops.map(\.key), ["shared", "deploy", "docs"])
        XCTAssertEqual(stops.map(\.item.hostID), [nil, "A", "B"])
        XCTAssertEqual(stops[1].item.kind, .attention(sessionID: worker.id, attentionID: "q1"))

        // With no remote hosts it's this Mac's list.
        XCTAssertEqual(HostNavigation.needsYouItems(local: local.view, remotes: []), local.needsYouItems())
    }

    @MainActor func testOwnedGoalsFollowHostOrder() throws {
        let local = try coordinator(), a = try coordinator(), b = try coordinator()
        let lead = Session(projectID: "/p", title: "Lead", workspace: "/tmp", manager: true)
        local.state.goals = [goal("l", "L", manager: lead)]
        a.state.goals = [goal("l", "L", manager: lead), goal("x", "X", manager: lead)]
        b.state.goals = [goal("x", "X", manager: lead), goal("y", "Y", manager: lead)]
        let owned = HostNavigation.ownedGoalIDs(local: local.view, remotes: [.init(hostID: "A", name: "A", view: a.view), .init(hostID: "B", name: "B", view: b.view)])
        XCTAssertEqual(owned, ["A": ["x"], "B": ["y"]])
    }

    @MainActor func testSwitcherListsRemoteGoalsAndAgentsAfterLocalOnes() throws {
        let local = try coordinator(), a = try coordinator()
        local.projects = [Project(name: "Alpha", path: "/alpha", workspaces: [])]
        let lead = Session(projectID: "/alpha", title: "Lead", workspace: "/tmp", manager: true)
        local.state.sessions = [lead]
        local.state.goals = [goal("shared", "Local copy", manager: lead), goal("mine", "Mine", manager: lead)]

        a.projects = [Project(name: "Server project", path: "/srv", workspaces: [])]
        let remoteLead = Session(projectID: "/srv", title: "Remote lead", workspace: "/srv", manager: true)
        var worker = Session(projectID: "/srv", title: "Fix the server", workspace: "/srv"); worker.goalID = "deploy"
        var onShared = Session(projectID: "/srv", title: "On the copy", workspace: "/srv"); onShared.goalID = "shared"
        let loose = Session(projectID: "/srv", title: "No goal", workspace: "/srv")
        var gone = Session(projectID: "/srv", title: "Archived", workspace: "/srv"); gone.goalID = "deploy"; gone.archived = true
        a.state.sessions = [remoteLead, worker, onShared, loose, gone]
        var deploy = goal("deploy", "Deploy", manager: remoteLead); deploy.projectIDs = ["/srv"]
        a.state.goals = [goal("shared", "Remote copy", manager: remoteLead), deploy]

        let remotes = [HostNavigation.Remote(hostID: "A", name: "Server A", view: a.view)]
        let targets = HostNavigation.switcherTargets(local: local.view, remotes: remotes)
        let remote = targets.filter { $0.hostID != nil }
        XCTAssertEqual(remote.map(\.id), ["goal:deploy", "session:" + worker.id], "only goals and agents host A shows; no projects or pages")
        XCTAssertEqual(remote.first?.subtitle, "Server project · on Server A")
        XCTAssertTrue(remote.last!.subtitle.hasSuffix("Deploy · on Server A"))
        XCTAssertEqual(Set(remote.map(\.hostID)), ["A"])
        // The local goal wins, and everything local comes first.
        XCTAssertEqual(targets.first { $0.targetID == "shared" }?.title, "Local copy")
        XCTAssertEqual(targets.filter { $0.targetID == "shared" }.count, 1)
        let firstRemote = targets.firstIndex { $0.hostID != nil }!
        XCTAssertFalse(targets[firstRemote...].contains { $0.hostID == nil })
        XCTAssertEqual(Array(targets[..<firstRemote].map(\.id)), local.view.switcherTargets().map(\.id))
        // A remote goal is a recent like a local one.
        XCTAssertEqual(HostNavigation.switcherTargets(local: local.view, remotes: remotes, recent: ["goal:deploy", "goal:mine"], current: "goal:mine").first?.id, "goal:deploy")
        XCTAssertEqual(NavigationSearchIndex(targets).search("fix server").targets.first?.hostID, "A")
        XCTAssertEqual(HostNavigation.switcherTargets(local: local.view, remotes: []).map(\.id), local.view.switcherTargets().map(\.id))
    }

    @MainActor func testPageGoalOfAnAgent() throws {
        let c = try coordinator()
        let lead = Session(projectID: "/p", title: "Lead", workspace: "/tmp", manager: true)
        var chat = Session(projectID: "/p", title: "Aside", workspace: "/tmp"); chat.sideChatGoalID = "g"; chat.goalID = "missing"
        var worker = Session(projectID: "/p", title: "Worker", workspace: "/tmp"); worker.goalID = "missing"
        var coordinator = Session(projectID: "/p", title: "Coordinator", workspace: "/tmp", manager: true); coordinator.coordinatorGoalID = "missing"; coordinator.goalID = "h"
        let loose = Session(projectID: "/p", title: "Loose", workspace: "/tmp")
        var done = goal("d", "Done", manager: loose); done.status = "done"
        c.state.sessions = [lead, chat, worker, coordinator, loose]
        c.state.goals = [goal("g", "G", manager: lead), goal("h", "H", manager: lead), done]
        XCTAssertEqual(c.view.pageGoalID(ofSession: chat.id), "g")
        XCTAssertEqual(c.view.pageGoalID(ofSession: coordinator.id), "h")
        XCTAssertEqual(c.view.pageGoalID(ofSession: lead.id), "g", "a goal's own lead opens the goal it owns")
        XCTAssertNil(c.view.pageGoalID(ofSession: worker.id))
        XCTAssertNil(c.view.pageGoalID(ofSession: loose.id), "a finished goal's owner opens nothing")
        XCTAssertNil(c.view.pageGoalID(ofSession: "unknown"))
    }
}
