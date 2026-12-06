import XCTest
@testable import YmuxCore

/// #194: the page keeps the version it shows while the lead commits fixes, and
/// a new version keeps viewed marks on steps whose code didn't change.
final class ReviewVersionPinTests: XCTestCase {
    @MainActor func testNewVersionsKeepViewedMarksOnUnchangedCode() async throws {
        let (repo, review, _, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-pin-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Drafts"])

        func diffTool() async throws -> Object {
            try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]) as! Object
        }
        func save(_ listing: Object, _ steps: [Object], revises: Int? = nil) async throws -> Object {
            var args: Object = ["goal_id": goal.id, "worktree": repo.root.path, "base": string(listing["base"]), "head": string(listing["head"]),
                                "summary": "Drafts survive Esc", "least_certain": "Unicode", "not_verified": "Nothing", "steps": steps]
            if let revises { args["revises"] = revises }
            return try await c.reviewTool("ymux_save_review_guide", manager: lead, args: args) as! Object
        }
        func page(_ id: String, _ version: Int? = nil) -> ReviewPresentation {
            let guide = c.reviewGuide(id)!
            return ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: version))
        }

        // v1: the first Store.swift edit, then everything else. The reviewer views both steps.
        let first = try await diffTool()
        let units = first["units"] as! Int
        let edit = try review.diff(base: string(first["base"]), head: head).files.first { $0.path == "Sources/Store.swift" }!.units[0]
        let rest = (1...units).filter { $0 != edit }.map { "U\($0)" }
        let v1 = try await save(first, [["title": "Save the draft before Esc clears it", "explanation": "Store first.", "units": ["U\(edit)"]],
                                        ["title": "Everything else", "explanation": "Rest.", "units": rest]])
        let id = string(v1["guide_id"])
        for step in page(id).steps { try c.setReviewStepViewed(guideID: id, stepID: step.step.id, fingerprint: step.fingerprint) }
        XCTAssertEqual(page(id).viewedCount, 2)

        // v2 rewrites the guide (new step IDs) with new wording for the same code: both steps stay viewed.
        let v2 = try await save(try await diffTool(), [["title": "Store the draft first", "explanation": "Reworded.", "units": ["U\(edit)"]],
                                                     ["title": "The rest of the change", "explanation": "Also reworded.", "units": rest]])
        XCTAssertEqual(v2["version"] as? Int, 2)
        let rewritten = page(id)
        XCTAssertEqual(rewritten.version.number, 2)
        XCTAssertNotEqual(rewritten.steps[0].step.id, c.reviewGuide(id)!.version(1)!.steps[0].id, "a rewrite has new step IDs")
        XCTAssertEqual(rewritten.steps.map(\.viewed), [true, true])
        XCTAssertEqual(page(id, 1).steps.map(\.viewed), [true, true], "and v1 still shows them viewed")

        // The lead commits a fix to step 1's code. The latest version's page stays at its own head and says it's behind.
        var store = (1...40).map { "store \($0)" }
        store[4] = "store 5 changed twice"; store.insert("store inserted", at: 5)
        store[30] = "store 31 <script>alert(1)</script>"
        try repo.write("Sources/Store.swift", store.joined(separator: "\n") + "\n")
        let fix = try repo.commit("Fix for the comment")
        let behind = page(id)
        XCTAssertEqual(behind.source.head, c.reviewGuide(id)!.latest!.head)
        XCTAssertEqual(behind.source.checkoutHead, fix)
        XCTAssertEqual(behind.source.commitsSince, 1)
        XCTAssertTrue(behind.behind); XCTAssertFalse(behind.drifted)
        XCTAssertEqual(behind.steps.map(\.viewed), [true, true], "nothing in the page the reviewer is reading changes")
        XCTAssertTrue(behind.assignment.unassigned.isEmpty)

        // When the reviewer asks, the lead revises: step 1's code changed, so only step 1 needs viewing again.
        let third = try await diffTool()
        let changed = try XCTUnwrap(string(third["unit_map"]).components(separatedBy: "\n").first { $0.contains("[unassigned]") }?.split(separator: " ").first.map(String.init))
        _ = try await save(third, [["previous_step": 1, "units": [changed], "revision_note": "Changed twice, as you asked"], ["previous_step": 2]], revises: 2)
        let revised = page(id)
        XCTAssertEqual(revised.version.number, 3)
        XCTAssertEqual(revised.steps.map(\.viewed), [false, true])
        XCTAssertTrue(revised.steps[0].changed, "step 1 shows as changed since viewed")
        XCTAssertFalse(revised.behind)
    }

    /// Marks saved before #194 covered the step's title and explanation too; they still count.
    func testMarksFromBeforeStillCount() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("All of it", diff.units.map(\.label))]), diff)
        let step = saved.steps[0]
        let legacy = ReviewGuides.legacyFingerprint(step, diff: diff)
        XCTAssertNotEqual(legacy, ReviewGuides.fingerprint(step, diff: diff))
        XCTAssertTrue(ReviewGuides.isViewed(legacy, step, diff: diff))
        XCTAssertTrue(ReviewGuides.isViewed(ReviewGuides.fingerprint(step, diff: diff), step, diff: diff))
        var reworded = step; reworded.explanation = "Something else"
        XCTAssertTrue(ReviewGuides.isViewed(ReviewGuides.fingerprint(step, diff: diff), reworded, diff: diff), "rewording alone keeps a new mark")
        XCTAssertFalse(ReviewGuides.isViewed(legacy, reworded, diff: diff), "an old mark is the old rule")
        XCTAssertFalse(ReviewGuides.isViewed(nil, step, diff: diff))
    }
}
