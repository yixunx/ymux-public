import Foundation
import JavaScriptCore
import WebKit
import YmuxCore

/// Math in Markdown pages (#317): KaTeX, vendored in `Resources/KaTeX` (version, checksum and
/// source in its README) and bundled as `Contents/Resources/KaTeX`, typesets each expression in
/// an in-process JavaScriptCore context when ymux builds a page's HTML. Pages keep their
/// JavaScript off; they get KaTeX's stylesheet, and its fonts from `ymux-asset://katex/fonts/…`,
/// which the web views answer from the bundle (`font`). Nothing is fetched from the network.
public enum KaTeX {
    public static let version = "0.19.1"
    /// Longer TeX shows as written: KaTeX's own limits (`maxExpand`, `maxSize`) bound the work for
    /// anything shorter.
    static let maximumLength = 4000

    /// Sets `LedgerMath.renderer` and loads KaTeX in the background, so the first page with math
    /// doesn't wait for it. Without the vendored files Markdown renders as before.
    public static func install() {
        guard let renderer = renderer() else { return }
        LedgerMath.renderer = renderer
        DispatchQueue.global(qos: .utility).async { _ = renderer.render("x", false) }
    }

    public static func renderer() -> MathRenderer? {
        guard let directory, let css = try? String(contentsOf: directory.appendingPathComponent("katex.min.css"), encoding: .utf8) else { return nil }
        let engine = Engine(script: directory.appendingPathComponent("katex.min.js"))
        return MathRenderer(id: "katex-" + version, stylesheet: stylesheet(css), fontSource: "ymux-asset:", render: { engine.render($0, display: $1) })
    }

    /// KaTeX's CSS with its fonts at `ymux-asset://katex/fonts/`, plus a scroll bar for a display
    /// equation wider than the page. The CSS lists woff, ttf after woff2; WebKit loads only woff2, so
    /// only those are vendored.
    static func stylesheet(_ css: String) -> String {
        css.replacingOccurrences(of: "url(fonts/", with: "url(ymux-asset://katex/fonts/") + ".katex-display{overflow-x:auto;overflow-y:hidden}"
    }

    /// A KaTeX font a page asked for (`ymux-asset://katex/fonts/KaTeX_….woff2`), else nil.
    public static func font(_ url: URL) -> Data? {
        guard url.scheme == "ymux-asset", url.host == "katex", url.query == nil, url.pathComponents.count == 3, url.pathComponents[1] == "fonts",
              url.lastPathComponent.range(of: #"^KaTeX_[A-Za-z0-9-]+\.woff2$"#, options: .regularExpression) != nil, let directory else { return nil }
        return try? Data(contentsOf: directory.appendingPathComponent("fonts").appendingPathComponent(url.lastPathComponent))
    }

    /// Answers a page's request for a KaTeX font, for a web view's `ymux-asset` handler; false
    /// for any other request.
    @MainActor public static func answer(_ task: WKURLSchemeTask) -> Bool {
        guard let url = task.request.url, url.host == "katex" else { return false }
        guard let data = font(url) else { task.didFailWithError(URLError(.fileDoesNotExist)); return true }
        task.didReceive(URLResponse(url: url, mimeType: "font/woff2", expectedContentLength: data.count, textEncodingName: nil))
        task.didReceive(data); task.didFinish()
        return true
    }

    /// The app bundle's `KaTeX` folder; a development build run outside a bundle (tests,
    /// `swift run`) uses the checkout's.
    public static let directory: URL? = {
        let manager = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("KaTeX"), manager.fileExists(atPath: bundled.appendingPathComponent("katex.min.js").path) { return bundled }
        #if DEBUG
        let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/KaTeX")
        if manager.fileExists(atPath: checkout.appendingPathComponent("katex.min.js").path) { return checkout }
        #endif
        return nil
    }()

    /// One JavaScriptCore context, loaded on first use, used by one caller at a time. Results are
    /// cached, since a streamed reply renders its math again with every update.
    final class Engine: @unchecked Sendable {
        private let script: URL
        private let lock = NSLock()
        private var context: JSContext?, function: JSValue?, failed = false
        private let cache: NSCache<NSString, NSString> = { let cache = NSCache<NSString, NSString>(); cache.countLimit = 2000; return cache }()
        /// Marks an expression that doesn't parse in the cache.
        private static let unparsed = "\u{0}" as NSString

        init(script: URL) { self.script = script }

        func render(_ tex: String, display: Bool) -> String? {
            guard tex.utf16.count <= KaTeX.maximumLength else { return nil }
            let key = ((display ? "D" : "I") + tex) as NSString
            if let cached = cache.object(forKey: key) { return cached == Self.unparsed ? nil : cached as String }
            lock.lock(); defer { lock.unlock() }
            guard let function = load() else { return nil }
            let value = function.call(withArguments: [tex, display])
            guard context?.exception == nil, let value, value.isString, let html = value.toString() else {
                context?.exception = nil
                cache.setObject(Self.unparsed, forKey: key)
                return nil
            }
            cache.setObject(html as NSString, forKey: key)
            return html
        }

        private func load() -> JSValue? {
            if let function { return function }
            guard !failed else { return nil }
            failed = true
            guard let source = try? String(contentsOf: script, encoding: .utf8), let context = JSContext() else { return nil }
            context.name = "ymux KaTeX"
            context.evaluateScript(source, withSourceURL: script)
            // No `trust`: \href, \url, \includegraphics and the like render as text. `strict:
            // "ignore"`, because KaTeX's warnings go to a console the context doesn't have.
            context.evaluateScript("""
            var ymuxRender = function (tex, display) {
              try { return katex.renderToString(tex, {displayMode: display, throwOnError: true, trust: false, strict: "ignore", maxExpand: 1000, maxSize: 50}); }
              catch (e) { return null; }
            };
            """)
            guard context.exception == nil, let function = context.objectForKeyedSubscript("ymuxRender"), function.isObject,
                  context.evaluateScript("typeof katex === 'object' && katex.version")?.toString() == KaTeX.version else { return nil }
            failed = false
            self.context = context; self.function = function
            return function
        }
    }
}
