import Foundation
import XCTest
@testable import YmuxCore

/// Math in Markdown (#317): which delimiters count, what stays text, and how pages carry it.
final class LedgerMathTests: XCTestCase {
    /// Marks math as `[I:tex]` or `[D:tex]`, so tests see exactly what was found.
    private static let marking = MathRenderer(id: "test-marking", stylesheet: ".katex{}", fontSource: "ymux-asset:") { tex, display in
        "[" + (display ? "D" : "I") + ":" + LedgerMarkdown.escape(tex) + "]"
    }
    /// Parses nothing, as KaTeX does with TeX it can't read.
    private static let failing = MathRenderer(id: "test-failing", stylesheet: "", fontSource: "ymux-asset:") { _, _ in nil }

    private func found(_ line: String) -> [String] {
        LedgerMath.spans(in: line).map { ($0.display ? "D:" : "I:") + $0.tex }
    }
    private func render(_ markdown: String, _ renderer: MathRenderer = marking) -> String {
        LedgerMath.$override.withValue(renderer) { LedgerMarkdown.render(markdown) }
    }

    func testDelimiters() {
        XCTAssertEqual(found(#"Inline: \(A=g^a\bmod p\) and \[S=B^a\]"#), [#"I:A=g^a\bmod p"#, "D:S=B^a"])
        XCTAssertEqual(found("Energy $E=mc^2$ and $$\\sum_i x_i$$ here"), ["I:E=mc^2", #"D:\sum_i x_i"#])
        XCTAssertEqual(found("($a+b$), 设$x$为整数, $x$."), ["I:a+b", "I:x", "I:x"])
        XCTAssertEqual(found("**$y$** and [$z$] and “$w$”"), ["I:y", "I:z", "I:w"])
        XCTAssertEqual(found(#"\(\{1,2\}\) and \(a \\ b\)"#), [#"I:\{1,2\}"#, #"I:a \\ b"#], "escapes inside TeX don't end it")
        XCTAssertEqual(found(#"$\$5$ is math"#), [#"I:\$5"#])
    }

    func testDollarsInProseStayText() {
        for line in ["It costs $5 and $10.", "Between $5-$10 per seat", "Use $HOME and $PATH", "echo $HOME/$USER",
                     "echo ${A}${B}", "US$5, ${A}${B}, and 100$ stay as written.", "x=$y$ and a$b$", "US$5 or US$10", "$ 5 $", "Price: $5, tax $ 1", "a $x $ b", "kill $$", "$$ $$",
                     #"Escaped \$x\$ stays"#, "$x\ny$", "costs $5. Later $x$y"] {
            XCTAssertEqual(found(line), [], line)
        }
    }

    func testCodeSpansAndFencesStayLiteral() {
        XCTAssertEqual(found("Run `echo $x$` then $y$"), ["I:y"])
        XCTAssertEqual(found(#"`\(a\)` and ``$b$ `c` $d$``"#), [])
        XCTAssertEqual(found("$a `b` c$"), [], "math that would hold a code span isn't math")
        let html = render("```sh\necho $x$ \\(y\\)\n$$z$$\n```\n\nThen $w$ and `$v$`.")
        XCTAssertTrue(html.contains("<pre><code>echo $x$ \\(y\\)\n$$z$$</code></pre>"), html)
        #if canImport(Darwin)  // LINUX: no Markdown parser, so no <code> (LedgerMarkdown.inlineText)
        XCTAssertTrue(html.contains("Then [I:w] and <code>$v$</code>."), html)
        #endif
    }

    /// The issue's Diffie–Hellman reply: an inline expression, then display blocks over three lines.
    func testIssueExample() {
        let reply = "Inline: \\(A=g^a\\bmod p\\)\n\n\\[\n\\text{Alice: } S=B^a\\bmod p=g^{ab}\\bmod p\n\\]\n\\[\n\\text{Bob: } S=A^b\\bmod p=g^{ab}\\bmod p\n\\]"
        XCTAssertEqual(render(reply), #"<p>Inline: [I:A=g^a\bmod p]</p>[D:"# + "\n" + #"\text{Alice: } S=B^a\bmod p=g^{ab}\bmod p"# + "\n]" + #"[D:"# + "\n" + #"\text{Bob: } S=A^b\bmod p=g^{ab}\bmod p"# + "\n]")
    }

    func testDisplayBlocks() {
        XCTAssertEqual(render("$$x^2$$"), "[D:x^2]")
        XCTAssertEqual(render("  $$\n  a_1 + a_2\n  $$\nAfter"), "[D:\n  a_1 + a_2\n]<p>After</p>")
        XCTAssertEqual(render("$$a$$ and $$b$$"), "<p>[D:a] and [D:b]</p>", "two on a line are inline")
        // An opener without its closer, or with a blank line first, is ordinary text.
        XCTAssertEqual(render("$$\nx\n\ny $$"), "<p>$$</p><p>x</p><p>y $$</p>")
        #if canImport(Darwin)
        XCTAssertEqual(render("\\[\nx"), "<p>[</p><p>x</p>")
        #endif
        XCTAssertEqual(render("> $$y$$\n> $z_1$"), "<blockquote>[D:y]<p>[I:z_1]</p></blockquote>")
    }

    /// TeX goes past Markdown untouched: `_` and `*` aren't emphasis, and Markdown around it still works.
    func testMarkdownAroundMath() throws {
        #if !canImport(Darwin)
        throw XCTSkip("Linux has no Markdown parser")
        #else
        XCTAssertEqual(render("**Key:** $a_1 * b_2 * c$ and *it*"), "<p><strong>Key:</strong> [I:a_1 * b_2 * c] and <em>it</em></p>")
        XCTAssertEqual(render("- $x<y$ & `$z$`"), "<ul><li>[I:x&lt;y] &amp; <code>$z$</code></li></ul>")
        XCTAssertEqual(render("| a | b |\n|---|---|\n| $x^2$ | 1 |"), "<div class=\"table\"><table><thead><tr><th>a</th><th>b</th></tr></thead><tbody><tr><td>[I:x^2]</td><td>1</td></tr></tbody></table></div>")
        XCTAssertEqual(LedgerMath.$override.withValue(Self.marking) { LedgerMarkdown.inline("## $\\alpha$") }, "## [I:\\alpha]")
        #endif
    }

    /// TeX that doesn't parse shows as written, delimiters included.
    func testUnparsedMathShowsItsSource() {
        XCTAssertEqual(render("Bad \\(\\frac{a\\) and $x_<$", Self.failing), "<p>Bad \\(\\frac{a\\) and $x_&lt;$</p>")
        XCTAssertEqual(render("\\[\n\\frac{\n\\]", Self.failing), "<p>\\[<br>\\frac{<br>\\]</p>")
    }

    /// Without a renderer (Linux, the iPhone's host API, the probe) Markdown renders as before.
    func testNoRendererLeavesMarkdownAsBefore() {
        XCTAssertNil(LedgerMath.current)
        #if canImport(Darwin)
        XCTAssertEqual(LedgerMarkdown.render("\\(a\\) and $b_1$ and $$c$$"), "<p>(a) and $b_1$ and $$c$$</p>")
        #endif
        let page = LedgerMarkdown.document("<p>x</p>")
        XCTAssertFalse(page.contains("font-src"))
        XCTAssertTrue(page.contains("content=\"default-src 'none'; img-src https: http: ymux-asset:; style-src 'unsafe-inline'; script-src 'none'; base-uri 'none'; form-action 'none'\""))
    }

    /// With a renderer every page gets its stylesheet and fonts from `ymux-asset:` only; scripts stay off.
    func testPagesCarryTheStylesheetAndFontSource() {
        let page = LedgerMath.$override.withValue(Self.marking) { LedgerMarkdown.document("<p>x</p>", sources: "img-src ymux-media: ymux-asset:; media-src ymux-media:") }
        XCTAssertTrue(page.contains("content=\"default-src 'none'; img-src ymux-media: ymux-asset:; media-src ymux-media:; font-src ymux-asset:; style-src 'unsafe-inline'; script-src 'none'; base-uri 'none'; form-action 'none'\""), page)
        XCTAssertTrue(page.contains(".katex{}"))
    }

    /// The renderer is part of the cache key, so a page rendered before it was set isn't reused.
    func testCacheKeepsRenderersApart() {
        let text = "Cache $q_1$ check"
        XCTAssertEqual(LedgerMarkdown.render(text), "<p>Cache $q_1$ check</p>")
        XCTAssertEqual(render(text), "<p>Cache [I:q_1] check</p>")
        XCTAssertEqual(render(text, Self.failing), "<p>Cache $q_1$ check</p>")
    }
}
