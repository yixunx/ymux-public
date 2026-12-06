#if os(macOS)  // runs the page in WKWebView
import AppKit
import WebKit
import XCTest
@testable import YmuxCore

/// Discussion search (#117) runs as an app-evaluated script in a page whose own
/// JavaScript is disabled, so it is exercised here in a real WebKit view.
@MainActor final class LedgerFindScriptTests: XCTestCase {
    private final class Loader: NSObject, WKNavigationDelegate {
        var done: CheckedContinuation<Void, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?.resume(); done = nil }
    }
    private let loader = Loader()

    private func page(_ body: String, fontSize: Double = 15) async -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: configuration)
        view.navigationDelegate = loader
        await withCheckedContinuation { continuation in
            loader.done = continuation
            view.loadHTMLString(LedgerMarkdown.document(body, fontSize: fontSize), baseURL: nil)
        }
        return view
    }

    private func find(_ view: WKWebView, _ query: String, index: Int = -1, step: Int = 0) async throws -> [Int] {
        let value = try await view.evaluateJavaScript(LedgerFindScript.source(query, index: index, step: step, reveal: true))
        return (value as? [NSNumber])?.map(\.intValue) ?? []
    }

    private func text(_ view: WKWebView, _ script: String) async throws -> String {
        try await view.evaluateJavaScript(script) as? String ?? ""
    }

    func testFindAndSelectionCrossCJKBoldBoundary() async throws {
        let entry = GoalLedgerEntry(id: "cjk", author: "You", authorID: "human", kind: "reply", body: "**结论。**按 **结论。**按")
        XCTAssertEqual(DiscussionSearch.matches([entry], query: "论。按"), ["cjk"])
        let html = LedgerMarkdown.render(entry.body)
        let view = await page("<article id=\"entry-cjk\">" + html + "</article>")
        let selection = try await text(view, """
        (() => {
          const r = document.createRange();
          r.selectNodeContents(document.querySelector('#entry-cjk p'));
          const s = getSelection(); s.removeAllRanges(); s.addRange(r);
          return s.toString();
        })()
        """)
        XCTAssertEqual(selection, "结论。按 结论。按")
        let result = try await view.evaluateJavaScript(
            LedgerFindScript.source("论。按", within: "entry-cjk", index: LedgerFindScript.firstMatch, step: 0, reveal: true)
        ) as? [Int]
        XCTAssertEqual(result, [2, 0, 0])
        let marked = try await text(view, "[...document.querySelectorAll('mark.current')].map(m=>m.textContent).join('|')")
        XCTAssertEqual(marked, "论。|按")
    }

    /// #237: on a discussion page the matches are counted inside one message, and a step
    /// past its last match reports that, so the app can show the next message.
    func testMatchesAreCountedInsideTheCurrentMessage() async throws {
        let view = await page("<article id=\"entry-a\"><p>needle one</p></article><article id=\"entry-b\"><p>needle two, needle three</p></article><article id=\"entry-c\"><p>none</p></article>")
        func step(_ entry: String, _ index: Int, _ step: Int) async throws -> [Int] {
            let value = try await view.evaluateJavaScript(LedgerFindScript.source("needle", within: entry, index: index, step: step, reveal: true))
            return (value as? [NSNumber])?.map(\.intValue) ?? []
        }
        let current = "document.querySelector('mark.current').parentElement.textContent"
        var result = try await step("entry-b", LedgerFindScript.firstMatch, 0)
        XCTAssertEqual(result, [2, 0, 0])
        var marked = try await text(view, current)
        XCTAssertEqual(marked, "needle two, needle three")
        let all = try await view.evaluateJavaScript("document.querySelectorAll('mark.ymux-find').length") as? Int
        XCTAssertEqual(all, 3, "Every match on the page stays highlighted")
        result = try await step("entry-b", 0, 1)
        XCTAssertEqual(result, [2, 1, 0])
        result = try await step("entry-b", 1, 1)
        XCTAssertEqual(result, [2, 1, 1], "Past the last match")
        result = try await step("entry-b", 0, -1)
        XCTAssertEqual(result, [2, 0, 1], "Before the first match")
        result = try await step("entry-a", LedgerFindScript.lastMatch, 0)
        XCTAssertEqual(result, [1, 0, 0])
        marked = try await text(view, current)
        XCTAssertEqual(marked, "needle one")
        // The query is nowhere visible in this message: nothing to mark, and any step moves on.
        result = try await step("entry-c", LedgerFindScript.firstMatch, 0)
        XCTAssertEqual(result, [0, -1, 0])
        result = try await step("entry-c", LedgerFindScript.firstMatch, 1)
        XCTAssertEqual(result, [0, -1, 1])
    }

    /// #188 round 4: the Review page uses the same search. Text being typed in a
    /// comment box is left alone, and a match in a collapsed section opens it.
    func testReviewPageSearchSkipsCommentBoxesAndOpensCollapsedSections() async throws {
        let view = await page("<p>alpha one</p><textarea id=\"draft-x\">\nalpha typed</textarea><details id=\"outdated-s\"><summary>Outdated comments (1)</summary><p>alpha hidden</p></details>")
        let first = try await find(view, "alpha")
        XCTAssertEqual(first, [2, 0], "the box's text isn't searched")
        let typed = try await text(view, "document.getElementById('draft-x').value"), closed = try await text(view, "String(document.getElementById('outdated-s').open)")
        XCTAssertEqual(typed, "alpha typed", "the box keeps its text")
        XCTAssertEqual(closed, "false")
        let second = try await find(view, "alpha", index: first[1], step: 1)
        XCTAssertEqual(second, [2, 1])
        let opened = try await text(view, "String(document.getElementById('outdated-s').open)")
        XCTAssertEqual(opened, "true", "the match is shown")
    }

    /// R4-10: a query matches code across its highlighted tokens, not across
    /// blocks, and showing a match opens every collapsed section around it.
    func testMatchesCrossHighlightedTokensAndOpenNestedSections() async throws {
        let line = try XCTUnwrap(ReviewHighlight.lines(["let token = 42"], language: "swift")?.first)
        XCTAssertTrue(line.contains("hljs-keyword"), line)
        let view = await page("<table><tr><td class=\"cd\">\(line)</td></tr></table><p>alpha</p><p>beta</p>"
            + "<details id=\"outer\"><summary>Outdated comments (1)</summary><div><details id=\"inner\"><summary>Show changes</summary><p>NEEDLE</p></details></div></details>")
        let across = try await find(view, "let token")
        XCTAssertEqual(across, [1, 0])
        let marked = try await text(view, "[...document.querySelectorAll('mark.current')].map(m=>m.textContent).join('|')")
        XCTAssertEqual(marked, "let| token", "one match in two marks")
        let line42 = try await text(view, "document.querySelector('td').textContent")
        XCTAssertEqual(line42, "let token = 42", "the code reads the same")
        let blocks = try await find(view, "alphabeta")
        XCTAssertEqual(blocks, [0, -1], "not across paragraphs")
        _ = try await find(view, "NEEDLE")
        let open = try await text(view, "document.getElementById('outer').open+'/'+document.getElementById('inner').open")
        XCTAssertEqual(open, "true/true")
        let cleared = try await find(view, "")
        XCTAssertEqual(cleared, [0, -1])
        let restored = try await text(view, "document.querySelector('td').innerHTML")
        XCTAssertEqual(restored, line, "clearing restores the highlighted line")
    }

    func testDiscussionTypographyScalesTextWithoutScalingLayout() async throws {
        let markup = "<p>Readable text</p><pre><code>let x = 1</code></pre><table><tr><td>cell</td></tr></table>"
        let small = await page(markup, fontSize: 10)
        let large = await page(markup, fontSize: 20)
        for selector in ["body", "code", "td"] {
            let script = "parseFloat(getComputedStyle(document.querySelector('\(selector)')).fontSize)"
            let a = try await small.evaluateJavaScript(script) as? Double ?? 0
            let b = try await large.evaluateJavaScript(script) as? Double ?? 0
            XCTAssertGreaterThan(a, 0)
            XCTAssertEqual(b, a * 2, accuracy: 0.01)
        }
        let padding = try await large.evaluateJavaScript("getComputedStyle(document.body).paddingLeft") as? String
        XCTAssertEqual(padding, "20px")
    }

    func testHighlightsEveryCaseInsensitiveMatchOutsideMessageTools() async throws {
        let view = await page("""
        <article><p>Deploy the <b>build</b> after the BUILD passes.</p><span class="tools"><a>Edit build</a></span></article>
        <article><p>Rebuild failed; build again.</p></article>
        """)
        let result = try await find(view, "build")
        XCTAssertEqual(result.first, 4)
        let current = try await text(view, "document.querySelector('mark.ymux-find.current').textContent")
        XCTAssertFalse(current.isEmpty)
        let toolMarks = try await view.evaluateJavaScript("document.querySelectorAll('.tools mark').length") as? Int
        XCTAssertEqual(toolMarks, 0)
    }

    func testSearchDoesNotHighlightInlineAppSlotsOrFallbacks() async throws {
        let view = await page("""
        <article id="entry-app"><p>Widget in the discussion</p>
        <div class="app-slot" data-app="app"><div class="app-fallback"><strong>Widget</strong></div></div>
        <div class="app-note">Widget is unavailable</div><p>Another widget</p></article>
        """)
        let value = try await view.evaluateJavaScript(LedgerFindScript.source("widget", within: "entry-app", index: LedgerFindScript.firstMatch, step: 0, reveal: true))
        XCTAssertEqual((value as? [NSNumber])?.map(\.intValue), [2, 0, 0])
        let marks = try await view.evaluateJavaScript("document.querySelectorAll('[data-app] mark, .app-note mark').length") as? Int
        XCTAssertEqual(marks, 0)
    }

    func testStepsWrapInBothDirections() async throws {
        let view = await page("<p>one alpha</p><p>two alpha</p><p>three alpha</p>")
        let start = try await find(view, "alpha")
        XCTAssertEqual(start, [3, 0])
        let previous = try await find(view, "alpha", index: 0, step: -1)
        XCTAssertEqual(previous, [3, 2])
        let next = try await find(view, "alpha", index: 2, step: 1)
        XCTAssertEqual(next, [3, 0])
        let current = try await text(view, "document.querySelector('mark.current').parentNode.textContent")
        XCTAssertEqual(current, "one alpha")
    }

    func testQueryIsLiteralAndClearingRestoresText() async throws {
        let view = await page("<p>Call f(x) or f(y) with a.b.</p>")
        let original = try await text(view, "document.body.innerHTML")
        let literal = try await find(view, "f(x)")
        XCTAssertEqual(literal, [1, 0])
        let dots = try await find(view, ".")
        XCTAssertEqual(dots.first, 2)
        let missing = try await find(view, "zzz")
        XCTAssertEqual(missing, [0, -1])
        let cleared = try await find(view, "")
        XCTAssertEqual(cleared, [0, -1])
        let restored = try await text(view, "document.body.innerHTML.replace(/<style id=\"ymux-find-style\">.*?<\\/style>/, '')")
        XCTAssertEqual(restored, original)
    }
}
#endif
