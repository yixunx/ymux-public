#if os(macOS)
import AppKit
import WebKit
import XCTest
@testable import YmuxCore
import YmuxMac

@MainActor final class ReviewPagePatchTests: XCTestCase {
    private final class Navigation: NSObject, WKNavigationDelegate {
        var finished = false
        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
    }

    private func document(_ content: String, theme: WorkspaceTheme = .classic) -> String {
        LedgerMarkdown.document("<main id=\"review\">" + content + "</main>", theme: theme,
                                sources: "img-src ymux-media: ymux-asset:; media-src ymux-media:")
    }

    private func page(earlier: String = "", reply: String = "", editor: String = "", theme: WorkspaceTheme = .classic) -> String {
        let rows = (1...80).map { n in
            "<tr class=\"r new\" data-p=\"Demo.swift\" data-n=\"\(n)\" data-o=\"\" data-nav=\"line-\(n)\"><td><span id=\"line-\(n)\">Demo line \(n)</span></td></tr>"
        }
        return document("""
        <details id="history"><summary>Older activity</summary><p>Earlier activity</p></details>
        <section class="file" id="file-demo"><table class="diff"><tbody>
        \(rows.prefix(12).joined())
        <tr class="threadrow"><td><div class="thread" id="comment-first">Earlier thread\(earlier)</div></td></tr>
        \(rows.dropFirst(12).prefix(38).joined())
        <tr class="threadrow"><td><div class="thread" id="comment-current">Current thread\(reply)\(editor)</div></td></tr>
        \(rows.suffix(30).joined())
        </tbody></table></section>
        """, theme: theme)
    }

    private func composer() -> String {
        var draft = ReviewDraft(guideID: "fixture", target: .reply("current"), version: 1, title: "Reply", excerpt: "")
        draft.id = "current"
        return "<div class=\"tr\">" + ReviewPage.composer(draft, .init()) + "</div>"
    }

    private func load(_ html: String, configure: (WKWebViewConfiguration) -> Void = { _ in }) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        ReviewPagePatch.install(in: configuration.userContentController)
        configure(configuration)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 400), configuration: configuration)
        let navigation = Navigation()
        view.navigationDelegate = navigation
        view.loadHTMLString(html, baseURL: nil)
        for _ in 0..<200 where !navigation.finished { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(navigation.finished)
        return view
    }

    @discardableResult private func patch(_ view: WKWebView, with html: String, options: [String: Any] = [:],
                                          find: String? = nil) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            ReviewPagePatch.apply(html, options: options, find: find, to: view) { result in
                continuation.resume(with: result.flatMap { value in
                    Result { try XCTUnwrap(value as? [String: Any]) }
                })
            }
        }
    }

    private func number(_ view: WKWebView, _ script: String) async throws -> Double {
        let result = try await view.evaluateJavaScript(script)
        return try XCTUnwrap(result as? NSNumber).doubleValue
    }

    private func string(_ view: WKWebView, _ script: String) async throws -> String {
        let result = try await view.evaluateJavaScript(script)
        return try XCTUnwrap(result as? String)
    }

    func testPostingReplyKeepsViewportAcrossTwoQueuedUpdates() async throws {
        let view = try await load(page(editor: composer()))
        let before = try await number(view, """
        window.marker = 29; window.scrollTo(0, document.getElementById('line-46').getBoundingClientRect().top - 40); scrollY
        """)
        XCTAssertGreaterThan(before, 700)

        // Post saved, then a lead reply arrives before native code has heard back.
        let both: [[String: Any]] = try await withCheckedThrowingContinuation { continuation in
            var results: [Result<Any, Error>] = []
            let done: (Result<Any, Error>) -> Void = { result in
                results.append(result)
                if results.count == 2 {
                    continuation.resume(with: Result {
                        try results.map { try XCTUnwrap(try $0.get() as? [String: Any]) }
                    })
                }
            }
            ReviewPagePatch.apply(page(reply: "<p>Reply saved</p>"), options: [:], to: view, completion: done)
            ReviewPagePatch.apply(page(reply: "<p>Reply saved</p><p>Lead answered</p>"), options: [:], to: view, completion: done)
        }
        XCTAssertEqual(both.count, 2)
        let final = try await string(view, """
        [marker,scrollY,!!document.querySelector('textarea'),document.getElementById('comment-current').textContent].join('|')
        """)
        XCTAssertEqual(final, "29|\(Int(before))|false|Current threadReply savedLead answered")
    }

    func testEarlierReplyKeepsCodeAnchorAndDraftSelectionAndUndo() async throws {
        let view = try await load(page(editor: composer()))
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        window.makeFirstResponder(view)
        defer { window.contentView = nil }
        let top = "document.getElementById('line-44').getBoundingClientRect().top"
        _ = try await view.evaluateJavaScript("""
        window.editor = document.getElementById('draft-current');
        editor.focus({preventScroll:true});
        document.execCommand('insertText',false,'typing a draft');
        editor.setSelectionRange(2,8,'backward');
        document.getElementById('history').open = true;
        document.querySelector('[data-nav="line-44"]').classList.add('cur');
        window.__ymuxNav = 'line-44';
        window.scrollTo(0,scrollY+\(top)-36);
        """)
        let oldY = try await number(view, "scrollY")
        let oldTop = try await number(view, top)

        try await patch(view, with: page(earlier: "<p style=\"height:230px\">Lead reply</p>", editor: composer(), theme: WorkspaceTheme.resolve("catppuccin-latte")),
                        find: LedgerFindScript.source("Demo line", index: -1, step: 0, reveal: false))
        let newY = try await number(view, "scrollY")
        let newTop = try await number(view, top)
        XCTAssertGreaterThan(newY, oldY + 200)
        XCTAssertEqual(newTop, oldTop, accuracy: 1)
        let state = try await string(view, """
        [editor===document.activeElement,editor.value,editor.selectionStart,editor.selectionEnd,editor.selectionDirection,
        document.getElementById('history').open,document.querySelector('.cur').dataset.nav,
        document.querySelectorAll('mark.ymux-find.current').length,
        getComputedStyle(document.documentElement).colorScheme].join('|')
        """)
        XCTAssertEqual(state, "true|typing a draft|2|8|backward|true|line-44|1|light")
        let undo = try XCTUnwrap(view.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        let undone = try await string(view, "editor.value")
        XCTAssertEqual(undone, "")
    }

    func testCheckoutArrivalKeepsDraftFocusSelectionAndScroll() async throws {
        let (repo, _, base, head) = try ReviewFixture.feature()
        defer { try? FileManager.default.removeItem(at: repo.root) }
        var guide = ReviewGuide(goalID: "fixture", worktree: repo.root.path)
        let beforeCode = "Look at `Sources/Store.swift:1` while reading."
        let paragraphs = (1...60).map { "Paragraph \($0) of the saved summary." }.joined(separator: "\n\n")
        guide.versions = [.init(number: 1, base: base, head: head, summary: beforeCode + "\n\n" + paragraphs,
                                leastCertain: "", notVerified: "", steps: [], authorID: "lead")]
        let pending = try XCTUnwrap(ReviewPresentation(guide: guide, version: 1))
        let loaded = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: 1))
        let draft = ReviewDraft(guideID: guide.id, target: .summary, version: 1, title: "Comment on the summary", excerpt: "")
        func html(_ page: ReviewPresentation) -> String { ReviewPage.html(page, view: .summary, expansion: ReviewExpansion(), drafts: [draft]) }
        let view = try await load(html(pending))
        _ = try await view.evaluateJavaScript("""
        window.draft = document.querySelector('textarea');
        draft.focus();
        draft.value = 'draft typed before Git returned';
        draft.setSelectionRange(2, 7, 'backward');
        window.marker = 466;
        """)
        let viewport = try await number(view, "draft.getBoundingClientRect().top")
        try await patch(view, with: html(loaded))
        let state = try await string(view, """
        [marker, draft===document.activeElement, draft.value, draft.selectionStart, draft.selectionEnd, draft.selectionDirection,
        !!document.querySelector('.linecounts')].join('|')
        """)
        XCTAssertEqual(state, "466|true|draft typed before Git returned|2|7|backward|true")
        let after = try await number(view, "draft.getBoundingClientRect().top")
        XCTAssertEqual(after, viewport, accuracy: 1)

        // The selected code span is replaced by a link when the checkout is known.
        let reading = try await load(html(pending))
        let selected = try await string(reading, """
        (() => { const node=document.querySelector('.md p code').firstChild;
        getSelection().setBaseAndExtent(node, 7, node, 0); return getSelection().toString(); })()
        """)
        XCTAssertEqual(selected, "Sources")
        try await patch(reading, with: html(loaded))
        let linked = try await string(reading, """
        (()=>{const selection=getSelection(), range=selection.getRangeAt(0);
        const backward=selection.anchorNode===range.endContainer && selection.anchorOffset===range.endOffset;
        return [selection.toString(),backward,!!document.querySelector('.md p a[href^="ymux-review://goto"]')].join('|');})()

        """)
        XCTAssertEqual(linked, "Sources|true|true")
    }

    func testNativeMarkedTextSurvivesAReplyAndCanBeCommitted() async throws {
        let view = try await load(page(editor: composer()))
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        window.makeFirstResponder(view)
        defer { window.contentView = nil }
        _ = try await view.evaluateJavaScript("""
        window.editor = document.getElementById('draft-current');editor.focus();
        window.compositions = [];
        for (const name of ['compositionstart','compositionupdate','compositionend']) {
            editor.addEventListener(name, event => compositions.push(name + ':' + event.data));
        }
        """)
        let input = try XCTUnwrap(view as? NSTextInputClient)
        input.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0),
                            replacementRange: NSRange(location: NSNotFound, length: 0))
        let composing = try await string(view, """
        [editor.value, window.__ymuxReviewComposing===editor, compositions.join(',')].join('|')
        """)
        XCTAssertEqual(composing, "にほん|true|compositionstart:,compositionupdate:にほん")

        try await patch(view, with: page(earlier: "<p>Unrelated reply</p>", reply: "<p>New reply in this thread</p>", editor: composer()))
        let during = try await string(view, """
        [editor===document.activeElement,editor.value,window.__ymuxReviewComposing===editor,compositions.join(',')].join('|')
        """)
        XCTAssertEqual(during, "true|にほん|true|compositionstart:,compositionupdate:にほん")
        input.insertText("日本", replacementRange: NSRange(location: NSNotFound, length: 0))
        let committed = try await string(view, "[editor.value,!!window.__ymuxReviewComposing,compositions.at(-1)].join('|')")
        XCTAssertEqual(committed, "日本|false|compositionend:日本")

        input.setMarkedText("し", selectedRange: NSRange(location: 1, length: 0),
                            replacementRange: NSRange(location: NSNotFound, length: 0))
        let waiting = expectation(description: "The destructive update waits for composition to end")
        ReviewPagePatch.apply(page(reply: "<p>The draft was closed elsewhere</p>"), options: [:], to: view) { result in
            XCTAssertEqual((try? result.get() as? [String: Any])?["retry"] as? Bool, true)
            waiting.fulfill()
        }
        let untouched = try await string(view, "[editor.isConnected, window.__ymuxReviewComposing===editor].join('|')")
        XCTAssertEqual(untouched, "true|true")
        input.insertText("し", replacementRange: NSRange(location: NSNotFound, length: 0))
        await fulfillment(of: [waiting], timeout: 2)
        try await patch(view, with: page(reply: "<p>The draft was closed elsewhere</p>"))
        let closed = try await string(view, "String(editor.isConnected)")
        XCTAssertEqual(closed, "false")
    }

    private final class Images: NSObject, WKURLSchemeHandler {
        var starts: [String: Int] = [:]
        private var pending: Set<ObjectIdentifier> = []
        func webView(_ view: WKWebView, start task: WKURLSchemeTask) {
            guard let url = task.request.url else { return }
            starts[url.scheme!, default: 0] += 1
            let id = ObjectIdentifier(task)
            pending.insert(id)
            Task { @MainActor in
                try await Task.sleep(for: .milliseconds(100))
                guard pending.remove(id) != nil else { return }
                let data = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="90" height="240"><rect width="90" height="240"/></svg>"#.utf8)
                task.didReceive(URLResponse(url: url, mimeType: "image/svg+xml", expectedContentLength: data.count, textEncodingName: nil))
                task.didReceive(data)
                task.didFinish()
            }
        }
        func webView(_ view: WKWebView, stop task: WKURLSchemeTask) { pending.remove(ObjectIdentifier(task)) }
    }

    func testPicturesStayLoadedAndALateImageKeepsTheCodeAnchor() async throws {
        let media = #"<img id="media" src="ymux-media://media/diagram.svg">"#
        let asset = #"<img id="asset" src="ymux-asset://attachment/one">"#
        let images = Images()
        let view = try await load(page(earlier: media)) {
            $0.setURLSchemeHandler(images, forURLScheme: "ymux-media")
            $0.setURLSchemeHandler(images, forURLScheme: "ymux-asset")
        }
        let top = "document.getElementById('line-44').getBoundingClientRect().top"
        _ = try await view.evaluateJavaScript("""
        document.documentElement.style.overflowAnchor = 'none';
        window.mediaElement = document.getElementById('media');
        window.scrollTo(0, \(top) - 40);
        """)
        let original = try await number(view, top)
        try await patch(view, with: page(earlier: media + asset))
        for _ in 0..<100 {
            if try await number(view, "document.getElementById('asset').naturalHeight") > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(50))
        let state = try await string(view, """
        [mediaElement===document.getElementById('media'),mediaElement.naturalHeight,document.getElementById('asset').naturalHeight].join('|')
        """)
        XCTAssertEqual(state, "true|240|240")
        XCTAssertEqual(images.starts, ["ymux-media": 1, "ymux-asset": 1])
        let after = try await number(view, top)
        XCTAssertEqual(after, original, accuracy: 1)
    }

    func testNewComposerIsFocusedAndContentScriptsStayDisabled() async throws {
        let view = try await load(page())
        let hostile = """
        <p><button id="untrusted" onclick="window.__reviewContentRan = true">Click</button></p>
        <script>window.__reviewContentRan = true</script>
        """
        try await patch(view, with: page(reply: hostile, editor: composer()), options: ["focus": "current"])
        let result = try await string(view, """
        document.getElementById('untrusted').click();
        const rect = document.activeElement.getBoundingClientRect();
        [document.activeElement.id,rect.top>=0,rect.bottom<=innerHeight,!!window.__reviewContentRan,
        document.querySelectorAll('meta[http-equiv="Content-Security-Policy"]').length,
        document.querySelectorAll('main script').length].join('|')
        """)
        XCTAssertEqual(result, "draft-current|true|true|false|1|0")

        _ = try await view.evaluateJavaScript("document.activeElement.value = 'Keep this draft';")
        _ = try await view.evaluateJavaScript(ReviewPage.escapeDraftScript)
        try await patch(view, with: page(reply: "<p>A new reply</p>", editor: composer()))
        let resumed = try await string(view, """
        document.activeElement.click();
        [document.activeElement.id,document.activeElement.value].join('|')
        """)
        XCTAssertEqual(resumed, "draft-current|Keep this draft")
    }
}
#endif
