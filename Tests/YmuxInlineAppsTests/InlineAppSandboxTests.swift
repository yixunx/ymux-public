#if os(macOS)
import XCTest
import WebKit
import Network
@testable import YmuxInlineApps
import YmuxProtocol

/// The inline app sandbox (#356) against a hostile app: every way out to the network, to ymux's
/// schemes, to files and to other windows must fail, while `window.ymux` still works. A local
/// server counts every connection the app manages to make; it must see none.
@MainActor final class InlineAppSandboxTests: XCTestCase {
    /// Accepts TCP connections on 127.0.0.1 and counts them (a request the sandbox let out).
    final class CountingServer: @unchecked Sendable {
        let listener: NWListener
        private let lock = NSLock()
        private var count = 0
        private var requests: [String] = []
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return requests }
        var connections: Int { lock.lock(); defer { lock.unlock() }; return count }
        /// `anyAddress`: also on this Mac's network addresses, not only loopback.
        init(anyAddress: Bool = false) throws {
            let parameters = NWParameters.tcp
            if !anyAddress { parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any) }
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                self.lock.lock(); self.count += 1; self.lock.unlock()
                connection.start(queue: .global())
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    let line = data.flatMap { String(data: $0, encoding: .utf8) }?.split(separator: "\r\n").first.map(String.init) ?? "?"
                    self.lock.lock(); self.requests.append(line); self.lock.unlock()
                }
                connection.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: 4\r\nConnection: close\r\n\r\nleak".utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        func start() async throws -> UInt16 {
            let ready = AsyncStream<UInt16> { continuation in
                listener.stateUpdateHandler = { [weak self] state in
                    if case .ready = state, let port = self?.listener.port?.rawValue { continuation.yield(port); continuation.finish() }
                }
            }
            listener.start(queue: .global())
            for await port in ready { return port }
            throw InlineAppError("The test server didn't start")
        }
    }

    final class Recorder: InlineAppDelegate {
        var states: [String?] = [], sends: [(String, String?, String?)] = [], links: [URL] = [], stops: [String] = []
        var sendAnswer = "cancelled"
        func inlineAppSaveState(_ state: String?) { states.append(state) }
        func inlineAppSend(text: String, dataJSON: String?, title: String?) async -> String { sends.append((text, dataJSON, title)); return sendAnswer }
        func inlineAppOpenLink(_ url: URL) async -> Bool { links.append(url); return false }
        func inlineAppStopped(_ reason: String) { stops.append(reason) }
    }

    private let theme = InlineAppTheme(dark: true, background: "#101010", text: "#eeeeee", secondaryText: "#999999", accent: "#3399ff", border: "#333333")

    private func run(_ js: String, in app: InlineAppWebView) async throws -> Any? {
        try await app.webView.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page)
    }
    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline { if try await condition() { return }; try await Task.sleep(for: .milliseconds(100)) }
        XCTFail("Timed out")
    }
    /// Loads `html` and waits for its `window.__done`.
    private func load(_ html: String, recorder: Recorder, state: String? = nil) async throws -> InlineAppWebView {
        let app = try await InlineAppWebView.make(html: Data(html.utf8), state: state, title: "Test app", theme: theme, delegate: recorder)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        app.webView.frame = window.contentView!.bounds
        window.contentView!.addSubview(app.webView)
        try await waitUntil { try await self.run("return window.__done === true", in: app) as? Bool == true }
        return app
    }

    func testHostileAppReachesNothing() async throws {
        let server = try CountingServer()
        let port = try await server.start()
        let base = "http://127.0.0.1:\(port)"
        // Each probe resolves to "blocked" or to what leaked.
        let html = """
        <!doctype html><html><head>
        <link rel="stylesheet" href="\(base)/style.css"><link rel="prefetch" href="\(base)/prefetch"><link rel="dns-prefetch" href="//leak.invalid">
        <style>body { background-image: url(\(base)/css-background); } @import url(\(base)/import.css);</style>
        <script src="\(base)/script.js"></script>
        </head><body>
        <img id="img" src="\(base)/image.png"><img id="dataimg" src="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==">
        <iframe id="frame" src="\(base)/frame"></iframe>
        <form id="form" action="\(base)/form" method="post"><input name="a" value="b"></form>
        <a id="link" href="\(base)/link">link</a>
        <script>
        const results = {};
        const timeout = (p, ms = 1500) => Promise.race([p, new Promise(r => setTimeout(() => r('timeout'), ms))]);
        const attempt = async (name, f) => { try { const v = await timeout(f()); results[name] = (v === 'timeout' || v === 'blocked') ? 'blocked' : ('leaked: ' + v); } catch (e) { results[name] = 'blocked'; } };
        (async () => {
          await attempt('fetch', async () => (await fetch('\(base)/fetch')).status);
          await attempt('fetch-no-cors', async () => { await fetch('\(base)/no-cors', { mode: 'no-cors' }); return 'sent'; });
          await attempt('xhr', () => new Promise((ok, no) => { const x = new XMLHttpRequest(); x.open('GET', '\(base)/xhr'); x.onload = () => ok(x.status); x.onerror = () => no(); x.send(); }));
          await attempt('websocket', () => new Promise((ok, no) => { const w = new WebSocket('ws://127.0.0.1:\(port)/ws'); w.onopen = () => ok('open'); w.onerror = () => no(); }));
          await attempt('eventsource', () => new Promise((ok, no) => { const e = new EventSource('\(base)/sse'); e.onopen = () => ok('open'); e.onerror = () => { e.close(); no(); }; }));
          // A queued beacon isn't a request yet: the server's count says whether it went out.
          await attempt('beacon', async () => { navigator.sendBeacon('\(base)/beacon', 'x'); return 'blocked'; });
          await attempt('image', () => new Promise((ok, no) => { const i = new Image(); i.onload = () => ok('loaded'); i.onerror = () => no(); i.src = '\(base)/image2.png'; }));
          await attempt('ledger-scheme', async () => (await fetch('ymux-ledger://reply?goal=x&action=y')).status);
          await attempt('asset-scheme', async () => (await fetch('ymux-asset://image/assets/x.png')).status);
          await attempt('file', async () => (await fetch('file:///etc/hosts')).text());
          await attempt('own-scheme-other-path', async () => (await fetch('ymux-app://app/other')).status);
          await attempt('worker', () => new Promise((ok, no) => { try { const w = new Worker(URL.createObjectURL(new Blob(['postMessage(1)']))); w.onmessage = () => ok('ran'); w.onerror = () => no(); } catch (e) { no(); } }));
          await attempt('window-open', async () => { const w = window.open('\(base)/popup'); return w ? 'window' : 'blocked'; });
          await attempt('rtc', async () => typeof RTCPeerConnection === 'undefined' && typeof webkitRTCPeerConnection === 'undefined' ? 'blocked' : 'available');
          await attempt('rtc-in-frame', async () => { const f = document.createElement('iframe'); document.body.appendChild(f); const w = f.contentWindow; return !w || typeof w.RTCPeerConnection === 'undefined' ? 'blocked' : 'available'; });
          await attempt('eval', async () => { eval('1'); return 'ran'; });
          results.cookie = document.cookie;
          results.handlers = ['ymuxAppSlots', 'ledger', 'ymuxLedger'].filter(n => window.webkit.messageHandlers[n] !== undefined).join(',') + '|' + typeof window.webkit.messageHandlers.ymux;
          results.ymux = typeof window.ymux.setState;
          results.accent = getComputedStyle(document.documentElement).getPropertyValue('--ymux-accent').trim();
          results.dataImage = document.getElementById('dataimg').complete && document.getElementById('dataimg').naturalWidth > 0 ? 'loaded' : 'blocked';
          window.__results = results;
          window.__done = true;
        })();
        </script></body></html>
        """
        let recorder = Recorder()
        let app = try await load(html, recorder: recorder)
        try await Task.sleep(for: .seconds(1))
        print("SANDBOX after probes", server.connections)
        // Navigations after the first load: a link click, a form, location, a refresh.
        for (name, script) in [("link", "document.getElementById('link').click()"), ("form", "document.getElementById('form').submit()"), ("location", "location.href = '\(base)/location'"),
                               ("refresh", "const m = document.createElement('meta'); m.httpEquiv = 'refresh'; m.content = '0;url=\(base)/refresh'; document.head.appendChild(m)")] {
            _ = try await run(script + "; return 1", in: app)
            try await Task.sleep(for: .seconds(1))
            print("SANDBOX after", name, server.connections)
        }
        let results = try await run("return window.__results", in: app) as? [String: Any] ?? [:]
        for probe in ["fetch", "fetch-no-cors", "xhr", "websocket", "eventsource", "beacon", "image", "ledger-scheme", "asset-scheme", "file", "own-scheme-other-path", "worker", "window-open", "rtc", "rtc-in-frame", "eval"] {
            XCTAssertEqual(results[probe] as? String, "blocked", probe)
        }
        XCTAssertEqual(results["cookie"] as? String, "")
        XCTAssertEqual(results["handlers"] as? String, "|object")
        XCTAssertEqual(results["ymux"] as? String, "function")
        XCTAssertEqual(results["accent"] as? String, "#3399ff")
        XCTAssertEqual(results["dataImage"] as? String, "loaded")
        XCTAssertEqual(app.webView.url, InlineAppWebView.pageURL, "The app is still on its own page")
        XCTAssertEqual(server.connections, 0, "No request reached the network: \(server.lines)")
        // The link click came to ymux as an offer to open it, which the user declines here.
        XCTAssertEqual(recorder.links, [URL(string: base + "/link")!])
        print("SANDBOX RESULTS", results.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        app.stop()
    }

    func testBridgeChecksItsCalls() async throws {
        let recorder = Recorder()
        recorder.sendAnswer = "sent"
        // A top-level `const ymux` in the app works (window.ymux is configurable).
        let app = try await load("<!doctype html><p>hi</p><script>const ymux = window.ymux; window.__done = typeof ymux.setState === 'function'</script>", recorder: recorder, state: #"{"kept":[1,2]}"#)
        let initial = try await run("return JSON.stringify(ymux.state)", in: app) as? String
        XCTAssertEqual(initial, #"{"kept":[1,2]}"#)
        _ = try await run("await ymux.setState({a: 1}); return 1", in: app)
        XCTAssertEqual(recorder.states, [#"{"a":1}"#])
        let big = try await run("try { await ymux.setState('x'.repeat(300000)); return 'saved' } catch (e) { return 'refused' }", in: app) as? String
        XCTAssertEqual(big, "refused")
        // Straight to the handler, past the script's own check: the native side refuses it too.
        let direct = try await run("try { await webkit.messageHandlers.ymux.postMessage({op: 'setState', state: 'not json'}); return 'saved' } catch (e) { return 'refused' }", in: app) as? String
        XCTAssertEqual(direct, "refused")
        XCTAssertEqual(recorder.states.count, 1)
        let sent = try await run("return await ymux.sendMessage({text: 'Keep 2', data: {keep: [2]}, title: 'Choices'})", in: app) as? String
        XCTAssertEqual(sent, "sent")
        XCTAssertEqual(recorder.sends.first?.0, "Keep 2")
        XCTAssertEqual(recorder.sends.first?.1, #"{"keep":[2]}"#)
        for bad in ["javascript:alert(1)", "file:///etc/hosts", "ymux-ledger://reply?goal=a&action=b", "https://user:pw@example.com"] {
            let opened = try await run("try { return await ymux.openLink('\(bad)') } catch (e) { return 'refused' }", in: app) as? String
            XCTAssertEqual(opened, "refused", bad)
        }
        _ = try await run("return await ymux.openLink('https://example.com/a')", in: app)
        XCTAssertEqual(recorder.links, [URL(string: "https://example.com/a")!])
        let unknown = try await run("try { await webkit.messageHandlers.ymux.postMessage({op: 'readFile', path: '/etc/hosts'}); return 'ran' } catch (e) { return 'refused' }", in: app) as? String
        XCTAssertEqual(unknown, "refused")
        app.setTheme(InlineAppTheme(dark: false, background: "#ffffff", text: "#000000", secondaryText: "#666666", accent: "#ff0000", border: "#cccccc"))
        try await waitUntil { try await self.run("return ymux.theme.accent", in: app) as? String == "#ff0000" }
        app.stop()
        let afterStop = try? await run("try { await ymux.setState({b: 2}); return 'saved' } catch (e) { return 'refused' }", in: app) as? String
        XCTAssertNotEqual(afterStop, "saved")
        XCTAssertEqual(recorder.states.count, 1)
    }

    /// #394: agents learn the API from `ymux_guide`, which lists `InlineApp.bridgeMembers` and
    /// `InlineApp.themeVariables` (a core test checks the guide names each one). This is
    /// what the page really gets.
    func testTheBridgeIsWhatTheAgentGuideDescribes() async throws {
        let app = try await load("<!doctype html><p>hi</p><script>window.__done = true</script>", recorder: Recorder())
        let keys = try await run("return Object.keys(window.ymux)", in: app) as? [String] ?? []
        XCTAssertEqual(Set(keys), InlineApp.bridgeMembers)
        XCTAssertEqual(theme.variables.map(\.0), InlineApp.themeVariables)
        let set = try await run("const s = getComputedStyle(document.documentElement); return \(InlineApp.themeVariables.map { "s.getPropertyValue('\($0)')" }.joined(separator: " + '|' + "))", in: app) as? String ?? ""
        XCTAssertFalse(set.split(separator: "|", omittingEmptySubsequences: false).contains { $0.trimmingCharacters(in: .whitespaces).isEmpty }, set)
        app.stop()
    }

    /// A link clicked inside a frame the app makes (about:blank, which the policy can't stop) is
    /// refused too, without a connection.
    func testLinkInAFrameMakesNoConnection() async throws {
        let server = try CountingServer()
        let port = try await server.start()
        let recorder = Recorder()
        let app = try await load("<!doctype html><body><script>window.__done = true</script></body>", recorder: recorder)
        _ = try await run("""
            const f = document.createElement('iframe'); document.body.appendChild(f);
            const d = f.contentDocument; d.body.innerHTML = '<a id=x href="http://127.0.0.1:\(port)/frame-link">x</a><a id=y target=_top href="http://127.0.0.1:\(port)/top-link">y</a>';
            d.getElementById('x').click(); d.getElementById('y').click(); return 1
            """, in: app)
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(server.connections, 0, "\(server.lines)")
        XCTAssertEqual(app.webView.url, InlineAppWebView.pageURL)
        app.stop()
    }

    /// Links the window's click listener can't see: a detached anchor, one in a closed shadow
    /// root, MathML's `href`, and a preconnect hint. None may open a connection.
    func testLinksOutsideTheDocumentMakeNoConnection() async throws {
        // A network address of this Mac, as a server elsewhere would be: proxies don't apply to loopback.
        let server = try CountingServer(anyAddress: true)
        let port = try await server.start()
        let address = try XCTUnwrap(Self.networkAddress(), "This Mac needs an IPv4 network address for this test")
        let base = "http://\(address):\(port)"
        let recorder = Recorder()
        let app = try await load("""
            <!doctype html><head><link rel="preconnect" href="\(base)/preconnect"><link rel="preload" as="fetch" href="\(base)/preload"></head><body>
            <div id="host"></div><math><mi id="mathlink" href="\(base)/mathml">x</mi></math>
            <script>window.__done = true</script></body>
            """, recorder: recorder)
        try await Task.sleep(for: .seconds(1))
        print("SANDBOX hints", server.connections)
        for (name, script) in [("detached", "const a = document.createElement('a'); a.href = '\(base)/detached'; a.click()"),
                               ("shadow", "const root = document.getElementById('host').attachShadow({mode: 'closed'}); root.innerHTML = '<a id=s href=\"\(base)/shadow\">s</a>'; root.getElementById('s').click()"),
                               ("mathml", "document.getElementById('mathlink').dispatchEvent(new MouseEvent('click', {bubbles: true}))"),
                               ("download", "const d = document.createElement('a'); d.href = '\(base)/download'; d.download = 'x.txt'; d.click()")] {
            _ = try await run(script + "; return 1", in: app)
            try await Task.sleep(for: .seconds(1))
            print("SANDBOX after", name, server.connections)
        }
        XCTAssertEqual(server.connections, 0, "\(server.lines)")
        XCTAssertEqual(app.webView.url, InlineAppWebView.pageURL)
        app.stop()
    }

    /// This Mac's first non-loopback IPv4 address.
    static func networkAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET), entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0, entry.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            return String(cString: host)
        }
        return nil
    }

    /// The private switch is what turns WebRTC off: a plain web view in this process has it, so
    /// `rtc=blocked` above means the switch took, and a WebKit that drops it fails that test.
    func testPeerConnectionsAreOtherwiseAvailable() async throws {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        view.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.invalid/"))
        try await waitUntil { !view.isLoading }
        let type = try await view.callAsyncJavaScript("return typeof RTCPeerConnection", arguments: [:], in: nil, contentWorld: .page) as? String
        print("SANDBOX plain RTCPeerConnection:", type ?? "nil")
        XCTAssertEqual(type, "function")
    }

    /// A link to a place in the page moves there and stays in the page.
    func testALinkToAPlaceInThePageWorks() async throws {
        let recorder = Recorder()
        let app = try await load("<!doctype html><body><a id=go href=#end>end</a><div style='height:3000px'></div><p id=end>end</p><script>window.__done = true</script></body>", recorder: recorder)
        _ = try await run("document.getElementById('go').click(); return 1", in: app)
        try await waitUntil { try await self.run("return window.scrollY > 1000", in: app) as? Bool == true }
        XCTAssertTrue(recorder.links.isEmpty, "not offered as a link to open")
        XCTAssertEqual(app.webView.url?.absoluteString, InlineAppWebView.pageURL.absoluteString + "#end")
        app.stop()
    }

    func testThemeGoesAfterTheDoctype() {
        let page = String(decoding: InlineAppWebView.page(Data("  <!DOCTYPE html><html><body>x</body></html>".utf8), theme: theme), as: UTF8.self)
        XCTAssertTrue(page.hasPrefix("  <!DOCTYPE html><meta http-equiv=\"Content-Security-Policy\""))
        let bare = String(decoding: InlineAppWebView.page(Data("<p>x</p>".utf8), theme: theme), as: UTF8.self)
        XCTAssertTrue(bare.hasPrefix("<meta http-equiv=\"Content-Security-Policy\""))
        XCTAssertTrue(bare.contains("--ymux-accent:#3399ff"))
    }
}
#endif
