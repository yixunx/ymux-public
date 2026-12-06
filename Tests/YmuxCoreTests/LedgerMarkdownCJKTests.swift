#if canImport(Darwin)
import Foundation
import XCTest
@testable import YmuxCore

final class LedgerMarkdownCJKTests: XCTestCase {
    func testCJKEmphasisIssueTable() {
        let examples = [
            ("**对，就是这个意思。**按建议的改法", "对，就是这个意思。", "按建议的改法", ""),
            ("**结论：**这是", "结论：", "这是", ""),
            ("中文**「引用」**中文", "「引用」", "中文", "中文"),
            ("**对，就是这个意思**。按建议的改法", "对，就是这个意思", "。按建议的改法", ""),
            ("**结论**：这是", "结论", "：这是", ""),
            ("**结论。**\n", "结论。", "\n", ""),
            ("**Done.** Next sentence", "Done.", " Next sentence", "")
        ]
        for (source, bold, suffix, prefix) in examples {
            let result = LedgerMarkdown.attributedInline(source)
            XCTAssertEqual(content(result, with: .stronglyEmphasized), bold, source)
            XCTAssertEqual(String(result.characters), prefix + bold + suffix, source)
            XCTAssertEqual(LedgerMarkdown.inline(source), prefix + "<strong>" + bold + "</strong>" + (suffix == "\n" ? "<br>" : suffix), source)
        }
    }

    func testCJKEmphasisSupportsItalicStrikeAndUnicodeVariants() {
        XCTAssertEqual(LedgerMarkdown.inline("中文*「斜体」*中文"), "中文<em>「斜体」</em>中文")
        XCTAssertEqual(LedgerMarkdown.inline("中文~~「删除」~~中文"), "中文<del>「删除」</del>中文")
        XCTAssertEqual(LedgerMarkdown.inline("中文***「兩種」***中文"), "中文<em><strong>「兩種」</strong></em>中文")
        XCTAssertEqual(LedgerMarkdown.inline("**結論｡**ｺﾚ"), "<strong>結論｡</strong>ｺﾚ")
        XCTAssertEqual(LedgerMarkdown.inline("**결론。**한글"), "<strong>결론。</strong>한글")
        XCTAssertEqual(LedgerMarkdown.inline("**𠀀。**𠀁"), "<strong>𠀀。</strong>𠀁")
        XCTAssertEqual(LedgerMarkdown.inline("**结论。**𠀀\u{E0100}"), "<strong>结论。</strong>𠀀\u{E0100}")
        XCTAssertEqual(LedgerMarkdown.inline("中文**“\u{FE01}引用”\u{FE01}**中文"), "中文<strong>“\u{FE01}引用”\u{FE01}</strong>中文")
    }

    func testCJKEmphasisPreservesEnglishCodeLinksAndMath() throws {
        let originals = [
            "**Done.**Next sentence",
            "English**「quotes」**English",
            "**结论。**🐱",
            #"`**结论。**按`"#,
            #"``backtick ` **结论。**按``"#,
            "[**结论。**按](https://example.org/a/结论。**按)",
            "[foo [**结论。**按]](https://example.org/(x(y)z)/结论。**按)",
            "<https://example.org/结论。**按>",
            #"\(**结论。**按\)"#,
            #"\[**结论。**按\]"#,
            "$**结论。**按$",
            "$$**结论。**按$$",
            #"中文\**「引用」\**中文"#
        ]
        for source in originals {
            let original = try AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
            XCTAssertEqual(LedgerMarkdown.attributedInline(source), original, source)
        }
        XCTAssertEqual(LedgerMarkdown.inline("`**结论。**按` **结论。**按"), "<code>**结论。**按</code> <strong>结论。</strong>按")
        let math = MathRenderer(id: "cjk-emphasis-test", stylesheet: "", fontSource: "") { tex, _ in
            "<math>" + LedgerMarkdown.escape(tex) + "</math>"
        }
        LedgerMath.$override.withValue(math) {
            XCTAssertEqual(LedgerMarkdown.render(#"\(**结论。**按\) **结论。**按"#), "<p><math>**结论。**按</math> <strong>结论。</strong>按</p>")
        }
    }

    func testCJKEmphasisPreservesAuthoredPrivateUseAndHidesInsertedSentinel() {
        let source = "\u{E010} **结论。**按 &#xE011; 中文**「引用」**中文"
        let visible = "\u{E010} 结论。按 \u{E011} 中文「引用」中文"
        XCTAssertEqual(LedgerMarkdown.plainInline(source), visible)
        XCTAssertEqual(LedgerMarkdown.inline(source), "\u{E010} <strong>结论。</strong>按 \u{E011} 中文<strong>「引用」</strong>中文")
        XCTAssertFalse(LedgerMarkdown.render("**结论。**按").unicodeScalars.contains { $0.properties.generalCategory == .privateUse })
    }

    private func content(_ text: AttributedString, with style: InlinePresentationIntent) -> String {
        text.runs.filter { $0.inlinePresentationIntent?.contains(style) == true }
            .map { String(text[$0.range].characters) }.joined()
    }
}
#endif
