#if canImport(WebKit)
import Foundation
import WebKit
import Network
import YmuxProtocol
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// The sandbox an inline app runs in (#356), the same on the Mac and the iPhone. The app is
/// untrusted code from an agent's reply, so its web view is a page of its own:
///
/// - Its own `WKWebView` and non-persistent data store; nothing is shared with ymux's pages or
///   with another app. JavaScript is on.
/// - The only thing it can load is its snapshot, served by `Loader` at `ymux-app://app/index.html`
///   with a Content-Security-Policy (`csp`: no network, no frames, no workers; inline scripts,
///   styles and `data:`/`blob:` images allowed). The same policy is put in the page's head, and a
///   content rule list blocks every other URL, so a request the policy misses is still blocked.
/// - Every navigation after the first load is refused (links, `location`, forms, refresh,
///   downloads) except a link to a place in the page (`#id`), `window.open` makes no window,
///   JavaScript dialogs and (on the Mac) file pickers return nothing, camera and microphone are
///   denied, link previews and context menus are off, and WebRTC is disabled.
/// - What WebKit does before asking the navigation delegate is off too: link preconnect (also on
///   a click, which the sandbox test caught connecting), preload, prefetch, speculation rules and
///   DNS prefetch. Underneath, every connection goes to a proxy that isn't there, so a public host
///   is unreachable even if one of those private switches stops working.
///   ymux's own schemes (`ymux-ledger:`, `ymux-asset:`) have no handler here.
/// - The page reaches ymux only through `window.ymux` (`bridgeScript`), whose calls arrive at
///   `Bridge`, which accepts them only from this view's main frame and app origin, with the
///   expected types and sizes, and hands them to the `InlineAppDelegate`.
@MainActor public protocol InlineAppDelegate: AnyObject {
    /// The app saved its state (JSON, already checked), or cleared it with nil.
    func inlineAppSaveState(_ state: String?)
    /// The app asked to send a message. Returns "sent", "composer" or "cancelled".
    func inlineAppSend(text: String, dataJSON: String?, title: String?) async -> String
    /// The app asked to open a link (http, https or mailto). Returns whether it was opened.
    func inlineAppOpenLink(_ url: URL) async -> Bool
    /// The app's page stopped (its process ended) or failed to load.
    func inlineAppStopped(_ reason: String)
}

/// The colors and fonts an app gets, as `ymux.theme` and CSS variables.
public struct InlineAppTheme: Codable, Equatable, Sendable {
    public var dark: Bool
    public var background: String, text: String, secondaryText: String, accent: String, border: String
    public var font: String, monoFont: String
    public var fontSize: Double
    public init(dark: Bool, background: String, text: String, secondaryText: String, accent: String, border: String,
                font: String = "-apple-system, BlinkMacSystemFont, system-ui, sans-serif", monoFont: String = "ui-monospace, SFMono-Regular, Menlo, monospace", fontSize: Double = 14) {
        self.dark = dark; self.background = background; self.text = text; self.secondaryText = secondaryText; self.accent = accent; self.border = border
        self.font = font; self.monoFont = monoFont; self.fontSize = fontSize
    }
    /// `:root`'s variables, for the page's head and for changes.
    var variables: [(String, String)] {
        [("--ymux-background", background), ("--ymux-text", text), ("--ymux-secondary-text", secondaryText), ("--ymux-accent", accent),
         ("--ymux-border", border), ("--ymux-font", font), ("--ymux-mono-font", monoFont), ("--ymux-font-size", String(format: "%.0fpx", fontSize))]
    }
    var json: String { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}" }
}

@MainActor public final class InlineAppWebView: NSObject {
    public static let scheme = "ymux-app"
    public static let pageURL = URL(string: "ymux-app://app/index.html")!
    /// No network of any kind; inline scripts and styles; images, fonts and media only from
    /// `data:` and `blob:`. `eval` stays off.
    public static let csp = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; media-src data: blob:; connect-src 'none'; frame-src 'none'; child-src 'none'; worker-src 'none'; object-src 'none'; manifest-src 'none'; form-action 'none'; base-uri 'none'"
    /// Blocks every load but the app's page and `data:`/`blob:` URLs, in case the policy misses one.
    static let ruleList = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},{"trigger":{"url-filter":"^ymux-app://app/index\\.html"},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}}]"#
    private static var compiled: WKContentRuleList?

    public let webView: WKWebView
    public weak var delegate: InlineAppDelegate?
    private let loader: Loader
    private let bridge: Bridge
    private var loaded = false
    private var stopped = false

    /// Compiles the rule list once per process; an app never loads without it.
    public static func prepare() async throws -> WKContentRuleList {
        if let compiled { return compiled }
        guard let store = WKContentRuleListStore.default() else { throw InlineAppError("Content blocking is unavailable") }
        let list: WKContentRuleList = try await withCheckedThrowingContinuation { continuation in
            store.compileContentRuleList(forIdentifier: "ymux-inline-app-v1", encodedContentRuleList: ruleList) { list, error in
                if let list { continuation.resume(returning: list) } else { continuation.resume(throwing: error ?? InlineAppError("Couldn't prepare the app's sandbox")) }
            }
        }
        compiled = list
        return list
    }

    /// Makes the app's view and starts loading `html`. `state` is its saved JSON, or nil.
    public static func make(html: Data, state: String?, title: String, theme: InlineAppTheme, delegate: InlineAppDelegate?) async throws -> InlineAppWebView {
        let rules = try await prepare()
        return InlineAppWebView(html: html, state: state, title: title, theme: theme, rules: rules, delegate: delegate)
    }

    private init(html: Data, state: String?, title: String, theme: InlineAppTheme, rules: WKContentRuleList, delegate: InlineAppDelegate?) {
        loader = Loader(page: Self.page(html, theme: theme))
        bridge = Bridge()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // The backstop under everything else: every connection this view's pages make goes to a
        // proxy that isn't there, without failing over to a direct connection. The policy and the
        // rule list stop requests; this also stops what WebKit does before asking anyone, such as
        // connecting to a link's server when it's clicked (a detached anchor, one in a closed
        // shadow root, MathML's href, a preconnect hint) and the DNS lookup that would go with it.
        configuration.websiteDataStore.proxyConfigurations = [Self.deadProxy()]
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        Self.disablePeerConnections(configuration.preferences)
        Self.disableSpeculativeLoads(configuration.preferences)
        #if os(iOS)
        configuration.dataDetectorTypes = []
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = false
        configuration.allowsAirPlayForMediaPlayback = false
        #else
        configuration.allowsAirPlayForMediaPlayback = false
        #endif
        configuration.setURLSchemeHandler(loader, forURLScheme: Self.scheme)
        let content = configuration.userContentController
        content.add(rules)
        content.addUserScript(WKUserScript(source: Self.bridgeScript(state: state, theme: theme, title: title), injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        content.addScriptMessageHandler(bridge, contentWorld: .page, name: "ymux")
        content.addUserScript(WKUserScript(source: Self.linkGuardScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Self.guardWorld))
        content.addScriptMessageHandler(bridge, contentWorld: Self.guardWorld, name: "ymuxLink")
        webView = SandboxView(frame: .zero, configuration: configuration)
        self.delegate = delegate
        super.init()
        bridge.owner = self
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsLinkPreview = false
        #if os(macOS)
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsMagnification = false
        #else
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        #endif
        webView.load(URLRequest(url: Self.pageURL))
    }

    /// Updates `ymux.theme` and the CSS variables, and tells the app (`ymux:themechange`).
    public func setTheme(_ theme: InlineAppTheme) {
        guard !stopped else { return }
        webView.evaluateJavaScript("window.__ymuxSetTheme && window.__ymuxSetTheme(\(theme.json))", in: nil, in: .page, completionHandler: nil)
    }

    /// Ends the app: its page is unloaded and nothing it asks for afterwards is done.
    public func stop() {
        guard !stopped else { return }
        stopped = true
        webView.stopLoading()
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.navigationDelegate = nil; webView.uiDelegate = nil
        webView.loadHTMLString("", baseURL: nil)
        webView.removeFromSuperview()
    }

    // MARK: The page

    /// The snapshot with ymux's head first: the policy, no DNS prefetch, and the theme's variables
    /// with quiet defaults the app's own styles override. They go after a leading doctype, so the
    /// page keeps its standards mode.
    static func page(_ html: Data, theme: InlineAppTheme) -> Data {
        let source = String(decoding: html, as: UTF8.self)
        let variables = theme.variables.map { "\($0.0):\(cssEscape($0.1))" }.joined(separator: ";")
        let head = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(csp)\"><meta http-equiv=\"x-dns-prefetch-control\" content=\"off\">"
            // The card's width, without the zoom iOS does when a small-text field is focused; an app's own viewport comes later and wins.
            + "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1,maximum-scale=1\">"
            + "<style id=\"ymux-theme\">:root{color-scheme:\(theme.dark ? "dark" : "light");\(variables)}:where(html){background:var(--ymux-background);color:var(--ymux-text);font-family:var(--ymux-font);font-size:var(--ymux-font-size)}</style>"
        var start = source.startIndex
        while start < source.endIndex, source[start].isWhitespace || source[start] == "\u{FEFF}" { start = source.index(after: start) }
        if source[start...].prefix(9).lowercased() == "<!doctype", let end = source[start...].firstIndex(of: ">") {
            let after = source.index(after: end)
            return Data((source[..<after] + head + source[after...]).utf8)
        }
        return Data((head + source).utf8)
    }
    private static func cssEscape(_ value: String) -> String {
        String(value.unicodeScalars.filter { !"<>{};\\\n\r".unicodeScalars.contains($0) }.map(Character.init))
    }

    /// `window.ymux`, defined before the app's scripts run.
    static func bridgeScript(state: String?, theme: InlineAppTheme, title: String) -> String {
        func literal(_ text: String?) -> String {
            guard let text, let data = try? JSONSerialization.data(withJSONObject: [text], options: [.fragmentsAllowed]) else { return "null" }
            return String(decoding: data, as: UTF8.self).dropFirst().dropLast().description
        }
        return """
        (() => {
          'use strict';
          const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.ymux;
          const post = (message) => handler ? handler.postMessage(message) : Promise.reject(new Error('ymux is unavailable'));
          let state = null;
          try { const saved = \(literal(state)); state = saved === null ? null : JSON.parse(saved); } catch (e) { state = null; }
          let theme = \(theme.json);
          const listeners = new Set();
          const clone = (value) => value === undefined ? null : JSON.parse(JSON.stringify(value));
          const api = Object.freeze({
            version: 1,
            title: \(literal(title)),
            ready: Promise.resolve(),
            get state() { return clone(state); },
            get theme() { return clone(theme); },
            setState(value) {
              let json;
              try { json = JSON.stringify(value === undefined ? null : value); } catch (e) { return Promise.reject(new Error('State must be JSON')); }
              if (new TextEncoder().encode(json).length > \(InlineApp.maximumStateBytes)) { return Promise.reject(new Error('State is limited to 256 KiB')); }
              state = JSON.parse(json);
              return post({ op: 'setState', state: json }).then(() => undefined);
            },
            sendMessage(message) {
              const m = message || {};
              let data = null;
              try { data = m.data === undefined ? null : JSON.stringify(m.data); } catch (e) { return Promise.reject(new Error('data must be JSON')); }
              return post({ op: 'sendMessage', text: String(m.text == null ? '' : m.text), data: data, title: m.title == null ? null : String(m.title) });
            },
            openLink(url) { return post({ op: 'openLink', url: String(url) }); },
            onThemeChange(callback) { listeners.add(callback); return () => listeners.delete(callback); }
          });
          // Configurable, so an app's own top-level `const ymux = window.ymux` is allowed (a
          // non-configurable global makes that declaration a SyntaxError).
          Object.defineProperty(window, 'ymux', { value: api, enumerable: true, configurable: true });
          Object.defineProperty(window, '__ymuxSetTheme', { value: (next) => {
            theme = next;
            const root = document.documentElement;
            if (root) {
              root.style.colorScheme = next.dark ? 'dark' : 'light';
              const vars = { '--ymux-background': next.background, '--ymux-text': next.text, '--ymux-secondary-text': next.secondaryText, '--ymux-accent': next.accent,
                             '--ymux-border': next.border, '--ymux-font': next.font, '--ymux-mono-font': next.monoFont, '--ymux-font-size': Math.round(next.fontSize) + 'px' };
              for (const key in vars) root.style.setProperty(key, vars[key]);
            }
            for (const callback of listeners) { try { callback(clone(next)); } catch (e) {} }
            window.dispatchEvent(new CustomEvent('ymux:themechange', { detail: clone(next) }));
          } });
        })();
        """
    }

    /// The world of `linkGuardScript`, which the app's scripts can't reach.
    static let guardWorld = WKContentWorld.world(name: "ymux-inline-app-guard")
    /// WebKit connects to a clicked link's server while it asks whether to follow it, before
    /// the navigation delegate refuses (the sandbox test caught the connection). So a click on a
    /// link never gets that far: this listener, the first on the window and in a world the app
    /// can't reach, cancels it and asks ymux to offer the link as `ymux.openLink` does.
    static let linkGuardScript = """
    (() => {
      const guard = (event) => {
        const path = event.composedPath ? event.composedPath() : [event.target];
        for (const node of path) {
          if (node && node.nodeType === 1 && (node.localName === 'a' || node.localName === 'area') && (node.hasAttribute('href') || node.hasAttribute('xlink:href'))) {
            const target = node.href && node.href.baseVal !== undefined ? node.href.baseVal : String(node.href);
            // A link to a place in the page itself moves there.
            if (target.startsWith('ymux-app://app/index.html#') && !node.hasAttribute('download') && !node.target) return;
            event.preventDefault();
            if (event.type === 'click' && window === window.top) {
              const href = node.href && node.href.baseVal !== undefined ? node.href.baseVal : node.href;
              try { window.webkit.messageHandlers.ymuxLink.postMessage({ op: 'openLink', url: String(href) }).catch(() => {}); } catch (e) {}
            }
            return;
          }
        }
      };
      for (const type of ['click', 'auxclick']) window.addEventListener(type, guard, true);
    })();
    """

    /// Hints that load or connect before anything asks the navigation delegate: `<link rel=preconnect>`,
    /// preload, prefetch, speculation rules and DNS prefetching. WebKit's switches are private
    /// (`_setEnabled:forFeature:`, `_setDNSPrefetchingEnabled:`); a missing one is skipped.
    static func disableSpeculativeLoads(_ preferences: WKPreferences) {
        let features = NSSelectorFromString("_features"), set = NSSelectorFromString("_setEnabled:forFeature:")
        if WKPreferences.responds(to: features), preferences.responds(to: set), let method = class_getInstanceMethod(type(of: preferences), set),
           let list = WKPreferences.perform(features)?.takeUnretainedValue() as? [NSObject] {
            typealias Setter = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
            let setter = unsafeBitCast(method_getImplementation(method), to: Setter.self)
            for feature in list where ["LinkPreconnect", "LinkPreloadEnabled", "LinkPreconnectEarlyHintsEnabled", "LinkPrefetchEnabled", "SpeculationRulesPrefetchEnabled"].contains(feature.value(forKey: "key") as? String ?? "") {
                setter(preferences, set, false, feature)
            }
        }
        let dns = NSSelectorFromString("_setDNSPrefetchingEnabled:")
        if preferences.responds(to: dns), let method = class_getInstanceMethod(type(of: preferences), dns) {
            typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(method_getImplementation(method), to: Setter.self)(preferences, dns, false)
        }
    }

    /// An HTTP CONNECT proxy on 127.0.0.1's discard port, where nothing listens.
    static func deadProxy() -> ProxyConfiguration {
        var proxy = ProxyConfiguration(httpCONNECTProxy: NWEndpoint.hostPort(host: "127.0.0.1", port: 9), tlsOptions: nil)
        proxy.allowFailover = false
        return proxy
    }

    /// WebRTC can reach the network without a request the policy or the rule list sees (STUN,
    /// and the DNS lookup of a STUN server's name). WebKit's switch for it is private
    /// (`_setPeerConnectionEnabled:`); the sandbox test checks that it took.
    static func disablePeerConnections(_ preferences: WKPreferences) {
        let selector = NSSelectorFromString("_setPeerConnectionEnabled:")
        guard preferences.responds(to: selector), let method = class_getInstanceMethod(type(of: preferences), selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(preferences, selector, false)
    }

    // MARK: Bridge

    fileprivate func handle(_ message: WKScriptMessage) async -> (Any?, String?) {
        guard !stopped, message.webView === webView, message.frameInfo.isMainFrame, message.world == .page || message.world == Self.guardWorld,
              message.frameInfo.securityOrigin.protocol == Self.scheme, message.frameInfo.securityOrigin.host == "app",
              let body = message.body as? [String: Any], let op = body["op"] as? String else { return (nil, "Not allowed") }
        // The link guard only offers links.
        if message.world == Self.guardWorld, op != "openLink" { return (nil, "Not allowed") }
        switch op {
        case "setState":
            guard let state = body["state"] as? String, InlineApp.validState(state) else { return (nil, "State must be JSON of at most 256 KiB") }
            delegate?.inlineAppSaveState(state == "null" ? nil : state)
            return (nil, nil)
        case "sendMessage":
            guard let text = body["text"] as? String, text.count <= InlineApp.maximumMessageCharacters, text.utf8.count <= InlineApp.maximumMessageBytes else { return (nil, "The text is too long") }
            let data = body["data"] as? String
            guard data == nil || data!.utf8.count <= InlineApp.maximumMessageBytes else { return (nil, "The data is too large") }
            let title = (body["title"] as? String).map { String($0.prefix(200)) }
            guard let delegate else { return (nil, "ymux is unavailable") }
            return (await delegate.inlineAppSend(text: text, dataJSON: data, title: title), nil)
        case "openLink":
            guard let text = body["url"] as? String, text.count <= 4096, let url = URL(string: text),
                  ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? ""), url.user == nil, url.password == nil else { return (nil, "Only http, https and mailto links open") }
            guard let delegate else { return (false, nil) }
            return (await delegate.inlineAppOpenLink(url), nil)
        default: return (nil, "Unknown call")
        }
    }

    /// Serves the snapshot at `pageURL`, and nothing else.
    final class Loader: NSObject, WKURLSchemeHandler {
        let page: Data
        init(page: Data) { self.page = page }
        func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
            guard let url = task.request.url, url == InlineAppWebView.pageURL,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": InlineAppWebView.csp,
                    "X-DNS-Prefetch-Control": "off", "Cache-Control": "no-store", "Referrer-Policy": "no-referrer"]) else {
                task.didFailWithError(URLError(.resourceUnavailable)); return
            }
            task.didReceive(response); task.didReceive(page); task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
    }

    final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
        weak var owner: InlineAppWebView?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            MainActor.assumeIsolated {
                guard let owner else { replyHandler(nil, "ymux is unavailable"); return }
                Task { @MainActor in
                    let (value, error) = await owner.handle(message)
                    replyHandler(value, error)
                }
            }
        }
    }
}

extension InlineAppWebView: WKNavigationDelegate, WKUIDelegate {
    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        // Only the first load of the page, in the main frame. No link, form, redirect, reload or frame.
        if !loaded, !stopped, action.targetFrame?.isMainFrame == true, action.request.url == Self.pageURL, !action.shouldPerformDownload {
            loaded = true
            decisionHandler(.allow)
        } else if loaded, !stopped, action.targetFrame?.isMainFrame == true, !action.shouldPerformDownload, let url = action.request.url,
                  url.absoluteString.hasPrefix(Self.pageURL.absoluteString + "#"), action.navigationType == .linkActivated {
            // A link to a place in the page (`#id`): it stays in the page.
            decisionHandler(.allow)
        } else { decisionHandler(.cancel) }
    }
    public func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(response.isForMainFrame && response.canShowMIMEType && response.response.url == Self.pageURL ? .allow : .cancel)
    }
    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if !stopped { delegate?.inlineAppStopped("The app couldn't load") }
    }
    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if !stopped { delegate?.inlineAppStopped("The app stopped") }
    }
    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    public func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void) { completionHandler() }
    public func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) { completionHandler(false) }
    public func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (String?) -> Void) { completionHandler(nil) }
    #if os(iOS)
    /// No long-press menu on links or images (Share, Add to Reading List, Open).
    public func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo, completionHandler: @escaping @MainActor @Sendable (UIContextMenuConfiguration?) -> Void) { completionHandler(nil) }
    #endif
    public func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
    #if os(macOS)
    public func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) { completionHandler(nil) }
    #else
    public func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
    #endif
}
/// The app's web view. On the Mac its context menu is empty: Open Link, Download Linked File
/// and the like would load outside the navigation policy.
final class SandboxView: WKWebView {
    #if os(macOS)
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) { menu.removeAllItems() }
    #endif
}
#endif
