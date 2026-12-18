import XCTest
@testable import YmuxCore

/// The Review tab's presentation and HTML (#188).
final class ReviewPageTests: XCTestCase {
    func testWrappedCodeContinuesPastItsIndentOnATabStop() {
        for (text, stop) in [("x", 4), ("  x", 4), ("   x", 8), ("    x", 8), ("        x", 12), ("\tx", 8), ("\t\tx", 12), ("\t  x", 8), ("  \tx", 8)] {
            XCTAssertEqual(ReviewPage.wrapIndent(text), " style=\"--i:\(stop)ch\"", text.debugDescription)
        }
        for blank in ["", "    ", "\t", "  \r"] { XCTAssertEqual(ReviewPage.wrapIndent(blank), "", "nothing wraps on " + blank.debugDescription) }
        let row = ReviewPage.row(ReviewRow(kind: .added, oldLine: nil, newLine: 3, text: "    let x = 1", unit: nil, unitLine: nil), path: "a.swift", committed: true, focus: true, tag: nil)
        XCTAssertTrue(row.contains("<td class=\"cd\" style=\"--i:8ch\">    let x = 1</td>"), row)
    }

    @MainActor func testPresentationShowsEveryLineAndEscapesCode() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let store = diff.files.first { $0.path == "Sources/Store.swift" }!.units.map { "U\($0)" }
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("First edit", [store[0] + ":1-2"]), ("The rest", [store[0] + ":3"] + diff.units.map(\.label).filter { $0 != store[0] })]), diff)
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "**Bold** summary [Folder](<\(repo.root.path)>)", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead")]
        // Uncommitted and untracked changes.
        try repo.write("Sources/Draft.swift", ReviewFixture.lines("draft", 6) + "uncommitted\n")
        try repo.write("Scratch.txt", "untracked <b>\n")
        let source = ReviewSource.load(guide, version: nil)
        XCTAssertNil(source.error)
        let p = ReviewPresentation(guide: guide, source: source)
        XCTAssertFalse(p.drifted)
        XCTAssertEqual(p.uncommittedFileCount, 2)
        // Code text without its syntax-highlighting spans.
        let plain = { (html: String) in html.replacingOccurrences(of: #"<span class="hljs-[^"]*">"#, with: "", options: .regularExpression).replacingOccurrences(of: "</span>", with: "") }
        let step1 = ReviewPage.html(p, view: .step(saved.steps[0].id), expansion: ReviewExpansion())
        XCTAssertTrue(plain(step1).contains("store 5 changed"))
        XCTAssertTrue(step1.contains("class=\"r add dim\""), "the other step's line in the same unit is dimmed")
        XCTAssertTrue(step1.contains(">step 2</a>"))
        XCTAssertTrue(step1.contains("Show 34 lines (2 changed)"), "unchanged and other lines fold into a link that shows them")
        let all = ReviewPage.html(p, view: .all, expansion: ReviewExpansion())
        XCTAssertTrue(plain(all).contains("store 31 &lt;script&gt;alert(1)&lt;/script&gt;"), "code is escaped")
        XCTAssertFalse(all.contains("<script>alert"))
        for file in diff.files { XCTAssertTrue(all.contains(LedgerMarkdown.escape(file.displayPath)), file.path) }
        XCTAssertTrue(all.contains("Uncommitted changes")); XCTAssertTrue(all.contains("untracked &lt;b&gt;"))
        let unassigned = ReviewPage.html(p, view: .unassigned, expansion: ReviewExpansion())
        XCTAssertTrue(unassigned.contains("+uncommitted") || unassigned.contains(">uncommitted<"))
        var whole = ReviewExpansion(); whole.wholeFiles = ["c\(diff.files.firstIndex { $0.path == "Sources/Store.swift" }!)"]
        let expanded = ReviewPage.html(p, view: .step(saved.steps[0].id), expansion: whole)
        XCTAssertTrue(plain(expanded).contains(">store 40<"), "the whole file can be shown")
        #if os(macOS)  // Linux: no Markdown parser (LinuxGap.markdown)
        let summary = ReviewPage.html(p, view: .summary, expansion: ReviewExpansion())
        XCTAssertTrue(summary.contains("<strong>Bold</strong> summary"))
        XCTAssertTrue(summary.contains("href=\"ymux-file://"))
        #endif
        // Commit later (#194): the page keeps showing the version at its own head and only counts the commits.
        try repo.commit("more")
        let later = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertFalse(later.drifted)
        XCTAssertEqual(later.source.head, head, "the version's own head, not the checkout's HEAD")
        XCTAssertTrue(later.behind)
        XCTAssertEqual(later.source.commitsSince, 1)
        XCTAssertFalse(later.source.rewritten)
        XCTAssertTrue(later.assignment.unassigned.isEmpty, "nothing new appears in the page")
        XCTAssertEqual(later.uncommittedFileCount, 0)
        XCTAssertTrue(later.steps.allSatisfy { $0.lost == 0 })
        XCTAssertEqual(ReviewPage.html(later, view: .step(saved.steps[0].id), expansion: ReviewExpansion()), step1, "the step's page is unchanged")
        XCTAssertEqual(later.behindText, "1 commit since guide v1 (head \(head.prefix(7)) → \(review.head()!.prefix(7))). This page keeps showing v1 until you update the guide.")
        XCTAssertEqual(later.updateDetail, ["The checkout's HEAD is now \(review.head()!.prefix(10)); the guide was written for \(head.prefix(10)) (1 commit later)."])
        // Uncommitted changes against the new HEAD are counted, not listed.
        try repo.write("Late.txt", "late\n")
        let edited = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertNil(edited.source.uncommitted)
        XCTAssertEqual(edited.source.uncommittedSince, 1)
        XCTAssertTrue(edited.behindText?.hasPrefix("1 commit since guide v1 (head \(head.prefix(7)) → \(review.head()!.prefix(7))), and 1 file has uncommitted changes.") == true, edited.behindText ?? "")
        try FileManager.default.removeItem(at: repo.root.appendingPathComponent("Late.txt"))
        // Only when the version's own commit is gone does the latest version show HEAD, with drift as unassigned units.
        var gone = guide
        gone.versions[0].head = String(repeating: "0", count: 40)
        let drifted = ReviewPresentation(guide: gone, source: ReviewSource.load(gone, version: nil))
        XCTAssertTrue(drifted.drifted); XCTAssertFalse(drifted.behind)
        XCTAssertTrue(drifted.source.notes.contains { $0.contains("no longer in the checkout") })
        XCTAssertEqual(drifted.assignment.unassigned.count, 2, "Draft.swift's edit and the new file")
        XCTAssertTrue(drifted.steps[1].changed == false && drifted.steps[1].lost == 1)
        XCTAssertTrue(ReviewPage.html(drifted, view: .unassigned, expansion: ReviewExpansion()).contains("Scratch.txt"))
        // Excerpt for a comment message.
        let excerpt = ReviewPage.excerpt(p, path: "Sources/Store.swift", side: "new", range: 5...5)
        XCTAssertTrue(excerpt.contains("+       5  store 5 changed")); XCTAssertTrue(excerpt.contains("-   old 5  store 5"))
        // Page links read back.
        let url = URL(string: ReviewPage.link("line", ["path": "a b.swift", "n": "4", "o": ""]).replacingOccurrences(of: "&amp;", with: "&"))!
        XCTAssertEqual(ReviewPage.action(url)?.operation, "line"); XCTAssertEqual(ReviewPage.action(url)?.values["path"], "a b.swift")
    }

    /// Round 2: comment boxes in the page, j/k blocks and the ]/[ order.
    @MainActor func testInlineCommentBoxesBlocksAndKeyOrder() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let store = diff.files.first { $0.path == "Sources/Store.swift" }!.units.map { "U\($0)" }
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("Store edits", store), ("The rest", diff.units.map(\.label).filter { !store.contains($0) })]), diff)
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead")]
        var comment = ReviewComment(version: 1, stepID: saved.steps[0].id, anchor: ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 31, end: 31, head: head, lines: ["store 31 <script>alert(1)</script>"]), authorID: "human", body: "Why?")
        comment.id = "C1"
        var stepComment = ReviewComment(version: 1, stepID: saved.steps[0].id, anchor: nil, authorID: "human", body: "Step feedback")
        stepComment.id = "whole-step"
        var summaryComment = ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: "human", body: "Summary feedback")
        summaryComment.id = "whole-summary"
        guide.comments = [comment, stepComment, summaryComment]
        let p = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(p.keyOrder, [.summary, .step(saved.steps[0].id), .step(saved.steps[1].id)], "no Unassigned when nothing is unassigned")
        let line = ReviewDraft(guideID: guide.id, target: .lines(path: "Sources/Store.swift", side: "new", start: 5, end: 6), stepID: saved.steps[0].id, version: 1, title: "Comment on Sources/Store.swift lines 5–6", excerpt: "+ x")
        let stepDraft = ReviewDraft(guideID: guide.id, target: .step(saved.steps[0].id), version: 1, title: "Comment on step 1", excerpt: "")
        var reply = ReviewDraft(guideID: guide.id, target: .reply("C1"), version: 1, title: "Reply", excerpt: ""); reply.error = "Couldn't send <it>"
        let texts = [line.id: "\nfirst line was empty </textarea><script>", reply.id: "回复 + 100%"]
        let html = ReviewPage.html(p, view: .step(saved.steps[0].id), expansion: ReviewExpansion(), drafts: [line, stepDraft, reply], texts: texts)
        XCTAssertTrue(html.contains(#"<main id="review" spellcheck="false">"#))
        // The line box sits right after line 6, inside the diff table.
        let row6 = try XCTUnwrap(html.range(of: "data-n=\"6\""))
        let box = try XCTUnwrap(html.range(of: "id=\"composer-\(line.id)\""))
        XCTAssertLessThan(row6.lowerBound, box.lowerBound)
        XCTAssertNil(html[row6.upperBound..<box.lowerBound].range(of: "<tr class=\"r "), "no other row between them")
        XCTAssertFalse(html.contains("<form"), "no form: a cancelled form submission stalled the page's next loads")
        XCTAssertTrue(html.contains("<a class=\"send\" href=\"ymux-review://post?d=\(line.id)\">Comment</a>"))
        XCTAssertTrue(html.contains("form-action 'none'"))
        XCTAssertTrue(ReviewPage.draftTextScript("x\"y").contains("document.getElementById(\"draft-x\\\"y\")"))
        // The snapshot that keeps typed text across re-renders finds the boxes by their ID.
        XCTAssertTrue(html.contains("<textarea id=\"draft-\(line.id)\"") && ReviewPage.snapshotScript.contains("textarea[id^=\"draft-\"]"))
        XCTAssertTrue(html.contains(">\n\nfirst line was empty &lt;/textarea&gt;&lt;script&gt;</textarea>"), "text is escaped and a leading newline kept")
        XCTAssertFalse(html.contains("Comment on this step</a>"), "the step's box replaces its button")
        let stepBox = try XCTUnwrap(html.range(of: "id=\"composer-\(stepDraft.id)\""))
        let stepThread = try XCTUnwrap(html.range(of: "id=\"comment-whole-step\""))
        XCTAssertLessThan(stepBox.lowerBound, stepThread.lowerBound)
        let summaryDraft = ReviewDraft(guideID: guide.id, target: .summary, version: 1, title: "Comment on the summary", excerpt: "")
        let summary = ReviewPage.html(p, view: .summary, expansion: ReviewExpansion(), drafts: [summaryDraft])
        let summaryBox = try XCTUnwrap(summary.range(of: "id=\"composer-\(summaryDraft.id)\""))
        let summaryThread = try XCTUnwrap(summary.range(of: "id=\"comment-whole-summary\""))
        XCTAssertLessThan(summaryBox.lowerBound, summaryThread.lowerBound)
        XCTAssertTrue(html.contains("回复 + 100%</textarea>")); XCTAssertTrue(html.contains("Couldn&#39;t send &lt;it&gt;"))
        XCTAssertFalse(html.contains("href=\"ymux-review://reply?c=C1\""), "a thread with a reply box has no Reply link")
        // Blocks: each run of this step's changed lines shares an ID; the first row says which line o opens.
        XCTAssertTrue(html.contains("data-n=\"5\" data-nav=\"c"), html)
        let navs = Set(html.components(separatedBy: "data-nav=\"").dropFirst().map { $0.prefix { $0 != "\"" } })
        XCTAssertEqual(navs.count, 2, "the two Store.swift edits are two blocks")
        XCTAssertTrue(html.contains("data-at=\"5\""))
        // Comments lists unsent boxes and makes threads j/k stops.
        let comments = ReviewPage.html(p, view: .comments, expansion: ReviewExpansion(), drafts: [line, stepDraft, reply], texts: texts)
        XCTAssertTrue(comments.contains("Not sent yet · 2")); XCTAssertTrue(comments.contains("<pre class=\"quoted\">+ x</pre>"))
        XCTAssertTrue(comments.contains("data-nav=\"t-C1\" data-p=\"Sources/Store.swift\" data-at=\"31\""))
        XCTAssertTrue(ReviewPage.navScript(-1).hasSuffix("(-1)"))
    }

    /// Resolved and dismissed threads fold to one line until opened (#201).
    @MainActor func testResolvedThreadsFoldToOneLine() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("All", diff.units.map(\.label))]), diff)
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead")]
        let step = saved.steps[0].id
        var resolved = ReviewComment(version: 1, stepID: step, anchor: nil, authorID: "human", body: "\nWhy does <Store> save twice?\nSecond line")
        resolved.id = "R1"; resolved.resolvedAt = Date()
        resolved.replies = [ReviewReply(authorID: "lead", body: "It doesn't any more."), ReviewReply(authorID: "human", body: "Thanks")]
        var dismissed = ReviewComment(version: 1, stepID: step, anchor: nil, authorID: "lead", body: "Nit: rename this")
        dismissed.id = "D1"; dismissed.dismissedAt = Date(); dismissed.resolvedAt = Date()
        var open = ReviewComment(version: 1, stepID: step, anchor: nil, authorID: "human", body: "Still open")
        open.id = "O1"
        guide.comments = [resolved, dismissed, open]
        let p = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        func thread(_ id: String, _ html: String) throws -> Substring {
            // From the thread's opening tag (its classes) to the next thread.
            let anchor = try XCTUnwrap(html.range(of: "id=\"comment-\(id)\""))
            let start = try XCTUnwrap(html[..<anchor.lowerBound].range(of: "<div class=\"thread ", options: .backwards))
            let end = html[anchor.upperBound...].range(of: "<div class=\"thread ")?.lowerBound ?? html.endIndex
            return html[start.lowerBound..<end]
        }
        for view in [ReviewView.step(step), .comments] {
            let html = ReviewPage.html(p, view: view, expansion: ReviewExpansion())
            let r = try thread("R1", html), d = try thread("D1", html), o = try thread("O1", html)
            XCTAssertTrue(html.contains("<div class=\"thread resolved folded\" id=\"comment-R1\""), "\(view)")
            XCTAssertTrue(r.contains("href=\"ymux-review://expand?k=thread:R1\""))
            XCTAssertTrue(r.contains("Why does &lt;Store&gt; save twice?") && !r.contains("Second line"), "the opening line, escaped")
            XCTAssertTrue(r.contains("2 replies") && r.contains(">Resolved<") && r.contains(">You<"))
            XCTAssertFalse(r.contains("It doesn&#39;t any more") || r.contains("It doesn't any more"), "replies are hidden")
            XCTAssertFalse(r.contains("Reopen"), "actions come with the opened thread")
            XCTAssertTrue(d.contains(" folded") && d.contains(">Dismissed<") && !d.contains("replies"), String(d))
            XCTAssertFalse(o.contains(" folded")); XCTAssertTrue(o.contains("Still open"))
        }
        // Opened, it shows the whole conversation and a way to fold it again.
        var opened = ReviewExpansion(); opened.expanded.insert(ReviewPage.threadKey("R1"))
        let shown = try thread("R1", ReviewPage.html(p, view: .step(step), expansion: opened))
        XCTAssertFalse(shown.contains(" folded")); XCTAssertTrue(shown.contains("It doesn") && shown.contains("Second line"))
        XCTAssertTrue(shown.contains("Reopen") && shown.contains("href=\"ymux-review://expand?k=thread:R1&amp;on=0\">Collapse</a>"), String(shown))
        // A reply being written keeps its thread open.
        let reply = ReviewDraft(guideID: guide.id, target: .reply("R1"), version: 1, title: "Reply", excerpt: "")
        XCTAssertFalse(try thread("R1", ReviewPage.html(p, view: .step(step), expansion: ReviewExpansion(), drafts: [reply])).contains(" folded"))
    }

    /// Steps 1 and 3 change different hunks of one file (#304). A step's page also shows
    /// the other steps' changed lines in its files, tagged with their step, and their line
    /// numbers open a comment box. A comment on step 3's lines belongs to step 3,
    /// whichever page it was started or sent on.
    @MainActor func testLineCommentBelongsToTheStepHoldingItsChangedLines() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let path = "Sources/Store.swift"
        // Store.swift: new lines 5–6 replace old line 5 (one hunk); new line 31 replaces old line 30 (another).
        let store = diff.files.first { $0.path == path }!.units.map { "U\($0)" }
        XCTAssertEqual(store.count, 2)
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("First Store edit", [store[0]]), ("The rest", diff.units.map(\.label).filter { !store.contains($0) }),
                                                                    ("Second Store edit", [store[1]])]), diff)
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead")]
        let p = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        let (one, two, three) = (saved.steps[0].id, saved.steps[1].id, saved.steps[2].id)
        // Step 1's page shows line 31, step 3's, with a link to step 3 and a line link that starts a
        // comment: at once when the hunks are close, else once the reviewer shows the lines between.
        var whole = ReviewExpansion(); whole.wholeFiles = ["c\(diff.files.firstIndex { $0.path == path }!)"]
        let page = ReviewPage.html(p, view: .step(one), expansion: whole)
        XCTAssertTrue(page.contains(">step 3</a>"), "step 3's line in the same file shows on step 1's page")
        XCTAssertTrue(page.contains(ReviewPage.link("line", ["path": path, "o": "", "n": "31"])), "and can take a comment there")
        // The issue: on any page, a line only step 3 changes is step 3's.
        for shown in [three, one, two, nil] as [String?] {
            XCTAssertEqual(p.lineCommentStep(shown: shown, path: path, side: "new", range: 31...31), three, "shown: \(shown ?? "none")")
        }
        XCTAssertEqual(p.lineCommentStep(shown: three, path: path, side: "old", range: 30...30), three, "step 3's removed line")
        XCTAssertEqual(p.lineCommentStep(shown: one, path: path, side: "new", range: 5...6), one)
        XCTAssertEqual(p.lineCommentStep(shown: three, path: path, side: "old", range: 5...5), one, "step 1's removed line, from step 3's page")
        // Lines of two steps: the shown step when it is one of them, else the first.
        XCTAssertEqual(p.lineCommentStep(shown: three, path: path, side: "new", range: 6...31), three)
        XCTAssertEqual(p.lineCommentStep(shown: one, path: path, side: "new", range: 6...31), one)
        XCTAssertEqual(p.lineCommentStep(shown: two, path: path, side: "new", range: 6...31), one)
        // Unchanged lines belong to the step shown, and to none from All files.
        XCTAssertEqual(p.lineCommentStep(shown: three, path: path, side: "new", range: 28...29), three)
        XCTAssertEqual(p.lineCommentStep(shown: one, path: path, side: "new", range: 28...29), one)
        XCTAssertNil(p.lineCommentStep(shown: nil, path: path, side: "new", range: 28...29))
        // The lead's comments (#195) with file and lines but no step go to the step holding the lines too; a named step wins.
        let inputs = [ReviewCommentInput(file: path, start: 31, end: 31, kind: "issue", text: "a"), ReviewCommentInput(file: path, start: 30, end: 30, side: "old", kind: "nit", text: "b"),
                      ReviewCommentInput(file: path, start: 5, end: 6, kind: "nit", text: "c"), ReviewCommentInput(step: 1, file: path, start: 31, end: 31, kind: "question", text: "d")]
        let placed = ReviewGuides.placeComments(inputs, stepCount: 3, diff: diff, head: head, headLines: { p.source.contents[$0] })
        XCTAssertEqual(placed.errors, [])
        let agent = ReviewGuides.agentComments(placed.placed, version: guide.versions[0], diff: diff, authorID: "lead", authorName: nil, now: Date())
        XCTAssertEqual(agent.map(\.stepID), [three, three, one, one])
    }

    /// The review sidebar lists the shown step's threads in page order, resolved ones too (#204).
    @MainActor func testStepThreadsListInPageOrder() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let store = diff.files.first { $0.path == "Sources/Store.swift" }!.units.map { "U\($0)" }
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("Store edits", store), ("The rest", diff.units.map(\.label).filter { !store.contains($0) })]), diff)
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead")]
        let a = saved.steps[0].id, b = saved.steps[1].id
        func comment(_ id: String, step: String?, _ file: String? = nil, _ line: Int = 0, _ text: String = "", resolved: Bool = false) -> ReviewComment {
            let anchor = file.map { ReviewAnchor(file: $0, side: "new", start: line, end: line, head: head, lines: [text]) }
            var c = ReviewComment(version: 1, stepID: step, anchor: anchor, authorID: "human", body: "Comment " + id)
            c.id = id; if resolved { c.resolvedAt = Date() }
            return c
        }
        // Added out of page order: a later line first, an outdated one, a step comment last.
        // D2 is on no step (written from Unassigned), in a file only step b changes.
        guide.comments = [comment("S6", step: a, "Sources/Store.swift", 6, "store inserted"),
                          comment("OUT", step: a, "Sources/Store.swift", 12, "text that isn't there"),
                          comment("D2", step: nil, "Sources/Draft.swift", 2, "draft 2"),
                          comment("S5", step: a, "Sources/Store.swift", 5, "store 5 changed", resolved: true),
                          comment("OTHER", step: b),
                          comment("SUM", step: nil),
                          comment("WHOLE", step: a)]
        let p = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(p.threads(on: .step(a)).map(\.comment.id), ["WHOLE", "S5", "S6", "OUT"], "whole step, lines in order, outdated last; resolved S5 included")
        XCTAssertEqual(p.threads(on: .step(b)).map(\.comment.id), ["OTHER", "D2"])
        XCTAssertEqual(p.threads(on: .summary).map(\.comment.id), ["SUM"])
        XCTAssertTrue(p.threads(on: .comments).isEmpty && p.threads(on: .all).isEmpty)
        let place = Dictionary(uniqueKeysWithValues: (p.threads(on: .step(a)) + p.threads(on: .step(b)) + p.threads(on: .summary)).map { ($0.comment.id, p.place(of: $0)) })
        XCTAssertEqual(place, ["WHOLE": "Whole step", "OTHER": "Whole step", "D2": "Draft.swift:2", "S5": "Store.swift:5", "S6": "Store.swift:6", "OUT": "Store.swift (outdated)", "SUM": "Summary"])
        // Each listed thread is on its page, where the sidebar's jump looks for it.
        for step in [a, b] {
            let page = ReviewPage.html(p, view: .step(step), expansion: ReviewExpansion())
            let listed = Set(p.threads(on: .step(step)).map(\.comment.id))
            for id in ["WHOLE", "D2", "S5", "S6", "OUT", "OTHER", "SUM"] { XCTAssertEqual(page.contains("id=\"comment-\(id)\""), listed.contains(id), "\(id) on step \(step == a ? "a" : "b")") }
        }
        XCTAssertTrue(ReviewPage.revealBody.contains("getElementById('comment-'+s.c)"))
    }

    /// A line comment on a step's context excerpt opens there and its thread stays there (#205):
    /// in a file the step doesn't change (no diff to put it in), and in one it does.
    @MainActor func testContextExcerptsTakeLineComments() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let storePath = "Sources/Store.swift", draftPath = "Sources/Draft.swift"
        let store = diff.files.first { $0.path == storePath }!.units.map { "U\($0)" }
        var steps = try ReviewFixture.resolve(ReviewFixture.inputs([("Store edits", store), ("The rest", diff.units.map(\.label).filter { !store.contains($0) })]), diff).steps
        // Step a changes Store.swift; Draft.swift is step b's, so here it is context only.
        steps[0].context = [ReviewContext(file: storePath, start: 20, end: 24, lines: (19...23).map { "store \($0)" }),
                            ReviewContext(file: draftPath, start: 2, end: 4, lines: (2...4).map { "draft \($0)" })]
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: steps, authorID: "lead")]
        let a = steps[0].id, b = steps[1].id
        func comment(_ id: String, _ file: String, _ line: Int, context: Int?) -> ReviewComment {
            let text = file == storePath ? "store \(line - 1)" : "draft \(line)"
            var c = ReviewComment(version: 1, stepID: a, anchor: ReviewAnchor(file: file, side: "new", start: line, end: line, head: head, lines: [text]), authorID: "human", body: "Comment " + id)
            c.id = id; c.context = context
            return c
        }
        // Written in excerpt 0; on a context-only file before excerpts were remembered; in the diff;
        // and one remembered in an excerpt that doesn't hold its lines (it goes to the one that does).
        guide.comments = [comment("CX", storePath, 22, context: 0), comment("CD", draftPath, 3, context: nil), comment("CS", storePath, 22, context: nil), comment("CR", draftPath, 4, context: 0)]
        guide.comments[2].replies = [ReviewReply(authorID: "lead", body: "An existing reply")]
        let p = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertEqual(p.steps[0].step.context.map(p.contextRange), [20...24, 2...4])
        XCTAssertEqual(p.contextPlacements(step: a), ["CX": 0, "CD": 1, "CR": 1])
        func draft(_ file: String, _ line: Int, context: Int?) -> ReviewDraft {
            var d = ReviewDraft(guideID: guide.id, target: .lines(path: file, side: "new", start: line, end: line), stepID: a, version: 1, title: "Comment on \(file)", excerpt: "")
            d.context = context
            return d
        }
        let inStore = draft(storePath, 22, context: 0), inDraft = draft(draftPath, 3, context: 1), inDiff = draft(storePath, 22, context: nil)
        let reply = ReviewDraft(guideID: guide.id, target: .reply("CS"), version: 1, title: "Reply", excerpt: "")
        let html = ReviewPage.html(p, view: .step(a), expansion: ReviewExpansion(), drafts: [inStore, inDraft, inDiff, reply])
        func block(_ marker: String) throws -> Substring {
            let start = try XCTUnwrap(html.range(of: marker), marker)
            return html[start.lowerBound..<(html[start.upperBound...].range(of: "</section>")?.upperBound ?? html.endIndex)]
        }
        let storeDiff = try block("id=\"file-c\(diff.files.firstIndex { $0.path == storePath }!)\""), excerpt0 = try block("id=\"context-0\""), excerpt1 = try block("id=\"context-1\"")
        // Comment boxes: each in the block it was started in, once.
        XCTAssertTrue(excerpt0.contains("composer-\(inStore.id)") && !storeDiff.contains("composer-\(inStore.id)"), "the box opens at the clicked excerpt, not the file's diff")
        XCTAssertTrue(excerpt1.contains("composer-\(inDraft.id)"), "a context-only file shows the box")
        XCTAssertTrue(storeDiff.contains("composer-\(inDiff.id)") && !excerpt0.contains("composer-\(inDiff.id)"))
        // Threads, each once.
        for (id, place) in [("CX", excerpt0), ("CD", excerpt1), ("CS", storeDiff), ("CR", excerpt1)] {
            XCTAssertTrue(place.contains("id=\"comment-\(id)\""), id)
            XCTAssertEqual(html.components(separatedBy: "id=\"comment-\(id)\"").count, 2, id)
        }
        for (place, draft, comment) in [(storeDiff, inDiff, "CS"), (excerpt0, inStore, "CX"), (excerpt1, inDraft, "CD")] {
            let box = try XCTUnwrap(place.range(of: "id=\"composer-\(draft.id)\""))
            let thread = try XCTUnwrap(place.range(of: "id=\"comment-\(comment)\""))
            XCTAssertLessThan(box.lowerBound, thread.lowerBound)
        }
        let diffThread = try XCTUnwrap(storeDiff.range(of: "id=\"comment-CS\""))
        let threadRowEnd = try XCTUnwrap(storeDiff[diffThread.upperBound...].range(of: "</tr>"))
        let threadRow = storeDiff[diffThread.upperBound..<threadRowEnd.lowerBound]
        let previousReply = try XCTUnwrap(threadRow.range(of: "An existing reply"))
        let replyBox = try XCTUnwrap(threadRow.range(of: #"<div class="tr"><div class="composer" id="composer-\#(reply.id)""#))
        XCTAssertLessThan(previousReply.lowerBound, replyBox.lowerBound, "the reply box remains below the existing reply in the same thread row")
        let split = ReviewPage.html(p, view: .step(a), expansion: ReviewExpansion(), drafts: [inDiff], sideBySide: true)
        XCTAssertLessThan(try XCTUnwrap(split.range(of: "id=\"composer-\(inDiff.id)\"")).lowerBound,
                          try XCTUnwrap(split.range(of: "id=\"comment-CS\"")).lowerBound)
        // The excerpt's line links and rows say which excerpt they are in, so the box opens there.
        XCTAssertTrue(excerpt1.contains("ymux-review://line?n=3&amp;o=&amp;path=Sources/Draft.swift&amp;x=1\""), String(excerpt1))
        XCTAssertTrue(excerpt1.contains("data-x=\"1\"") && !storeDiff.contains("data-x="))
        XCTAssertTrue(ReviewPage.selectionScript.contains("x:a.dataset.x"))
        // The sidebar's list (#204) has them all, in page order; step b shows none of them.
        XCTAssertEqual(p.threads(on: .step(a)).map(\.comment.id), ["CS", "CX", "CD", "CR"])
        XCTAssertTrue(p.threads(on: .step(b)).isEmpty)
        let other = ReviewPage.html(p, view: .step(b), expansion: ReviewExpansion(), drafts: [inStore, inDraft, inDiff])
        for id in ["CX", "CD", "CS", "CR"] { XCTAssertFalse(other.contains("id=\"comment-\(id)\""), id) }
    }
}
