import XCTest
@testable import YmuxCore

/// #448: the review counts changed lines in tests apart from code. ymux decides by path and
/// Rust's #[cfg(test)]; the lead corrects it with test_code, and its marks carry to revisions.
final class ReviewTestCodeTests: XCTestCase {
    func testTestPathsFollowCommonConventions() {
        let tests = ["Tests/YmuxCoreTests/ReviewTests.swift", "ios/YmuxUITests/FlowTests.swift", "test/unit/a.js", "src/__tests__/a.tsx", "spec/models/user_spec.rb",
                     "pkg/store/store_test.go", "pkg/store/testdata/input.json", "tools/test_parser.py", "tools/parser_test.py", "app/conftest.py",
                     "web/src/button.test.ts", "web/src/button.spec.jsx", "src/test/java/com/x/FooTest.java", "Sources/FooTests.swift", "crate/tests/integration.rs",
                     "crate/src/parser/tests.rs", "lib/a_unittest.cc", "App.Tests/Thing.cs", "scripts/tests/test_release.py", "e2e/login.ts", "web/__snapshots__/a.snap"]
        for path in tests { XCTAssertTrue(ReviewTestCode.isTestPath(path), path) }
        let code = ["Sources/YmuxCore/ReviewTestCode.swift", "src/latest.rs", "src/contest/main.go", "docs/testing.md", "src/lib.rs", "README.md",
                    "pkg/attest/verify.go", "web/src/testimonials.tsx", "Sources/Spectrum.swift"]
        for path in code { XCTAssertFalse(ReviewTestCode.isTestPath(path), path) }
    }

    func testRustInlineTestsAreTheItemsUnderCfgTest() {
        let file = ["use std::fmt;", "", "pub fn add(a: i32, b: i32) -> i32 {", "    a + b", "}", "",
                    "#[cfg(test)]", "use proptest::prelude::*;", "",
                    "#[cfg(test)]", "#[allow(unused)]", "mod tests {", "    use super::*;", "", "    #[test]", "    fn adds() {", "        assert_eq!(add(1, 2), 3);", "    }", "}",
                    "", "pub fn after() {}"]
        XCTAssertEqual(ReviewTestCode.inlineRanges(path: "src/lib.rs", lines: file), [7...8, 10...19])
        // Nested in a module, at its indentation; CRLF lines too.
        let nested = ["mod inner {", "    pub fn f() {}", "", "    #[cfg(test)]", "    mod tests {", "        #[test]", "        fn t() {}", "    }", "}"].map { $0 + "\r" }
        XCTAssertEqual(ReviewTestCode.inlineRanges(path: "src/inner.rs", lines: nested), [4...8])
        XCTAssertEqual(ReviewTestCode.inlineRanges(path: "src/only_tests.rs", lines: ["#![cfg(test)]", "use super::*;", "fn t() {}"]), [1...3])
        // No closing brace at the item's indentation: not guessed.
        XCTAssertEqual(ReviewTestCode.inlineRanges(path: "src/odd.rs", lines: ["#[cfg(test)]", "mod tests { fn t() {}", "  }"]), [])
        // Only Rust.
        XCTAssertEqual(ReviewTestCode.inlineRanges(path: "src/lib.swift", lines: file), [])
    }

    /// A Rust crate: a fix with a new inline test, a new integration test and a new helper.
    static func crate() throws -> (ReviewFixture, ReviewRepository, String, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-tests-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = ReviewFixture(root: root)
        try repo.git(["init", "-q", "-b", "main"])
        let lib = ["pub fn add(a: i32, b: i32) -> i32 {", "    a + b", "}", "", "#[cfg(test)]", "mod tests {", "    use super::*;", "", "    #[test]", "    fn adds() {", "        assert_eq!(add(1, 2), 3);", "    }", "}"]
        try repo.write("src/lib.rs", lib.joined(separator: "\n") + "\n")
        try repo.commit("base")
        try repo.git(["checkout", "-q", "-b", "feature"])
        var changed = lib
        changed[1] = "    a.wrapping_add(b)"
        changed.insert(contentsOf: ["", "    #[test]", "    fn wraps() {", "        assert_eq!(add(i32::MAX, 1), i32::MIN);", "    }"], at: 12)
        try repo.write("src/lib.rs", changed.joined(separator: "\n") + "\n")
        try repo.write("tests/integration.rs", "#[test]\nfn it() {}\n// end\n")
        try repo.write("src/fixtures.rs", "pub fn sample() -> i32 {\n    7 }\n")
        let head = try repo.commit("Wrap on overflow")
        let review = try ReviewRepository.open(repo.root.path)
        return (repo, review, try review.mergeBase(review.commit("main"), head), head)
    }

    func testTheSplitCountsInlineTestsByLineAndFilesByPath() throws {
        let (repo, review, base, head) = try Self.crate(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let files = try review.files(diff.files.map { (head, $0.path) })
        let split = ReviewTestCode.split(diff, contents: { files[head + ":" + $0] })
        XCTAssertEqual(split.code, ReviewLineCounts(added: 3, removed: 1))
        XCTAssertEqual(split.test, ReviewLineCounts(added: 8, removed: 0))
        XCTAssertEqual(split.total, ReviewLineCounts(added: diff.addedCount, removed: diff.removedCount))
        XCTAssertEqual(split.text, "code +3 −1 · tests +8 −0")
        let lib = try XCTUnwrap(diff.files.firstIndex { $0.path == "src/lib.rs" }), integration = try XCTUnwrap(diff.files.firstIndex { $0.path == "tests/integration.rs" })
        XCTAssertEqual(split.fileText(lib), "+6 −1 (tests +5 −0)")
        XCTAssertEqual(split.fileText(integration), "+3 −0 · tests")
        let inlineUnit = diff.files[lib].hunkUnits.last!
        XCTAssertEqual(split.testUnits[inlineUnit], true)
        XCTAssertNil(split.testUnits[diff.files[lib].hunkUnits.first!])
        // Without the file's content (past the page's budget) only paths count.
        XCTAssertEqual(ReviewTestCode.split(diff).test, ReviewLineCounts(added: 3, removed: 0))
        // No tests: the total, as before #448.
        var none = ReviewLineSplit(); none.code = ReviewLineCounts(added: 184, removed: 26)
        XCTAssertEqual(none.text, "+184 −26")
        XCTAssertTrue(none.detail.contains("none of them in tests"), none.detail)
    }

    @MainActor func testTheLeadsMarksOverrideDetectionAndCarryToRevisions() async throws {
        let (repo, review, base, head) = try Self.crate(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-testcode-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Overflow"])
        func diffTool(files: [String]? = nil) async throws -> Object {
            var args: Object = ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]
            if let files { args["files"] = files }
            return try await c.reviewTool("ymux_review_diff", manager: lead, args: args) as! Object
        }
        func save(_ args: Object) async throws -> Object {
            var all: Object = ["goal_id": goal.id, "worktree": repo.root.path, "base": base, "summary": "Wraps.", "least_certain": "-", "not_verified": "Nothing"]
            for (key, value) in args { all[key] = value }
            return try await c.reviewTool("ymux_save_review_guide", manager: lead, args: all) as! Object
        }
        let first = try await diffTool()
        XCTAssertEqual(first["test_lines"] as? [String: Int], ["added": 8, "removed": 0])
        let map = string(first["unit_map"])
        XCTAssertTrue(map.contains("### tests/integration.rs (added, +3 −0, test code)"), map)
        XCTAssertTrue(map.contains("[test]"), map)
        XCTAssertTrue(string(first["writing_guide"]).contains("## Test code"))
        let diff = try review.diff(base: base, head: head)
        let units = diff.units.map(\.label)
        let integration = "U\(diff.files.first { $0.path == "tests/integration.rs" }!.units[0])"
        func steps() -> [Object] { [["title": "Wrap on overflow", "explanation": "**Before** … **After** …", "units": units]] }

        // Bad marks reject the save with the rest of the list.
        do { _ = try await save(["head": head, "steps": steps(), "test_code": ["test": ["U1:1-2", "file:nope.rs"], "not_test": [integration]]]); XCTFail("bad marks") }
        catch {
            XCTAssertTrue(error.localizedDescription.contains("mark whole units"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("file:nope.rs doesn't name a changed file"), error.localizedDescription)
        }
        let v1 = try await save(["head": head, "title": "Wrap on overflow", "steps": steps(), "test_code": ["test": ["file:src/fixtures.rs"], "not_test": [integration]]])
        XCTAssertEqual(string(v1["changed_lines"]), "code +4 −1 · tests +7 −0 (with 2 test_code marks)")
        let guideID = string(v1["guide_id"])
        let marks = try XCTUnwrap(c.reviewGuide(guideID)?.latest?.testMarks)
        XCTAssertEqual(marks["file:src/fixtures.rs"], true)
        XCTAssertEqual(marks[diff.units[Int(integration.dropFirst())! - 1].key], false)

        // The page counts with the marks.
        let guide = try XCTUnwrap(c.reviewGuide(guideID))
        let p = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(p.lineSplit.text, "code +4 −1 · tests +7 −0")
        let summary = ReviewPage.summary(p)
        XCTAssertTrue(summary.contains("3 files, <span class=\"linecounts\" title=\"11 added and 1 removed lines: code +4 −1, tests +7 −0. Tests are files"), summary)
        XCTAssertTrue(summary.contains(">code +4 −1 · tests +7 −0</span>"), summary)
        let all = ReviewPage.allFiles(p, ReviewExpansion())
        XCTAssertTrue(all.contains("src/fixtures.rs <span class=\"muted\">+2 −0 · tests</span>"), all)
        XCTAssertTrue(all.contains("tests/integration.rs <span class=\"muted\">+3 −0</span>"), all)

        // A revision for a new commit sends no test_code: the marks carry over.
        try repo.write("src/lib.rs", "/// Adds, wrapping.\n" + (try String(contentsOf: repo.path("src/lib.rs"), encoding: .utf8)))
        let head2 = try repo.commit("Doc")
        let second = try await diffTool()
        XCTAssertEqual(second["test_lines"] as? [String: Int], ["added": 7, "removed": 0], "the map counts with version 1's marks")
        let diff2 = try review.diff(base: base, head: head2)
        let v2 = try await save(["head": head2, "revises": 1, "steps": [["previous_step": 1, "units": diff2.units.map(\.label)]]])
        XCTAssertEqual(string(v2["changed_lines"]), "code +5 −1 · tests +7 −0 (with 2 test_code marks)")
        XCTAssertEqual(c.reviewGuide(guideID)?.latest?.testMarks, marks, "unchanged units keep their keys and marks")

        // A later save adds or flips a mark without repeating the others (unit numbers are the new diff's).
        let v3 = try await save(["head": head2, "revises": 2, "steps": [["previous_step": 1]], "test_code": ["test": ["U\(diff2.files.first { $0.path == "tests/integration.rs" }!.units[0])"]]])
        XCTAssertEqual(string(v3["changed_lines"]), "code +2 −1 · tests +10 −0 (with 2 test_code marks)")
    }

    func testAVersionSavedBeforeHasNoMarksAndStillCounts() throws {
        let (repo, review, base, head) = try Self.crate(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("All", diff.units.map(\.label))]), diff)
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead")]
        // Stored before #448: no testMarks key.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(guide)) as? [String: Any])
        var versions = try XCTUnwrap(json["versions"] as? [[String: Any]])
        XCTAssertNil(versions[0]["testMarks"], "a version without marks doesn't write the key")
        versions[0].removeValue(forKey: "testMarks"); json["versions"] = versions
        let decoded = try JSONDecoder().decode(ReviewGuide.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.latest?.testMarks)
        let p = ReviewPresentation(guide: decoded, source: ReviewSource.load(decoded, version: nil))
        XCTAssertEqual(p.lineSplit.text, "code +3 −1 · tests +8 −0")
    }
}
