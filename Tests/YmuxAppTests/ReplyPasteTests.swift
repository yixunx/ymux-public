import AppKit
import WebKit
import XCTest
import YmuxCanvas
import YmuxCore
import YmuxMac
@testable import YmuxApp

@MainActor final class ReplyPasteTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    private let namespace = UUID().uuidString
    private let board = NSPasteboard.withUniqueName()
    override func tearDown() async throws {
        board.releaseGlobally()
        try? FileManager.default.removeItem(at: directory)
    }
    private func copy(_ value: String) {
        board.clearContents(); board.setString(value, forType: .string)
    }
    private func importPaste(_ p: EditorPaste) throws -> String? {
        try LedgerAttachments.pasteboard(p.board, directory: directory, namespace: namespace, reply: p.reply)
    }

    func testSelectionUndoPasteAsTextAndTyping() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let view = AttachmentTextView(frame: window.contentView!.bounds)
        view.isRichText = false; view.allowsUndo = true
        window.contentView?.addSubview(view); window.makeFirstResponder(view)
        view.attachmentPaste = importPaste
        let text = String(repeating: "👋🏻", count: 8000)
        copy(text)
        view.string = "前 SELECT 后"
        view.setSelectedRange(NSRange(location: 2, length: 6))
        XCTAssertTrue(view.pasteAttachments(from: board))
        XCTAssertTrue(view.string.hasPrefix("前 [Pasted.txt](assets/"))
        XCTAssertTrue(view.string.hasSuffix(")\n 后"))
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "前 SELECT 后")
        view.setSelectedRange(NSRange(location: 2, length: 6))
        XCTAssertTrue(view.pasteAttachments(from: board, asText: true))
        XCTAssertEqual(view.string, "前 " + text + " 后")
        view.insertText(text, replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(view.string, text + "前 " + text + " 后")
    }

    func testFitAccountsForSelectionAndMarkdownAndRefusesAnUnsendableLink() throws {
        XCTAssertEqual(ReplyPaste.limit, ReviewGuides.commentLimit)
        let draft = "👍" + String(repeating: "a", count: 31999)
        func insert(_ length: Int, asText: Bool = false) throws -> String? {
            try importPaste(EditorPaste(board, draft: draft, selection: NSRange(location: 0, length: length), asText: asText))
        }
        copy(String(repeating: "文", count: 200))
        XCTAssertNil(try insert(201), "200 Characters selected, exactly 32,000 after the paste")
        XCTAssertThrowsError(try insert(200, asText: true))
        XCTAssertThrowsError(try insert(2), "the link itself wouldn't fit")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let link = try XCTUnwrap(try insert(200))
        XCTAssertNil(ComposerState.textBlocker(link + "\n" + draft.dropFirst(199)))
        XCTAssertThrowsError(try insert(link.count + 1))
        XCTAssertNotNil(try insert(link.count + 2))
        copy("short")
        board.setString("<a href=\"https://example.com/" + String(repeating: "a", count: 500) + "\">short</a>", forType: .html)
        XCTAssertNotNil(try insert(200), "restoring a link would push the draft over the limit")
        XCTAssertNil(try insert(200, asText: true))
    }

    func testReviewCommentAndReplyPasteAtTheSelection() async throws {
        let web = ReviewWKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 250), configuration: WKWebViewConfiguration())
        let html = "<textarea id='draft-comment'>before replace after</textarea><textarea id='draft-reply'>before replace after</textarea>"
        web.loadHTMLString(html, baseURL: nil)
        for _ in 0..<200 {
            if (try? await web.evaluateJavaScript("document.querySelectorAll('textarea').length") as? Int) == 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        var imported: [String] = []
        web.onAttachmentPaste = { paste, id in
            imported.append(id)
            return try self.importPaste(paste)
        }
        copy(String(repeating: "x", count: 32001))
        for id in ["comment", "reply"] {
            _ = try await web.evaluateJavaScript("window.box=document.getElementById('draft-\(id)');box.focus();box.setSelectionRange(7,14)")
            XCTAssertTrue(web.pasteFrom(board))
            var value = ""
            for _ in 0..<200 {
                value = try await web.evaluateJavaScript("box.value") as? String ?? ""
                if value != "before replace after" { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(value.hasPrefix("before [Pasted.txt](assets/"))
            XCTAssertTrue(value.hasSuffix(")\n after"))
            XCTAssertEqual(LedgerMarkdown.attachmentPaths(in: value, directory: directory).count, 1)
        }
        XCTAssertEqual(imported, ["comment", "reply"])
    }
}
