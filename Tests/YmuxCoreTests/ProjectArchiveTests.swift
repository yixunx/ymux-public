import XCTest
@testable import YmuxCore
import YmuxProtocol

/// #298: archiving projects in ymux, Tidy Up Projects' suggestions, and the routing data in
/// `ymux_list_projects`. Archiving only filters ymux's pickers and lists; nothing on disk moves.
@MainActor final class ProjectArchiveTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = [] }

    private let day: TimeInterval = 86_400
    private func fixture(_ names: [String] = ["0_meta", "alpha", "beta", "old"], notes: [String: String] = [:]) throws -> (Coordinator, URL, [String: Project]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-archive-" + UUID().uuidString)
        roots.append(root)
        for name in names {
            let folder = root.appendingPathComponent("projects/" + name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let text = notes[name] { try text.write(to: folder.appendingPathComponent("PROJECT.md"), atomically: true, encoding: .utf8) }
        }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        c.state.settings.metaProject = c.projects.first { $0.name == "0_meta" }?.id ?? ""
        return (c, root, Dictionary(uniqueKeysWithValues: c.projects.map { ($0.name, $0) }))
    }
    /// Backdates a project's folder and PROJECT.md, then reads the catalog again.
    private func age(_ c: Coordinator, _ project: Project, days: Double) throws {
        let date = Date().addingTimeInterval(-days * day)
        for path in [project.path, project.path + "/PROJECT.md"] where FileManager.default.fileExists(atPath: path) {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
        }
        c.discoverProjects()
    }
    /// A goal in `project` whose discussion last moved `days` ago, done or open.
    @discardableResult private func goal(_ c: Coordinator, _ project: Project, days: Double, done: Bool) throws -> Goal {
        let made = try c.createGoal(title: "Goal in " + project.name, detail: "", projectIDs: [project.id], workState: .human, humanAction: "Look")
        if done { try c.setGoalStatus(made.id, status: "done") }
        let i = c.state.goals!.firstIndex { $0.id == made.id }!
        let when = Date().addingTimeInterval(-days * day)
        for j in c.state.goals![i].ledgerEntries!.indices { c.state.goals![i].ledgerEntries![j].createdAt = when }
        if done { c.state.goals![i].completedAt = when }
        return c.state.goals![i]
    }

    func testArchivingIsSavedLeavesTheFolderAndUnarchiveClearsIt() throws {
        var c: Coordinator!; let root: URL, p: [String: Project]
        (c, root, p) = try fixture()
        let alpha = p["alpha"]!
        try c.setProjectArchived(alpha.id, archived: true)
        XCTAssertTrue(c.isProjectArchived(alpha.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: alpha.path), "the folder stays")
        XCTAssertTrue(c.projects.contains { $0.id == alpha.id }, "still in the catalog")
        let archivedAt = try XCTUnwrap(c.state.archivedProjects?[alpha.id])

        // Saved across a restart; archiving again keeps the first date.
        c.flushSaves(); c = nil
        c = try Coordinator(directory: root.appendingPathComponent("data")); c.discoverProjects()
        XCTAssertEqual(c.state.archivedProjects?[alpha.id]?.timeIntervalSince1970 ?? 0, archivedAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertTrue(c.isProjectArchived(alpha.id))
        try c.setProjectArchived(alpha.id, archived: true)
        XCTAssertEqual(c.state.archivedProjects?[alpha.id]?.timeIntervalSince1970 ?? 0, archivedAt.timeIntervalSince1970, accuracy: 0.001)

        try c.setProjectArchived(alpha.id, archived: false)
        XCTAssertFalse(c.isProjectArchived(alpha.id)); XCTAssertNil(c.state.archivedProjects)
        XCTAssertThrowsError(try c.setProjectArchived("/no/such/project", archived: true))

        // A folder that left the catalog can still be unarchived, to clear its entry.
        try c.setProjectArchived(p["old"]!.id, archived: true)
        try FileManager.default.removeItem(atPath: p["old"]!.path); c.discoverProjects()
        try c.setProjectArchived(p["old"]!.id, archived: false)
        XCTAssertNil(c.state.archivedProjects)
    }

    func testPickersAndTheListToolLeaveOutArchivedProjects() async throws {
        let (c, _, p) = try fixture()
        try c.setProjectsArchived([p["beta"]!.id, p["old"]!.id], archived: true)
        let view = c.view
        XCTAssertEqual(view.activeProjects.map(\.name), ["0_meta", "alpha"])
        XCTAssertEqual(view.projectTargets().map(\.title), ["0_meta", "alpha"])
        let archived = view.projectTargets(archived: true)
        XCTAssertEqual(archived.map(\.title), ["beta", "old"])
        XCTAssertTrue(archived.allSatisfy { $0.subtitle.hasPrefix("Archived · ") })
        // ⌘P keeps them, so an archived project's page is still reachable.
        XCTAssertEqual(view.navigationTargets().filter { $0.kind == .project }.map(\.title), ["0_meta", "alpha", "beta", "old"])

        let listed = await c.listProjectsTool(args: [:])
        XCTAssertEqual(listed.map { $0["name"] as? String }, ["0_meta", "alpha"])
        XCTAssertTrue(listed.allSatisfy { $0["archived"] == nil })
        let all = await c.listProjectsTool(args: ["include_archived": true])
        XCTAssertEqual(all.map { $0["name"] as? String }, ["0_meta", "alpha", "beta", "old"])
        XCTAssertEqual(all.filter { $0["archived"] as? Bool == true }.map { $0["name"] as? String }, ["beta", "old"])

        // The goal manager's tool, and leads can't use it.
        _ = try c.setProjectArchivedTool(args: ["project_id": p["beta"]!.id, "archived": false])
        XCTAssertFalse(c.isProjectArchived(p["beta"]!.id))
        XCTAssertThrowsError(try c.setProjectArchivedTool(args: ["project_id": p["beta"]!.id]))
        XCTAssertTrue(Coordinator.tools.contains { $0["name"] as? String == "ymux_set_project_archived" })
        XCTAssertFalse(Coordinator.leadTools.contains { $0["name"] as? String == "ymux_set_project_archived" })
    }

    func testAGoalLeadCannotArchiveProjects() throws {
        let (c, root, p) = try fixture()
        var lead = Session(projectID: p["alpha"]!.id, title: "Lead", workspace: p["alpha"]!.path, manager: true); lead.threadID = "t"
        var front = Session(projectID: p["0_meta"]!.id, title: "Manager", workspace: root.path, manager: true); front.threadID = "f"
        c.state.sessions = [front, lead]
        let made = try c.updateGoal(managerID: front.id, args: ["title": "Work", "project_ids": [p["alpha"]!.id]])
        let i = c.state.goals!.firstIndex { $0.id == made.id }!
        c.state.goals![i].managerID = lead.id; c.state.goals![i].coordinatorGeneration = 1
        lead.coordinatorGoalID = made.id; lead.coordinatorGeneration = 1; c.state.sessions[1] = lead
        XCTAssertThrowsError(try c.validateCoordinatorTool(lead, name: "ymux_set_project_archived", args: ["project_id": p["beta"]!.id, "archived": true]))
        XCTAssertNoThrow(try c.validateCoordinatorTool(lead, name: "ymux_list_projects", args: ["include_archived": true]))
    }

    func testGivingAGoalAnArchivedProjectUnarchivesItAndExistingGoalsAreUnaffected() throws {
        let (c, root, p) = try fixture()
        let alpha = p["alpha"]!, beta = p["beta"]!, old = p["old"]!
        // A goal already in alpha before it's archived keeps working and shows as usual.
        let existing = try c.createGoal(title: "Existing", detail: "", projectIDs: [alpha.id], workState: .human, humanAction: "Look")
        try c.setProjectsArchived([alpha.id, beta.id, old.id], archived: true)
        c.projection.applyIfStale()
        XCTAssertNotNil(c.projection.goals[existing.id])
        let sections = MergedSidebar.projectSections([MergedSidebar.Host(c.projection, id: nil)])
        XCTAssertEqual(sections.compactMap(\.projectID), [alpha.id], "its open goal keeps the archived project's section")
        XCTAssertTrue(c.projection.archivedProjectIDs.contains(alpha.id), "whose header says it's archived")

        // A lead updating that goal (same projects) doesn't bring the project back.
        var front = Session(projectID: p["0_meta"]!.id, title: "Manager", workspace: root.path, manager: true); front.threadID = "f"
        c.state.sessions = [front]
        let mine = try c.updateGoal(managerID: front.id, args: ["title": "Manager goal", "project_ids": [beta.id]])
        XCTAssertFalse(c.isProjectArchived(beta.id), "the goal manager naming it unarchives it")
        try c.setProjectArchived(beta.id, archived: true)
        let current = c.state.goals!.first { $0.id == mine.id }!
        _ = try c.updateGoal(managerID: front.id, args: ["goal_id": mine.id, "expected_revision": current.revision, "ledger_message": "Progress", "project_ids": [beta.id]])
        XCTAssertTrue(c.isProjectArchived(beta.id), "an unchanged project list doesn't unarchive")

        // New goal (and a scheduled run, which creates goals the same way).
        _ = try c.createGoal(title: "New", detail: "", projectIDs: [alpha.id], workState: .human, humanAction: "Look")
        XCTAssertFalse(c.isProjectArchived(alpha.id))
        // A goal's Projects sheet adding one.
        let goal = c.state.goals!.first { $0.id == existing.id }!
        try c.setGoalProjects(goal.id, projectIDs: [alpha.id, old.id], expectedRevision: goal.revision)
        XCTAssertFalse(c.isProjectArchived(old.id))
        XCTAssertTrue(c.isProjectArchived(beta.id))
    }

    func testTidyUpSuggestsOnlyIdleProjectsWithoutOpenGoals() throws {
        let (c, _, _) = try fixture(["0_meta", "chat", "scheduled", "done_long_ago", "done_recently", "snoozed_open", "untouched_old", "untouched_new", "worker_recent", "already_archived", "edge_31", "edge_29"])
        let p = Dictionary(uniqueKeysWithValues: c.projects.map { ($0.name, $0) })
        for project in c.projects { try age(c, project, days: 90) }
        try age(c, p["untouched_new"]!, days: 2)
        try goal(c, p["done_long_ago"]!, days: 40, done: true)
        try goal(c, p["done_long_ago"]!, days: 60, done: true)
        try goal(c, p["done_recently"]!, days: 10, done: true)
        let snoozed = try goal(c, p["snoozed_open"]!, days: 80, done: false)
        try c.setGoalStatus(snoozed.id, status: "snoozed", until: Date().addingTimeInterval(day))
        let i = c.state.goals!.firstIndex { $0.id == snoozed.id }!
        for j in c.state.goals![i].ledgerEntries!.indices { c.state.goals![i].ledgerEntries![j].createdAt = Date().addingTimeInterval(-80 * day) }
        try goal(c, p["edge_31"]!, days: 31, done: true)
        try goal(c, p["edge_29"]!, days: 29, done: true)
        var worker = Session(projectID: p["worker_recent"]!.id, title: "Worker", workspace: p["worker_recent"]!.path)
        worker.updatedAt = Date().addingTimeInterval(-3 * day); worker.archived = true
        c.state.sessions.append(worker)
        c.state.settings.quickChatProjectID = p["chat"]!.id
        var schedule = ScheduledGoal(schedule: GoalRepeat(kind: .daily, start: Date().addingTimeInterval(day)))
        schedule.title = "Daily"; schedule.projectIDs = [p["scheduled"]!.id]
        c.state.scheduledGoals = [schedule]
        try c.setProjectArchived(p["already_archived"]!.id, archived: true)

        let candidates = c.view.tidyUpCandidates()
        XCTAssertEqual(Set(candidates.map(\.project.name)), ["done_long_ago", "untouched_old", "edge_31"])
        let activity = c.view.projectActivity()
        let longAgo = try XCTUnwrap(activity[p["done_long_ago"]!.id])
        XCTAssertEqual(longAgo.doneGoals, 2); XCTAssertEqual(longAgo.openGoals, 0); XCTAssertFalse(longAgo.fromFolder)
        XCTAssertEqual(longAgo.lastActivity!.timeIntervalSinceNow, -40 * day, accuracy: 60, "the newest of its goals")
        let untouched = try XCTUnwrap(activity[p["untouched_old"]!.id])
        XCTAssertTrue(untouched.fromFolder, "no ymux record: the folder's date")
        XCTAssertEqual(activity[p["snoozed_open"]!.id]?.openGoals, 1, "a snoozed goal is open")
        XCTAssertEqual(c.view.projectActivity()[p["worker_recent"]!.id]?.lastActivity?.timeIntervalSinceNow ?? 0, -3 * day, accuracy: 60)
        // A disabled schedule doesn't keep its project in use.
        c.state.scheduledGoals?[0].enabled = false
        XCTAssertTrue(c.view.tidyUpCandidates().contains { $0.project.name == "scheduled" })
        // Oldest first.
        XCTAssertEqual(candidates.first?.project.name, "untouched_old")
    }

    func testTheGoalLineIsReadOnceBoundedAndListedWithActivity() async throws {
        let long = String(repeating: "word ", count: 80)
        let (c, _, p) = try fixture(["0_meta", "garden", "long", "none"], notes: [
            "garden": "---\nstatus: active\n---\n## Goal\n\nPlan the  spring\nbeds.\n## TODO\n- [ ] Dig\n",
            "long": "## Goal\n" + long + "\n",
            "none": "# None\n\nJust notes.\n"])
        XCTAssertEqual(p["garden"]!.goalLine, "Plan the spring beds.")
        XCTAssertEqual(p["long"]!.goalLine?.count, ProjectNotes.goalLineLimit)
        XCTAssertTrue(p["long"]!.goalLine?.hasSuffix("…") == true)
        XCTAssertNil(p["none"]!.goalLine)
        XCTAssertEqual(p["garden"]!.suggestedIconID, "gardening", "the icon guess reads the same goal")

        try goal(c, p["garden"]!, days: 1, done: false)
        let listed = await c.listProjectsTool(args: [:])
        let garden = try XCTUnwrap(listed.first { $0["name"] as? String == "garden" })
        XCTAssertEqual(garden["goal"] as? String, "Plan the spring beds.")
        XCTAssertEqual(garden["open_goals"] as? Int, 1)
        let last = try XCTUnwrap(ISO8601DateFormatter().date(from: garden["last_activity"] as? String ?? ""))
        XCTAssertEqual(last.timeIntervalSinceNow, -day, accuracy: 60)
        XCTAssertNil(garden["last_activity_source"])
        let none = try XCTUnwrap(listed.first { $0["name"] as? String == "none" })
        XCTAssertNil(none["goal"]); XCTAssertEqual(none["last_activity_source"] as? String, "folder"); XCTAssertEqual(none["open_goals"] as? Int, 0)
    }

    func testCreatingAProjectNamedLikeAnArchivedOneSaysSo() throws {
        let (c, _, p) = try fixture()
        try c.setProjectArchived(p["old"]!.id, archived: true)
        XCTAssertThrowsError(try c.createProject(name: "old", goal: "Again")) { error in
            XCTAssertTrue(error.localizedDescription.contains("archived project named old"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains(p["old"]!.id))
        }
        XCTAssertThrowsError(try c.createProject(name: "alpha", goal: "Again")) { error in
            XCTAssertTrue(error.localizedDescription.contains("already exists; list projects"), error.localizedDescription)
        }
        XCTAssertTrue(c.isProjectArchived(p["old"]!.id), "nothing changed")
    }

    func testRoutingInstructionsPreferRecentProjectsAndIgnoreArchived() {
        var manager = Session(projectID: "meta", title: "Manager", workspace: "/", manager: true)
        let text = Coordinator.instructions(for: manager)
        XCTAssertTrue(text.contains("prefer the one in recent use"))
        XCTAssertTrue(text.contains("include_archived"))
        XCTAssertTrue(text.contains("ymux_set_project_archived only when the user asks"))
        var lead = manager; lead.coordinatorGoalID = "g"
        XCTAssertTrue(Coordinator.instructions(for: lead).contains("leaves out projects the user archived"))
        // A lead with the guide's topics reads it there (#464).
        lead.reviewToolRevision = Coordinator.reviewToolRevision
        XCTAssertTrue(Coordinator.instructions(for: lead).contains("topic goal_routing"))
        XCTAssertTrue(Coordinator.ownerRouting.contains("leaves out projects the user archived"))
        // A Codex manager from before the tool is told it doesn't have it.
        manager.modelChoice = ModelChoice(provider: .codex, model: "c1", effort: "low"); manager.reviewToolRevision = 4
        XCTAssertTrue(Coordinator.instructions(for: manager).contains("started before ymux could archive projects"))
        manager.reviewToolRevision = Coordinator.reviewToolRevision
        XCTAssertFalse(Coordinator.instructions(for: manager).contains("started before ymux could archive projects"))
    }
}

/// The host API's part (#298): `archived` on projects, behind feature `projects.archived`.
@MainActor final class HostProjectArchiveTests: XCTestCase {
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    nonisolated(unsafe) private var roots: [URL] = []
    override func tearDown() { pipes = []; for root in roots { try? FileManager.default.removeItem(at: root) }; roots = [] }

    func testPhoneAndMacClientsSeeArchivedProjectsAndAGoalThereUnarchivesIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-archive-" + UUID().uuidString)
        roots.append(root)
        for name in ["Alpha", "Old"] { try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/" + name), withIntermediateDirectories: true) }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        let old = c.projects.first { $0.name == "Old" }!
        try c.setProjectArchived(old.id, archived: true)
        let service = HostService(model: c, hostName: "test-host", ymuxVersion: "9.9.9")
        XCTAssertTrue(service.features.contains(HostAPI.Feature.projectsArchived.rawValue))

        // The phone (version 1): projects.list marks it.
        let pipe = MemoryPipe(); pipes.append(pipe)
        service.serve(pipe.host, caller: .human(via: "test"))
        let phone = HostClient(timeout: 5)
        try await phone.connect(pipe.client)
        let supported = await phone.supports(.projectsArchived)
        XCTAssertTrue(supported)
        try await phone.loadChoices()
        let projects = await phone.projects
        XCTAssertEqual(projects.map(\.name), ["Alpha", "Old"])
        XCTAssertEqual(projects.filter(\.isArchived).map(\.name), ["Old"])

        // A Mac client (version 2): the workspace carries it, and its view leaves it out of pickers.
        let feed = HostWorkspaceFeed(model: c)
        let wire = try HostJSON.decoder().decode(HostAPI.Workspace.self, from: HostJSON.encoder().encode(feed.workspace()))
        XCTAssertEqual(wire.projects.first { $0.name == "Old" }?.archived, true)
        XCTAssertNil(wire.projects.first { $0.name == "Alpha" }?.archived)
        let view = HostWorkspaceMapping.view(wire, discussions: [:], settings: Settings(), connected: true, offline: nil)
        XCTAssertTrue(view.isProjectArchived(old.id))
        XCTAssertEqual(view.projectTargets().map(\.title), ["Alpha"])
        XCTAssertEqual(view.projectTargets(archived: true).map(\.title), ["Old"])

        // A goal the phone creates there unarchives it on the host.
        let requestID = UUID().uuidString
        await phone.send(.create(HostAPI.NewGoal(title: "Back to it", detail: "", projectIDs: [old.id], requestID: requestID)))
        for _ in 0..<200 where c.isProjectArchived(old.id) { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(c.isProjectArchived(old.id))
        XCTAssertNil(HostWorkspaceFeed(model: c).workspace().projects.first { $0.name == "Old" }?.archived)
    }

    func testAnOlderPeersProjectsHaveNoFlagAndAreNotArchived() throws {
        let decoder = HostJSON.decoder()
        let project = try decoder.decode(HostAPI.Project.self, from: Data(#"{"id":"/p","name":"P"}"#.utf8))
        XCTAssertFalse(project.isArchived)
        let workspaceProject = try decoder.decode(HostAPI.WorkspaceProject.self, from: Data(#"{"id":"/p","name":"P"}"#.utf8))
        XCTAssertNil(workspaceProject.archived)
        // Not archived: the field is left out, so an older client sees what it always did.
        let encoded = String(decoding: try HostJSON.encoder().encode(HostAPI.Project(id: "/p", name: "P")), as: UTF8.self)
        XCTAssertFalse(encoded.contains("archived"))
    }
}
