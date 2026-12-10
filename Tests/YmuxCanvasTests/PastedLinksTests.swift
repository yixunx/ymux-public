import AppKit
import XCTest
@testable import YmuxCanvas

@MainActor final class PastedLinksTests: XCTestCase {
    func testSlackPasteboardHTMLAndPlainText() {
        let url = "https://docs.example.com/guides/getting-started/install-the-sample-application-on-a-new-machine"
        let html = #"… the steps are in <a target="_blank" href="\#(url)" rel="noopener noreferrer" style="…">this</a>."#
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setData(Data(html.utf8), forType: .html)
        item.setString("… the steps are in this.", forType: .string)
        board.writeObjects([item])

        XCTAssertEqual(PastedLinks.markdown(from: board), "… the steps are in [this](\(url)).")
    }

    func testRepeatedLabelsAndSlackMentionFollowTheirOwnAnchors() {
        let html = """
        <div>this is plain; <a href='https://example.com/first'>this</a> and <a href='https://example.com/second'>this</a> are links.</div>
        <p>Ask <a href='https://workspace.slack.com/team/U987654'>@Mika</a>.</p>
        """
        let plain = "this is plain; this and this are links.\nAsk @Mika."
        XCTAssertEqual(PastedLinks.markdown(html: html, plain: plain),
            "this is plain; [this](https://example.com/first) and [this](https://example.com/second) are links.\nAsk [@Mika](https://workspace.slack.com/team/U987654).")
    }

    func testLiteralAndSchemelessURLsStayBare() {
        let url = "https://example.com/docs"
        let bare = "<a href='\(url)'>\(url)</a> <a href='\(url)'>example.com/docs</a>"
        let plain = "\(url) example.com/docs"
        XCTAssertNil(PastedLinks.markdown(html: bare, plain: plain))
        XCTAssertEqual(PastedLinks.markdown(html: bare + " <a href='\(url)'>docs</a>", plain: plain + " docs"),
            plain + " [docs](\(url))")
    }

    func testEscapesLabelAndDestination() {
        let html = #"<a href='https://example.com/with(white space)?one=1&amp;two=2'>docs [2] \ example</a>"#
        let plain = #"docs [2] \ example"#
        XCTAssertEqual(PastedLinks.markdown(html: html, plain: plain),
            #"[docs &#91;2&#93; \\ example](https://example.com/with%28white%20space%29?one=1&two=2)"#)
    }

    func testListsAndParagraphsPreserveThePlainTextLayout() {
        let html = """
        <p>First paragraph</p>
        <ul><li><a href='https://example.com/one'>one</a><ol><li><a href='https://example.com/two'>two</a></li></ol></li>
        <li>Without a link</li></ul>
        <p>More<br>lines.</p>
        """
        let plain = "First paragraph\r\n\r\n\t•  one\r\n\t\t1.\ttwo\r\n\t•  Without a link\r\n\r\nMore\r\nlines.\n"
        XCTAssertEqual(PastedLinks.markdown(html: html, plain: plain),
            "First paragraph\r\n\r\n\t•  [one](https://example.com/one)\r\n\t\t1.\t[two](https://example.com/two)\r\n\t•  Without a link\r\n\r\nMore\r\nlines.\n")
    }

    func testNonbreakingSpacesInsideAndOutsideLinkUsePlainFlavor() {
        let html = "<p>See&nbsp;<a href='https://example.com'>this&nbsp;example</a>&nbsp;today.</p>"
        let plain = "See\u{00a0}\u{00a0}this example\ttoday."
        XCTAssertEqual(PastedLinks.markdown(html: html, plain: plain),
            "See\u{00a0}\u{00a0}[this example](https://example.com)\ttoday.")
    }

    func testNoLinksOrMismatchedFlavorsReturnNil() {
        XCTAssertNil(PastedLinks.markdown(html: "<h1><a name='bookmark'>Text</a></h1>", plain: "Text"))
        XCTAssertNil(PastedLinks.markdown(html: "<p><b>No link</b></p><!-- <a href='/other'>No link</a> -->", plain: "No link"))
        XCTAssertNil(PastedLinks.markdown(html: "<a href='https://example.com'>same</a>", plain: "same same"))

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Just text", forType: .string)
        XCTAssertNil(PastedLinks.markdown(from: board))
    }

    func testGoogleDocsWrappersAndMixedFormattingInsideLink() {
        let html = """
        <meta charset="utf-8"><b id="docs-internal-guid-demo"><span>Before 🎉 </span>
        <a href="https://example.com"><span><b>résumé</b></span><span>&nbsp;&amp;&nbsp;notes</span></a><span> after</span></b>
        """
        XCTAssertEqual(PastedLinks.markdown(html: html, plain: "Before 🎉 résumé & notes after"),
            "Before 🎉 [résumé & notes](https://example.com) after")
    }
}
