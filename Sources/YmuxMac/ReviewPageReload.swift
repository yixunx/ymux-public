import WebKit
import YmuxCore

/// Replaces the Review page's HTML without moving the reviewer (#259). Before a
/// re-render the page's place is read (`ReviewPage.snapshotScript`: scroll,
/// comment boxes' text, focus, highlighted block, opened sections), and once
/// the new page has loaded it is put back (`ReviewPage.restoreBody`).
///
/// Posting a comment re-renders several times within a moment (sending, sent,
/// the guide updated). On a long page the next starts while the last is still loading, and two
/// things went wrong: the page read then was the new page at its top with empty
/// boxes, and the replaced page's didFinish took the place meant for the latest
/// page, which then stayed at the top. So while a page loads, its place is the
/// one waiting to be put back, and only the latest page's load puts it back.
@MainActor public final class ReviewPageReload {
    /// The latest page has loaded and its place was put back.
    public private(set) var loaded = false
    /// What to put back on the latest page once it has loaded.
    private var restore: [String: Any]?
    private var navigation: WKNavigation?
    public init() {}

    /// The page's place, in `ReviewPage.snapshotScript`'s shape. While the latest
    /// page is still loading, it's the place waiting to be put back on it.
    public func read(_ view: WKWebView, _ done: @escaping (Any?) -> Void) {
        if !loaded, let restore { done(restore); return }
        view.evaluateJavaScript(ReviewPage.snapshotScript) { value, _ in done(value) }
    }

    /// Shows `html` and, once it has loaded, puts `restore` back.
    public func load(_ view: WKWebView, html: String, restore: [String: Any]) {
        self.restore = restore; loaded = false
        navigation = view.loadHTMLString(html, baseURL: nil)
    }

    /// For the navigation delegate's didFinish. A page replaced while it was
    /// loading can still report finishing; for it this returns false and keeps
    /// the place for the latest page.
    @discardableResult public func finished(_ navigation: WKNavigation?, in view: WKWebView) -> Bool {
        guard self.navigation == nil || navigation === self.navigation else { return false }
        loaded = true
        if let restore { self.restore = nil; Self.apply(restore, to: view) }
        return true
    }

    public static func apply(_ restore: [String: Any], to view: WKWebView) {
        view.callAsyncJavaScript(ReviewPage.restoreBody, arguments: ["s": restore], in: nil, in: .page, completionHandler: nil)
    }
}
