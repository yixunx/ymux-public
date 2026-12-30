import XCTest
@testable import YmuxCore
import YmuxProtocol

/// #315: `ymux_update_goal` echoes only the artifacts a call changed. #316: artifacts
/// can be marked finished; reads leave them out and the Artifacts tab collapses them.
@MainActor final class GoalArtifactFinishTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = [] }

    private func fixture(artifacts count: Int) throws -> (Coordinator, URL, String, Goal) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-artifact-finish-" + UUID().uuidString)
        roots.append(dir)
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead"
        c.state.sessions = [lead]
        let entries: [Object] = (0..<count).map { ["title": "Issue \($0)", "url": "https://github.com/o/r/issues/\($0)"] }
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Issue runner", "artifacts": entries])
        return (c, dir, lead.id, goal)
    }
    private func update(_ c: Coordinator, _ lead: String, _ args: Object) throws -> Object {
        let goal = c.state.goals![0]
        let result = try c.goalTool("ymux_update_goal", managerID: lead, args: args.merging(["goal_id": goal.id, "expected_revision": goal.revision]) { $1 })
        return try XCTUnwrap(result as? Object)
    }
    private func read(_ c: Coordinator, _ lead: String, _ args: Object = [:]) throws -> Object {
        try XCTUnwrap(c.goalTool("ymux_read_goal", managerID: lead, args: args.merging(["goal_id": c.state.goals![0].id]) { $1 }) as? Object)
    }
    private func urls(_ value: Any?) -> [String] { (value as? [Object] ?? []).map { string($0["url"]) } }

    // MARK: #315

    /// Check: adding one artifact to a goal with 45 returns that one entry and `artifact_count: 46`.
    func testAddingOneOfFortySixEchoesOnlyThatEntry() throws {
        let (c, _, lead, _) = try fixture(artifacts: 45)
        let result = try update(c, lead, ["add_artifacts": [["title": "Release", "url": "https://github.com/o/r/releases/tag/v1"]]])
        XCTAssertEqual(urls(result["changed_artifacts"]), ["https://github.com/o/r/releases/tag/v1"])
        XCTAssertEqual(result["artifact_count"] as? Int, 46)
        XCTAssertEqual(result["finished_artifact_count"] as? Int, 0)
        XCTAssertNil(result["artifacts"], "never the whole list, nor a partial one under the whole list's name")
        XCTAssertNil(result["removed_artifacts"]); XCTAssertNil(result["unmatched_artifacts"])
        XCTAssertLessThan(jsonText(result).count, 2_000, jsonText(result))
        // Sending an entry again unchanged changes nothing, so nothing is echoed; changing it echoes it.
        let same = try update(c, lead, ["add_artifacts": [["title": "Issue 3", "url": "https://github.com/o/r/issues/3"]]])
        XCTAssertNil(same["changed_artifacts"])
        let renamed = try update(c, lead, ["add_artifacts": [["title": "Issue 3 (fixed)", "url": "https://github.com/o/r/issues/3"]]])
        XCTAssertEqual((renamed["changed_artifacts"] as? [Object])?.map { string($0["title"]) }, ["Issue 3 (fixed)"])
        // A discussion post leaves the whole artifact list and counts out of the receipt.
        let post = try update(c, lead, ["ledger_message": "Progress"])
        for key in ["changed_artifacts", "removed_artifacts", "artifacts"] { XCTAssertNil(post[key], key) }
        XCTAssertNil(post["artifact_count"]); XCTAssertNil(post["finished_artifact_count"])
    }

    /// Check: removing one returns its url and the new count.
    func testRemovingOneReturnsItsURLAndTheNewCount() throws {
        let (c, _, lead, _) = try fixture(artifacts: 45)
        let result = try update(c, lead, ["remove_artifacts": ["https://github.com/o/r/issues/7", "https://example.com/never-added"]])
        XCTAssertEqual(result["removed_artifacts"] as? [String], ["https://github.com/o/r/issues/7"])
        XCTAssertEqual(result["artifact_count"] as? Int, 44)
        XCTAssertNil(result["changed_artifacts"])
        XCTAssertEqual(result["unmatched_artifacts"] as? [String], ["https://example.com/never-added"], "a name that matched nothing is reported, not an error")
    }

    /// The whole-list form gets the same difference, not the list it just sent.
    func testTheWholeListFormReturnsTheDifference() throws {
        let (c, _, lead, _) = try fixture(artifacts: 3)
        let result = try update(c, lead, ["artifacts": [["title": "Issue 0", "url": "https://github.com/o/r/issues/0"],
                                                       ["title": "Issue 1 renamed", "url": "https://github.com/o/r/issues/1"],
                                                       ["title": "New", "url": "https://example.com/new"]]])
        XCTAssertEqual(urls(result["changed_artifacts"]), ["https://github.com/o/r/issues/1", "https://example.com/new"])
        XCTAssertEqual(result["removed_artifacts"] as? [String], ["https://github.com/o/r/issues/2"])
        XCTAssertEqual(result["artifact_count"] as? Int, 3)
    }

    // MARK: #316

    /// Check: `ymux_read_goal` on a goal with 40 finished and 5 current artifacts lists 5 and reports 40 finished.
    func testReadListsCurrentArtifactsAndCountsFinishedOnes() throws {
        let (c, _, lead, _) = try fixture(artifacts: 45)
        let finished = (0..<40).map { "https://github.com/o/r/issues/\($0)" }
        let result = try update(c, lead, ["finish_artifacts": finished])
        XCTAssertEqual(result["finished_artifact_count"] as? Int, 40); XCTAssertEqual(result["artifact_count"] as? Int, 45)
        XCTAssertEqual((result["changed_artifacts"] as? [Object])?.count, 40)
        XCTAssertTrue((result["changed_artifacts"] as? [Object] ?? []).allSatisfy { $0["finished_at"] is String })

        let goal = try read(c, lead)
        XCTAssertEqual(urls(goal["artifacts"]), (40..<45).map { "https://github.com/o/r/issues/\($0)" })
        XCTAssertEqual(goal["finished_artifact_count"] as? Int, 40)
        XCTAssertEqual(goal["artifact_count"] as? Int, 45)
        XCTAssertNil(goal["finished_artifacts"])
        let all = try read(c, lead, ["include_finished_artifacts": true])
        XCTAssertEqual(urls(all["finished_artifacts"]), finished)
        XCTAssertEqual((all["artifacts"] as? [Object])?.count, 5)
        // The list summary has the counts too.
        let summary = try XCTUnwrap((c.goalTool("ymux_list_goals", managerID: lead, args: [:]) as? Object)?["goals"] as? [Object]).first
        XCTAssertEqual(summary?["finished_artifact_count"] as? Int, 40)
    }

    /// Check: a finished artifact leaves the main sections for the Finished section; undoing it brings it back.
    func testFinishingAndUndoingMovesAnEntryBetweenSections() throws {
        let (c, _, lead, _) = try fixture(artifacts: 3)
        var worktree = GoalArtifact(title: "Fix", worktree: "/tmp/ymux-wt"); worktree.addedAt = Date()
        c.state.goals![0].artifacts!.append(worktree)
        _ = try update(c, lead, ["finish_artifacts": ["https://github.com/o/r/issues/1", "/tmp/ymux-wt/"]])
        let artifacts = c.state.goals![0].artifacts!
        XCTAssertEqual(GoalArtifact.sections(artifacts.filter { !$0.isFinished }).flatMap(\.artifacts).map(\.url).sorted(), ["https://github.com/o/r/issues/0", "https://github.com/o/r/issues/2"])
        XCTAssertEqual(Set(GoalArtifact.finished(artifacts).map(\.id)), ["https://github.com/o/r/issues/1", worktree.id], "a worktree is named by its path, as remove names it")

        let undone = try update(c, lead, ["unfinish_artifacts": ["https://github.com/o/r/issues/1"]])
        XCTAssertEqual(urls(undone["changed_artifacts"]), ["https://github.com/o/r/issues/1"])
        XCTAssertNil((undone["changed_artifacts"] as? [Object])?.first?["finished_at"])
        XCTAssertEqual(undone["finished_artifact_count"] as? Int, 1)
        XCTAssertEqual(GoalArtifact.finished(c.state.goals![0].artifacts!).map(\.id), [worktree.id])

        // The user's Mark as Finished / Unfinished does the same, checked against the revision.
        let goal = c.state.goals![0]
        XCTAssertThrowsError(try c.setGoalArtifactsFinished(goal.id, artifactIDs: ["https://github.com/o/r/issues/0"], finished: true, expectedRevision: goal.revision - 1))
        try c.setGoalArtifactsFinished(goal.id, artifactIDs: ["https://github.com/o/r/issues/0"], finished: true, expectedRevision: goal.revision)
        XCTAssertEqual(c.state.goals![0].revision, goal.revision + 1)
        XCTAssertTrue(c.state.goals![0].artifacts![0].isFinished)
        try c.setGoalArtifactsFinished(goal.id, artifactIDs: ["https://github.com/o/r/issues/0"], finished: false, expectedRevision: goal.revision + 1)
        XCTAssertFalse(c.state.goals![0].artifacts![0].isFinished)
        // Finishing an entry that is already finished keeps its first time and doesn't bump the revision.
        let revision = c.state.goals![0].revision, first = c.state.goals![0].artifacts!.first { $0.worktree != nil }!.finishedAt
        try c.setGoalArtifactsFinished(goal.id, artifactIDs: [worktree.id], finished: true, expectedRevision: revision)
        XCTAssertEqual(c.state.goals![0].revision, revision)
        _ = try update(c, lead, ["finish_artifacts": [worktree.id]])
        XCTAssertEqual(c.state.goals![0].artifacts!.first { $0.worktree != nil }!.finishedAt, first)
    }

    /// Decided for #316: re-adding a finished entry keeps it finished; a whole-list rewrite
    /// built from a read (which leaves finished entries out) keeps them; asking for both
    /// finish and unfinish of one entry is refused without changing anything.
    func testFinishedEntriesSurviveReAddsAndWholeListRewrites() throws {
        let (c, _, lead, _) = try fixture(artifacts: 4)
        _ = try update(c, lead, ["finish_artifacts": ["https://github.com/o/r/issues/0", "https://github.com/o/r/issues/1"]])
        let readd = try update(c, lead, ["add_artifacts": [["title": "Issue 0 (reopened?)", "url": "https://github.com/o/r/issues/0"]]])
        XCTAssertTrue(c.state.goals![0].artifacts![0].isFinished)
        XCTAssertNotNil((readd["changed_artifacts"] as? [Object])?.first?["finished_at"], "the echo shows it is still finished")

        let current = try read(c, lead)["artifacts"] as? [Object] ?? []
        let rewrite = try update(c, lead, ["artifacts": Array(current.reversed())])
        XCTAssertEqual(c.state.goals![0].artifacts!.map(\.url), ["https://github.com/o/r/issues/3", "https://github.com/o/r/issues/2", "https://github.com/o/r/issues/0", "https://github.com/o/r/issues/1"])
        XCTAssertEqual(c.state.goals![0].artifacts!.filter(\.isFinished).count, 2)
        XCTAssertNil(rewrite["removed_artifacts"])
        // An empty list clears the current entries only; remove_artifacts removes finished ones.
        _ = try update(c, lead, ["artifacts": []])
        XCTAssertEqual(c.state.goals![0].artifacts!.map(\.url), ["https://github.com/o/r/issues/0", "https://github.com/o/r/issues/1"])
        let removed = try update(c, lead, ["remove_artifacts": ["https://github.com/o/r/issues/0"]])
        XCTAssertEqual(removed["removed_artifacts"] as? [String], ["https://github.com/o/r/issues/0"])
        XCTAssertEqual(removed["finished_artifact_count"] as? Int, 1)

        let before = c.state.goals![0]
        XCTAssertThrowsError(try update(c, lead, ["finish_artifacts": ["https://github.com/o/r/issues/1"], "unfinish_artifacts": ["https://github.com/o/r/issues/1"], "ledger_message": "lost?"]))
        XCTAssertThrowsError(try update(c, lead, ["finish_artifacts": "https://github.com/o/r/issues/1"]))
        XCTAssertEqual(c.state.goals![0], before)
        // Finish and add in one call: the entry is added, then finished.
        let both = try update(c, lead, ["add_artifacts": [["title": "Release", "url": "https://github.com/o/r/releases/tag/v2"]], "finish_artifacts": ["https://github.com/o/r/releases/tag/v2", "https://example.com/unknown"]])
        XCTAssertNotNil((both["changed_artifacts"] as? [Object])?.first?["finished_at"])
        XCTAssertEqual(both["unmatched_artifacts"] as? [String], ["https://example.com/unknown"])
    }

    /// The tab label and the Goal → Artifacts menu count current entries only; with none
    /// current the label has no count, as for an empty list.
    func testTheTabCountsCurrentArtifactsOnly() throws {
        var artifacts = (0..<15).map { GoalArtifact(title: "A\($0)", url: "https://example.com/\($0)") }
        XCTAssertEqual(GoalArtifact.tabTitle(artifacts), "Artifacts (15)")
        for i in 0..<10 { artifacts[i].finishedAt = Date() }
        XCTAssertEqual(GoalArtifact.tabTitle(artifacts), "Artifacts (5)")
        XCTAssertEqual(GoalArtifact.current(artifacts).map(\.title), ["A10", "A11", "A12", "A13", "A14"])
        for i in 10..<15 { artifacts[i].finishedAt = Date() }
        XCTAssertEqual(GoalArtifact.tabTitle(artifacts), "Artifacts")
        XCTAssertEqual(GoalArtifact.finished(artifacts).count, 15, "the finished ones are still listed in the tab")
        XCTAssertEqual(GoalArtifact.tabTitle([]), "Artifacts"); XCTAssertEqual(GoalArtifact.tabTitle(nil), "Artifacts")
    }

    /// The flag is saved: it survives a restart and an older store without it reads as current.
    func testFinishedArtifactsPersistAcrossRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-artifact-finish-disk-" + UUID().uuidString)
        roots.append(root)
        var owner: Coordinator? = try Coordinator(directory: root)
        let manager = Session(projectID: "meta", title: "Manager", workspace: root.path, manager: true)
        owner!.state.sessions = [manager]
        let goal = try owner!.updateGoal(managerID: manager.id, args: ["title": "Runner", "add_artifacts": [["title": "Issue", "url": "https://github.com/o/r/issues/1"], ["title": "Release", "url": "https://github.com/o/r/releases/tag/v1"]]])
        try owner!.setGoalArtifactsFinished(goal.id, artifactIDs: ["https://github.com/o/r/issues/1"], finished: true, expectedRevision: goal.revision)
        let saved = owner!.state.goals![0].artifacts![0].finishedAt
        owner = nil
        let c = try Coordinator(directory: root)
        XCTAssertEqual(c.state.goals![0].artifacts!.map(\.finishedAt), [saved, nil])
        let old = try JSONDecoder().decode(GoalArtifact.self, from: Data(#"{"title":"Old","url":"https://example.com/old"}"#.utf8))
        XCTAssertFalse(old.isFinished)
    }

    /// A lead whose Codex tool catalog predates #315/#316 (Codex keeps a thread's catalog
    /// from its creation) keeps working: the handler accepts the new arguments from any
    /// session, its own whole-list and add forms keep finished entries, and its results
    /// never carry a partial list under the whole list's `artifacts` key.
    func testALeadWithAnOlderCatalogKeepsWorking() async throws {
        let (c, _, leadID, goal) = try fixture(artifacts: 5)
        let lead = c.state.sessions[0]
        func call(_ tool: String, _ args: Object) async throws -> Object {
            let response = await c.executeTool(id: tool, params: ["threadId": lead.threadID, "callId": tool + UUID().uuidString, "tool": tool, "arguments": args])
            let text = string(((response["contentItems"] as? [Object]) ?? []).first?["text"])
            XCTAssertEqual(response["success"] as? Bool, true, "\(tool): \(text)")
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object, text)
        }
        // Its catalog: the update schema without the new parameters.
        let old = try XCTUnwrap(Coordinator.goalTools.first { string($0["name"]) == "ymux_update_goal" })
        var properties = try XCTUnwrap((old["inputSchema"] as? Object)?["properties"] as? Object)
        XCTAssertNotNil(properties.removeValue(forKey: "finish_artifacts")); XCTAssertNotNil(properties.removeValue(forKey: "unfinish_artifacts"))
        XCTAssertNotNil(properties["artifacts"]); XCTAssertNotNil(properties["add_artifacts"])
        // The goal-owner instructions, which reach every turn, tell it about finish_artifacts anyway.
        XCTAssertTrue(Coordinator.goalOwnerInstructions.contains("mark its artifacts finished with finish_artifacts"))
        XCTAssertTrue(Coordinator.goalOwnerInstructions.contains("Keep user-given links after the work is done; use remove_artifacts only for an entry that is wrong or replaced"))
        XCTAssertTrue(Coordinator.managerInstructions.contains("finish_artifacts"))

        _ = try await call("ymux_update_goal", ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "finish_artifacts": ["https://github.com/o/r/issues/0"]])
        XCTAssertTrue(c.state.goals![0].artifacts![0].isFinished)
        let current = try await call("ymux_read_goal", ["goal_id": goal.id])["artifacts"] as? [Object] ?? []
        let rewritten = try await call("ymux_update_goal", ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "artifacts": current + [["title": "PR", "url": "https://github.com/o/r/pull/9"]]])
        XCTAssertNil(rewritten["artifacts"])
        XCTAssertEqual(urls(rewritten["changed_artifacts"]), ["https://github.com/o/r/pull/9"])
        XCTAssertEqual(rewritten["artifact_count"] as? Int, 6)
        XCTAssertTrue(c.state.goals![0].artifacts!.first { $0.url.hasSuffix("/issues/0") }!.isFinished)
        _ = leadID
    }

    /// The current catalog lists the new parameters for new threads, and describes the result.
    func testTheCatalogDescribesTheNewParametersAndResult() throws {
        let tools = Dictionary(Coordinator.goalTools.map { (string($0["name"]), $0) }, uniquingKeysWith: { a, _ in a })
        let update = try XCTUnwrap(tools["ymux_update_goal"]), read = try XCTUnwrap(tools["ymux_read_goal"])
        let updateProps = try XCTUnwrap((update["inputSchema"] as? Object)?["properties"] as? Object)
        XCTAssertNotNil(updateProps["finish_artifacts"]); XCTAssertNotNil(updateProps["unfinish_artifacts"])
        XCTAssertNotNil(((read["inputSchema"] as? Object)?["properties"] as? Object)?["include_finished_artifacts"])
        // The details are on the parameters, so the description stays under Claude's limit (#182).
        XCTAssertFalse(string(update["description"]).contains("plus artifacts when you changed them"))
        XCTAssertLessThanOrEqual(string(update["description"]).utf16.count, 3781, "no longer than before #315/#316, leaving room for other parameters")
        let text = string(update["description"]) + updateProps.values.map { string(($0 as? Object)?["description"]) }.joined(separator: "\n")
        for key in ["changed_artifacts", "removed_artifacts", "unmatched_artifacts", "artifact_count", "finished_artifact_count", "include_finished_artifacts", "remove_artifacts names them"] { XCTAssertTrue(text.contains(key), key) }
        XCTAssertTrue(string(read["description"]).contains("include_finished_artifacts"))
        XCTAssertTrue(Coordinator.dynamicTools(for: c_lead()).contains { string($0["name"]) == "ymux_update_goal" && (($0["inputSchema"] as? Object)?["properties"] as? Object)?["finish_artifacts"] != nil })
    }
    private func c_lead() -> Session { var s = Session(projectID: "p", title: "Lead", workspace: "/tmp", manager: true); s.coordinatorGoalID = "g"; return s }

    // MARK: Host API

    /// The flag crosses the host API both ways; a host or client without it reads as "current".
    func testTheFinishedFlagCrossesTheHostAPI() throws {
        let (c, _, lead, _) = try fixture(artifacts: 2)
        _ = try update(c, lead, ["finish_artifacts": ["https://github.com/o/r/issues/1"]])
        let feed = HostWorkspaceFeed(model: c)
        let wire = try HostJSON.decoder().decode(HostAPI.Workspace.self, from: HostJSON.encoder().encode(feed.workspace()))
        XCTAssertEqual(wire.goals.first?.artifacts.map { $0.finishedAt != nil }, [false, true])
        let view = HostWorkspaceMapping.view(wire, discussions: [:], settings: Settings(), connected: true, offline: nil)
        XCTAssertEqual(view.state.goals?.first?.artifacts?.map(\.isFinished), [false, true])
        let sent = try XCTUnwrap(c.state.goals![0].artifacts![1].finishedAt), received = try XCTUnwrap(view.state.goals?.first?.artifacts?[1].finishedAt)
        XCTAssertEqual(received.timeIntervalSince1970, sent.timeIntervalSince1970, accuracy: 0.001)
        // An older host's artifact has no finishedAt; an older client ignores the key.
        let older = try HostJSON.decoder().decode(HostAPI.WorkspaceArtifact.self, from: Data(#"{"title":"Old","url":"https://example.com/old"}"#.utf8))
        XCTAssertNil(older.finishedAt)
        struct OldClientArtifact: Decodable { let title: String; let url: String }
        let encoded = try HostJSON.encoder().encode(wire.goals[0].artifacts[1])
        XCTAssertEqual(try HostJSON.decoder().decode(OldClientArtifact.self, from: encoded).url, "https://github.com/o/r/issues/1")
        XCTAssertTrue(HostAPI.features.contains("artifacts.finished"))
        XCTAssertTrue(HostService(model: c, hostName: "t", ymuxVersion: "1").features.contains(HostAPI.Feature.artifactsFinished.rawValue))
    }
}
