import XCTest
@testable import YmuxCore

/// #438: a revision sends only what changed. It may leave out summary, least_certain and
/// not_verified, and a step continued with only previous_step keeps everything else, while
/// the save still checks that every changed line is in exactly one step.
final class ReviewRevisionDeltaTests: XCTestCase {
    @MainActor func testARevisionKeepsWhatItLeavesOutAndStillChecksEveryLine() async throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-delta-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Drafts"])
        func diffTool() async throws -> Object {
            try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]) as! Object
        }
        func save(_ args: Object) async throws -> Object {
            var all: Object = ["goal_id": goal.id, "worktree": repo.root.path, "base": base]
            for (key, value) in args { all[key] = value }
            return try await c.reviewTool("ymux_save_review_guide", manager: lead, args: all) as! Object
        }
        let first = try await diffTool()
        XCTAssertTrue(string(first["next"]).contains("summary, least_certain, not_verified"), "a first version sends everything")
        let diff = try review.diff(base: base, head: head)
        let store = diff.files.first { $0.path == "Sources/Store.swift" }!.units.map { "U\($0)" }
        let rest = diff.units.map(\.label).filter { !store.contains($0) }
        let chart = dir.appendingPathComponent("chart.png")
        try ReviewContentStepTests.png.write(to: chart)
        let diagram: Object = ["nodes": [["id": "store", "label": "Store", "kind": "changed", "step": 1]]]
        let v1Args: Object = ["head": head, "title": "Drafts survive Esc", "summary": "Drafts survive Esc.\n\n![chart](\(chart.path))", "least_certain": "Unicode", "not_verified": "Nothing",
                              "steps": [["title": "Save the draft first", "explanation": "**Before** … **After** …", "units": store, "context": [["file": "README.md", "start": 1, "end": 1]],
                                         "collapse": [["ref": store[0], "reason": "mechanical"]], "diagram": diagram],
                                        ["title": "Everything else", "explanation": "Rest.", "units": rest]]]
        _ = try await save(v1Args)
        let guideID = try XCTUnwrap(c.state.goals?.first?.reviewGuides?.first?.id)
        let v1 = try XCTUnwrap(c.reviewGuide(guideID)?.latest)
        XCTAssertTrue(v1.summary.contains("ymux-media:"), v1.summary)

        // The fix for a comment: a new change in Store.swift, which no step holds yet.
        var lines = try String(contentsOf: repo.path("Sources/Store.swift"), encoding: .utf8).components(separatedBy: "\n")
        lines.insert("store trimmed first", at: 20)
        try repo.write("Sources/Store.swift", lines.joined(separator: "\n"))
        let head2 = try repo.commit("Trim first")
        let second = try await diffTool()
        let next = string(second["next"])
        XCTAssertTrue(next.contains("revises: 1") && next.contains("{\"previous_step\": k}") && next.contains("Leave out summary, least_certain and not_verified"), next)
        let unassigned = try XCTUnwrap((second["latest_guide"] as? Object)?["unassigned_units"] as? [String])
        XCTAssertFalse(unassigned.isEmpty)

        // Continuing every step with only previous_step still leaves the new lines out: rejected.
        do {
            _ = try await save(["head": head2, "revises": 1, "steps": [["previous_step": 1], ["previous_step": 2]]])
            XCTFail("the new change is in no step")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Changed lines in no step"), error.localizedDescription) }
        XCTAssertEqual(c.reviewGuide(guideID)?.versions.count, 1)

        // Only what changed: the new units and a revision note.
        let saved = try await save(["head": head2, "revises": 1, "steps": [["previous_step": 1, "units": unassigned, "revision_note": "Trims first, as you asked"], ["previous_step": 2]]])
        XCTAssertEqual(saved["kept"] as? String, "summary, least_certain, not_verified from version 1")
        XCTAssertEqual(saved["title"] as? String, "Drafts survive Esc (kept from an earlier version)")
        let v2 = try XCTUnwrap(c.reviewGuide(guideID)?.latest)
        XCTAssertEqual(v2.number, 2)
        XCTAssertEqual(v2.summary, v1.summary, "the summary and its picture carry over"); XCTAssertEqual(v2.leastCertain, "Unicode"); XCTAssertEqual(v2.notVerified, "Nothing")
        XCTAssertEqual(v2.steps.map(\.id), v1.steps.map(\.id))
        XCTAssertEqual(v2.steps.map(\.title), v1.steps.map(\.title)); XCTAssertEqual(v2.steps.map(\.explanation), v1.steps.map(\.explanation))
        XCTAssertEqual(v2.steps[0].context.first?.lines, ["# Readme"])
        XCTAssertNotNil(v2.steps[0].diagram); XCTAssertEqual(v2.steps[0].collapsed?.first?.reason, "mechanical")
        XCTAssertEqual(v2.steps[0].revisionNote, "Trims first, as you asked"); XCTAssertNil(v2.steps[1].revisionNote)
        XCTAssertFalse((saved["warnings"] as? [String] ?? []).contains { $0.contains("least_certain") || $0.contains("not_verified") }, "\(saved["warnings"] ?? "")")
        // The new units are in step 1 and nothing is unassigned.
        let third = try await diffTool()
        XCTAssertEqual((third["latest_guide"] as? Object)?["unassigned_units"] as? [String], [])

        // A field that changed replaces only itself; an empty one is empty, with its warning.
        let changed = try await save(["head": head2, "revises": 2, "least_certain": "Whitespace-only drafts", "not_verified": "", "steps": [["previous_step": 1], ["previous_step": 2]]])
        XCTAssertEqual(changed["kept"] as? String, "summary from version 2")
        let v3 = try XCTUnwrap(c.reviewGuide(guideID)?.latest)
        XCTAssertEqual(v3.summary, v1.summary); XCTAssertEqual(v3.leastCertain, "Whitespace-only drafts"); XCTAssertEqual(v3.notVerified, "")
        XCTAssertTrue((changed["warnings"] as? [String] ?? []).contains { $0.hasPrefix("not_verified is empty") })
        // Sending everything still works, and reports nothing kept.
        let full = try await save(["head": head2, "revises": 3, "summary": "s", "least_certain": "l", "not_verified": "n", "steps": [["previous_step": 1], ["previous_step": 2]]])
        XCTAssertNil(full["kept"]); XCTAssertEqual(c.reviewGuide(guideID)?.latest?.summary, "s")

        // A rewrite has nothing to keep: it needs a summary.
        do {
            _ = try await save(["head": head2, "steps": [["title": "All", "explanation": "x", "units": (try review.diff(base: base, head: head2)).units.map(\.label)]]])
            XCTFail("a rewrite without a summary")
        } catch { XCTAssertTrue(error.localizedDescription.contains("summary is empty"), error.localizedDescription) }
    }

    /// The reply's result is short, and asks for a revision only when the reply names a commit.
    @MainActor func testTheReplyResultAsksForARevisionOnlyAfterACommit() async throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-delta-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Drafts"])
        _ = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"])
        let units = try review.diff(base: base, head: head).units.map(\.label)
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": base, "head": head,
                                                                                            "summary": "s", "least_certain": "l", "not_verified": "n", "steps": [["title": "All", "explanation": "x", "units": units]]]) as! Object
        let guideID = string(saved["guide_id"]), step = try XCTUnwrap(c.reviewGuide(guideID)?.latest?.steps.first?.id)
        let comment = try await c.postReviewComment(guideID: guideID, version: 1, stepID: step, anchor: nil, text: "Why?")
        let plain = try await c.reviewTool("ymux_reply_review_comment", manager: lead, args: ["comment_id": comment.id, "text": "Because.", "asks_user": false]) as! Object
        XCTAssertTrue(string(plain["note"]).contains("If you changed code for it, commit it"), string(plain["note"]))
        XCTAssertFalse(string(plain["note"]).contains("revision"), string(plain["note"]))
        let fixed = try await c.reviewTool("ymux_reply_review_comment", manager: lead, args: ["comment_id": comment.id, "text": "Fixed.", "commit": "HEAD", "asks_user": false]) as! Object
        XCTAssertTrue(string(fixed["note"]).contains("save one revision for all of them"), string(fixed["note"]))
        XCTAssertLessThan(string(fixed["note"]).count, 300, "it comes back for every reply")
    }

    /// The schema no longer requires the summary's fields, and says a revision keeps them.
    @MainActor func testTheSaveToolDescribesWhatARevisionKeeps() throws {
        let tool = try XCTUnwrap(Coordinator.goalTools.first { string($0["name"]) == "ymux_save_review_guide" })
        let required = ((tool["inputSchema"] as? Object)?["required"] as? [String]) ?? []
        XCTAssertEqual(required, ["goal_id", "worktree", "base", "head", "steps"])
        XCTAssertTrue(string(tool["description"]).contains("which keeps the previous version's when you leave them out"))
        XCTAssertTrue(ReviewWritingGuide.text.contains("A revision sends only what changed"))
    }
}
