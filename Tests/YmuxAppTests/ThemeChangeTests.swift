import SwiftUI
import WebKit
import XCTest
import YmuxCore
@testable import YmuxApp

@MainActor final class ThemeChangeTests: XCTestCase {
    private func window() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 450),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        return window
    }

    /// Preparations that reached their last step, WebKit's presentation callback, held there by `hold()`.
    private var held: [() -> Void] = []

    override func tearDown() async throws {
        ThemeChange.presented = { LedgerStack.afterPresentation($0, then: $1) }
    }

    /// From now on a preparation stops just short of ready, so the test decides what happens first.
    private func hold() {
        ThemeChange.presented = { [unowned self] _, then in held.append(then) }
    }

    /// Long enough that a loaded machine (the full test run) doesn't decide the outcome. A theme
    /// change that isn't about its timeout gets `Self.patient` for one, too.
    private static let patient: TimeInterval = 30

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(Self.patient)
        while !condition() {
            guard Date() < deadline else { throw YmuxError.message("Window update timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testWindowChromeDoesNotAddANativeTitleBesideWorkspaceTitle() async throws {
        let window = window()
        window.title = "Workspace title"
        let host = NSHostingView(rootView: WindowChrome(background: .red, appearance: nil))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.rootView = WindowChrome(background: .blue, appearance: nil)
        host.layoutSubtreeIfNeeded()
        try await waitFor { window.backgroundColor == .blue }
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertEqual(window.title, "Workspace title")
        // Once in a window, an update sets the appearance in the update itself, not a turn later.
        host.rootView = WindowChrome(background: .white, appearance: NSAppearance(named: .aqua))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.appearance?.isDark, false)
        XCTAssertEqual(window.backgroundColor, .white)
        host.rootView = WindowChrome(background: .black, appearance: NSAppearance(named: .darkAqua))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.appearance?.isDark, true)
    }

    func testThemeUpdatesLiveDiscussionAndKeepsSelectionAndScroll() async throws {
        let window = window(), handle = DiscussionHandle()
        func page(_ theme: WorkspaceTheme) -> LedgerWebView {
            let thread = NextThreadHTML.Thread(head: NextThreadHTML.head(theme: theme), blocks: [
                .init(id: "post", html: #"<article id="post" style="height:2600px">Selected text</article>"#)
            ])
            return LedgerWebView(html: thread.html, patchable: (thread.head, thread.blocks),
                                 assetDirectory: nil, identity: "test", entryCount: 1, handle: handle,
                                 onAction: { _, _, _ in })
        }
        let host = NSHostingView(rootView: page(.monokai))
        host.sizingOptions = []
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await waitFor { handle.stack?.spareBridge?.loading == false }
        let stack = try XCTUnwrap(handle.stack)
        let web = stack.current
        let color = "getComputedStyle(document.body).color"
        let before = try await web.evaluateJavaScript("""
            window.originalPost = document.getElementById('post');
            getSelection().selectAllChildren(originalPost); scrollTo(0, 700); \(color)
            """) as? String
        XCTAssertNotNil(before)
        let selection = try await web.evaluateJavaScript("String(getSelection())") as? String
        XCTAssertEqual(selection, "Selected text")
        let next = page(.graphite)
        host.rootView = next
        host.layoutSubtreeIfNeeded()
        try await waitFor { stack.currentBridge.html == next.html && !stack.currentBridge.loading }
        let state = try await web.evaluateJavaScript("""
            [\(color), String(window.originalPost === document.getElementById('post')), String(getSelection()), String(scrollY)]
            """) as? [String]
        let values = try XCTUnwrap(state)
        XCTAssertNotEqual(values.first, before)
        XCTAssertEqual(Array(values.dropFirst()), ["true", "Selected text", "700"])
        try await waitFor { stack.spareBridge?.head == stack.currentBridge.head && stack.spareBridge?.loading == false }
        let spare = try XCTUnwrap(stack.spare)
        let spareColor = try await spare.evaluateJavaScript(color) as? String
        XCTAssertEqual(spareColor, values.first)
    }

    // MARK: Prepared theme changes (#496)

    private static let blocks: [DiscussionPatch.Block] = [
        .init(id: "history", html: #"<div id="history" style="height:1500px">Earlier</div>"#),
        .init(id: "reading", html: #"<article id="reading" style="height:900px"><p id="text">Selected text</p><details><summary>More</summary>Inside</details><input type="checkbox"></article>"#),
        .init(id: "entry-last", html: #"<article id="entry-last" style="height:400px">Last</article>"#)
    ]

    /// A session discussion (goal manager, quick chat) has no goal-switch handle; a goal page passes one.
    private func page(_ theme: WorkspaceTheme, handle: DiscussionHandle? = nil) -> LedgerWebView {
        let thread = NextThreadHTML.Thread(head: NextThreadHTML.head(theme: theme), blocks: Self.blocks)
        return LedgerWebView(html: thread.html, patchable: (thread.head, thread.blocks), assetDirectory: nil,
                             identity: "chat", entryCount: Self.blocks.count, handle: handle, onAction: { _, _, _ in })
    }

    private func stack(in view: NSView) -> LedgerStack? {
        (view as? LedgerStack) ?? view.subviews.lazy.compactMap { self.stack(in: $0) }.first
    }

    /// A loaded discussion and its loaded spare, in Monokai.
    private func open(_ root: LedgerWebView, in window: NSWindow) async throws -> (NSHostingView<LedgerWebView>, LedgerStack) {
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let stack = try XCTUnwrap(stack(in: host))
        // A first load shows the view once WebKit has painted it.
        try await waitFor { !stack.currentBridge.loading && stack.current.alphaValue == 1
            && stack.spareBridge?.loading == false && stack.spareBridge?.blocks != nil }
        return (host, stack)
    }

    private func colors(_ web: WKWebView) async throws -> String? {
        try await web.evaluateJavaScript("document.getElementById('thread-colors').textContent") as? String
    }

    func testRecoloredHeadIsTheHeadTheNewThemeBuilds() {
        let head = NextThreadHTML.head(theme: .monokai, fontSize: 17, maxWidth: 720)
        XCTAssertEqual(head.recolored(.graphite), NextThreadHTML.head(theme: .graphite, fontSize: 17, maxWidth: 720))
        XCTAssertEqual(head.recolored(.monokai), head)
    }

    func testPreparedSpareAppliesTheThemeOnlyOncePaintedAndKeepsTheReadersPlace() async throws {
        XCTAssertFalse(WorkspaceTheme.monokai.isLightAppearance || WorkspaceTheme.graphite.isLightAppearance)
        let window = window()
        let (host, stack) = try await open(page(.monokai), in: window)
        let shown = stack.current, spare = try XCTUnwrap(stack.spare)
        let reading = "document.getElementById('reading').getBoundingClientRect().top"
        let top = try await shown.evaluateJavaScript("""
            getSelection().selectAllChildren(document.getElementById('text'));
            document.querySelector('details').open = true;
            document.querySelector('input').checked = true;
            scrollBy(0, \(reading) - 120); \(reading)
            """) as? Double
        _ = try await shown.evaluateJavaScript(DiscussionPatch.ringScript("entry-last", transient: false) + ";0")
        shown.highlighted = "entry-last"
        var applied = 0, flips = 0, spareHeadWhenApplied: NextThreadHTML.Head?
        ThemeChange.change(to: .graphite, in: [stack], timeout: Self.patient, apply: {
            applied += 1
            spareHeadWhenApplied = stack.spareBridge?.head
            host.rootView = self.page(.graphite)
            host.layoutSubtreeIfNeeded()
        }, flipped: { flips += 1 })
        XCTAssertEqual(applied, 0, "The theme waits for the spare")
        try await waitFor { applied == 1 }

        let graphite = NextThreadHTML.head(theme: .graphite)
        XCTAssertEqual(spareHeadWhenApplied, graphite)
        XCTAssertTrue(stack.current === spare, "The update that applies the theme shows the prepared page")
        XCTAssertTrue(stack.spare === shown)
        XCTAssertEqual(flips, 1)
        XCTAssertEqual(spare.alphaValue, 1)
        XCTAssertFalse(spare.isHidden || spare.isSpare)
        XCTAssertTrue(shown.isHidden && shown.isSpare)
        XCTAssertEqual(spare.highlighted, "entry-last")
        let colors = try await colors(spare)
        XCTAssertEqual(colors, graphite.colors)
        let state = try await spare.evaluateJavaScript("""
            [String(getSelection()), String(document.querySelector('details').open), String(document.querySelector('input').checked),
             String(document.getElementById('entry-last').classList.contains('target'))]
            """) as? [String]
        XCTAssertEqual(state, ["Selected text", "true", "true", "true"])
        let restored = try await spare.evaluateJavaScript(reading) as? Double
        XCTAssertEqual(try XCTUnwrap(restored), try XCTUnwrap(top), accuracy: 1)
        // The old view becomes the spare in the new colors, ready for a goal switch.
        try await waitFor { stack.spareBridge?.head == graphite }
        let old = try await self.colors(shown)
        XCTAssertEqual(old, graphite.colors)
    }

    func testEveryWindowsDiscussionIsPreparedBeforeTheThemeApplies() async throws {
        let first = window(), second = window()
        let (firstHost, a) = try await open(page(.monokai), in: first)
        let (secondHost, b) = try await open(page(.monokai), in: second)
        let shown = [a.current, b.current]
        var applied = 0, flips = 0
        ThemeChange.change(to: .graphite, in: [a, b], timeout: Self.patient, apply: {
            applied += 1
            XCTAssertTrue(a.spareBridge?.head == NextThreadHTML.head(theme: .graphite) && b.spareBridge?.head == NextThreadHTML.head(theme: .graphite))
            for host in [firstHost, secondHost] { host.rootView = self.page(.graphite); host.layoutSubtreeIfNeeded() }
        }, flipped: { flips += 1 })
        try await waitFor { applied == 1 }
        XCTAssertFalse(a.current === shown[0] || b.current === shown[1], "Both windows show their prepared page")
        XCTAssertEqual(flips, 2)
    }

    func testLightDarkChangePreparesTheSpareInTheNewAppearanceUntilTheWindowHasIt() async throws {
        XCTAssertTrue(WorkspaceTheme.githubLight.isLightAppearance)
        let window = window()
        window.appearance = NSAppearance(named: .darkAqua)
        let (host, stack) = try await open(page(.monokai), in: window)
        let shown = stack.current, spare = try XCTUnwrap(stack.spare)
        let dark = "String(matchMedia('(prefers-color-scheme: dark)').matches)"
        let before = try await shown.evaluateJavaScript(dark) as? String
        XCTAssertEqual(before, "true")
        var applied = 0, flips = 0, spareWasLight = false
        ThemeChange.change(to: .githubLight, in: [stack], timeout: Self.patient, apply: {
            applied += 1
            spareWasLight = spare.appearance?.isDark == false && spare.effectiveAppearance.isDark == false
            host.rootView = self.page(.githubLight)
            host.layoutSubtreeIfNeeded()
        }, flipped: { flips += 1 })
        XCTAssertEqual(applied, 0, "Between light and dark the theme also waits for the spare")
        try await waitFor { applied == 1 }
        XCTAssertTrue(spareWasLight, "The spare is drawn in the new appearance before the window has it")
        XCTAssertTrue(stack.current === spare)
        XCTAssertEqual(flips, 1)
        // The window is still dark: the shown page keeps its own light appearance, as WebKit drew it.
        XCTAssertEqual(spare.appearance?.isDark, false)
        let shownScheme = try await spare.evaluateJavaScript(dark) as? String
        XCTAssertEqual(shownScheme, "false")
        XCTAssertNil(shown.appearance)
        // Once the window is light too, both views inherit its appearance again.
        window.appearance = NSAppearance(named: .aqua)
        try await waitFor { spare.appearance == nil }
        XCTAssertFalse(spare.effectiveAppearance.isDark)
        let after = try await spare.evaluateJavaScript(dark) as? String
        XCTAssertEqual(after, "false")
    }

    func testACancelledLightDarkPreparationReturnsTheSpareToTheWindowsAppearance() async throws {
        let window = window()
        window.appearance = NSAppearance(named: .darkAqua)
        let (_, stack) = try await open(page(.monokai), in: window)
        let shown = stack.current, spare = try XCTUnwrap(stack.spare)
        hold()
        ThemeChange.change(to: .githubLight, in: [stack], timeout: Self.patient, apply: { XCTFail("Cancelled") })
        // Prepared in the light appearance, waiting only for WebKit to show it.
        try await waitFor { self.held.count == 1 }
        XCTAssertEqual(spare.appearance?.isDark, false)
        XCTAssertFalse(spare.isHidden)
        var applied = 0
        ThemeChange.change(to: .monokai, in: [stack], timeout: Self.patient, apply: { applied += 1 })
        XCTAssertEqual(applied, 1)
        XCTAssertNil(spare.appearance)
        XCTAssertTrue(spare.isHidden)
        // WebKit's late callback changes nothing.
        held.forEach { $0() }
        XCTAssertTrue(stack.current === shown && spare.isHidden)
        XCTAssertNil(spare.appearance)
    }

    func testTimeoutAppliesTheThemeInPlace() async throws {
        let window = window()
        let (host, stack) = try await open(page(.monokai), in: window)
        let shown = stack.current, spare = try XCTUnwrap(stack.spare)
        // The preparation can't get ready, so only the timeout applies the theme.
        hold()
        var applied = 0, flips = 0
        ThemeChange.change(to: .graphite, in: [stack], timeout: 0, apply: {
            applied += 1
            host.rootView = self.page(.graphite)
            host.layoutSubtreeIfNeeded()
        }, flipped: { flips += 1 })
        XCTAssertEqual(applied, 0)
        try await waitFor { applied == 1 }
        XCTAssertTrue(stack.current === shown)
        XCTAssertTrue(spare.isHidden)
        XCTAssertEqual(flips, 0)
        let graphite = NextThreadHTML.head(theme: .graphite)
        XCTAssertEqual(stack.currentBridge.head, graphite)
        // Late callbacks of the given-up preparation change nothing.
        try await Task.sleep(for: .milliseconds(400))
        held.forEach { $0() }
        XCTAssertTrue(stack.current === shown && spare.isHidden)
        XCTAssertNil(spare.appearance)
        XCTAssertEqual(applied, 1)
        try await waitFor { stack.spareBridge?.head == graphite }
        let colors = try await colors(shown)
        XCTAssertEqual(colors, graphite.colors)
    }

    func testANewerChoiceCancelsTheEarlierOne() async throws {
        XCTAssertFalse(WorkspaceTheme.midnight.isLightAppearance)
        let window = window()
        let (host, stack) = try await open(page(.monokai), in: window)
        var first = 0, second = 0, flips = 0
        ThemeChange.change(to: .graphite, in: [stack], timeout: 0.2, apply: { first += 1 }, flipped: { flips += 1 })
        ThemeChange.change(to: .midnight, in: [stack], timeout: Self.patient, apply: {
            second += 1
            host.rootView = self.page(.midnight)
            host.layoutSubtreeIfNeeded()
        }, flipped: { flips += 1 })
        try await waitFor { second == 1 }
        // Past the first one's deadline: it never applies.
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(first, 0)
        XCTAssertEqual(flips, 1)
        let colors = try await colors(stack.current)
        XCTAssertEqual(colors, NextThreadHTML.head(theme: .midnight).colors)
    }

    func testThemeAppliesAtOnceWhenNoDiscussionCanBePrepared() async throws {
        let window = window()
        let (_, stack) = try await open(page(.monokai), in: window)
        var applied = 0
        // The same theme: nothing to prepare.
        ThemeChange.change(to: .monokai, in: [stack], timeout: Self.patient, apply: { applied += 1 })
        XCTAssertEqual(applied, 1)
        XCTAssertTrue(stack.spare?.isHidden == true)
        applied = 0
        // A page still loading.
        let loadingHost = NSHostingView(rootView: page(.monokai))
        window.contentView = loadingHost
        loadingHost.layoutSubtreeIfNeeded()
        let loading = try XCTUnwrap(self.stack(in: loadingHost))
        XCTAssertTrue(loading.currentBridge.loading)
        ThemeChange.change(to: .graphite, in: [loading], timeout: Self.patient, apply: { applied += 1 })
        XCTAssertEqual(applied, 1)
        // A page without a spare (a Markdown preview).
        let preview = LedgerWebView(html: NextThreadHTML.document("<p>Preview</p>", theme: .monokai), assetDirectory: nil,
                                    identity: "preview", entryCount: 0, onAction: { _, _, _ in })
        let host = NSHostingView(rootView: preview)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let previewStack = try XCTUnwrap(self.stack(in: host))
        try await waitFor { !previewStack.currentBridge.loading }
        XCTAssertNil(previewStack.spare)
        ThemeChange.change(to: .graphite, in: [previewStack], timeout: Self.patient, apply: { applied += 1 })
        XCTAssertEqual(applied, 2)
    }

    func testGoalSwitchTakesTheSpareAndTheThemeAppliesInPlace() async throws {
        let window = window(), handle = DiscussionHandle()
        let (_, stack) = try await open(page(.monokai, handle: handle), in: window)
        var applied = 0, flips = 0
        ThemeChange.change(to: .graphite, in: [stack], timeout: Self.patient, apply: { applied += 1 }, flipped: { flips += 1 })
        XCTAssertEqual(applied, 0)
        let other = NextThreadHTML.Thread(head: NextThreadHTML.head(theme: .monokai), blocks: [.init(id: "other", html: #"<p id="other">Other</p>"#)])
        XCTAssertTrue(handle.show(identity: "other", thread: other, entryCount: 1, assets: nil) {})
        XCTAssertEqual(applied, 1, "The theme no longer waits for a spare the goal switch uses")
        XCTAssertEqual(stack.spareBridge?.identity, "other")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(applied, 1)
        XCTAssertEqual(flips, 0)
    }
}
