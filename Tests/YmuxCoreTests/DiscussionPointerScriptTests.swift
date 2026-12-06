#if os(macOS)
import WebKit
import XCTest
import YmuxCore

@MainActor final class DiscussionPointerScriptTests: XCTestCase {
    private final class Loader: NSObject, WKNavigationDelegate {
        var done: CheckedContinuation<Void, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            done?.resume()
            done = nil
        }
    }

    func testOnlyBlankSpaceCanSkipTheDoubleClickInterval() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 400), configuration: configuration)
        let loader = Loader()
        view.navigationDelegate = loader
        await withCheckedContinuation { continuation in
            loader.done = continuation
            view.loadHTMLString(LedgerMarkdown.document("""
            <p><span id="words">Selectable words</span></p>
            <p><a href="https://example.invalid"><span id="link">Link</span></a></p>
            <details><summary><span id="fold">Fold</span></summary>More text</details>
            """), baseURL: nil)
        }
        for (id, x, wantBlank) in [("words", nil, false), ("words", 580.0, true), ("link", nil, false), ("fold", nil, false)] {
            let value = try await view.evaluateJavaScript("""
            (()=>{const r=document.getElementById('\(id)').getBoundingClientRect();
            return [r.left+r.width/2,r.top+r.height/2]})()
            """)
            let centre = try XCTUnwrap(value as? [Double])
            let result = try await view.evaluateJavaScript(DiscussionPatch.blankClickScript(x: x ?? centre[0], y: centre[1]))
            XCTAssertEqual(result as? Bool, wantBlank, "\(id) at \(x ?? centre[0])")
        }
    }
}
#endif
