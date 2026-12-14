import XCTest
@testable import YmuxCore

/// Round 4 of the Review tab (#188): what the reviewer can fold and unfold.
final class ReviewRoundFourTests: XCTestCase {
    private func storePage() throws -> (ReviewFixture, ReviewPresentation, ReviewDiff, [ReviewStep]) {
        let (repo, review, base, head) = try ReviewFixture.feature()
        let diff = try review.diff(base: base, head: head)
        let store = diff.files.first { $0.path == "Sources/Store.swift" }!.units.map { "U\($0)" }
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("Store edits", store), ("The rest", diff.units.map(\.label).filter { !store.contains($0) })]), diff)
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead")]
        // A comment whose lines are gone: outdated.
        let gone = ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 3, end: 3, head: head, lines: ["no such line"])
        guide.comments = [ReviewComment(version: 1, stepID: saved.steps[0].id, anchor: gone, authorID: "human", body: "OUTDATED QUESTION")]
        return (repo, ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil)), diff, saved.steps)
    }

    /// Item 7: "Whole file" and opened gaps can be folded again.
    @MainActor func testWholeFileAndOpenedGapsFoldAgain() throws {
        let (repo, p, diff, steps) = try storePage(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let key = "c\(diff.files.firstIndex { $0.path == "Sources/Store.swift" }!)"
        let plain = ReviewPage.html(p, view: .step(steps[0].id), expansion: ReviewExpansion())
        XCTAssertTrue(plain.contains(ReviewPage.link("whole", ["f": key]) + "\">Whole file</a>"))
        XCTAssertFalse(plain.contains("Changed lines only"))
        var whole = ReviewExpansion(); whole.wholeFiles = [key]
        let wholePage = ReviewPage.html(p, view: .step(steps[0].id), expansion: whole)
        XCTAssertTrue(wholePage.contains(ReviewPage.link("whole", ["f": key, "on": "0"]) + "\">Changed lines only</a>"), "the whole file folds back")
        XCTAssertFalse(wholePage.contains(">Whole file</a>"))
        // Open the first gap, then it has a link to hide it again.
        let gap = try XCTUnwrap(plain.range(of: #"ymux-review://gap\?k=([^"&]+)"#, options: .regularExpression).map { String(plain[$0].dropFirst("ymux-review://gap?k=".count)) }).removingPercentEncoding!
        let shown = try XCTUnwrap(plain.range(of: #"⋯ Show (\d+) line"#, options: .regularExpression).map { plain[$0] }.flatMap { Int($0.filter(\.isNumber)) })
        var opened = ReviewExpansion(); opened.gaps = [gap]
        let openedPage = ReviewPage.html(p, view: .step(steps[0].id), expansion: opened)
        XCTAssertTrue(openedPage.contains(ReviewPage.link("gap", ["k": gap, "on": "0"]) + "\">Hide these \(shown) line\(shown == 1 ? "" : "s")</a>"), gap)
        XCTAssertFalse(plain.contains("Hide these"))
    }

    /// Item 8: short author names, the two sides apart, and the question marked
    /// on the message that asks it.
    @MainActor func testThreadsNameTheLeadShortlyAndMarkTheQuestion() throws {
        let (repo, p0, _, steps) = try storePage(); defer { try? FileManager.default.removeItem(at: repo.root) }
        var guide = p0.guide
        var comment = ReviewComment(version: 1, stepID: steps[0].id, anchor: nil, authorID: "human", body: "Which one?")
        comment.replies = [ReviewReply(authorID: "lead-1", authorName: "Goal · 为 #188 写一份 guided review", body: "A or B?", asksUser: true)]
        guide.comments = [comment]
        var p = ReviewPresentation(guide: guide, source: p0.source)
        XCTAssertEqual(p.author("lead-1", stored: "Goal · 为 #188 写一份 guided review"), "Lead", "a lead's conversation title isn't shown")
        XCTAssertEqual(p.author("human", stored: nil), "You")
        p.authors = ["lead-1": "Lead · claude-opus-5-5"]
        let page = ReviewPage.html(p, view: .step(steps[0].id), expansion: ReviewExpansion())
        XCTAssertFalse(page.contains("为 #188"))
        XCTAssertTrue(page.contains(#"<div class="msg human"><div class="av" aria-hidden="true">Y</div><div class="mb"><div class="by"><span class="who">You</span>"#), page)
        XCTAssertTrue(page.contains(#"<div class="msg agent asks"><div class="av" aria-hidden="true">L</div><div class="mb"><div class="by"><span class="who">Lead</span><span class="model">claude-opus-5-5</span>"#))
        XCTAssertTrue(page.contains(#"<span class="pill asked">Asks you</span></div><div class="md"><p>A or B?</p>"#), "the pill is on the question")
        XCTAssertEqual(page.components(separatedBy: "Asks you").count, 2, "once")
    }

    /// Item 5: outdated comments are collapsed behind "Outdated comments (n)".
    @MainActor func testOutdatedCommentsAreCollapsed() throws {
        let (repo, p, _, steps) = try storePage(); defer { try? FileManager.default.removeItem(at: repo.root) }
        XCTAssertTrue(p.comments[0].outdated)
        let page = ReviewPage.html(p, view: .step(steps[0].id), expansion: ReviewExpansion())
        let details = try XCTUnwrap(page.range(of: #"<details class="outdated" id="outdated-[^"]+"><summary>Outdated comments \(1\)</summary>"#, options: .regularExpression), "closed by default")
        let body = page[details.upperBound...]
        XCTAssertLessThan(body.range(of: "OUTDATED QUESTION")!.lowerBound, body.range(of: "</details>")!.lowerBound, "the thread is inside the collapsed section")
        // The page keeps one the reviewer opened across re-renders.
        XCTAssertTrue(ReviewPage.snapshotScript.contains("details[id][open]")); XCTAssertTrue(ReviewPage.restoreBody.contains("e.open=true"))
    }

    /// Item 4: what the guide and ymux show collapsed.
    @MainActor func testCollapsedChangesAreFoldedAndNotBuiltUntilOpened() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let store = diff.files.first { $0.path == "Sources/Store.swift" }!.units.map { "U\($0)" }
        let draft = diff.files.first { $0.path == "Sources/Draft.swift" }!.units.map { "U\($0)" }
        let rest = diff.units.map(\.label).filter { !store.contains($0) && !draft.contains($0) }
        func steps(_ collapse: [[String: Any]], units: [String] = store + draft) throws -> [ReviewStepInput] {
            try ReviewStepInput.parse([["title": "Store", "explanation": "x", "units": units, "collapse": collapse], ["title": "Rest", "explanation": "y", "units": rest]])
        }
        // Checked like units: whole units or files of the step only.
        for (bad, message) in [([["ref": rest[0]]], "isn't in this step's units"), ([["ref": store[0] + ":1-2"]], "not line ranges"), ([["ref": "U999"]], "unknown unit"),
                               ([["ref": "file:Sources/Draft.swift", "reason": String(repeating: "x", count: 201)]], "limited to 200")] {
            XCTAssertThrowsError(try ReviewFixture.resolve(try steps(bad), diff)) { XCTAssertTrue($0.localizedDescription.contains(message), $0.localizedDescription) }
        }
        XCTAssertThrowsError(try ReviewStepInput.parse([["title": "t", "explanation": "x", "units": store, "collapse": ["U1"]]]))
        let saved = try ReviewFixture.resolve(try steps([["ref": "file:Sources/Draft.swift", "reason": "generated from drafts.proto"], ["ref": store[1]]]), diff)
        XCTAssertEqual(saved.steps[0].collapsed?.first?.reason, "generated from drafts.proto")
        XCTAssertEqual(saved.steps[0].collapsed?.count, 2)
        let whole = try ReviewFixture.resolve(try steps([["ref": "*", "reason": "rename only"]]), diff)
        XCTAssertEqual(whole.steps[0].collapsed, [ReviewCollapse(units: [], all: true, reason: "rename only")])
        // A revision keeps a continued step's collapse unless it sends one.
        let v1 = ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: saved.steps, unitKeys: diff.units.map(\.key), authorID: "lead")
        let revised = try ReviewGuides.resolve([ReviewStepInput(title: nil, explanation: nil, units: [], previousStep: 1), ReviewStepInput(title: nil, explanation: nil, units: [], previousStep: 2)],
                                               diff: diff, previous: v1, summary: "s", leastCertain: "l", notVerified: "n", head: head, headLines: { try? String(contentsOf: repo.path($0), encoding: .utf8).components(separatedBy: "\n") })
        XCTAssertEqual(revised.steps[0].collapsed, saved.steps[0].collapsed)

        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [v1]
        let source = ReviewSource.load(guide, version: nil)
        XCTAssertNil(source.highlights.files["Sources/Draft.swift"], "a collapsed file isn't highlighted")
        #if os(macOS)  // Linux: no jsc to highlight with
        XCTAssertNotNil(source.highlights.files["Sources/Store.swift"], "the rest is")
        XCTAssertNotNil(ReviewSource.load(guide, version: nil, expanded: ["Sources/Draft.swift"]).highlights.files["Sources/Draft.swift"], "until it's opened")
        #endif
        let p = ReviewPresentation(guide: guide, source: source)
        let page = ReviewPage.html(p, view: .step(saved.steps[0].id), expansion: ReviewExpansion())
        // The file: its name, counts and reason, and no rows.
        XCTAssertTrue(page.contains(#"<section class="file folded" id="file-c"#))
        XCTAssertTrue(page.contains("generated from drafts.proto · collapsed by the lead"))
        XCTAssertTrue(page.contains("added · +6 −0"), page)
        XCTAssertFalse(page.contains(#"data-p="Sources/Draft.swift" data-k="c""#), "its rows aren't built")
        // A unit of a file whose other lines show: a row that opens it.
        XCTAssertTrue(page.contains(#"<tr class="gap folded""#))
        XCTAssertTrue(page.contains("collapsed line"))
        // Opened: the rows, and a link to collapse it again.
        var open = ReviewExpansion(); open.expanded = ["file:Sources/Draft.swift", "unit:\(diff.unit(Int(store[1].dropFirst())!)!.number)"]
        let opened = ReviewPage.html(p, view: .step(saved.steps[0].id), expansion: open)
        XCTAssertTrue(opened.contains(#"data-p="Sources/Draft.swift" data-k="c""#))
        XCTAssertTrue(opened.contains(ReviewPage.link("expand", ["k": "file:Sources/Draft.swift", "on": "0"]) + "\" title="))
        XCTAssertTrue(opened.contains("Collapse these lines"))
        XCTAssertFalse(opened.contains(#"<tr class="gap folded""#))
        // The whole step collapsed, and the e key's script.
        var wholeGuide = guide; wholeGuide.versions[0].steps = whole.steps
        let wholePage = ReviewPage.html(ReviewPresentation(guide: wholeGuide, source: source), view: .step(whole.steps[0].id), expansion: ReviewExpansion())
        XCTAssertEqual(wholePage.components(separatedBy: #"<section class="file folded""#).count - 1, 2, "both files")
        XCTAssertTrue(wholePage.contains("rename only · collapsed by the lead"))
        XCTAssertTrue(ReviewPage.expandScript.contains("data-expand"))
    }

    /// #219, #221: every file can be collapsed, and the one link that does it sits at
    /// the start of the header whether the file is open or collapsed. #220: headers stick.
    @MainActor func testEveryFileCollapsesFromTheSameHeaderLink() throws {
        let (repo, p, _, steps) = try storePage(); defer { try? FileManager.default.removeItem(at: repo.root) }
        func header(_ page: String, _ path: String) -> String? {
            guard let at = page.range(of: "<span class=\"path\">" + path + "</span>") else { return nil }
            let start = page[..<at.lowerBound].range(of: "<div class=\"fh\">", options: .backwards)!.upperBound
            return String(page[start..<at.lowerBound])
        }
        let path = "Sources/Store.swift"
        for view in [ReviewView.step(steps[0].id), .all] {
            // Open by default: the header starts with the collapse link; no "Collapse" text link on the right.
            let open = ReviewPage.html(p, view: view, expansion: ReviewExpansion())
            let close = ReviewPage.link("expand", ["k": "closed:file:" + path, "on": "1"])
            XCTAssertEqual(header(open, path), "<a class=\"tog\" href=\"\(close)\" title=\"Collapse this file\" aria-label=\"Collapse this file\" aria-expanded=\"true\">▾</a>", "\(view)")
            XCTAssertFalse(open.contains(">Collapse</a>"))
            XCTAssertTrue(open.contains("data-p=\"\(path)\" data-k=\"c\""), "its rows are shown")
            // Collapsed by the reviewer: same place, the opposite link; no rows; the note says who.
            var closed = ReviewExpansion(); closed.expanded = ["closed:file:" + path]
            let page = ReviewPage.html(p, view: view, expansion: closed)
            let reopen = ReviewPage.link("expand", ["k": "closed:file:" + path, "on": "0"])
            XCTAssertEqual(header(page, path), "<a class=\"tog\" href=\"\(reopen)\" title=\"Show this file\" aria-label=\"Show this file\" aria-expanded=\"false\">▸</a>")
            XCTAssertFalse(page.contains("data-p=\"\(path)\" data-k=\"c\""), "its rows aren't built")
            XCTAssertTrue(page.contains("collapsed by you"))
            XCTAssertFalse(page.contains(">Show</a>"))
            // The reviewer's own collapse isn't what `e` reopens or collapses: no data-collapse on open files.
            XCTAssertFalse(open.contains("data-collapse=\"\(close)\""))
        }
        // A file ymux collapses keeps its keys, with the link in the same place.
        let auto = ReviewPage.fileFold("file:yarn.lock", auto: .init(text: "lock file", byAgent: false), ReviewExpansion())
        XCTAssertTrue(auto.collapsed); XCTAssertEqual(auto.toggle, ReviewPage.link("expand", ["k": "file:yarn.lock", "on": "1"]))
        var opened = ReviewExpansion(); opened.expanded = ["file:yarn.lock"]
        XCTAssertEqual(ReviewPage.fileFold("file:yarn.lock", auto: .init(text: "lock file", byAgent: false), opened).toggle, ReviewPage.link("expand", ["k": "file:yarn.lock", "on": "0"]))
        // Sticky headers need the file box to clip without becoming a scroll container.
        let css = ReviewPage.html(p, view: .all, expansion: ReviewExpansion())
        XCTAssertTrue(css.contains("position:sticky;top:0")); XCTAssertTrue(css.contains("section.file{") && css.contains("overflow:clip"))
    }

    /// Item 4: well-known generated and vendored files.
    func testWellKnownGeneratedFilesCollapseByThemselves() {
        for path in ["package-lock.json", "web/yarn.lock", "pnpm-lock.yaml", "Package.resolved", "x.xcworkspace/xcshareddata/swiftpm/Package.resolved", "Cargo.lock", "go.sum",
                     "poetry.lock", "Gemfile.lock", "composer.lock"] { XCTAssertEqual(ReviewCollapsing.automatic(path), "lock file", path) }
        XCTAssertEqual(ReviewCollapsing.automatic("static/app.min.js"), "minified"); XCTAssertEqual(ReviewCollapsing.automatic("a.MIN.CSS"), "minified")
        XCTAssertEqual(ReviewCollapsing.automatic("api/v1/service.pb.go"), "generated code")
        XCTAssertEqual(ReviewCollapsing.automatic("Vendor/GhosttyKit/include/x.h"), "vendored code")
        XCTAssertEqual(ReviewCollapsing.automatic("third_party/zlib/zlib.c"), "vendored code")
        for path in ["Sources/Vendor.swift", "vendor", "go.mod", "package.json", "src/lockfile.ts", "main.go"] { XCTAssertNil(ReviewCollapsing.automatic(path), path) }
    }

    /// Item 9: `path:line` in agent text links to the lines; only files of the checkout.
    @MainActor func testCodeReferencesLinkToTheirLinesInsideTheCheckoutOnly() throws {
        try skipOnLinux(.markdown)
        let (repo, p0, _, steps) = try storePage(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let root = repo.root.path
        func target(_ text: String, line: Bool = true) -> String? { ReviewPage.codeTarget(text, p0, needsLine: line).map { "\($0.path):\($0.start)-\($0.end)" } }
        XCTAssertEqual(target("Sources/Store.swift:5"), "Sources/Store.swift:5-5")
        XCTAssertEqual(target("Sources/Store.swift:5-9"), "Sources/Store.swift:5-9")
        XCTAssertEqual(target("Sources/Store.swift#L31"), "Sources/Store.swift:31-31")
        XCTAssertEqual(target("Sources/Store.swift#L3-L4"), "Sources/Store.swift:3-4")
        XCTAssertEqual(target("./Sources/Store.swift:2:7"), "Sources/Store.swift:2-2", "a column is dropped")
        XCTAssertEqual(target("Store.swift:12"), "Sources/Store.swift:12-12", "a changed file's bare name")
        XCTAssertEqual(target(root + "/Sources/Store.swift:3"), "Sources/Store.swift:3-3")
        XCTAssertEqual(target("README.md:1"), "README.md:1-1", "a file of the checkout outside the diff")
        XCTAssertNil(target("README.md", line: true), "a code span needs a line")
        XCTAssertEqual(target("Sources/Store.swift", line: false), "Sources/Store.swift:1-1", "a Markdown link to a changed file")
        for bad in ["../outside.swift:1", "Sources/../../x:1", "/etc/passwd:1", "https://example.com/a.swift:1", "file:///etc/hosts:1", "javascript:alert(1)", "-x:1", "10:30", "~/x:1", "Sources/Nope.swift:1", "a b.swift:1"] {
            XCTAssertNil(target(bad), bad)
        }
        // On the page: code spans and Markdown links in agent text, nothing else.
        var guide = p0.guide
        var comment = ReviewComment(version: 1, stepID: steps[0].id, anchor: nil, authorID: "human", body: "q")
        comment.replies = [ReviewReply(authorID: "lead", body: "See `Sources/Store.swift:5` and [the check](Sources/Store.swift#L31), not [this](../x.swift:1) or `10:30`; [web](https://example.com).")]
        guide.comments = [comment]
        let page = ReviewPage.html(ReviewPresentation(guide: guide, source: p0.source), view: .step(steps[0].id), expansion: ReviewExpansion())
        XCTAssertTrue(page.contains(#"<a class="codelink" href="ymux-review://goto?path=Sources/Store.swift&amp;line=5&amp;end=5"><code>Sources/Store.swift:5</code></a>"#), page)
        XCTAssertTrue(page.contains(#"<a class="codelink" href="ymux-review://goto?path=Sources/Store.swift&amp;line=31&amp;end=31">the check</a>"#))
        XCTAssertTrue(page.contains("not this or <code>10:30</code>"), "an unsafe target stays text")
        XCTAssertTrue(page.contains(#"<a href="https://example.com">web</a>"#))
        // The discussion's rendering is unchanged.
        XCTAssertFalse(LedgerMarkdown.render("`Sources/Store.swift:5`").contains("codelink"))
        let url = try XCTUnwrap(URL(string: "ymux-review://goto?path=Sources/Store.swift&line=5&end=5"))
        XCTAssertEqual(ReviewPage.action(url)?.values["path"], "Sources/Store.swift")
    }

    /// Item 9: a reply's commit shows its changes under it, collapsed.
    @MainActor func testAReplysCommitShowsItsChangesUnderIt() throws {
        let (repo, p0, _, steps) = try storePage(); defer { try? FileManager.default.removeItem(at: repo.root) }
        try repo.write("Sources/Store.swift", (1...41).map { $0 == 41 ? "store fix" : "store \($0)" }.joined(separator: "\n") + "\n")
        let fix = try repo.commit("fix")
        var guide = p0.guide
        var comment = ReviewComment(version: 1, stepID: steps[0].id, anchor: nil, authorID: "human", body: "q")
        comment.replies = [ReviewReply(authorID: "lead", body: "Done.", commit: fix), ReviewReply(authorID: "lead", body: "Bad.", commit: "-notacommit")]
        guide.comments = [comment]
        // Closed: a link, nothing read (R4-3).
        let closed = ReviewSource.load(guide, version: nil)
        XCTAssertTrue(closed.commits.isEmpty)
        let closedPage = ReviewPage.html(ReviewPresentation(guide: guide, source: closed), view: .comments, expansion: ReviewExpansion())
        XCTAssertTrue(closedPage.contains(ReviewPage.link("expand", ["k": "commit:" + fix]) + "\">▸ Show changes in <code>\(fix.prefix(7))</code></a>"), String(closedPage.suffix(3000)))
        // Opened: its changed lines; a name that isn't a commit says so.
        let source = ReviewSource.load(guide, version: nil, commits: [fix, "-notacommit"])
        var open = ReviewExpansion(); open.expanded = ["commit:" + fix, "commit:-notacommit"]
        let page = ReviewPage.html(ReviewPresentation(guide: guide, source: source), view: .comments, expansion: open)
        XCTAssertTrue(page.contains("▾ Hide changes in <code>\(fix.prefix(7))</code></a> <span class=\"muted\">+3 −3</span>"), page)
        XCTAssertTrue(page.contains(">store fix<") || page.contains("store fix</"), "its changed lines")
        XCTAssertTrue(page.contains("can't show it here"), "the bad name")
    }

    /// R4-3: a small review isn't held up by large commits its replies name, and
    /// an opened one that is too large says so instead of loading it all.
    @MainActor func testLargeReplyCommitsLoadOnlyWhenOpenedAndAreBounded() throws {
        let (repo, p0, _, steps) = try storePage(); defer { try? FileManager.default.removeItem(at: repo.root) }
        var shas: [String] = []
        // Large commits in the history whose changes the current diff doesn't have.
        for k in 0..<3 {
            try repo.write("Big.txt", (0..<60_000).map { "line \($0) of a large generated file \(k)" }.joined(separator: "\n") + "\n")
            shas.append(try repo.commit("big \(k)"))
            try FileManager.default.removeItem(at: repo.path("Big.txt")); try repo.commit("remove \(k)")
        }
        var guide = p0.guide
        var comment = ReviewComment(version: 1, stepID: steps[0].id, anchor: nil, authorID: "human", body: "q")
        comment.replies = shas.map { ReviewReply(authorID: "lead", body: "Done.", commit: $0) }
        guide.comments = [comment]
        let started = Date()
        XCTAssertTrue(ReviewSource.load(guide, version: nil).commits.isEmpty)
        let opened = ReviewSource.load(guide, version: nil, commits: [shas[0]])
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
        guard case .failure(let error) = opened.commits[shas[0]] else { return XCTFail("a 2 MB diff isn't previewed") }
        XCTAssertTrue(error.localizedDescription.contains("more than"), error.localizedDescription)
        XCTAssertEqual(opened.commits.count, 1, "only the opened one")
    }

    /// Item 10: pictures are checked by content, copied into ymux's storage and
    /// shown only from there; a step can have its own diagram.
    @MainActor func testStepPicturesAreStoredAndShownOnlyFromYmuxStorage() async throws {
        let (repo, review, _, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-media-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: dir) }
        // Kinds by content.
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13]), gif = Data("GIF89a....".utf8), jpg = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2])
        let mp4 = Data([0, 0, 0, 24] + Array("ftypisom".utf8) + [0, 0, 0, 0]), svg = Data(#"<?xml version="1.0"?><!-- x --><svg xmlns="http://www.w3.org/2000/svg"><rect/></svg>"#.utf8)
        XCTAssertEqual([png, gif, jpg, mp4, svg].map(ReviewMedia.kind), ["png", "gif", "jpg", "mp4", "svg"])
        XCTAssertNil(ReviewMedia.kind(of: Data("<html><svg/></html>".utf8))); XCTAssertNil(ReviewMedia.kind(of: Data("just text".utf8)))
        try repo.write("shots/after.png", ""); try png.write(to: repo.path("shots/after.png"))
        let outside = dir.appendingPathComponent("demo.gif"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); try gif.write(to: outside)
        try repo.write("notes.txt", "not a picture")
        let folder = dir.appendingPathComponent("review-media")
        let stored = ReviewMedia.store(["Before ![after](shots/after.png) and ![demo](\(outside.path))", "![x](https://example.com/a.png) ![y](notes.txt) ![z](missing.png)"], checkout: repo.root.path, folder: folder)
        XCTAssertEqual(stored.errors.count, 2, "\(stored.errors)")
        XCTAssertTrue(stored.errors.allSatisfy { $0.hasPrefix("Step 2: ") })
        // A remote picture is left as text with a warning (#417), not an error: a PR description is pasted as it is.
        XCTAssertEqual(stored.warnings.count, 1); XCTAssertTrue(stored.warnings[0].hasPrefix("Step 2: https://example.com/a.png isn't loaded"), "\(stored.warnings)")
        XCTAssertTrue(stored.texts[1].contains("![x](https://example.com/a.png)"))
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(names.count, 2); XCTAssertTrue(names.allSatisfy(ReviewMedia.isName))
        XCTAssertTrue(stored.texts[0].contains("![after](ymux-media:"), stored.texts[0]); XCTAssertFalse(stored.texts[0].contains("shots/after.png"))
        // Stored references stay valid only for stored files.
        XCTAssertTrue(ReviewMedia.store([stored.texts[0]], checkout: repo.root.path, folder: folder).errors.isEmpty)
        XCTAssertFalse(ReviewMedia.store(["![x](ymux-media:" + String(repeating: "0", count: 64) + ".png)"], checkout: repo.root.path, folder: folder).errors.isEmpty)
        // At most countLimit files per version.
        let many = (0...ReviewMedia.countLimit).map { i -> String in
            let file = dir.appendingPathComponent("p\(i).png"); try? (png + Data([UInt8(i)])).write(to: file); return "![p](\(file.path))"
        }
        XCTAssertTrue(ReviewMedia.store([many.joined(separator: " ")], checkout: repo.root.path, folder: dir.appendingPathComponent("other")).errors.contains { $0.contains("at most \(ReviewMedia.countLimit)") })
        // Shown as <img> or <video> from ymux's scheme only; other targets stay text; CSP allows only that scheme.
        let name = names.first { $0.hasSuffix(".png") }!
        XCTAssertEqual(ReviewMedia.html("ymux-media:" + name, alt: "after"), #"<img class="media" loading="lazy" src="ymux-media://media/"# + name + #"" alt="after"><span class="caption">after</span>"#)
        XCTAssertTrue(ReviewMedia.html("ymux-media:" + String(repeating: "a", count: 64) + ".mp4", alt: "").hasPrefix("<video class=\"media\" controls"))
        XCTAssertEqual(ReviewMedia.html("https://example.com/a.png", alt: "x"), "![x](https://example.com/a.png)")
        XCTAssertEqual(ReviewMedia.html("ymux-media:../x.png", alt: "x"), "![x](ymux-media:../x.png)")

        // Through the save tool: the explanation points at the copy, the step has its diagram.
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Pictures"])
        let first = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]) as! Object
        let units = (1...(first["units"] as! Int)).map { "U\($0)" }
        let diagram: Object = ["nodes": [["id": "a", "label": "Store", "kind": "changed"], ["id": "b", "label": "Draft", "kind": "new", "step": 1]], "edges": [["from": "a", "to": "b", "label": "saves"]]]
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": string(first["base"]), "head": head,
            "summary": "s", "least_certain": "l", "not_verified": "n", "steps": [["title": "All of it", "explanation": "Looks like ![after](shots/after.png)", "units": units, "diagram": diagram]]]) as! Object
        let guide = try XCTUnwrap(c.reviewGuide(string(saved["guide_id"])))
        let step = try XCTUnwrap(guide.latest?.steps.first)
        XCTAssertEqual(step.diagram?.nodes.count, 2)
        XCTAssertTrue(step.explanation.contains("ymux-media:"), step.explanation)
        let mediaFolder = try XCTUnwrap(c.reviewMediaFolder(goal.id))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mediaFolder.path).count, 1)
        // A remote picture saves with a warning (#417) and shows as text, never loaded.
        let remote = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": string(first["base"]), "head": head,
            "summary": "s", "least_certain": "l", "not_verified": "n", "revises": 1, "steps": [["previous_step": 1, "explanation": "![x](https://example.com/a.png)"]]]) as! Object
        XCTAssertTrue(((remote["warnings"] as? [String]) ?? []).contains { $0.contains("https://example.com/a.png isn't loaded") }, "\(remote)")
        let remoteGuide = try XCTUnwrap(c.reviewGuide(string(saved["guide_id"])))
        let remotePage = ReviewPage.html(ReviewPresentation(guide: remoteGuide, source: ReviewSource.load(remoteGuide, version: nil)), view: .step(step.id), expansion: ReviewExpansion())
        XCTAssertTrue(remotePage.contains("![x](https://example.com/a.png)") && !remotePage.contains("src=\"https://example.com"), remotePage)
        let page = ReviewPage.html(ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil)), view: .step(step.id), expansion: ReviewExpansion())
        XCTAssertTrue(page.contains(#"<img class="media" loading="lazy" src="ymux-media://media/"#))
        // Stored media, and pictures pasted into comments from the goal's own assets (#256).
        XCTAssertTrue(page.contains("img-src ymux-media: ymux-asset:; media-src ymux-media:"), "no remote pictures")
        XCTAssertTrue(page.contains(#"<figure class="diagram">"#), "the step's diagram")
        _ = review
    }

    /// R4-1: comments posted, and resolutions made, while the media of a save is
    /// copied stay; a version saved meanwhile makes the save stale instead.
    @MainActor func testASaveKeepsWhatChangedWhileItsMediaCopied() async throws {
        let (repo, _, _, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-race-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Race"])
        let diff = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": "main"]) as! Object
        let units = (1...(diff["units"] as! Int)).map { "U\($0)" }
        func save(_ explanation: String, revises: Int) async throws -> Object {
            try await c.reviewTool("ymux_save_review_guide", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": string(diff["base"]), "head": head, "summary": "s",
                "least_certain": "l", "not_verified": "n", "revises": revises, "steps": [["title": "All", "explanation": explanation, "units": units]]]) as! Object
        }
        let first = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: ["goal_id": goal.id, "worktree": repo.root.path, "base": string(diff["base"]), "head": head, "summary": "s",
            "least_certain": "l", "not_verified": "n", "steps": [["title": "All", "explanation": "x", "units": units]]]) as! Object
        let guideID = string(first["guide_id"])
        let old = try await c.postReviewComment(guideID: guideID, version: 1, stepID: nil, anchor: nil, text: "Earlier comment")
        // Twenty large pictures, so the copy takes a while.
        var pictures: [String] = []
        for k in 0..<20 {
            let file = dir.appendingPathComponent("p\(k).png")
            try (Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, UInt8(k)]) + Data(count: 2_900_000)).write(to: file)
            pictures.append("![p](\(file.path))")
        }
        let folder = try XCTUnwrap(c.reviewMediaFolder(goal.id))
        func copying() async throws -> Int {
            for _ in 0..<5000 { if let n = try? FileManager.default.contentsOfDirectory(atPath: folder.path).count, n > 0 { return n }; try await Task.sleep(nanoseconds: 500_000) }
            return 0
        }
        let saving = Task { try await save(pictures.joined(separator: " "), revises: 1) }
        let copied = try await copying()
        XCTAssertTrue((1..<20).contains(copied), "changes arrive while the media copies (\(copied) of 20 copied)")
        try c.setReviewCommentResolved(guideID: guideID, commentID: old.id, resolved: true)
        let posted = try await c.postReviewComment(guideID: guideID, version: 1, stepID: nil, anchor: nil, text: "POSTED WHILE COPYING MEDIA")
        let saved = try await saving.value
        XCTAssertEqual(saved["version"] as? Int, 2)
        let guide = try XCTUnwrap(c.reviewGuide(guideID))
        XCTAssertEqual(guide.versions.count, 2)
        XCTAssertTrue(guide.comments.contains { $0.id == posted.id }, "the posted comment stays")
        XCTAssertNotNil(guide.comment(old.id)?.resolvedAt, "and the resolution")
        // On disk too (read with sqlite3: the coordinator holds the folder's lock).
        let sqlite = Process(), output = Pipe()
        sqlite.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        sqlite.arguments = ["-readonly", dir.appendingPathComponent("data/ymux.sqlite").path, "SELECT data FROM items WHERE data LIKE '%POSTED WHILE COPYING MEDIA%'"]
        // Read before waiting: output that fills the pipe would keep sqlite3 from exiting.
        sqlite.standardOutput = output; try sqlite.run()
        let row = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        sqlite.waitUntilExit()
        XCTAssertTrue(row.contains("POSTED WHILE COPYING MEDIA"), "on disk too")
        // A version saved meanwhile: the save is stale and changes nothing.
        try FileManager.default.removeItem(at: folder)
        let racing = Task { try await save(pictures.joined(separator: " ") + " again", revises: 2) }
        _ = try await copying()
        let g = try XCTUnwrap(c.state.goals?.firstIndex { $0.id == goal.id }), i = try XCTUnwrap(c.state.goals?[g].reviewGuides?.firstIndex { $0.id == guideID })
        var meanwhile = guide.versions[1]; meanwhile.number = 3
        c.state.goals?[g].reviewGuides?[i].versions.append(meanwhile)
        do { _ = try await racing.value; XCTFail("a version saved meanwhile makes it stale") }
        catch { XCTAssertTrue(error.localizedDescription.contains("was saved while this one was being saved"), error.localizedDescription) }
        XCTAssertEqual(c.reviewGuide(guideID)?.versions.map(\.number), [1, 2, 3])
    }

    /// R4-4: reading the commented file for a comment's place doesn't follow a
    /// symlink and doesn't read past the size limit.
    func testTheCommentedFileIsReadOnlyAsARegularFileWithinTheLimit() async throws {
        let (repo, _, _, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-outside-" + UUID().uuidString + ".txt"); defer { try? FileManager.default.removeItem(at: outside) }
        try Data(repeating: 65, count: 6 * 1024 * 1024).write(to: outside)
        try FileManager.default.createSymbolicLink(atPath: repo.path("link.txt").path, withDestinationPath: outside.path)
        try Data(repeating: 66, count: ReviewRepository.fileLimit + 10).write(to: repo.path("big.txt"))
        func file(_ name: String) async -> ReviewWorkingFile {
            await Coordinator.checkoutFacts(worktree: repo.root.path, anchor: ReviewAnchor(file: name, side: "new", start: 1, end: 1, head: head, lines: ["x"])).file
        }
        let link = await file("link.txt"), big = await file("big.txt"), gone = await file("gone.swift"), store = await file("Sources/Store.swift")
        XCTAssertEqual(link, .unknown); XCTAssertEqual(big, .unknown); XCTAssertEqual(gone, .missing)
        guard case .lines(let lines) = store else { return XCTFail("a regular file is read") }
        XCTAssertEqual(lines[4], "store 5 changed")
    }

    /// R4-6 and R4-7: each goal has its own pictures, and pictures a version
    /// already had count toward its limits.
    @MainActor func testPicturesBelongToTheirGoalAndAllCountTowardTheLimits() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-goals-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead-thread"
        c.state.sessions = [lead]
        let a = try c.updateGoal(managerID: lead.id, args: ["title": "A"]), b = try c.updateGoal(managerID: lead.id, args: ["title": "B"])
        let fa = try XCTUnwrap(c.reviewMediaFolder(a.id)), fb = try XCTUnwrap(c.reviewMediaFolder(b.id))
        XCTAssertNotEqual(fa, fb); XCTAssertNil(c.reviewMediaFolder("../x"))
        let png = dir.appendingPathComponent("a.png"); try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1]).write(to: png)
        let stored = ReviewMedia.store(["![a](\(png.path))"], checkout: dir.path, folder: fa)
        XCTAssertTrue(stored.errors.isEmpty)
        let reference = try XCTUnwrap(stored.texts[0].range(of: #"ymux-media:[0-9a-f]+\.png"#, options: .regularExpression).map { String(stored.texts[0][$0]) })
        XCTAssertTrue(ReviewMedia.store(["![a](\(reference))"], checkout: dir.path, folder: fa).errors.isEmpty, "A's own picture")
        XCTAssertTrue(ReviewMedia.store(["![a](\(reference))"], checkout: dir.path, folder: fb).errors.first?.contains("isn't a picture ymux has for this goal") == true, "not B's")
        // Twenty pictures A already has, and one more.
        var references: [String] = []
        for k in 0..<ReviewMedia.countLimit {
            let file = dir.appendingPathComponent("p\(k).png"); try (Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data([UInt8(k), 2])).write(to: file)
            references.append(ReviewMedia.store(["![p](\(file.path))"], checkout: dir.path, folder: fa).texts[0])
        }
        let svg = dir.appendingPathComponent("x.svg"); try Data(#"<svg xmlns="http://www.w3.org/2000/svg"/>"#.utf8).write(to: svg)
        XCTAssertTrue(ReviewMedia.store([references.joined(separator: " ") + " ![x](\(svg.path))"], checkout: dir.path, folder: fa).errors.contains { $0.contains("at most \(ReviewMedia.countLimit)") })
        XCTAssertTrue(ReviewMedia.store([references.joined(separator: " ") + " " + references[0]], checkout: dir.path, folder: fa).errors.isEmpty, "the same picture twice counts once")
    }

    /// R4-8: a step collapses only units it holds whole.
    @MainActor func testAStepCannotCollapseLinesAnotherStepHolds() throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let store = diff.files.first { $0.path == "Sources/Store.swift" }!.units.map { "U\($0)" }
        let rest = diff.units.map(\.label).filter { !store.contains($0) }
        let split = try ReviewStepInput.parse([["title": "A", "explanation": "x", "units": [store[0] + ":1-2"], "collapse": [["ref": store[0], "reason": "A is generated"]]],
                                               ["title": "B", "explanation": "y", "units": [store[0] + ":3"] + Array(store.dropFirst()) + rest]])
        XCTAssertThrowsError(try ReviewFixture.resolve(split, diff)) { XCTAssertTrue($0.localizedDescription.contains("other steps hold some of its lines"), $0.localizedDescription) }
        let whole = try ReviewStepInput.parse([["title": "A", "explanation": "x", "units": [store[0]], "collapse": [["ref": store[0]]]], ["title": "B", "explanation": "y", "units": Array(store.dropFirst()) + rest]])
        XCTAssertNotNil(try ReviewFixture.resolve(whole, diff).steps[0].collapsed)
    }

    /// R4-9: a link to a line deep in a long file shows that line.
    @MainActor func testALinkedLineShowsWhateverFoldsIt() throws {
        let (repo, review, _, _) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        try repo.write("Long.swift", (1...2001).map { "long \($0)" }.joined(separator: "\n") + "\n")
        let head = try repo.commit("long")
        let base = try review.mergeBase(review.commit("main"), head), diff = try review.diff(base: base, head: head)
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("All", diff.units.map(\.label))]), diff)
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead")]
        let p = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        XCTAssertNotNil(ReviewPage.codeTarget("Long.swift:1900", p, needsLine: true))
        XCTAssertFalse(ReviewPage.html(p, view: .step(saved.steps[0].id), expansion: ReviewExpansion()).contains(#"data-n="1900""#), "past the long section's fold")
        var linked = ReviewExpansion(); linked.targets = ["c:Long.swift": 1900...1900]
        XCTAssertTrue(ReviewPage.html(p, view: .step(saved.steps[0].id), expansion: linked).contains(#"data-n="1900""#), "the link shows it")
        // An unchanged line in a gap shows too.
        var gap = ReviewExpansion(); gap.targets = ["c:Sources/Store.swift": 20...20]
        XCTAssertTrue(ReviewPage.html(p, view: .all, expansion: gap).contains(#"data-p="Sources/Store.swift" data-k="c" data-o="" data-n="20""#))
        XCTAssertFalse(ReviewPage.html(p, view: .all, expansion: ReviewExpansion()).contains(#"data-p="Sources/Store.swift" data-k="c" data-o="" data-n="20""#))
    }

    /// R4-11: video byte ranges, including the last n bytes.
    func testByteRanges() {
        XCTAssertEqual(ReviewMedia.byteRange("bytes=-4", count: 10), 6..<10)
        XCTAssertEqual(ReviewMedia.byteRange("bytes=2-5", count: 10), 2..<6)
        XCTAssertEqual(ReviewMedia.byteRange("bytes=7-", count: 10), 7..<10)
        XCTAssertEqual(ReviewMedia.byteRange("bytes=8-100", count: 10), 8..<10)
        XCTAssertEqual(ReviewMedia.byteRange("bytes=-40", count: 10), 0..<10)
        for whole in [nil, "", "bytes=5-2", "bytes=10-", "bytes=-0", "bytes=a-b", "bytes=0-1,4-5", "items=0-1", "bytes=-"] { XCTAssertNil(ReviewMedia.byteRange(whole, count: 10), whole ?? "nil") }
    }
}
