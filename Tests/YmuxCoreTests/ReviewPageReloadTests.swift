#if os(macOS)  // WKWebView: YmuxMac
import AppKit
import WebKit
import XCTest
@testable import YmuxCore
import YmuxMac

/// #259: posting a comment re-renders the Review page twice in quick succession,
/// and the reviewer must stay where they were. Real WKWebView, the same scripts.
@MainActor final class ReviewPageReloadTests: XCTestCase {
    private final class Delegate: NSObject, WKNavigationDelegate {
        let reload: ReviewPageReload
        var onCommit: (() -> Void)?
        var finishes = 0
        init(_ reload: ReviewPageReload) { self.reload = reload }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { let hook = onCommit; onCommit = nil; hook?() }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishes += 1; reload.finished(navigation, in: webView) }
    }

    /// A long page with a comment box, like a step with its diff.
    private func page(_ label: String) -> String {
        "<html><body>" + (1...3000).map { "<p>\(label) line \($0)</p>" }.joined() + "<textarea id=\"draft-x\"></textarea></body></html>"
    }
    /// What `ReviewWebView` does on each new HTML: read the page's place, then load with it.
    private func rerender(_ reload: ReviewPageReload, _ view: WKWebView, _ html: String) {
        reload.read(view) { value in
            let place = value as? [String: Any] ?? [:]
            reload.load(view, html: html, restore: ["y": (place["y"] as? NSNumber)?.doubleValue ?? 0, "d": place["d"] ?? [:]])
        }
    }
    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "timed out")
    }
    private func number(_ view: WKWebView, _ script: String) async throws -> Double {
        let value = try await view.evaluateJavaScript(script)
        return try XCTUnwrap(value as? NSNumber).doubleValue
    }

    func testCommentModeShortcutTargetsOnlyAnAvailableNewComment() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let reload = ReviewPageReload(), delegate = Delegate(reload)
        view.navigationDelegate = delegate
        func box(_ id: String, _ target: ReviewDraft.Target, keep: Bool = false, posting: Bool = false) -> String {
            var draft = ReviewDraft(guideID: "g", target: target, version: 1, title: "Comment", excerpt: "")
            draft.id = id; draft.posting = posting
            if keep { draft.keep = true }
            let html = ReviewPage.composer(draft, .init())
            XCTAssertEqual(html.contains("⌘⇧P switches."), !draft.inThread)
            if !draft.inThread {
                let selected = keep ? "Keep to post" : "Send to agent"
                XCTAssertTrue(html.contains(#"<span class="on" aria-current="true">\#(selected)</span>"#), html)
            }
            return html
        }
        let html = box("summary", .summary)
            + box("step", .step("s"), keep: true)
            + box("reply", .reply("thread"))
            + box("edit", .edit("held"))
            + box("posting", .summary, posting: true)
        reload.load(view, html: html, restore: [:])
        try await until { reload.loaded }

        func target(_ id: String) async throws -> String? {
            _ = try await view.evaluateJavaScript("document.getElementById('draft-\(id)').focus()")
            return try await view.evaluateJavaScript(ReviewPage.commentModeDraftScript) as? String
        }
        for id in ["summary", "step", "reply", "edit", "posting"] {
            let result = try await target(id)
            XCTAssertEqual(result, ["summary", "step"].contains(id) ? id : nil)
        }
        _ = try await view.evaluateJavaScript("""
            const t=document.getElementById('draft-summary');
            t.value='Unsaved text';t.focus();
            """)
        _ = try await view.evaluateJavaScript(ReviewPage.escapeDraftScript)
        let confirming = try await view.evaluateJavaScript(ReviewPage.commentModeDraftScript) as? String
        XCTAssertNil(confirming, "The shortcut leaves the discard confirmation alone")
    }

    func testEscapeConfirmsDiscardForEachCommentEditor() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let reload = ReviewPageReload(), delegate = Delegate(reload)
        view.navigationDelegate = delegate
        let original = "Original \"wording\"\nSecond line"
        let targets: [ReviewDraft.Target] = [.summary, .reply("thread"), .edit("kept")]
        let composers = targets.enumerated().map { i, target in
            var draft = ReviewDraft(guideID: "g", target: target, version: 1, title: "Comment", excerpt: "")
            draft.id = "test-\(i)"
            return ReviewPage.composer(draft, .init(), original: draft.isEdit ? original : nil)
        }
        reload.load(view, html: composers.joined(), restore: [:])
        try await until { reload.loaded }

        func edit(_ index: Int, text: String) async throws {
            _ = try await view.callAsyncJavaScript("""
            const t=document.getElementById(id);t.value=text;t.focus();t.setSelectionRange(2,5);return true;
            """, arguments: ["id": "draft-test-\(index)", "text": text], in: nil, contentWorld: .page)
        }
        func escape() async throws -> [String: String]? {
            try await view.evaluateJavaScript(ReviewPage.escapeDraftScript) as? [String: String]
        }
        func state() async throws -> [String: Any] {
            let value = try await view.evaluateJavaScript("""
            (()=>{const a=document.activeElement,c=a.closest('.composer'),t=c.querySelector('textarea');
            return {showing:!c.querySelector('.discard-confirm').hidden,keep:a.textContent==='Keep editing',
                    focused:a===t,text:t.value,start:t.selectionStart,end:t.selectionEnd}})()
            """)
            return try XCTUnwrap(value as? [String: Any])
        }

        for index in targets.indices {
            let text = "Draft text \(index)  "
            try await edit(index, text: text)
            let pending = try await escape()
            XCTAssertEqual(pending, [:], "First Escape keeps the editor open")
            var shown = try await state()
            XCTAssertEqual(shown["showing"] as? Bool, true)
            XCTAssertEqual(shown["keep"] as? Bool, true, "Return defaults to Keep editing")
            XCTAssertEqual(shown["text"] as? String, text)

            _ = try await view.evaluateJavaScript("document.activeElement.click()")
            shown = try await state()
            XCTAssertEqual(shown["showing"] as? Bool, false)
            XCTAssertEqual(shown["focused"] as? Bool, true)
            XCTAssertEqual(shown["text"] as? String, text)
            XCTAssertEqual(shown["start"] as? Int, 2)
            XCTAssertEqual(shown["end"] as? Int, 5)

            _ = try await escape()
            let discard = try await escape()
            XCTAssertEqual(discard, ["d": "test-\(index)", "t": text], "Second Escape cancels this draft")
        }
    }

    func testEscapeCancelsAnEmptyDraftOrUnchangedEditImmediately() async throws {
        let view = WKWebView()
        let reload = ReviewPageReload(), delegate = Delegate(reload)
        view.navigationDelegate = delegate
        var draft = ReviewDraft(guideID: "g", target: .edit("kept"), version: 1, title: "Edit comment", excerpt: "")
        draft.id = "edit"
        let original = "Original \"wording\"\nSecond line"
        reload.load(view, html: ReviewPage.composer(draft, .init(texts: [draft.id: original]), original: original), restore: [:])
        try await until { reload.loaded }
        _ = try await view.evaluateJavaScript("document.querySelector('textarea').focus()")
        for text in [original, "", " \n\t"] {
            _ = try await view.callAsyncJavaScript("document.querySelector('textarea').value=text;return true;",
                                                  arguments: ["text": text], in: nil, contentWorld: .page)
            let cancel = try await view.evaluateJavaScript(ReviewPage.escapeDraftScript) as? [String: String]
            XCTAssertEqual(cancel, ["d": "edit", "t": text])
        }
    }


    func testOpeningLongDiffGapKeepsTheOriginalCodeLineInView() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-gap-anchor-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = ReviewFixture(root: root)
        let path = "Retry.swift"
        try fixture.git(["init", "-qb", "main"])
        try fixture.write(path, (1...1_900).map { "let retry\($0) = 5\n" }.joined())
        let base = try fixture.commit("Defaults")
        let changed = (1...1_900).map { line in
            line == 100 || (520...1_119).contains(line) ? "let limit\(line) = 3" : "let retry\(line) = 5"
        }.joined(separator: "\n") + "\n"
        try fixture.write(path, changed)
        let head = try fixture.commit("Update limits")
        let diff = try ReviewRepository.open(root.path).diff(base: base, head: head)
        let saved = try ReviewFixture.resolve(ReviewFixture.inputs([("Retry limits", diff.units.map(\.label))]), diff)
        var guide = ReviewGuide(goalID: "g", worktree: root.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "", leastCertain: "",
                                             notVerified: "", steps: saved.steps, authorID: "lead")]
        let presentation = ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil))
        let step = ReviewView.step(try XCTUnwrap(saved.steps.first).id)
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 950, height: 550), configuration: configuration)
        let reload = ReviewPageReload(), delegate = Delegate(reload)
        view.navigationDelegate = delegate

        // Including the explicit gap in the automatic row cap would hide the old
        // anchor at line 517 after opening, even if we captured it correctly.
        for split in [false, true] {
            var expansion = ReviewExpansion()
            func html() -> String { ReviewPage.html(presentation, view: step, expansion: expansion, sideBySide: split) }
            func update(_ options: [String: Any] = [:]) async throws {
                try await withCheckedThrowingContinuation { continuation in
                    ReviewPagePatch.apply(html(), options: options, to: view) { result in
                        continuation.resume(with: result.map { _ in () })
                    }
                }
            }
            reload.load(view, html: html(), restore: [:])
            try await until { reload.loaded }

            let gap = "Array.from(document.querySelectorAll('tr.gap a')).find(a=>a.textContent.includes('Show 413 lines'))"
            let hrefValue = try await view.evaluateJavaScript("""
                (()=>{const a=\(gap);
                window.scrollBy(0,a.getBoundingClientRect().top-125);
                return a.href})()
                """)
            let href = try XCTUnwrap(hrefValue as? String)
            let anchorValue = try await view.callAsyncJavaScript(ReviewPage.gapAnchorBody, arguments: ["href": href], in: nil, contentWorld: .page)
            let anchor = try XCTUnwrap(anchorValue as? [String: Any])
            XCTAssertEqual(anchor["line"] as? String, "517")
            let y = try await number(view, "window.scrollY")
            let rect = "document.querySelector('#file-c0 tr.r[data-n=\"517\"]').getBoundingClientRect().top"
            let top = try await number(view, rect)
            XCTAssertGreaterThan(top, 0)
            XCTAssertLessThan(top, 550)
            let key = try XCTUnwrap(ReviewPage.action(try XCTUnwrap(URL(string: href)))?.values["k"])
            expansion.gaps.insert(key)
            try await update(["gapAnchor": anchor])

            let after = try await number(view, rect)
            XCTAssertEqual(after, top, accuracy: 1, "anchor moved when split=\(split)")
            let newY = try await number(view, "window.scrollY")
            XCTAssertGreaterThan(newY, y + 3_000, "the long gap really opened above the anchor")

            let tailValue = try await view.evaluateJavaScript("Array.from(document.querySelectorAll('tr.gap a')).find(a=>a.textContent.includes('Show 778 lines')).href")
            let tail = try XCTUnwrap(tailValue as? String)
            let below = try await view.callAsyncJavaScript(ReviewPage.gapAnchorBody, arguments: ["href": tail], in: nil, contentWorld: .page)
            XCTAssertTrue(below == nil || below is NSNull, "a gap below the viewport should not pick an anchor")
            let tailKey = try XCTUnwrap(ReviewPage.action(try XCTUnwrap(URL(string: tail)))?.values["k"])
            expansion.gaps.insert(tailKey)
            try await update()
            let tailY = try await number(view, "window.scrollY")
            XCTAssertEqual(tailY, newY, accuracy: 1, "expansion below the viewport moved the scroll position")
        }
    }

    func testARerenderDuringTheLastOneKeepsThePlace() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let reload = ReviewPageReload(), delegate = Delegate(reload)
        view.navigationDelegate = delegate
        reload.load(view, html: page("A"), restore: [:])
        try await until { reload.loaded }
        _ = try await view.evaluateJavaScript("(()=>{window.scrollTo(0,6000);document.getElementById('draft-x').value='half a comment';return 1})()")
        let start = try await number(view, "window.scrollY")
        XCTAssertEqual(start, 6000)

        // Sending: the next page is shown; as soon as it is on screen (still at its
        // top, not yet put back), the sent comment re-renders it again.
        delegate.onCommit = { [self] in rerender(reload, view, page("C")) }
        rerender(reload, view, page("B"))
        try await until { delegate.onCommit == nil && reload.loaded && delegate.finishes >= 3 }
        try await Task.sleep(nanoseconds: 300_000_000)

        let shown = try await view.evaluateJavaScript("document.body.firstChild.textContent") as? String
        let scroll = try await number(view, "window.scrollY")
        let text = try await view.evaluateJavaScript("document.getElementById('draft-x').value") as? String
        XCTAssertEqual(shown, "C line 1")
        XCTAssertEqual(scroll, 6000, "the page jumped instead of staying where the reviewer was")
        XCTAssertEqual(text, "half a comment")
    }

    func testAPageReplacedWhileLoadingDoesNotTakeThePlace() async throws {
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        let reload = ReviewPageReload(), delegate = Delegate(reload)
        view.navigationDelegate = delegate
        reload.load(view, html: page("A"), restore: [:])
        try await until { reload.loaded }
        // B is replaced right after it appears; B's own finish must not use C's place.
        delegate.onCommit = { [self] in reload.load(view, html: page("C"), restore: ["y": 4000.0]) }
        reload.load(view, html: page("B"), restore: ["y": 4000.0])
        try await until { delegate.onCommit == nil && reload.loaded }
        try await Task.sleep(nanoseconds: 300_000_000)
        let shown = try await view.evaluateJavaScript("document.body.firstChild.textContent") as? String
        let scroll = try await number(view, "window.scrollY")
        XCTAssertEqual(shown, "C line 1")
        XCTAssertEqual(scroll, 4000)
    }
}
#endif
