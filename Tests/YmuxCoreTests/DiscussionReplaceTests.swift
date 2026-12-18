#if canImport(WebKit)
import WebKit
import XCTest
@testable import YmuxCore

/// The in-place goal switch (#270) in a real web view, set up as the discussion's: page
/// JavaScript off, only app-evaluated scripts.
@MainActor final class DiscussionReplaceTests: XCTestCase {
    private var web: WKWebView!
    private var window: NSWindow!
    private final class Loaded: NSObject, WKNavigationDelegate {
        var done: (() -> Void)?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?(); done = nil }
    }
    private let loaded = Loaded()

    override func setUp() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        web.navigationDelegate = loaded
        // In a window, as in the app: a view outside one doesn't lay out again when resized.
        window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 400, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView?.addSubview(web)
        window.orderBack(nil)
        let page = "<!doctype html><html><head><style>body{margin:0}.m{height:120px}</style></head><body><main id=\"thread\">"
            + blocks("a", 3).map(\.html).joined() + "</main><div id=\"end\"></div></body></html>"
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in loaded.done = { c.resume() }; web.loadHTMLString(page, baseURL: nil) }
    }

    override func tearDown() async throws { window.close() }

    private func blocks(_ prefix: String, _ count: Int) -> [DiscussionPatch.Block] {
        (0..<count).map { DiscussionPatch.Block(id: "entry-\(prefix)\($0)", html: "<article id=\"entry-\(prefix)\($0)\" class=\"m\">\(prefix) \($0)</article>") }
    }
    private func run(_ script: String) async throws -> Any? { try await web.evaluateJavaScript(script) }
    private func number(_ script: String) async throws -> Double { (try await run(script) as? NSNumber)?.doubleValue ?? .nan }
    private func atEnd() async throws -> Bool { try await run("window.innerHeight+window.scrollY>=document.documentElement.scrollHeight-2") as? Bool ?? false }
    /// Lets the page handle queued events (scroll, resize).
    private func settle() async throws { _ = try await web.callAsyncJavaScript("await new Promise(r=>setTimeout(r,50)); return 1", contentWorld: .defaultClient) }

    func testReplacesTheThreadAndOpensAtTheEndInOneScript() async throws {
        let next = blocks("b", 12)
        let ids = try await run(DiscussionPatch.replaceScript(next, container: "thread", anchor: nil, bottom: true)) as? [String]
        XCTAssertEqual(ids, next.map(\.id))
        let scrolled = try await number("window.scrollY")
        XCTAssertGreaterThan(scrolled, 0)
        let endedInScript = try await atEnd()
        XCTAssertTrue(endedInScript, "the script itself scrolls to the end, before any paint")
        let left = try await number("document.querySelectorAll('[id^=entry-a]').length")
        XCTAssertEqual(left, 0, "no block of the last page is left")
    }

    func testShowingEarlierMessagesKeepsThePostAfterTheGapInPlace() async throws {
        let gap = DiscussionPatch.Block(id: "gap", html: "<div id='gap' style='height:40px'>Show earlier</div>")
        let recent = blocks("recent", 10)
        for atTop in [false, true] {
            let opening = atTop ? [] : blocks("opening", 1)
            let old = opening + [gap] + recent
            let new = opening + (atTop ? [] : [gap]) + blocks("older", 20) + recent
            _ = try await run(DiscussionPatch.replaceScript(old, container: "thread", anchor: nil, bottom: false))
            let top = "document.getElementById('entry-recent0').getBoundingClientRect().top"
            let before = try await number(top)
            let changes = try XCTUnwrap(DiscussionPatch.operations(from: old, to: new))
            _ = try await run(DiscussionPatch.script(changes, container: "thread", reveal: false, expansion: (recent[0].id, before)))
            try await settle()
            let after = try await number(top)
            XCTAssertEqual(after, before, accuracy: 1)
            if atTop {
                let target = try await run(DiscussionPatch.highlightAfterExpandScript(next: recent[0].id)) as? String
                XCTAssertEqual(target, "entry-older19")
                let highlighted = try await number(top)
                XCTAssertEqual(highlighted, before, accuracy: 1, "the newest loaded post is already partly visible")
            }
        }
    }

    func testExpansionAfterReloadRevealsOnlyTheEdgeOfAnOffscreenHighlight() async throws {
        let older = DiscussionPatch.Block(id: "entry-tall", html: "<div id='entry-tall' style='height:900px'></div>")
        let entries = blocks("recent", 10)
        _ = try await run(DiscussionPatch.replaceScript([older] + entries, container: "thread", anchor: nil, bottom: false))
        _ = try await run(DiscussionPatch.restoreExpansionScript(next: entries[0].id, top: -10))
        let top = "document.getElementById('entry-recent0').getBoundingClientRect().top"
        let restored = try await number(top)
        XCTAssertEqual(restored, -10, accuracy: 1)
        let target = try await run(DiscussionPatch.highlightAfterExpandScript(next: entries[0].id)) as? String
        XCTAssertEqual(target, older.id)
        let after = try await number(top)
        XCTAssertGreaterThan(after, 0)
        XCTAssertLessThan(after, 40)
    }

    func testFollowingTallIncomingReplyOpensAtItsStart() async throws {
        let previous = blocks("b", 12)
        _ = try await run(DiscussionPatch.replaceScript(previous, container: "thread", anchor: nil, bottom: true))
        let reply = DiscussionPatch.Block(id: "entry-incoming", html: #"<article id="entry-incoming" style="height:800px">Incoming</article>"#)
        let patch = DiscussionPatch.script([.insert(before: nil, reply.html)], container: "thread", reveal: false, incoming: reply.id)
        let ids = try await run(patch) as? [String]
        let top = try await number("document.getElementById('entry-incoming').getBoundingClientRect().top")
        let ended = try await atEnd()
        XCTAssertEqual(ids, (previous + [reply]).map(\.id))
        XCTAssertEqual(top, 0, accuracy: 1)
        XCTAssertFalse(ended)
    }

    func testFollowingShortIncomingReplyStaysAtEndAndReadingHistoryStaysPut() async throws {
        let previous = blocks("b", 12), reply = blocks("short", 1)[0]
        _ = try await run(DiscussionPatch.replaceScript(previous, container: "thread", anchor: nil, bottom: true))
        _ = try await run(DiscussionPatch.script([.insert(before: nil, reply.html)], container: "thread", reveal: false, incoming: reply.id))
        let ended = try await atEnd()
        XCTAssertTrue(ended)

        _ = try await run("window.scrollTo(0,180)")
        let tall = DiscussionPatch.Block(id: "entry-incoming", html: #"<article id="entry-incoming" style="height:800px">Incoming</article>"#)
        _ = try await run(DiscussionPatch.script([.insert(before: nil, tall.html)], container: "thread", reveal: false, incoming: tall.id))
        let scroll = try await number("window.scrollY")
        XCTAssertEqual(scroll, 180, accuracy: 1)
    }

    func testAnAnchorIsHighlightedAndShownInsteadOfTheEnd() async throws {
        _ = try await run("document.getElementById('entry-a1').classList.add('target')")
        _ = try await run(DiscussionPatch.replaceScript(blocks("b", 12), container: "thread", anchor: "b4", bottom: true))
        let targets = try await number("document.querySelectorAll('.target').length")
        let target = try await run("document.querySelector('.target').id") as? String
        let top = try await number("Math.round(document.getElementById('entry-b4').getBoundingClientRect().top)")
        XCTAssertEqual(targets, 1, "the last page's highlight is gone")
        XCTAssertEqual(target, "entry-b4")
        XCTAssertEqual(top, 0)
    }

    func testRevealExpiresWithoutScrollingAgain() async throws {
        _ = try await run(DiscussionPatch.replaceScript(blocks("b", 12), container: "thread", anchor: "b4", bottom: true))
        let initial = try await number("window.scrollY")
        _ = try await web.callAsyncJavaScript("await new Promise(r=>setTimeout(r,3350)); return 1", contentWorld: .defaultClient)
        let targets = try await number("document.querySelectorAll('.target').length")
        let final = try await number("window.scrollY")
        XCTAssertEqual(targets, 0)
        XCTAssertEqual(final, initial)
    }

    func testChoiceViewportCompensationUsesScrollAndOnlyPadsAtTheTop() async throws {
        let contents = blocks("b", 12), anchor = contents[1].id
        _ = try await run(DiscussionPatch.replaceScript(contents, container: "thread", anchor: nil, bottom: false))
        let y = "document.getElementById('\(anchor)').getBoundingClientRect().top"
        let patch = DiscussionPatch.script([.replace(anchor, contents[1].html)], container: "thread", reveal: false, keeping: anchor)
        let compensate = DiscussionPatch.compensateViewportRise(58, keeping: anchor)

        _ = try await run("window.scrollTo(0,80)")
        let started = try await number(y)
        _ = try await run(patch)
        _ = try await run(compensate)
        let withScroll = try await number(y)
        let offset = try await number("window.scrollY")
        XCTAssertEqual(withScroll - started, 58, accuracy: 1)
        XCTAssertEqual(offset, 22, accuracy: 1)

        _ = try await run(patch)
        _ = try await run(compensate)
        let atTop = try await number(y)
        let topOffset = try await number("window.scrollY")
        XCTAssertEqual(atTop - withScroll, 58, accuracy: 1)
        XCTAssertEqual(topOffset, 0, accuracy: 1)

        _ = try await run("window.scrollTo(0,80);window.dispatchEvent(new Event('scroll'))")
        let afterScrolling = try await number(y)
        let afterOffset = try await number("window.scrollY")
        XCTAssertEqual(afterScrolling, atTop - 80, accuracy: 1, "removing the temporary padding must not move the post")
        XCTAssertEqual(afterOffset, 44, accuracy: 1)
    }

    func testChoiceViewportCompensationAccountsForScrollAlreadyMovedByResize() async throws {
        let contents = blocks("b", 12), anchor = contents[10].id
        _ = try await run(DiscussionPatch.replaceScript(contents, container: "thread", anchor: nil, bottom: true))
        let y = "document.getElementById('\(anchor)').getBoundingClientRect().top"
        let started = try await number(y)
        _ = try await run(DiscussionPatch.script([], container: "thread", reveal: false, keeping: anchor))
        web.setFrameSize(CGSize(width: 400, height: 358))
        try await settle()
        let duringResize = try await number(y)
        XCTAssertEqual(duringResize - started, 58, accuracy: 1, "WebKit keeps the position in the resize event")
        _ = try await run(DiscussionPatch.compensateViewportRise(58, keeping: anchor))
        let afterResize = try await number(y)
        XCTAssertEqual(afterResize - started, 58, accuracy: 1)
    }

    func testPatchKeepsTheCurrentKeyboardHighlightOnly() async throws {
        _ = try await run(DiscussionPatch.stepScript(1))
        let updated = DiscussionPatch.Block(id: "entry-a1", html: "<article id='entry-a1' class='m'>Edited</article>")
        let patch = DiscussionPatch.script([.replace(updated.id, updated.html)], container: "thread", reveal: false)
        _ = try await run(patch)
        let afterEdit = try await run("document.querySelector('.target')?.id") as? String
        XCTAssertEqual(afterEdit, "entry-a1")
        _ = try await run(DiscussionPatch.clearHighlightScript())
        _ = try await run(patch)
        let afterClear = try await number("document.querySelectorAll('.target').length")
        XCTAssertEqual(afterClear, 0)
    }

    func testCompletionClearsOnlyTheRevealAndAnOldTimerCannotClearTheKeyboardRing() async throws {
        let reveal = DiscussionPatch.revealScript("a1", highlight: true)
        let endRequest = DiscussionPatch.clearHighlightScript(onlyReveal: true)
        _ = try await run(reveal)
        _ = try await run(endRequest)
        let cleared = try await number("document.querySelectorAll('.target').length")
        XCTAssertEqual(cleared, 0)

        _ = try await run(reveal)
        let stepped = try await run(DiscussionPatch.stepScript(1)) as? String
        XCTAssertEqual(stepped, "entry-a2")
        _ = try await run(endRequest)
        _ = try await web.callAsyncJavaScript("await new Promise(r=>setTimeout(r,3350)); return 1", contentWorld: .defaultClient)
        let target = try await run("document.querySelector('.target')?.id") as? String
        XCTAssertEqual(target, "entry-a2")
    }

    func testTheTopWhenThePageDoesNotOpenAtTheEnd() async throws {
        _ = try await run("window.scrollTo(0,200)")
        _ = try await run(DiscussionPatch.replaceScript(blocks("b", 12), container: "thread", anchor: nil, bottom: false))
        let y = try await number("window.scrollY")
        XCTAssertEqual(y, 0)
    }

    func testAMissingContainerReturnsNull() async throws {
        let ids = try await run(DiscussionPatch.replaceScript(blocks("b", 2), container: "nothing", anchor: nil, bottom: true)) as? [String]
        XCTAssertNil(ids)
    }

    func testStaysAtTheEndWhenAnImageLoadsOrTheViewResizes() async throws {
        _ = try await run(DiscussionPatch.replaceScript(blocks("b", 12), container: "thread", anchor: nil, bottom: true))
        try await settle()
        // An image above finishes loading: the page grows, the view keeps showing the end.
        _ = try await run("const i=document.createElement('img');i.style.height='400px';i.style.display='block';document.getElementById('entry-b2').append(i);i.dispatchEvent(new Event('load'))")
        let afterImage = try await atEnd()
        XCTAssertTrue(afterImage)
        // The panels above the discussion get taller: the view shrinks and still shows the end.
        web.setFrameSize(NSSize(width: 400, height: 200))
        try await settle()
        let afterResize = try await atEnd()
        XCTAssertTrue(afterResize)
    }

    func testScrollingAwayStopsKeepingTheEnd() async throws {
        _ = try await run(DiscussionPatch.replaceScript(blocks("b", 12), container: "thread", anchor: nil, bottom: true))
        try await settle()
        _ = try await run("window.scrollTo(0,100)")
        try await settle()
        _ = try await run("const i=document.createElement('img');i.style.height='400px';i.style.display='block';document.getElementById('entry-b2').append(i);i.dispatchEvent(new Event('load'))")
        let y = try await number("window.scrollY")
        XCTAssertEqual(y, 100, "a reader who scrolled up stays where they are")
    }
}
#endif
