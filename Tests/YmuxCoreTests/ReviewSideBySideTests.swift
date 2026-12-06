import XCTest
@testable import YmuxCore

/// The Review tab's side-by-side diffs (#308): how rows pair up, how the page draws them,
/// and the setting that chooses them.
final class ReviewSideBySideTests: XCTestCase {
    private func r(_ kind: ReviewRow.Kind, _ line: Int, hunk: Int? = 0) -> ReviewRow {
        switch kind {
        case .context: ReviewRow(kind: .context, oldLine: line, newLine: line, text: "c\(line)", unit: nil, unitLine: nil)
        case .removed: ReviewRow(kind: .removed, oldLine: line, newLine: nil, text: "-\(line)", unit: 0, unitLine: nil, hunk: hunk)
        case .added: ReviewRow(kind: .added, oldLine: nil, newLine: line, text: "+\(line)", unit: 0, unitLine: nil, hunk: hunk)
        }
    }
    private func pairs(_ rows: [ReviewRow]) -> [[Int?]] { ReviewSplit.lines(rows[...]).map { [$0.old, $0.new] } }

    func testRowsPairUpWithinEachBlockOfChanges() {
        XCTAssertEqual(pairs([r(.added, 1), r(.added, 2), r(.added, 3)]), [[nil, 0], [nil, 1], [nil, 2]], "a pure addition is all right side")
        XCTAssertEqual(pairs([r(.removed, 1), r(.removed, 2)]), [[0, nil], [1, nil]], "a pure removal is all left side")
        XCTAssertEqual(pairs([r(.removed, 5), r(.added, 5)]), [[0, 1]], "a changed line sits beside its new version")
        XCTAssertEqual(pairs([r(.removed, 5), r(.added, 5), r(.added, 6), r(.added, 7)]), [[0, 1], [nil, 2], [nil, 3]], "more added than removed")
        XCTAssertEqual(pairs([r(.removed, 5), r(.removed, 6), r(.removed, 7), r(.added, 5)]), [[0, 3], [1, nil], [2, nil]], "more removed than added")
        XCTAssertEqual(pairs([r(.context, 4), r(.removed, 5), r(.added, 5), r(.context, 6), r(.added, 7), r(.context, 8)]),
                       [[0, 0], [1, 2], [3, 3], [nil, 4], [5, 5]], "unchanged rows are both sides and end a block")
        // Without the file's text there are no unchanged rows between hunks; a hunk's rows never pair with another's.
        XCTAssertEqual(pairs([r(.removed, 3, hunk: 0), r(.added, 9, hunk: 1)]), [[0, nil], [nil, 1]], "a pure removal beside the next hunk's addition")
        XCTAssertEqual(pairs([r(.removed, 3, hunk: 0), r(.added, 3, hunk: 0), r(.removed, 9, hunk: 1), r(.added, 9, hunk: 1)]), [[0, 1], [2, 3]])
        XCTAssertEqual(pairs([r(.added, 3, hunk: nil), r(.removed, 9, hunk: nil)]), [[nil, 0], [1, nil]], "a removal after an addition starts a new block")
        // A slice keeps the indices of the rows it is cut from.
        let rows = [r(.context, 1), r(.context, 2), r(.removed, 3), r(.added, 3), r(.added, 4)]
        XCTAssertEqual(ReviewSplit.lines(rows[2...]), [.init(old: 2, new: 3), .init(old: nil, new: 4)])
        XCTAssertEqual(ReviewSplit.lines(rows[0..<0]), [])
    }

    func testRowsKnowTheirHunk() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let store = try review.diff(base: base, head: head).files.first { $0.path == "Sources/Store.swift" }!
        for rows in [store.rows(newLines: nil), store.rows(newLines: try String(contentsOf: repo.path("Sources/Store.swift"), encoding: .utf8).split(separator: "\n").map(String.init))] {
            XCTAssertTrue(rows.allSatisfy { ($0.kind == .context) == ($0.hunk == nil) })
            XCTAssertEqual(Set(rows.compactMap(\.hunk)).count, 2, "Store.swift has two separate edits")
        }
        // Without the text, the two edits' rows are next to each other and still don't pair across.
        XCTAssertEqual(ReviewSplit.lines(store.rows(newLines: nil)[...]).map { [$0.old, $0.new] }, [[0, 1], [nil, 2], [3, 4]])
    }

    @MainActor func testPageDrawsBothSidesWithCommentsLinksAndLabels() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let store = diff.files.first { $0.path == "Sources/Store.swift" }!.units.map { "U\($0)" }
        // Step 1 has the changed "store 5"; step 2 the line inserted after it, in the same file.
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("First edit", [store[0] + ":1-2"]), ("The rest", [store[0] + ":3"] + diff.units.map(\.label).filter { $0 != store[0] })]), diff)
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead")]
        let p = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        let plain = { (html: String) in html.replacingOccurrences(of: #"<span class="hljs-[^"]*">"#, with: "", options: .regularExpression).replacingOccurrences(of: "</span>", with: "") }
        func line(_ html: String, o: String, n: String) -> String? {
            html.range(of: #"<tr class="r s" data-p="Sources/Store.swift" data-k="c" data-o="\#(o)" data-n="\#(n)"[^>]*>.*?</tr>"#, options: .regularExpression).map { String(html[$0]) }
        }

        // Comment boxes on each side of the changed line: the removed line's (old side) and the inserted line's (new side).
        let old = ReviewDraft(guideID: guide.id, target: .lines(path: "Sources/Store.swift", side: "old", start: 5, end: 5), stepID: saved.steps[0].id, version: 1, title: "OLD-BOX", excerpt: "")
        let new = ReviewDraft(guideID: guide.id, target: .lines(path: "Sources/Store.swift", side: "new", start: 6, end: 6), stepID: saved.steps[1].id, version: 1, title: "NEW-BOX", excerpt: "")
        let unified = plain(ReviewPage.html(p, view: .step(saved.steps[0].id), expansion: ReviewExpansion(), drafts: [old, new]))
        let split = plain(ReviewPage.html(p, view: .step(saved.steps[0].id), expansion: ReviewExpansion(), drafts: [old, new], sideBySide: true))
        XCTAssertTrue(unified.contains("class=\"r add dim\""), "unified is unchanged")
        XCTAssertFalse(unified.contains("diff split"))
        XCTAssertTrue(split.contains("<table class=\"diff split\">"))
        XCTAssertFalse(split.contains("class=\"r add"), "every changed row is in a two-sided line")

        // The changed line: old on the left, new on the right, each number opening a comment on its own side.
        let changed = try XCTUnwrap(line(split, o: "5", n: "5"), split)
        XCTAssertTrue(changed.contains("<td class=\"cd sl del\" style=\"--i:4ch\">store 5</td>"), changed)
        XCTAssertTrue(changed.contains("<td class=\"cd sr add\" style=\"--i:4ch\">store 5 changed</td>"), changed)
        XCTAssertTrue(changed.contains("href=\"ymux-review://line?n=&amp;o=5&amp;path=Sources/Store.swift\""), "the left number: the removed line, old side")
        XCTAssertTrue(changed.contains("href=\"ymux-review://line?n=5&amp;o=&amp;path=Sources/Store.swift\""), "the right number: the new line")
        XCTAssertTrue(changed.contains("data-nav="), "j/k reach it")
        // The inserted line is step 2's: a blank on the left, dimmed and labelled on the right.
        let inserted = try XCTUnwrap(line(split, o: "", n: "6"), split)
        XCTAssertTrue(inserted.contains("<td class=\"cd sl nil\"></td>"), inserted)
        XCTAssertTrue(inserted.contains("<td class=\"cd sr add dim\" style=\"--i:4ch\">store inserted</td>"), inserted)
        XCTAssertTrue(inserted.contains(">step 2</a></td>"), inserted)
        // Unchanged lines show both numbers; both open a comment on the new side.
        let context = try XCTUnwrap(line(split, o: "", n: "4"), split)
        XCTAssertTrue(context.contains("<td class=\"cd sl ctx\" style=\"--i:4ch\">store 4</td>") && context.contains("<td class=\"cd sr ctx\" style=\"--i:4ch\">store 4</td>"), context)
        XCTAssertEqual(context.components(separatedBy: "ymux-review://line?n=4&amp;o=&amp;path=").count - 1, 2, context)

        // Each box sits under the line holding its row, across the whole table.
        let oldBox = try XCTUnwrap(split.range(of: "OLD-BOX")), newBox = try XCTUnwrap(split.range(of: "NEW-BOX"))
        let changedAt = try XCTUnwrap(split.range(of: changed)), insertedAt = try XCTUnwrap(split.range(of: inserted))
        XCTAssertTrue(changedAt.upperBound <= oldBox.lowerBound && oldBox.upperBound <= insertedAt.lowerBound, "the old side's box under the changed line")
        XCTAssertTrue(insertedAt.upperBound <= newBox.lowerBound, "the new side's box under the inserted line")
        XCTAssertTrue(split.contains("<tr class=\"threadrow\"><td colspan=\"8\">"))
        XCTAssertFalse(split.contains("colspan=\"5\""), "folds, gaps and threads span both sides")
        XCTAssertTrue(split.contains("⋯ Show"), "unchanged lines still fold")

        // All files: a deleted file is all left side, a new file all right side.
        let all = plain(ReviewPage.html(p, view: .all, expansion: ReviewExpansion(), sideBySide: true))
        func section(_ path: String) throws -> String {
            let start = try XCTUnwrap(all.range(of: "<span class=\"path\">\(path) "), path)
            return String(all[start.lowerBound...]).components(separatedBy: "</section>")[0]
        }
        let deleted = try section("Sources/Old.swift"), added = try section("Sources/Draft.swift")
        XCTAssertEqual(deleted.components(separatedBy: "<td class=\"cd sr nil\"></td>").count - 1, 5, deleted)
        XCTAssertFalse(deleted.contains("sl nil"))
        XCTAssertEqual(added.components(separatedBy: "<td class=\"cd sl nil\"></td>").count - 1, 6, added)
        XCTAssertFalse(added.contains("sr nil"))
    }

    func testSelectionReadsOneSide() {
        // The script runs in the page; here, that it tells the sides apart by their cells' classes.
        XCTAssertTrue(ReviewPage.selectionScript.contains("'sl'") && ReviewPage.selectionScript.contains("'sr'"))
        XCTAssertTrue(ReviewPage.selectionScript.contains("td.cd.sl.nil"))
    }

    @MainActor func testTheChoiceIsSavedAndReachesRemoteViews() throws {
        let old = try JSONEncoder().encode(Settings())
        XCTAssertFalse(try JSONDecoder().decode(Settings.self, from: old).reviewsSideBySide, "unified unless chosen")
        var on = Settings(); on.reviewSideBySide = true
        XCTAssertNotEqual(on.clientAppearance, Settings().clientAppearance, "a remote goal's view follows it (#305)")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let model = try Coordinator(directory: dir)
            model.state.settings.reviewSideBySide = true
            try model.persist()
        }
        XCTAssertTrue(try Coordinator(directory: dir).state.settings.reviewsSideBySide, "kept across relaunch")
    }
}
