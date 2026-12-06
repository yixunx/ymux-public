#if os(macOS)  // KaTeX runs in JavaScriptCore; pages in WKWebView
import AppKit
import WebKit
import XCTest
@testable import YmuxCore
@testable import YmuxMac

/// The vendored KaTeX (#317) as the app uses it.
@MainActor final class KaTeXTests: XCTestCase {
    private func katex() throws -> MathRenderer { try XCTUnwrap(KaTeX.renderer(), "Resources/KaTeX is missing") }

    func testVendoredVersionRenders() throws {
        let math = try katex()
        XCTAssertEqual(math.id, "katex-0.19.1")
        let inline = try XCTUnwrap(math.render(#"A=g^a\bmod p"#, false))
        XCTAssertTrue(inline.hasPrefix("<span class=\"katex\">"), inline)
        XCTAssertTrue(inline.contains("<math"), "MathML for VoiceOver")
        let display = try XCTUnwrap(math.render("\n" + #"\text{Alice: } S=B^a\bmod p=g^{ab}\bmod p"# + "\n", true))
        XCTAssertTrue(display.hasPrefix("<span class=\"katex-display\">"), display)
        XCTAssertTrue(display.contains("Alice: "))
        XCTAssertNil(math.render(#"\frac{a"#, false), "unparsed TeX")
        XCTAssertNil(math.render(String(repeating: "x", count: KaTeX.maximumLength + 1), false))
    }

    /// Without `trust`, commands that would make links or load images render as text.
    func testUntrustedCommandsMakeNoLinksOrImages() throws {
        let math = try katex()
        for tex in [#"\href{https://example.com}{x}"#, #"\url{https://example.com}"#, #"\includegraphics{https://example.com/a.png}"#] {
            let html = math.render(tex, false) ?? ""
            XCTAssertFalse(html.contains("<a ") || html.contains("<img"), html)
        }
    }

    func testFontsOnlyFromTheVendoredFolder() throws {
        XCTAssertNotNil(KaTeX.font(URL(string: "ymux-asset://katex/fonts/KaTeX_Main-Regular.woff2")!))
        for bad in ["ymux-asset://katex/fonts/../katex.min.js", "ymux-asset://katex/fonts/KaTeX_Main-Regular.woff", "ymux-asset://katex/katex.min.js",
                    "ymux-asset://image/fonts/KaTeX_Main-Regular.woff2", "https://katex/fonts/KaTeX_Main-Regular.woff2", "ymux-asset://katex/fonts/KaTeX_Main-Regular.woff2?x=1",
                    "ymux-asset://katex/fonts/KaTeX_Nope.woff2"] {
            XCTAssertNil(KaTeX.font(URL(string: bad)!), bad)
        }
        let css = try katex().stylesheet
        XCTAssertFalse(css.contains("url(fonts/"))
        // Every woff2 the stylesheet names is vendored.
        let names = try NSRegularExpression(pattern: #"ymux-asset://katex/fonts/(KaTeX_[A-Za-z0-9-]+\.woff2)"#).matches(in: css, range: NSRange(css.startIndex..., in: css)).map { (css as NSString).substring(with: $0.range(at: 1)) }
        XCTAssertEqual(Set(names).count, 20)
        for name in Set(names) { XCTAssertNotNil(KaTeX.font(URL(string: "ymux-asset://katex/fonts/" + name)!), name) }
    }

    private final class Page: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
        var done: CheckedContinuation<Void, Never>?
        var requests: [String] = []
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?.resume(); done = nil }
        func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
            requests.append(task.request.url?.absoluteString ?? "")
            if !KaTeX.answer(task) { task.didFailWithError(URLError(.fileDoesNotExist)) }
        }
        func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
    }

    /// In a page set up as the discussion's (JavaScript off, its CSP), the math is typeset with
    /// KaTeX's fonts, served by the `ymux-asset` handler, and only those are requested.
    func testPageLoadsFontsUnderItsPolicy() async throws {
        let math = try katex(), page = Page()
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(page, forURLScheme: "ymux-asset")
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: configuration)
        view.navigationDelegate = page
        let html = LedgerMath.$override.withValue(math) {
            LedgerMarkdown.document(LedgerMarkdown.render("Inline: \\(A=g^a\\bmod p\\)\n\n$$\\sum_{i=1}^n i$$"), theme: .classic)
        }
        await withCheckedContinuation { continuation in page.done = continuation; view.loadHTMLString(html, baseURL: nil) }
        let ready = try await view.callAsyncJavaScript("await document.fonts.ready; return [...document.fonts].filter(f => f.status === 'loaded').map(f => f.family).sort().join(',')", contentWorld: .defaultClient) as? String ?? ""
        XCTAssertTrue(ready.contains("KaTeX_Main") && ready.contains("KaTeX_Math") && ready.contains("KaTeX_Size2"), ready)
        XCTAssertFalse(page.requests.isEmpty)
        XCTAssertTrue(page.requests.allSatisfy { $0.hasPrefix("ymux-asset://katex/fonts/KaTeX_") && $0.hasSuffix(".woff2") }, "\(page.requests)")
        let width = try await view.evaluateJavaScript("document.querySelector('.katex-display .katex').getBoundingClientRect().width") as? Double ?? 0
        XCTAssertGreaterThan(width, 40)
        // Page scripts stay off.
        XCTAssertTrue(html.contains("script-src 'none'"))
    }

    /// The Review page's step explanation and comment replies (`ReviewPage.html`) typeset math under
    /// its own policy, with links to code still working around it; code spans stay literal.
    func testReviewPageTypesetsExplanationsAndComments() async throws {
        let math = try katex()
        let (repo, review, base, head) = try ReviewFixture.feature(); defer { try? FileManager.default.removeItem(at: repo.root) }
        let diff = try review.diff(base: base, head: head)
        var saved = try ReviewFixture.resolve(ReviewFixture.inputs([("All", diff.units.map(\.label))]), diff)
        saved.steps[0].explanation = "Cost is $O(n\\log n)$, see `Sources/Store.swift:5` and `$HOME`.\n\n$$\\sum_{i=1}^n i = \\frac{n(n+1)}{2}$$"
        var guide = ReviewGuide(goalID: "g", worktree: repo.root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "", notVerified: "", steps: saved.steps, authorID: "lead")]
        var comment = ReviewComment(version: 1, stepID: saved.steps[0].id, anchor: nil, authorID: "human", body: "Why \\(p\\) prime?")
        comment.replies = [ReviewReply(authorID: "lead", body: "Because $\\gcd(a,p)=1$ for $0<a<p$.")]
        guide.comments = [comment]
        let p = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        let html = LedgerMath.$override.withValue(math) { ReviewPage.html(p, view: .step(saved.steps[0].id), expansion: ReviewExpansion()) }
        XCTAssertTrue(html.contains("img-src ymux-media: ymux-asset:; media-src ymux-media:; font-src ymux-asset:; style-src 'unsafe-inline'; script-src 'none'"))
        XCTAssertTrue(html.contains("<code>$HOME</code>"))
        XCTAssertTrue(html.contains("class=\"codelink\""), "a code span with a line still links to the code")
        let page = Page()
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(page, forURLScheme: "ymux-asset")
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: configuration)
        view.navigationDelegate = page
        await withCheckedContinuation { continuation in page.done = continuation; view.loadHTMLString(html, baseURL: nil) }
        let counts = try await view.callAsyncJavaScript("await document.fonts.ready; return [document.querySelectorAll('.katex').length, document.querySelectorAll('.katex-display').length, document.fonts.check('16px KaTeX_Math') ? 1 : 0]", contentWorld: .defaultClient) as? [Int]
        XCTAssertEqual(counts, [5, 1, 1], "inline O(n log n), the sum, p, gcd, 0<a<p; KaTeX_Math loaded")
    }
}
#endif
