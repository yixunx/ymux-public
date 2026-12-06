import XCTest
@testable import YmuxCore

/// Guided reviews (#188): diff units, validation, carry-over, comments and the tools.
final class ReviewGuideTests: XCTestCase {
    // MARK: Diff units

    func testDiffIsCutIntoUnitsWithWholeFileUnitsForRenamesBinariesAndDeletions() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let paths = diff.files.map(\.path)
        XCTAssertEqual(Set(paths), ["Assets/icon.png", "Sources/Draft.swift", "Sources/Old.swift", "Sources/Renamed.swift", "Sources/Store.swift", "Tests/DraftTests.swift"])
        let store = diff.files.first { $0.path == "Sources/Store.swift" }!
        XCTAssertEqual(store.units.count, 2, "two separate edits are two units")
        let first = diff.unit(store.units[0])!
        XCTAssertEqual(first.lineCount, 3, "one removed line plus two added lines")
        XCTAssertEqual(diff.lines(of: first).map(\.removed), [true, false, false])
        let renamed = diff.files.first { $0.path == "Sources/Renamed.swift" }!
        XCTAssertEqual(renamed.status, .renamed); XCTAssertEqual(renamed.oldPath, "Sources/Moved.swift"); XCTAssertEqual(renamed.wholeReason, "renamed")
        XCTAssertTrue(diff.files.first { $0.path == "Assets/icon.png" }!.binary)
        XCTAssertEqual(diff.files.first { $0.path == "Assets/icon.png" }!.wholeReason, "binary file")
        let deleted = diff.files.first { $0.path == "Sources/Old.swift" }!
        XCTAssertEqual(deleted.status, .deleted); XCTAssertEqual(deleted.removedCount, 5); XCTAssertEqual(deleted.units.count, 1)
        XCTAssertEqual(diff.units.map(\.number), Array(1...diff.units.count))
        XCTAssertEqual(Set(diff.units.map(\.key)).count, diff.units.count, "keys are unique")
        // Rows put removed and added lines in place among unchanged lines.
        let rows = store.rows(newLines: try review.files([(head, store.path)])[head + ":" + store.path])
        XCTAssertEqual(rows.count, 43, "41 lines at head plus two removed lines")
        XCTAssertEqual(rows[4].kind, .removed); XCTAssertEqual(rows[4].oldLine, 5); XCTAssertEqual(rows[4].unitLine, 1)
        XCTAssertEqual(rows[5].kind, .added); XCTAssertEqual(rows[5].newLine, 5); XCTAssertEqual(rows[6].newLine, 6); XCTAssertEqual(rows[6].unitLine, 3)
        XCTAssertEqual(rows[7].kind, .context); XCTAssertEqual(rows[7].oldLine, 6); XCTAssertEqual(rows[7].newLine, 7)
    }

    func testUnitKeysSurviveEditsElsewhereAndLargeFilesAreOneUnit() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let before = try review.diff(base: base, head: head)
        // A new line at the top of Store.swift moves both edits down.
        let text = try String(contentsOf: repo.path("Sources/Store.swift"), encoding: .utf8)
        try repo.write("Sources/Store.swift", "header\n" + text)
        let next = try repo.commit("header")
        let after = try review.diff(base: base, head: next)
        let oldKeys = Set(before.units.map(\.key)), newKeys = Set(after.units.map(\.key))
        XCTAssertTrue(oldKeys.isSubset(of: newKeys), "unchanged units keep their keys when lines move")
        XCTAssertEqual(newKeys.subtracting(oldKeys).count, 1, "only the new edit is new")
        // A file with more changed lines than the limit is one whole-file unit.
        let parsed = try ReviewDiff.parse(try review.git(ReviewRepository.diffOptions + [base, next, "--"]), wholeFileLineLimit: 3)
        XCTAssertEqual(parsed.files.first { $0.path == "Sources/Draft.swift" }?.wholeReason, "large file (6 changed lines)")
    }

    func testParserHandlesQuotedPathsNoNewlineMarkersAndModeChanges() throws {
        let text = """
        diff --git "a/caf\\303\\251 x.txt" "b/caf\\303\\251 x.txt"
        index 1111111111111111111111111111111111111111..2222222222222222222222222222222222222222 100644
        --- "a/caf\\303\\251 x.txt"
        +++ "b/caf\\303\\251 x.txt"
        @@ -2 +2 @@
        -old
        \\ No newline at end of file
        +--- not a header
        \\ No newline at end of file
        diff --git a/run.sh b/run.sh
        old mode 100644
        new mode 100755
        """
        let diff = try ReviewDiff.parse(text)
        XCTAssertEqual(diff.files.map(\.path), ["café x.txt", "run.sh"])
        let hunk = diff.files[0].hunks[0]
        XCTAssertEqual(hunk.removed, ["old"]); XCTAssertEqual(hunk.added, ["--- not a header"])
        XCTAssertTrue(hunk.oldMissingNewline); XCTAssertTrue(hunk.newMissingNewline)
        XCTAssertEqual(diff.files[1].wholeReason, "mode change"); XCTAssertEqual(diff.units.count, 2)
    }

    // MARK: Parser regressions (#188 review F1, F2, F5)

    /// A repository where `crlf.txt` (CRLF) and `lines.txt` (two separate edits) change.
    private func lineEndingsRepository() throws -> (ReviewFixture, ReviewRepository, String, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-crlf-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = ReviewFixture(root: root)
        try repo.git(["init", "-q", "-b", "main"])
        try repo.git(["config", "core.autocrlf", "false"])
        try repo.write("lines.txt", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n")
        try repo.write("crlf.txt", "one\r\ntwo\r\nthree\r\n")
        let base = try repo.commit("base")
        try repo.write("lines.txt", "ONE\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nTEN\n")
        try repo.write("crlf.txt", "ONE\r\nTWO\r\nthree\r\n")
        let head = try repo.commit("head")
        return (repo, try ReviewRepository.open(root.path), base, head)
    }

    func testCRLFLinesKeepTheirCarriageReturnAndTheNextFileSurvives() throws {
        let (repo, review, base, head) = try lineEndingsRepository(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        XCTAssertEqual(diff.files.map(\.path), ["crlf.txt", "lines.txt"], "the file after a CRLF file isn't swallowed")
        let crlf = diff.files[0]
        XCTAssertEqual(crlf.hunks.flatMap(\.removed), ["one\r", "two\r"]); XCTAssertEqual(crlf.hunks.flatMap(\.added), ["ONE\r", "TWO\r"])
        XCTAssertEqual(diff.files[1].units.count, 2); XCTAssertEqual(diff.addedCount, 4); XCTAssertEqual(diff.removedCount, 4)
        let rows = crlf.rows(newLines: try review.files([(head, "crlf.txt")])[head + ":crlf.txt"])
        XCTAssertEqual(rows.map(\.text), ["one\r", "two\r", "ONE\r", "TWO\r", "three\r"])
        XCTAssertEqual(reviewLines("a\r\nb\r\n"), ["a\r", "b\r"])
        XCTAssertTrue(ReviewPage.row(rows[2], path: "crlf.txt", committed: true, focus: true, tag: nil).contains("ONE<span class=\"cr\""), "the page shows the CR rather than a line break")
    }

    func testInterHunkContextCannotHideChanges() throws {
        let (repo, review, base, head) = try lineEndingsRepository(); defer { try? FileManager.default.removeItem(at: repo.root) }
        try repo.git(["config", "diff.interHunkContext", "20"])
        let lines = try review.diff(base: base, head: head).files.first { $0.path == "lines.txt" }!
        XCTAssertEqual(lines.hunks.map(\.added), [["ONE"], ["TEN"]], "ymux pins --inter-hunk-context=0")
        // A hunk with unchanged lines inside (as that setting produces) is cut into runs.
        let fused = try ReviewDiff.parse("diff --git a/l b/l\n--- a/l\n+++ b/l\n@@ -1,10 +1,11 @@\n-one\n+ONE\n two\n three\n four\n five\n six\n seven\n+new\n eight\n nine\n-ten\n+TEN\n")
        XCTAssertEqual(fused.files[0].hunks.map { [$0.oldStart, $0.oldCount, $0.newStart, $0.newCount] }, [[1, 1, 1, 1], [7, 0, 8, 1], [10, 1, 11, 1]])
        XCTAssertEqual(fused.units.count, 3); XCTAssertEqual(fused.addedCount, 3); XCTAssertEqual(fused.removedCount, 2)
    }

    /// R1: a line whose content starts with a combining mark or variation selector.
    func testLinesStartingWithCombiningMarksParse() throws {
        let (repo, review, _, _) = try lineEndingsRepository(); defer { try? FileManager.default.removeItem(at: repo.root) }
        try repo.write("unicode.txt", "\u{0301}old\n\u{FE0F}keep\n\u{20DD}x\n")
        let base = try repo.commit("unicode base")
        try repo.write("unicode.txt", "\u{0301}new\n\u{FE0F}keep\n\u{20DD}y\n")
        let head = try repo.commit("unicode head")
        let file = try XCTUnwrap(try review.diff(base: base, head: head).files.first)
        XCTAssertEqual(file.hunks.flatMap(\.removed), ["\u{0301}old", "\u{20DD}x"]); XCTAssertEqual(file.hunks.flatMap(\.added), ["\u{0301}new", "\u{20DD}y"])
        // Context lines and no-newline markers next to such content.
        let fused = try ReviewDiff.parse("diff --git a/u b/u\n--- a/u\n+++ b/u\n@@ -1,3 +1,3 @@\n-\u{0301}a\n+\u{0301}b\n \u{FE0F}c\n-\u{0301}d\n\\ No newline at end of file\n+\u{0301}e\n\\ No newline at end of file\n")
        XCTAssertEqual(fused.files[0].hunks.map(\.added), [["\u{0301}b"], ["\u{0301}e"]])
        XCTAssertTrue(fused.files[0].hunks[1].oldMissingNewline && fused.files[0].hunks[1].newMissingNewline)
        // A file name that starts with a combining mark.
        try repo.write("\u{0301}name.txt", "a\n")
        try repo.git(["add", "-A"])
        XCTAssertEqual(try review.uncommitted().files.map(\.path), ["\u{0301}name.txt"])
        XCTAssertEqual(ReviewDiff.headerPath("a/\u{0301}n b/\u{0301}n"), "\u{0301}n")
    }

    func testTruncatedOrUnexpectedDiffOutputThrows() {
        for text in ["diff --git a/l b/l\n--- a/l\n+++ b/l\n@@ -1,2 +1,2 @@\n-a\n+b\n",
                     "diff --git a/l b/l\n--- a/l\n+++ b/l\n@@ -1 +1 @@\n-a\n+b\n+c\n",
                     "diff --git a/l b/l\n--- a/l\n+++ b/l\n@@ -1 +1 @@\n-a\n+b\ngarbage\n"] {
            XCTAssertThrowsError(try ReviewDiff.parse(text), text)
        }
    }

    func testPathsWithSpacesDropGitsHeaderTab() throws {
        let (repo, review, _, _) = try lineEndingsRepository(); defer { try? FileManager.default.removeItem(at: repo.root) }
        try repo.write("space name.txt", "new\n")
        try repo.git(["add", "space name.txt"])
        let raw = try review.git(ReviewRepository.diffOptions + ["HEAD", "--", "space name.txt"])
        XCTAssertTrue(raw.contains("+++ b/space name.txt\t"), "git's own header ends with a tab")
        XCTAssertEqual(try review.uncommitted().files.map(\.path), ["space name.txt"])
        XCTAssertEqual(ReviewDiff.prefixed("\"b/tab\\tend\"", "b/"), "tab\tend", "a quoted name keeps its own tab")
    }

    // MARK: Validation

    func testValidationRejectsUnknownDuplicateAndMissingLinesAndAcceptsSplitUnits() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let all = diff.units.map(\.label)
        XCTAssertNoThrow(try ReviewFixture.resolve(ReviewFixture.inputs([("Everything", all)]), diff))
        func message(_ steps: [ReviewStepInput]) -> String {
            do { _ = try ReviewFixture.resolve(steps, diff); return "" } catch { return error.localizedDescription }
        }
        let edit = "U\(diff.files.first { $0.path == "Sources/Store.swift" }!.units[0])"
        let others = all.filter { $0 != edit }
        XCTAssertTrue(message(ReviewFixture.inputs([("A", all + ["U99"])])).contains("unknown unit U99"))
        XCTAssertTrue(message(ReviewFixture.inputs([("A", all), ("B", [edit])])).contains("Assigned twice: \(edit)"))
        XCTAssertTrue(message(ReviewFixture.inputs([("A", others)])).contains("Changed lines in no step: \(edit) (all 3 lines)"))
        XCTAssertTrue(message(ReviewFixture.inputs([("A", [edit + ":1-2"] + others)])).contains("\(edit) line 3"))
        XCTAssertTrue(message(ReviewFixture.inputs([("A", [edit + ":2-9"] + others)])).contains("outside \(edit)'s 3 lines"))
        let renamed = diff.units.first { $0.wholeReason == "renamed" }!
        XCTAssertTrue(message(ReviewFixture.inputs([("A", all + [renamed.label + ":1-2"])])).contains("whole-file unit"))
        XCTAssertTrue(message(ReviewFixture.inputs([("A", ["nonsense"])])).contains("isn't a unit reference"))
        // One unit split across two steps, and a file reference.
        let rest = others.filter { $0 != diff.files.first { $0.path == "Tests/DraftTests.swift" }!.units.map { "U\($0)" }.first! }
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("Remove the old line", [edit + ":1"]), ("Add the new lines", [edit + ":2-3", "file:Tests/DraftTests.swift"] + rest)]), diff)
        let editUnit = diff.unit(Int(edit.dropFirst())!)!
        XCTAssertEqual(saved.steps[0].refs, [ReviewRef(unit: editUnit.key, start: 1, end: 1)])
        let assignment = ReviewGuides.assign(ReviewGuideVersion(number: 1, base: base, head: head, summary: "", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead"), to: diff)
        XCTAssertEqual(assignment.step(of: editUnit.number, line: 1), 0); XCTAssertEqual(assignment.step(of: editUnit.number, line: 3), 1)
        XCTAssertTrue(assignment.unassigned.isEmpty)
    }

    func testWarningsFlagCommonGuideProblems() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        // One step per file, titled with file names, tests last, no uncertainty notes.
        let perFile = diff.files.map { file in ReviewStepInput(title: (file.path as NSString).lastPathComponent, explanation: "x", units: file.units.map { "U\($0)" }) }
        let ordered = perFile.filter { !$0.title!.contains("Tests") } + perFile.filter { $0.title!.contains("Tests") }
        let warnings = try ReviewGuides.resolve(ordered, diff: diff, previous: nil, summary: "s", leastCertain: "", notVerified: " ", headLines: { _ in nil }).warnings.joined(separator: "\n")
        XCTAssertTrue(warnings.contains("reads as a list of files"))
        XCTAssertTrue(warnings.contains("is a file name"))
        XCTAssertTrue(warnings.contains("All test changes are in the last step"))
        XCTAssertTrue(warnings.contains("least_certain is empty")); XCTAssertTrue(warnings.contains("not_verified is empty"))
        // A good split has none of these.
        let good = try ReviewFixture.resolve(ReviewFixture.inputs([("Persist drafts with tests", diff.units.map(\.label))]), diff).warnings
        XCTAssertTrue(good.isEmpty, good.joined())
        // Many steps.
        let many = (0..<12).map { ReviewStepInput(title: "Intent \($0)", explanation: "x", units: $0 == 0 ? diff.units.map(\.label) : [], context: []) }
        // Steps without code are content steps (#417): text only, which the guide may have many of.
        let content = try ReviewFixture.resolve(many, diff)
        XCTAssertEqual(content.steps.filter(\.isContent).count, 11)
        XCTAssertTrue(ReviewGuides.isTestPath("Tests/YmuxCoreTests/A.swift")); XCTAssertTrue(ReviewGuides.isTestPath("src/foo_test.go")); XCTAssertFalse(ReviewGuides.isTestPath("Sources/Contest.swift"))
    }

    /// Round 2: no warnings about step size or step count, however large the
    /// steps or however many there are; the structural ones stay.
    func testNoWarningsForLargeStepsOrManySteps() throws {
        // Twelve separate edits in one file, the first adding 300 lines (like a lock file).
        var text = "diff --git a/Sources/Big.swift b/Sources/Big.swift\n--- a/Sources/Big.swift\n+++ b/Sources/Big.swift\n@@ -0,0 +1,300 @@\n"
        text += (1...300).map { "+generated \($0)\n" }.joined()
        for k in 1...11 { text += "@@ -\(k * 10),1 +\(300 + k * 10),1 @@\n-old \(k)\n+new \(k)\n" }
        let diff = try ReviewDiff.parse(text)
        XCTAssertEqual(diff.units.count, 12)
        let steps = diff.units.enumerated().map { ReviewStepInput(title: "Intent \($0.offset + 1)", explanation: "Why", units: [$0.element.label]) }
        XCTAssertEqual(try ReviewFixture.resolve(steps, diff).warnings, [])
        // One step for the whole change isn't a warning either; the writing guide has no numbers.
        XCTAssertEqual(try ReviewFixture.resolve([ReviewStepInput(title: "Everything", explanation: "Why", units: diff.units.map(\.label))], diff).warnings, [])
        for number in ["150", "3–8", "ten steps"] { XCTAssertFalse(ReviewWritingGuide.text.contains(number), number) }
    }

    // MARK: Carry-over, viewed marks and comments after a new commit

    func testNewCommitKeepsUnchangedUnitsInTheirStepsAndRevisionContinuesThem() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let store = diff.files.first { $0.path == "Sources/Store.swift" }!.units.map { "U\($0)" }
        let others = diff.units.map(\.label).filter { !store.contains($0) }
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("Save the draft first", store), ("Everything else", others)]), diff)
        let v1 = ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "l", notVerified: "n", steps: saved.steps, authorID: "lead")
        // Change the second Store.swift edit and add a new file.
        var text = try String(contentsOf: repo.path("Sources/Store.swift"), encoding: .utf8)
        text = text.replacingOccurrences(of: "store 31 <script>alert(1)</script>", with: "store 31 trimmed")
        try repo.write("Sources/Store.swift", text); try repo.write("Sources/New.swift", "new\n")
        let next = try repo.commit("fix")
        let drifted = try review.diff(base: base, head: next)
        let assignment = ReviewGuides.assign(v1, to: drifted)
        XCTAssertEqual(assignment.unassigned.count, 2, "the changed edit and the new file")
        XCTAssertEqual(assignment.lost, [1, 0])
        XCTAssertNotEqual(ReviewGuides.fingerprint(v1.steps[0], diff: diff), ReviewGuides.fingerprint(v1.steps[0], diff: drifted), "step 1 changed")
        XCTAssertEqual(ReviewGuides.fingerprint(v1.steps[1], diff: diff), ReviewGuides.fingerprint(v1.steps[1], diff: drifted), "step 2 didn't")
        // A revision continues both steps and adds the new units.
        let newUnits = assignment.unassigned.map { "U\($0)" }
        let revision = try ReviewGuides.resolve([ReviewStepInput(title: nil, explanation: nil, units: [newUnits[0]], previousStep: 1, revisionNote: "Trims first"),
                                                  ReviewStepInput(title: nil, explanation: nil, units: [newUnits[1]], previousStep: 2)],
                                                 diff: drifted, previous: v1, summary: "s", leastCertain: "l", notVerified: "n", headLines: { _ in nil })
        XCTAssertEqual(revision.steps.map(\.id), v1.steps.map(\.id), "continued steps keep their IDs")
        // Step 2 continued as it was keeps its viewed mark, even with a note; step 1 gained lines.
        let unchanged = try ReviewGuides.resolve([ReviewStepInput(title: nil, explanation: nil, units: newUnits, previousStep: 1),
                                                   ReviewStepInput(title: nil, explanation: nil, units: [], previousStep: 2, revisionNote: "No change")],
                                                  diff: drifted, previous: v1, summary: "s", leastCertain: "l", notVerified: "n", headLines: { _ in nil })
        XCTAssertEqual(ReviewGuides.fingerprint(unchanged.steps[1], diff: drifted), ReviewGuides.fingerprint(v1.steps[1], diff: diff), "a continued, unchanged step keeps its viewed mark")
        XCTAssertNotEqual(ReviewGuides.fingerprint(unchanged.steps[0], diff: drifted), ReviewGuides.fingerprint(v1.steps[0], diff: diff))
        XCTAssertEqual(revision.steps[0].title, "Save the draft first"); XCTAssertEqual(revision.steps[0].revisionNote, "Trims first")
        XCTAssertThrowsError(try ReviewGuides.resolve([ReviewStepInput(title: nil, explanation: nil, units: newUnits, previousStep: 1)], diff: drifted, previous: v1, summary: "s", leastCertain: "l", notVerified: "n", headLines: { _ in nil }), "dropping step 2 leaves its lines out")
    }

    /// F7: a repeated identical change can't inherit another occurrence's step or viewed mark.
    func testRepeatedIdenticalChangesCarryOverOnlyWhenUnambiguous() throws {
        func diff(_ hunks: [(Int, String)]) throws -> ReviewDiff {
            try ReviewDiff.parse("diff --git a/a b/a\n--- a/a\n+++ b/a\n" + hunks.map { "@@ -\($0.0) +\($0.0) @@\n-old \($0.1)\n+new \($0.1)\n" }.joined())
        }
        /// The file at head: "new x" on changed lines, "line n" elsewhere.
        func content(_ hunks: [(Int, String)]) -> (String) -> [String]? {
            { _ in (1...100).map { n in hunks.first { $0.0 == n }.map { "new " + $0.1 } ?? "line \(n)" } }
        }
        func version(_ hunks: [(Int, String)], _ steps: [(String, [String])]) throws -> ReviewGuideVersion {
            let d = try diff(hunks)
            var v = ReviewGuideVersion(number: 1, base: "b", head: "h1", summary: "s", leastCertain: "l", notVerified: "n", steps: try ReviewFixture.resolve(ReviewFixture.inputs(steps), d).steps, authorID: "lead")
            v.unitKeys = d.units.map(\.key); v.unitContexts = ReviewGuides.occurrenceContexts(d, lines: content(hunks))
            return v
        }
        func assign(_ v: ReviewGuideVersion, _ hunks: [(Int, String)]) throws -> ReviewGuides.Assignment {
            ReviewGuides.assign(v, to: try diff(hunks), head: "h2", lines: content(hunks))
        }
        // The review's first case: v1 has the change at line 10; an identical one is inserted at line 1.
        let v1 = try version([(10, "x")], [("Original edit at 10", ["U1"])])
        let after = try diff([(1, "x"), (10, "x")])
        XCTAssertEqual(after.units.map(\.key), [v1.unitKeys![0], v1.unitKeys![0] + "#2"], "the new occurrence takes the old key")
        let a = try assign(v1, [(1, "x"), (10, "x")])
        XCTAssertEqual(a.unassigned, [1], "only the inserted one is new"); XCTAssertEqual(a.step(of: 2, line: 1), 0, "the original keeps its step under its new key")
        XCTAssertEqual(ReviewGuides.fingerprint(v1.steps[0], diff: try diff([(10, "x")])), ReviewGuides.fingerprint(v1.steps[0], diff: after, carried: a.carried), "and its viewed mark")
        // Without saved surroundings (or file content) a repeat is never carried over.
        var bare = v1; bare.unitContexts = nil
        XCTAssertEqual(ReviewGuides.assign(bare, to: after, head: "h2", lines: content([(1, "x"), (10, "x")])).unassigned, [1, 2])
        XCTAssertEqual(ReviewGuides.assign(v1, to: after, head: "h2").unassigned, [1, 2])
        // Same count, an occurrence replaced: the replacement is new.
        let v2 = try version([(5, "u1"), (10, "x"), (50, "x"), (60, "u2")], [("First", ["U1", "U2"]), ("Second", ["U3", "U4"])])
        let replaced = try assign(v2, [(5, "u1"), (20, "x"), (50, "x"), (60, "u2")])
        XCTAssertEqual(replaced.unassigned, [2]); XCTAssertEqual(replaced.lost, [1, 0]); XCTAssertEqual(replaced.step(of: 3, line: 1), 1)
        // Unchanged repeats keep their steps after an unrelated change elsewhere; the same head keeps everything.
        let same = try assign(v2, [(5, "u1"), (10, "x"), (50, "x"), (60, "u2"), (80, "u3")])
        XCTAssertEqual(same.unassigned, [5]); XCTAssertEqual(same.step(of: 2, line: 1), 0); XCTAssertEqual(same.step(of: 3, line: 1), 1); XCTAssertEqual(same.lost, [0, 0])
        XCTAssertEqual(ReviewGuides.assign(v2, to: try diff([(5, "u1"), (10, "x"), (50, "x"), (60, "u2")]), head: "h1").unassigned, [])
        // Identical surroundings can't tell occurrences apart.
        func flat(_ hunks: [(Int, String)]) -> (String) -> [String]? { { _ in (1...100).map { n in hunks.contains { $0.0 == n } ? "new x" : "same" } } }
        var v3 = try version([(10, "x"), (30, "x")], [("One", ["U1"]), ("Two", ["U2"])])
        v3.unitContexts = ReviewGuides.occurrenceContexts(try diff([(10, "x"), (30, "x")]), lines: flat([(10, "x"), (30, "x")]))
        XCTAssertEqual(ReviewGuides.assign(v3, to: try diff([(10, "x"), (30, "x")]), head: "h2", lines: flat([(10, "x"), (30, "x")])).unassigned, [1, 2])
        // A revision continues a step through a matched repeat under its new key.
        let revised = try ReviewGuides.resolve([ReviewStepInput(title: nil, explanation: nil, units: ["U1"], previousStep: 1)], diff: after, previous: v1,
                                               summary: "s", leastCertain: "l", notVerified: "n", head: "h2", headLines: content([(1, "x"), (10, "x")]))
        XCTAssertEqual(revised.steps[0].refs.map(\.unit).sorted(), after.units.map(\.key).sorted())
    }

    /// F7 with real git: changes at lines 10 and 30 become 20 and 30.
    func testAReplacedRepeatInARealRepositoryIsNew() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-repeat-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = ReviewFixture(root: root)
        try repo.git(["init", "-q", "-b", "main"])
        func file(_ new: Set<Int>) -> String { (1...40).map { [10, 20, 30].contains($0) ? (new.contains($0) ? "new" : "old") : "line \($0)" }.joined(separator: "\n") + "\n" }
        try repo.write("f.txt", file([]))
        let base = try repo.commit("base")
        try repo.write("f.txt", file([10, 30]))
        let head1 = try repo.commit("v1")
        let review = try ReviewRepository.open(root.path)
        let diff1 = try review.diff(base: base, head: head1)
        let lines1 = try review.files([(head1, "f.txt")])
        var v1 = ReviewGuideVersion(number: 1, base: base, head: head1, summary: "s", leastCertain: "l", notVerified: "n",
                                    steps: try ReviewFixture.resolve(ReviewFixture.inputs([("Line 10", ["U1"]), ("Line 30", ["U2"])]), diff1).steps, authorID: "lead")
        v1.unitKeys = diff1.units.map(\.key); v1.unitContexts = ReviewGuides.occurrenceContexts(diff1, lines: { lines1[head1 + ":" + $0] })
        let viewed = v1.steps.map { ReviewGuides.fingerprint($0, diff: diff1, carried: ReviewGuides.assign(v1, to: diff1, head: head1).carried) }
        try repo.write("f.txt", file([20, 30]))
        let head2 = try repo.commit("v2")
        let diff2 = try review.diff(base: base, head: head2)
        XCTAssertEqual(diff2.units.map(\.key), diff1.units.map(\.key), "same keys, same count")
        let lines2 = try review.files([(head2, "f.txt")])
        let a = ReviewGuides.assign(v1, to: diff2, head: head2, lines: { lines2[head2 + ":" + $0] })
        XCTAssertEqual(a.unassigned, [1], "the change at line 20 is new"); XCTAssertEqual(a.step(of: 2, line: 1), 1)
        XCTAssertNotEqual(ReviewGuides.fingerprint(v1.steps[0], diff: diff2, carried: a.carried), viewed[0], "step 1 is no longer viewed")
        XCTAssertEqual(ReviewGuides.fingerprint(v1.steps[1], diff: diff2, carried: a.carried), viewed[1], "step 2 still is")
    }

    func testCommentsReanchorByContentOrBecomeOutdated() throws {
        let anchor = ReviewAnchor(file: "a.swift", side: "new", start: 3, end: 4, head: "h1", lines: ["let a = 1", "let b = 2"])
        let moved = ["// header", "x", "y", "z", "let a = 1", "let b = 2"]
        XCTAssertEqual(ReviewGuides.reanchor(anchor, diff: ReviewDiff(), headLines: { _ in moved }), 5...6)
        XCTAssertEqual(ReviewGuides.reanchor(anchor, diff: ReviewDiff(), headLines: { _ in ["x", "x", "let a = 1", "let b = 2"] }), 3...4)
        XCTAssertNil(ReviewGuides.reanchor(anchor, diff: ReviewDiff(), headLines: { _ in ["let a = 1", "let b = 3"] }), "changed lines are outdated")
        XCTAssertNil(ReviewGuides.reanchor(anchor, diff: ReviewDiff(), headLines: { _ in nil }), "a missing file is outdated")
        // Two matches: the nearest to the original lines wins.
        XCTAssertEqual(ReviewGuides.reanchor(anchor, diff: ReviewDiff(), headLines: { _ in ["let a = 1", "let b = 2", "q", "let a = 1", "let b = 2"] }), 4...5)
        // A removed-line anchor is found among the diff's removed lines.
        var file = ReviewDiffFile(path: "a.swift")
        file.hunks = [ReviewHunk(oldStart: 10, oldCount: 2, newStart: 9, newCount: 0, removed: ["gone 1", "gone 2"])]
        let old = ReviewAnchor(file: "a.swift", side: "old", start: 7, end: 7, head: "h1", lines: ["gone 2"])
        XCTAssertEqual(ReviewGuides.reanchor(old, diff: ReviewDiff(files: [file]), headLines: { _ in nil }), 11...11)
        XCTAssertNil(ReviewGuides.reanchor(old, diff: ReviewDiff(), headLines: { _ in nil }))
        // Status follows the thread.
        var comment = ReviewComment(version: 1, stepID: nil, anchor: anchor, authorID: "human", body: "Why?")
        XCTAssertEqual(comment.status, .open)
        comment.replies.append(ReviewReply(authorID: "lead", body: "Because")); XCTAssertEqual(comment.status, .replied)
        comment.replies.append(ReviewReply(authorID: "human", body: "Hm")); XCTAssertEqual(comment.status, .open)
        comment.resolvedAt = Date(); XCTAssertEqual(comment.status, .resolved)
    }

    func testEachGoalComesBackOnItsOwnTab() {
        // #229: Canvas on A and Discussion on B; switching between them keeps each one's tab.
        // Reviews aren't a tab since #309, so a tab left as "Review" by an older window can't come back.
        var memory = GoalTabMemory()
        memory.shown("A", tab: "Canvas")
        XCTAssertEqual(memory.tab(for: "B"), "Discussion", "a goal not shown yet starts on Discussion, not the open tab")
        memory.shown("B", tab: "Discussion")
        XCTAssertEqual(memory.tab(for: "A"), "Canvas")
        XCTAssertEqual(memory.tab(for: "B"), "Discussion")
        memory.shown("E", tab: "Artifacts")
        XCTAssertEqual(memory.tab(for: "E"), "Artifacts")
    }

    func testWritingGuideCoversTheRules() {
        let text = ReviewWritingGuide.text
        for phrase in ["order a person would have built it", "List intents, not files", "Order by dependency", "mechanical changes", "least_certain", "not_verified", "language the user prefers", "previous_step", "Counter-examples", "A diagram (optional)", "Skip the diagram", "**Before**, **After**, **Why**, **Check**", "Before and After screenshots", "GIF or MP4", "a visualization explains it better", "take the Before screenshots"] {
            XCTAssertTrue(text.contains(phrase), phrase)
        }
    }

    func testAgentPanelReopeningAReviewDoesNotRememberItsManualOverride() {
        for preference in [false, true] {
            var panel = AgentPanelMemory(shown: preference)
            XCTAssertFalse(panel.moved(fromReview: false, toReview: true, shown: preference))
            let beforeInbox = panel
            // The person opened the panel on this review. Opening another review
            // (or opening this one again from Inbox) collapses it for the visit.
            XCTAssertFalse(panel.moved(fromReview: true, toReview: true, shown: true))
            XCTAssertEqual(panel, beforeInbox)
            XCTAssertEqual(panel.moved(fromReview: true, toReview: false, shown: false), preference)
        }
    }

    func testAgentPanelCollapsesOnEveryReviewAndComesBackElsewhere() {
        // #318: open on a goal, the panel collapses on a review.
        var panel = AgentPanelMemory(shown: true)
        XCTAssertFalse(panel.moved(fromReview: false, toReview: true, shown: true))
        // Shown on the review, it collapses again on the next review.
        XCTAssertFalse(panel.moved(fromReview: true, toReview: true, shown: true))
        // Back on a goal it's as the goal left it, whatever the review did.
        XCTAssertTrue(panel.moved(fromReview: true, toReview: false, shown: true))
        XCTAssertTrue(panel.moved(fromReview: true, toReview: false, shown: false))
        // Hidden on goals, it stays hidden there after a review it was shown on.
        panel = AgentPanelMemory(shown: true)
        XCTAssertFalse(panel.moved(fromReview: false, toReview: false, shown: false))
        XCTAssertFalse(panel.moved(fromReview: false, toReview: true, shown: false))
        XCTAssertFalse(panel.moved(fromReview: true, toReview: false, shown: true))
        XCTAssertFalse(panel.elsewhere)
        // Between other pages the panel isn't touched.
        XCTAssertTrue(panel.moved(fromReview: false, toReview: false, shown: true))
        XCTAssertTrue(panel.elsewhere)
        // Opening an agent's question from a review shows the panel on its goal.
        panel = AgentPanelMemory(shown: false)
        XCTAssertFalse(panel.moved(fromReview: false, toReview: true, shown: false))
        panel.shownElsewhere()
        XCTAssertTrue(panel.moved(fromReview: true, toReview: false, shown: true))
    }
}
