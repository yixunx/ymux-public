import XCTest
@testable import YmuxCore

final class LedgerLinkTests: XCTestCase {
    private let note = "obsidian://open?vault=Notes&file=_Projects_%2Factive%2F50_Example%2F000_note.html"

    func testBareObsidianURIIsClickableWithoutLosingUnderscores() throws {
        try skipOnLinux(.markdown)
        let html = LedgerMarkdown.inline("Open " + note + " now.")
        XCTAssertTrue(html.contains("<a href=\"" + LedgerMarkdown.escape(note) + "\">" + LedgerMarkdown.escape(note) + "</a>"), html)
        XCTAssertFalse(html.contains("<em>Projects</em>"))
    }
    func testMarkdownAndAngleLinksRetainLabelAndEncodedDestination() throws {
        try skipOnLinux(.markdown)
        for source in ["[project **document**](\(note))", "<\(note)>"] {
            let html = LedgerMarkdown.inline(source)
            XCTAssertTrue(html.contains("href=\"" + LedgerMarkdown.escape(note) + "\""), html)
            XCTAssertFalse(html.contains("%252F")); XCTAssertFalse(html.contains("&amp;amp;"))
        }
        XCTAssertTrue(LedgerMarkdown.inline("[project **document**](\(note))").contains(">project document</a>"))
    }
    func testBareLinksHandlePunctuationBalancedParenthesesAndUnicode() throws {
        try skipOnLinux(.markdown)
        let uri = "obsidian://open?vault=Notes&file=Plan_(v2)%23%E7%BB%93%E8%AE%BA"
        let html = LedgerMarkdown.inline("(**" + uri + "**), next.")
        XCTAssertTrue(html.contains("href=\"" + LedgerMarkdown.escape(uri) + "\""), html)
        XCTAssertTrue(html.hasSuffix("</strong></a>), next."), html)
        XCTAssertTrue(LedgerMarkdown.inline(uri + ".").hasSuffix("</a>."))
    }
    func testCodeAndExistingLinkLabelsAreNotRelinked() throws {
        try skipOnLinux(.markdown)
        XCTAssertFalse(LedgerMarkdown.inline("`" + note + "`").contains("<a"))
        XCTAssertFalse(LedgerMarkdown.render("```\n" + note + "\n```").contains("<a"))
        let html = LedgerMarkdown.inline("[" + note + "](https://example.com)")
        XCTAssertTrue(html.contains("href=\"https://example.com\""))
        XCTAssertFalse(html.contains("href=\"obsidian:"))
        XCTAssertFalse(LedgerMarkdown.inline("![" + note + "](assets/goal/image.png)").contains("<a"))
    }
    func testDocumentedObsidianOpenFormsAreLinks() throws {
        try skipOnLinux(.markdown)
        for uri in [
            "https://example.com:8443/note",
            "obsidian://open?vault=My%20Vault",
            "obsidian://open?path=%2Ftmp%2FMy%20Note.md",
            note + "&paneType=tab",
            "obsidian://vault/My%20Vault/Folder/Note%23Heading",
            "obsidian:///tmp/My%20Note.md"
        ] {
            XCTAssertTrue(LedgerMarkdown.inline("[Open](" + uri + ")").contains("<a href="), uri)
        }
    }
    func testNonNavigationCommandsAndAmbiguousOpenLinksStayInert() {
        for uri in [
            "obsidian://new?vault=Notes&file=Changed&content=bad",
            note + "&append=true", note + "&content=bad", note + "&x-success=other://run",
            note + "&vault=Other", "obsidian://open?file=Note", "obsidian://open?path=relative.md",
            "obsidian://open?vault=", note + "&paneType=invalid",
            "obsidian://user:password@open?vault=Notes&file=Note", "javascript:alert(1)",
            "file://server/tmp/Note.md"
        ] { XCTAssertFalse(LedgerMarkdown.inline("[Open](<" + uri + ">)").contains("<a href="), uri) }
    }
    /// #242: WebKit drops a click on a `file:` href before the app hears of it, so
    /// the page must not carry one, and the click must come back as the same link.
    func testLocalFileLinksSurviveTheTripThroughAPage() throws {
        try skipOnLinux(.markdown)
        for (markdown, file) in [
            ("[a](file:///tmp/report.md)", "file:///tmp/report.md"),
            ("[a](file:///tmp/plan%20note.md)", "file:///tmp/plan%20note.md"),
            ("[a](file:///tmp/%E7%AC%94%E8%AE%B0.md)", "file:///tmp/%E7%AC%94%E8%AE%B0.md"),
            ("[a](file:///tmp/a%23b%3Fc.md)", "file:///tmp/a%23b%3Fc.md")
        ] {
            let html = LedgerMarkdown.inline(markdown)
            XCTAssertFalse(html.contains("href=\"file:"), html)
            let href = try XCTUnwrap(html.range(of: #"(?<=href=")[^"]+"#, options: .regularExpression).map { String(html[$0]) })
            let clicked = try XCTUnwrap(LedgerMarkdown.clickedLink(try XCTUnwrap(URL(string: href))), href)
            XCTAssertEqual(clicked.absoluteString, file)
            XCTAssertTrue(clicked.isFileURL)
        }
        // Other links keep their own form, in the page and back.
        XCTAssertEqual(LedgerMarkdown.inline("[a](https://example.com/x)"), "<a href=\"https://example.com/x\">a</a>")
        XCTAssertEqual(LedgerMarkdown.clickedLink(URL(string: "https://example.com/x")!)?.absoluteString, "https://example.com/x")
        // The page's scheme isn't something a message can write, and a click on one
        // gets no more than a file link would.
        XCTAssertFalse(LedgerMarkdown.inline("[a](ymux-file:///tmp/report.md)").contains("<a href="))
        for bad in ["ymux-file://server/tmp/a.md", "ymux-file:///tmp/a.md?x=1", "ymux-file:///tmp/a.md#x", "javascript:alert(1)"] {
            XCTAssertNil(LedgerMarkdown.clickedLink(try XCTUnwrap(URL(string: bad))), bad)
        }
    }
    /// #164: in Chinese text a full-width comma follows the URL with no space.
    func testBareLinksEndAtFullWidthPunctuation() throws {
        try skipOnLinux(.markdown)
        XCTAssertEqual(LedgerMarkdown.render("https://example.com，blahblah"), "<p><a href=\"https://example.com\">https://example.com</a>，blahblah</p>")
        XCTAssertEqual(LedgerMarkdown.render("见https://example.com/a?b=1。下一句"), "<p>见<a href=\"https://example.com/a?b=1\">https://example.com/a?b=1</a>。下一句</p>")
        XCTAssertEqual(LedgerMarkdown.render("（https://example.com）"), "<p>（<a href=\"https://example.com\">https://example.com</a>）</p>")
        XCTAssertEqual(LedgerMarkdown.render("obsidian://open?vault=Notes，blah"), "<p><a href=\"obsidian://open?vault=Notes\">obsidian://open?vault=Notes</a>，blah</p>")
        // Non-ASCII paths and ordinary trailing punctuation still behave as before.
        XCTAssertEqual(LedgerMarkdown.render("https://zh.wikipedia.org/wiki/中文 next"), "<p><a href=\"https://zh.wikipedia.org/wiki/%E4%B8%AD%E6%96%87\">https://zh.wikipedia.org/wiki/中文</a> next</p>")
        XCTAssertEqual(LedgerMarkdown.render("see https://example.com/a_b_c, then (https://example.com/x)."), "<p>see <a href=\"https://example.com/a_b_c\">https://example.com/a_b_c</a>, then (<a href=\"https://example.com/x\">https://example.com/x</a>).</p>")
        XCTAssertEqual(LedgerMarkdown.render("`https://example.com，x` and [t](https://example.com)，y"), "<p><code>https://example.com，x</code> and <a href=\"https://example.com\">t</a>，y</p>")
    }

    func testHostLocalFileLinkNormalizationKeepsVaultRoutingAndAuthoredIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let vault = root.appendingPathComponent("Vault")
        let file = root.appendingPathComponent("deck #1.md")
        let note = vault.appendingPathComponent("deck.md")
        try FileManager.default.createDirectory(at: vault.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for url in [file, note] { try Data().write(to: url) }
        let source = "[Report](<\(file.path)/>)\n[Vault note](\(note.path))"
        let converted = LedgerMarkdown.linkingLocalPaths(source)
        XCTAssertTrue(converted.contains("[Report](\(file.absoluteString))"), converted)
        XCTAssertTrue(converted.contains("[Vault note](obsidian://open?vault=Vault&file=deck.md)"), converted)
        XCTAssertEqual(LedgerMarkdown.linkedFilePaths(in: converted), [file.path])
        XCTAssertEqual(LedgerMarkdown.linkedFilePaths(in: "[Report](\(file.absoluteString)/)"), [file.path])
        XCTAssertEqual(LedgerMarkdown.linkedFilePaths(in: "[Report](\(file.absoluteString.replacingOccurrences(of: "%20", with: " ")))"), [])
        XCTAssertEqual(LedgerMarkdown.linkedFilePaths(in: "[Report](\(file.absoluteString.replacingOccurrences(of: "%20", with: "%2520")))"), [file.path.replacingOccurrences(of: " ", with: "%20")])
        XCTAssertEqual(LedgerMarkdown.linkedFilePaths(in: "[Report](\(root.absoluteString)/%2e%2e/file.txt)"), [])
        XCTAssertEqual(LedgerMarkdown.linkedFilePaths(in: "<\(file.absoluteString)>"), [file.path])

        XCTAssertEqual(LedgerMarkdown.linkedFilePaths(in: "[Report](<~/\(file.lastPathComponent)>)", home: root.path), [file.path])
        XCTAssertEqual(LedgerMarkdown.linkedFilePaths(in: "[Report](~/deck%20%231.md)", home: root.path), [file.path])
    }
}
