#if os(macOS)  // runs the page in WKWebView
import AppKit
import WebKit
import XCTest
@testable import YmuxCore

/// Table column widths come from WebKit's automatic table layout, so #251 is measured in a real web view.
@MainActor final class LedgerTableLayoutTests: XCTestCase {
    private final class Loader: NSObject, WKNavigationDelegate {
        var done: CheckedContinuation<Void, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?.resume(); done = nil }
    }
    private let loader = Loader()

    private func page(_ html: String, width: Double = 900) async -> WKWebView {
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 700), configuration: WKWebViewConfiguration())
        view.navigationDelegate = loader
        await withCheckedContinuation { continuation in
            loader.done = continuation
            view.loadHTMLString(html, baseURL: nil)
        }
        return view
    }

    private func number(_ view: WKWebView, _ script: String) async throws -> Double {
        try await view.evaluateJavaScript(script) as? Double ?? -1
    }

    /// How many lines the first match's text takes: a word broken after every letter takes one per letter.
    private func lines(_ view: WKWebView, _ selector: String) async throws -> Double {
        try await number(view, "(()=>{const r=document.createRange();r.selectNodeContents(document.querySelector('\(selector)'));return new Set([...r.getClientRects()].map(x=>Math.round(x.top))).size})()")
    }

    /// The issue's table: one short column beside one with long text.
    private let table = """
    | Lorem | Ipsum |
    | --- | --- |
    | `loremIps` | Lorem ipsum dolor sit amet (`loremIpsumDolorSitAmetCo`). Consectetur adipiscing **elit sed** do eiusmod tempor (UT incididunt ut labore et dolore magna aliqua); ut enim ad minim tempor-incidid veniam quis nostrud exercitation ullamco laboris. 0.1234.0 (#12345) nisi ut aliquip ex ea commodo consequat duis aute, irure dolor `aliquam`. |
    | `sed` | Lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod. Tempor incididunt ut labore et dolore magna aliqua ut enim ad minim. |
    """

    func testShortColumnKeepsItsWordsWholeBesideLongText() async throws {
        let view = await page(LedgerMarkdown.document(LedgerMarkdown.render(table)))
        let header = try await lines(view, "th"), code = try await lines(view, "td code")
        XCTAssertEqual(header, 1, "\"Lorem\" broke across lines")
        XCTAssertEqual(code, 1, "`loremIps` broke across lines")
    }

    func testTokenWiderThanTheThreadScrollsInsideItsTable() async throws {
        let token = String(repeating: "x", count: 400)
        let view = await page(LedgerMarkdown.document(LedgerMarkdown.render("| A | B |\n| --- | --- |\n| short | \(token) |")), width: 500)
        let hidden = try await number(view, "(()=>{const t=document.querySelector('.table');return t.scrollWidth-t.clientWidth})()")
        let page = try await number(view, "document.documentElement.scrollWidth-document.documentElement.clientWidth")
        XCTAssertGreaterThan(hidden, 0, "the table should scroll")
        XCTAssertEqual(page, 0, "the page itself should not scroll sideways")
    }

    func testProseOutsideTablesStillBreaksALongToken() async throws {
        let view = await page(LedgerMarkdown.document(LedgerMarkdown.render(String(repeating: "x", count: 400))), width: 500)
        let overflow = try await number(view, "document.documentElement.scrollWidth-document.documentElement.clientWidth")
        XCTAssertEqual(overflow, 0)
    }

    /// The Review page shares this stylesheet; its diff lines must keep wrapping rather than scroll.
    func testReviewDiffLineStillBreaksALongToken() async throws {
        let row = "<table class=\"diff\"><tr><td class=\"ln\">120</td><td class=\"sg\">+</td><td class=\"cd\">\(String(repeating: "x", count: 400))</td></tr></table>"
        let view = await page(LedgerMarkdown.document(row, style: ReviewPage.style(.classic)), width: 500)
        let overflow = try await number(view, "document.documentElement.scrollWidth-document.documentElement.clientWidth")
        let number = try await lines(view, "td.ln"), code = try await lines(view, "td.cd")
        XCTAssertEqual(overflow, 0)
        XCTAssertEqual(number, 1)
        XCTAssertGreaterThan(code, 1)
    }

    /// #255: a line comment's thread sits in a cell of the file's diff table, so wide content in it must
    /// scroll in its own box instead of widening that table past the file section, which cuts it off.
    func testWideReplyInALineThreadScrollsInsideTheFileSection() async throws {
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        let store = diff.files.first { $0.path == "Sources/Store.swift" }!.units.map { "U\($0)" }
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("Store edits", store), ("The rest", diff.units.map(\.label).filter { !store.contains($0) })]), diff)
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead")]
        var comment = ReviewComment(version: 1, stepID: saved.steps[0].id, anchor: ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 5, end: 6, head: head, lines: ["store 5 changed", "store inserted"]), authorID: "human", body: "Why?")
        let prose = (1...6).map { _ in "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore." }.joined(separator: " ")
        let cell = "Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris nisi ut aliquip ex ea commodo consequat"
        let wide = "| Lorem | Ipsum | Dolor | Consectetur |\n| --- | --- | --- | --- |\n" + (1...3).map { k in "| `loremIpsumDolorSitAmetConsectet\(k)` | `loremIpsumDolorSit.ametConsecteturAdip()` | \(cell) | \(cell) |" }.joined(separator: "\n")
        let code = "```\n" + "let lorem = ipsum(" + (1...30).map { "dolor\($0)" }.joined(separator: ", ") + ")\n```"
        comment.replies = [ReviewReply(authorID: "lead", body: prose + "\n\n" + wide + "\n\n" + code)]
        guide.comments = [comment]
        let p = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        let html = ReviewPage.html(p, view: .step(saved.steps[0].id), expansion: ReviewExpansion())
        XCTAssertTrue(html.contains("<tr class=\"threadrow\">"), "the thread sits in the diff table")
        for width in [900.0, 700] {
            let view = await page(html, width: width)
            func measure(_ expression: String) async throws -> Double {
                try await number(view, "(()=>{const s=[...document.querySelectorAll('section.file')].find(s=>s.querySelector('tr.threadrow')),r=s.getBoundingClientRect(),m=[...s.querySelectorAll('tr.threadrow .msg')].at(-1),q=x=>m.querySelector(x);return \(expression)})()")
            }
            let table = try await measure("s.querySelector('table.diff').getBoundingClientRect().right-r.right")
            let text = try await measure("q('.md p').getBoundingClientRect().right-r.right")
            let rows = try await measure("(()=>{const g=document.createRange();g.selectNodeContents(q('.md p'));return new Set([...g.getClientRects()].map(x=>Math.round(x.top))).size})()")
            let wrapper = try await measure("q('.md .table').scrollWidth-q('.md .table').clientWidth")
            let block = try await measure("q('.md pre').scrollWidth-q('.md pre').clientWidth")
            let gap = try await measure("r.width-m.closest('.thread').getBoundingClientRect().width")
            let code = try await measure("(()=>{const g=document.createRange();g.selectNodeContents(q('.md td code'));return new Set([...g.getClientRects()].map(x=>Math.round(x.top))).size})()")
            XCTAssertLessThanOrEqual(table, 0, "the diff table is wider than its file section at \(width) px")
            XCTAssertLessThanOrEqual(text, 0, "the reply's text runs past the file section at \(width) px")
            XCTAssertGreaterThan(rows, 1, "the reply's text wraps")
            XCTAssertGreaterThan(wrapper, 0, "the reply's table scrolls in its wrapper at \(width) px")
            XCTAssertGreaterThan(block, 0, "the reply's code block scrolls at \(width) px")
            XCTAssertLessThan(gap, 40, "the thread still fills its row at \(width) px")
            XCTAssertEqual(code, 1, "inline code in the reply's table stays whole at \(width) px")
        }
    }

    /// #258: on a wide window the diff takes the page's width, so long lines stay on one line,
    /// while the step's prose and the comment threads keep their reading width. A wide reply
    /// still stays inside its file section (#255).
    func testCodeTakesTheWindowWidthAndProseKeepsItsMeasure() async throws {
        let (repo, _, base, _) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        var store = try String(contentsOf: repo.path("Sources/Store.swift"), encoding: .utf8).components(separatedBy: "\n")
        let long = "let summary = ReviewSummary(" + (1...12).map { "field\($0): value\($0)" }.joined(separator: ", ") + ")"
        XCTAssertGreaterThan(long.count, 190)
        store[19] = long
        try repo.write("Sources/Store.swift", store.joined(separator: "\n"))
        let head = try repo.commit("long line")
        let review = try ReviewRepository.open(repo.root.path), diff = try review.diff(base: base, head: head)
        let units = diff.files.first { $0.path == "Sources/Store.swift" }!.units.map { "U\($0)" }
        var inputs = ReviewFixture.inputs([("Store edits", units), ("The rest", diff.units.map(\.label).filter { !units.contains($0) })])
        inputs[0].explanation = (1...12).map { _ in "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore." }.joined(separator: " ")
        let saved = try ReviewFixture.resolve(inputs, diff)
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead")]
        var comment = ReviewComment(version: 1, stepID: saved.steps[0].id, anchor: ReviewAnchor(file: "Sources/Store.swift", side: "new", start: 5, end: 6, head: head, lines: ["store 5 changed", "store inserted"]), authorID: "human", body: "Why?")
        let cell = "Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris nisi ut aliquip ex ea commodo consequat"
        let wide = "| Lorem | Ipsum | Dolor |\n| --- | --- | --- |\n" + (1...3).map { "| `loremIpsumDolorSitAmetConsectetur\($0)` | \(cell) \(cell) | \(cell) \(cell) |" }.joined(separator: "\n")
        comment.replies = [ReviewReply(authorID: "lead", body: String(repeating: "Lorem ipsum dolor sit amet, consectetur adipiscing elit. ", count: 40) + "\n\n" + wide)]
        guide.comments = [comment]
        let p = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        let html = ReviewPage.html(p, view: .step(saved.steps[0].id), expansion: ReviewExpansion())
        func measure(_ view: WKWebView, _ expression: String) async throws -> Double {
            try await number(view, "(()=>{const m=document.querySelector('main'),s=[...document.querySelectorAll('section.file')].find(s=>s.querySelector('tr.threadrow')),r=s.getBoundingClientRect(),t=s.querySelector('tr.threadrow .thread').getBoundingClientRect(),lines=e=>{const g=document.createRange();g.selectNodeContents(e);return new Set([...g.getClientRects()].map(x=>Math.round(x.top))).size},code=[...s.querySelectorAll('td.cd')].find(c=>c.textContent.startsWith('let summary'));return \(expression)})()")
        }
        let view = await page(html, width: 2400)
        let main = try await measure(view, "m.getBoundingClientRect().width")
        XCTAssertGreaterThan(main, 2300, "the page's main column")
        let section = try await measure(view, "r.width"), table = try await measure(view, "s.querySelector('table.diff').getBoundingClientRect().width")
        XCTAssertEqual(section, main, accuracy: 1, "the file section takes the page's width")
        XCTAssertEqual(table, section, accuracy: 2, "the diff table fills its file section")
        let longLines = try await measure(view, "lines(code)")
        XCTAssertEqual(longLines, 1, "a \(long.count)-character line fits on one line at 2400 px")
        let prose = try await measure(view, "document.querySelector('main>.md').getBoundingClientRect().width")
        XCTAssertEqual(prose, Double(ReviewPage.proseWidth), accuracy: 1, "the step's explanation keeps its reading width")
        let thread = try await measure(view, "t.width"), threadRight = try await measure(view, "t.right-r.right")
        let tableRight = try await measure(view, "s.querySelector('table.diff').getBoundingClientRect().right-r.right")
        XCTAssertEqual(thread, Double(ReviewPage.proseWidth), accuracy: 1, "a thread in the diff keeps the reading width")
        XCTAssertLessThanOrEqual(threadRight, 0, "the thread stays inside its file section")
        XCTAssertLessThanOrEqual(tableRight, 0, "the wide reply doesn't widen the diff table past its section (#255)")
        let scroll = try await number(view, "document.documentElement.scrollWidth-document.documentElement.clientWidth")
        XCTAssertEqual(scroll, 0, "the page doesn't scroll sideways at 2400 px")

        // A narrow window is as before: everything fits and long lines wrap.
        let narrow = await page(html, width: 900)
        let fits = try await measure(narrow, "r.right-m.getBoundingClientRect().right")
        let wraps = try await measure(narrow, "lines(code)")
        let sideways = try await number(narrow, "document.documentElement.scrollWidth-document.documentElement.clientWidth")
        XCTAssertLessThanOrEqual(fits, 0)
        XCTAssertGreaterThan(wraps, 1)
        XCTAssertEqual(sideways, 0)
    }
}
#endif
