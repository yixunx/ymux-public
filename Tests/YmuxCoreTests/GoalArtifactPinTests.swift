import Foundation
import XCTest
@testable import YmuxCore
import YmuxProtocol

@MainActor final class GoalArtifactPinTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = [] }

    private func fixture() throws -> (Coordinator, Session, Goal) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-artifact-pin-" + UUID().uuidString)
        roots.append(root)
        let c = try Coordinator(directory: root)
        var lead = Session(projectID: "meta", title: "Lead", workspace: root.path, manager: true); lead.threadID = "lead"
        c.state.sessions = [lead]
        let items = (0..<4).map { ["title": "Link \($0)", "url": "https://example.com/\($0)", "description": "Report \($0)"] }
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Fixture", "artifacts": items])
        return (c, lead, goal)
    }

    func testPinOrderIncludesFinishedAndUsesListOrderForTies() {
        var entries = (0..<5).map { GoalArtifact(title: "Link \($0)", url: "https://example.com/\($0)") }
        let early = Date(timeIntervalSince1970: 10), late = Date(timeIntervalSince1970: 20)
        entries[0].pinnedAt = late
        entries[1].pinnedAt = early
        entries[1].finishedAt = late
        entries[2].pinnedAt = late
        entries[4].finishedAt = late
        XCTAssertEqual(GoalArtifact.pinned(entries), [entries[2], entries[0], entries[1]])
        XCTAssertEqual(GoalArtifact.finished(entries.filter { !$0.isPinned }), [entries[4]])
        XCTAssertEqual(GoalArtifact.sections(entries.filter { !$0.isPinned && !$0.isFinished }).flatMap(\.artifacts), [entries[3]])
    }

    func testUserPinAndUnpinPersistAndEditKeepsPin() throws {
        let (c, _, goal) = try fixture()
        let artifact = try XCTUnwrap(goal.artifacts?.first)
        try c.setGoalArtifactPinned(goal.id, artifactID: artifact.id, pinned: true, expectedRevision: goal.revision)
        let pinned = try XCTUnwrap(c.state.goals?.first?.artifacts?.first)
        XCTAssertNotNil(pinned.pinnedAt)
        XCTAssertEqual(pinned.addedAt, artifact.addedAt)
        XCTAssertEqual(pinned.updatedAt, artifact.updatedAt)
        let revision = goal.revision + 1
        XCTAssertThrowsError(try c.setGoalArtifactPinned(goal.id, artifactID: artifact.id, pinned: false, expectedRevision: goal.revision))
        try c.setGoalArtifactPinned(goal.id, artifactID: artifact.id, pinned: true, expectedRevision: revision)
        XCTAssertEqual(c.state.goals?.first?.revision, revision)
        try c.editGoalArtifact(goal.id, artifactID: artifact.id, title: "Revised report", link: "https://example.com/revised", detail: "Revised", expectedRevision: revision)
        let store = c.directory.appendingPathComponent("ymux.sqlite")
        let saved = try XCTUnwrap(Store.readOnlySnapshot(store).goals?.first?.artifacts?.first)
        XCTAssertEqual(saved.pinnedAt, pinned.pinnedAt)
        try c.setGoalArtifactPinned(goal.id, artifactID: saved.id, pinned: false, expectedRevision: revision + 1)
        XCTAssertNil(try Store.readOnlySnapshot(store).goals?.first?.artifacts?.first?.pinnedAt)
    }

    func testAgentPinToolSchemaUpdatesAndEchoesPinByURLOrWorktree() async throws {
        let (c, lead, goal) = try fixture()
        let link = try XCTUnwrap(goal.artifacts?.first?.url)
        let worktree = GoalArtifact(title: "Checkout", worktree: c.directory.appendingPathComponent("checkout").path)
        c.state.goals?[0].artifacts?.append(worktree)
        let tool = try XCTUnwrap(Coordinator.goalTools.first { $0["name"] as? String == "ymux_update_goal" })
        let properties = try XCTUnwrap((tool["inputSchema"] as? Object)?["properties"] as? Object)
        for name in ["pin_artifacts", "unpin_artifacts"] {
            XCTAssertTrue(((properties[name] as? Object)?["description"] as? String)?.contains("only when the user asks") == true)
            XCTAssertTrue(Coordinator.goalOwnerInstructions.contains(name))
        }
        func args(_ extra: Object) -> Object {
            extra.merging(["goal_id": goal.id, "expected_revision": c.state.goals![0].revision]) { $1 }
        }
        let response = await c.executeTool(id: "pin", params: ["threadId": lead.threadID, "callId": UUID().uuidString, "tool": "ymux_update_goal",
            "arguments": args(["pin_artifacts": [link, worktree.worktree!, "https://example.com/missing"]])])
        let text = string((response["contentItems"] as? [Object])?.first?["text"])
        XCTAssertEqual(response["success"] as? Bool, true, text)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
        let changed = try XCTUnwrap(result["changed_artifacts"] as? [Object])
        XCTAssertEqual(changed.count, 2)
        XCTAssertTrue(changed.allSatisfy { $0["pinned_at"] is String })
        XCTAssertEqual(result["unmatched_artifacts"] as? [String], ["https://example.com/missing"])
        let originalPins = try XCTUnwrap(c.state.goals?.first?.artifacts?.map(\.pinnedAt))
        _ = try c.goalTool("ymux_update_goal", managerID: lead.id, args: args(["add_artifacts": [["title": "Renamed", "url": link]], "pin_artifacts": [link]]))
        XCTAssertEqual(c.state.goals?.first?.artifacts?.map(\.pinnedAt), originalPins)
        XCTAssertThrowsError(try c.goalTool("ymux_update_goal", managerID: lead.id, args: args(["pin_artifacts": [link], "unpin_artifacts": [link]])))
        XCTAssertThrowsError(try c.goalTool("ymux_update_goal", managerID: lead.id, args: args(["unpin_artifacts": link])))
        _ = try c.goalTool("ymux_update_goal", managerID: lead.id, args: args(["unpin_artifacts": [link]]))
        XCTAssertNil(c.state.goals?.first?.artifacts?.first?.pinnedAt)
        let read = try XCTUnwrap(c.goalTool("ymux_read_goal", managerID: lead.id, args: ["goal_id": goal.id]) as? Object)
        XCTAssertEqual((read["artifacts"] as? [Object])?.filter { $0["pinned_at"] != nil }.count, 1)
    }

    func testRemoveAndUndoRestoresOriginalPositionAndPinWithConcurrentChanges() throws {
        let (c, lead, goal) = try fixture()
        let entries = try XCTUnwrap(goal.artifacts)
        let link = entries[1].id
        let pinnedGoal = try c.updateGoal(managerID: lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision, "pin_artifacts": [link], "finish_artifacts": [link]])
        let expected = try XCTUnwrap(pinnedGoal.artifacts?[1])
        let token = try c.removeGoalArtifact(goal.id, artifactID: link, expectedRevision: pinnedGoal.revision)
        XCTAssertEqual(c.state.goals?.first?.artifacts?.map(\.id), [entries[0].id, entries[2].id, entries[3].id])
        let edited = try c.updateGoal(managerID: lead.id, args: ["goal_id": goal.id, "expected_revision": pinnedGoal.revision + 1, "add_artifacts": [["title": "New", "url": "https://example.com/new"]]])
        try c.undoGoalArtifactRemoval(goal.id, token: token)
        XCTAssertEqual(c.state.goals?.first?.artifacts?.map(\.id), entries.map(\.id) + ["https://example.com/new"])
        XCTAssertEqual(c.state.goals?.first?.artifacts?[1], expected)
        XCTAssertEqual(c.state.goals?.first?.revision, edited.revision + 1)
        XCTAssertThrowsError(try c.undoGoalArtifactRemoval(goal.id, token: token))
    }

    func testUndoTokenExpiresAndCannotOverwriteAnAgentReadd() throws {
        let (c, lead, goal) = try fixture()
        let link = try XCTUnwrap(goal.artifacts?.first?.id)
        let now = Date()
        let token = try c.removeGoalArtifact(goal.id, artifactID: link, expectedRevision: goal.revision, now: now)
        XCTAssertThrowsError(try c.undoGoalArtifactRemoval("other-goal", token: token, now: now))
        let edited = try c.updateGoal(managerID: lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision + 1, "add_artifacts": [["title": "New title", "url": link]]])
        XCTAssertThrowsError(try c.undoGoalArtifactRemoval(goal.id, token: token, now: now))
        XCTAssertEqual(c.state.goals?.first?.artifacts?.last?.title, "New title")
        let laterToken = try c.removeGoalArtifact(goal.id, artifactID: link, expectedRevision: edited.revision, now: now)
        XCTAssertThrowsError(try c.undoGoalArtifactRemoval(goal.id, token: laterToken, now: now.addingTimeInterval(31)))
        XCTAssertFalse(c.state.goals?.first?.artifacts?.contains { $0.id == link } ?? true)
    }

    func testRemoveFromListAndUndoLeaveWorktreeAndLocalFileOnDisk() throws {
        let (c, lead, goal) = try fixture()
        let repo = c.directory.appendingPathComponent("repo"), checkout = c.directory.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        _ = try GoalMoveGit.run(repo.path, ["init", "-q"])
        _ = try GoalMoveGit.run(repo.path, ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "commit", "-qm", "Initial", "--allow-empty"])
        _ = try GoalMoveGit.run(repo.path, ["worktree", "add", "-qb", "fixture", checkout.path])
        let file = checkout.appendingPathComponent("report.txt")
        try "Uncommitted fixture".write(to: file, atomically: true, encoding: .utf8)
        let updated = try c.updateGoal(managerID: lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision, "add_artifacts": [
            ["title": "Checkout", "worktree": checkout.path], ["title": "Report", "path": file.path]
        ]])
        let before = try XCTUnwrap(updated.artifacts)
        let worktree = try XCTUnwrap(before.first { $0.worktree != nil })
        let fileArtifact = try XCTUnwrap(before.first { $0.kind == .file })
        let worktreeToken = try c.removeGoalArtifact(goal.id, artifactID: worktree.id, expectedRevision: updated.revision)
        let fileToken = try c.removeGoalArtifact(goal.id, artifactID: fileArtifact.id, expectedRevision: updated.revision + 1)
        XCTAssertEqual(try GitWorktree.validated(checkout.path), worktree.worktree)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Uncommitted fixture")
        XCTAssertEqual(c.state.goals?.first?.artifacts?.count, before.count - 2)
        try c.undoGoalArtifactRemoval(goal.id, token: fileToken)
        try c.undoGoalArtifactRemoval(goal.id, token: worktreeToken)
        XCTAssertEqual(c.state.goals?.first?.artifacts, before)
    }

    func testOldArtifactPayloadsDecodeAndOldReaderIgnoresPin() throws {
        struct LegacyArtifact: Decodable { let title: String; let url: String }
        let data = Data(#"{"title":"Old","url":"https://example.com/old"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(GoalArtifact.self, from: data).pinnedAt)
        XCTAssertNil(try HostJSON.decoder().decode(HostAPI.Artifact.self, from: data).pinnedAt)
        XCTAssertNil(try HostJSON.decoder().decode(HostAPI.WorkspaceArtifact.self, from: data).pinnedAt)
        let encoded = try HostJSON.encoder().encode(HostAPI.WorkspaceArtifact(title: "New", url: "https://example.com/new", detail: nil, worktree: nil, updatedAt: nil, addedAt: nil, pinnedAt: Date()))
        XCTAssertNotNil(try HostJSON.decoder().decode(HostAPI.WorkspaceArtifact.self, from: encoded).pinnedAt)
        XCTAssertEqual(try HostJSON.decoder().decode(LegacyArtifact.self, from: encoded).title, "New")
    }
}
