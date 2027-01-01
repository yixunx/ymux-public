import SwiftUI
import WebKit
import XCTest
import YmuxCore
@testable import YmuxApp

@MainActor final class DiscussionFindViewportTests: XCTestCase {
    // Use the same full-width insertion as DiscussionFindPane. Controlling the
    // request directly lets us lay out two toggles in the same run-loop turn.
    private struct Page: View {
        var goal = "first"
        var find: LedgerFind?
        var handle: DiscussionHandle?
        var short = false
        var panel: CGFloat = 0
        var composer: CGFloat = 0
        var sidebar: CGFloat = 0

        var thread: NextThreadHTML.Thread {
            let blocks: [DiscussionPatch.Block] = [
                .init(id: "start", html: "<div id='start' style='height:\(short ? 20 : 900)px'>\(goal)</div>"),
                .init(id: "entry-post", html: "<div id='entry-post' style='height:\(short ? 20 : 900)px'>Selected text</div>"),
                .init(id: "last", html: "<div id='last'>Newest reply</div>")
            ]
            return .init(head: NextThreadHTML.head(theme: .graphite), blocks: blocks)
        }

        var body: some View {
            VStack(spacing: 0) {
                Color.clear.frame(height: panel)
                if find != nil { Color.clear.frame(height: 28) }
                LedgerWebView(html: thread.html, patchable: (thread.head, thread.blocks), assetDirectory: nil,
                              identity: goal, entryCount: 3, opensAtBottom: true, find: find, handle: handle,
                              onAction: { _, _, _ in })
                Color.clear.frame(height: composer)
            }.padding(.leading, sidebar)
        }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            guard Date() < deadline else { throw YmuxError.message("Discussion layout timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func withPage(_ page: Page, check: (LedgerStack, (Page) -> Void) async throws -> Void) async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 450),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: page)
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let stack = try XCTUnwrap(WorkspaceKeyboard.descendants(host).compactMap { $0 as? LedgerStack }.first)
        try await waitFor { stack.spareBridge?.loading == false && stack.current.alphaValue == 1 }
        try await check(stack) { next in
            host.rootView = next
            host.layoutSubtreeIfNeeded()
        }
    }

    private func top(_ web: WKWebView) -> CGFloat { web.convert(web.bounds, to: nil).maxY }

    private func windowY(_ web: WKWebView, _ id: String) async throws -> CGFloat {
        let y = try await web.evaluateJavaScript("document.getElementById('\(id)').getBoundingClientRect().top") as? Double
        return top(web) - (try XCTUnwrap(y))
    }

    private func readHistory(_ web: WKWebView) async throws {
        _ = try await web.evaluateJavaScript("""
            window.post = document.getElementById('entry-post');
            getSelection().selectAllChildren(post);
            scrollBy(0,post.getBoundingClientRect().top-160);
            window.__ymuxPin.end = false
            """)
    }

    func testFindAtBottom() async throws {
        try await checkFind(reading: false)
    }

    func testFindWhileReadingSessionDiscussionKeepsSelection() async throws {
        try await checkFind(reading: true)
    }

    private func checkFind(reading: Bool) async throws {
        var page = Page(handle: reading ? nil : DiscussionHandle())
        try await withPage(page) { stack, update in
            let web = stack.current
            if reading { try await readHistory(web) }
            let id = reading ? "entry-post" : "last"
            let y = try await windowY(web, id)
            for open in [true, false] {
                let before = top(web)
                page.find = open ? LedgerFind() : nil
                update(page)
                XCTAssertEqual(stack.bounds.height, open ? 422 : 450)
                XCTAssertEqual(top(web), before)
                try await waitFor { web.frame == stack.bounds }
                let after = try await windowY(web, id)
                XCTAssertEqual(after, y)
                if reading {
                    let selection = try await web.evaluateJavaScript("String(getSelection())") as? String
                    XCTAssertEqual(selection, "Selected text")
                } else {
                    let gap = try await web.evaluateJavaScript("document.documentElement.scrollHeight-innerHeight-scrollY") as? Double
                    XCTAssertEqual(gap, 0)
                }
            }
        }
    }

    func testClosingFindKeepsMatchInHistory() async throws {
        var page = Page(find: LedgerFind())
        try await withPage(page) { stack, update in
            let web = stack.current
            page.find = LedgerFind(query: "Selected", request: 1, entryID: "post")
            update(page)
            try await waitFor { stack.currentBridge.findIndex == 0 }
            let y = try await windowY(web, "entry-post")
            XCTAssertEqual(y, top(web) - web.bounds.height / 2, accuracy: 20)
            // Escape may arrive before the scroll event updates the old pin.
            _ = try await web.evaluateJavaScript("window.__ymuxPin.end = true")
            page.find = nil
            update(page)
            try await waitFor { web.frame == stack.bounds }
            let after = try await windowY(web, "entry-post")
            XCTAssertEqual(after, y)
            let count = try await web.evaluateJavaScript("document.querySelectorAll('mark.ymux-find').length") as? Int
            XCTAssertEqual(count, 0)
        }
    }

    func testRapidFindTogglesRestoreFrameAndClipping() async throws {
        var page = Page()
        try await withPage(page) { stack, update in
            let web = stack.current
            try await readHistory(web)
            let y = try await windowY(web, "entry-post")
            let clip = web.layer?.sublayers?.first { $0.frame == web.bounds && $0.masksToBounds }
            for open in [true, false, true, false] {
                page.find = open ? LedgerFind() : nil
                update(page)
            }
            try await waitFor { web.frame == stack.bounds && clip?.masksToBounds != false }
            let after = try await windowY(web, "entry-post")
            XCTAssertEqual(after, y)
            XCTAssertTrue(stack.clipsToBounds)
        }
    }

    func testShortDiscussionMakesRoomForFind() async throws {
        var page = Page(short: true)
        try await withPage(page) { stack, update in
            let web = stack.current
            let y = try await windowY(web, "start")
            for open in [true, false] {
                page.find = open ? LedgerFind() : nil
                update(page)
                try await waitFor { web.frame == stack.bounds }
                let after = try await windowY(web, "start")
                XCTAssertEqual(after, open ? y - 28 : y)
            }
        }
    }

    func testPanelsWithoutAnAppendAndUnrelatedResizes() async throws {
        var page = Page()
        try await withPage(page) { stack, update in
            let web = stack.current
            try await readHistory(web)
            let y = try await windowY(web, "entry-post")
            for height: CGFloat in [85, 0] {
                let before = top(web)
                page.panel = height
                update(page)
                XCTAssertEqual(top(web), before)
                try await waitFor { web.frame == stack.bounds }
                let after = try await windowY(web, "entry-post")
                XCTAssertEqual(after, y)
            }
            page.composer = 34
            update(page)
            XCTAssertEqual(web.frame, stack.bounds)
            page.sidebar = 120
            page.panel = 40
            update(page)
            XCTAssertEqual(web.frame, stack.bounds)
            let moved = try await windowY(web, "entry-post")
            XCTAssertEqual(moved, y - 40)
        }
    }

    func testClosingFindWithinOneBarHeightOfBottom() async throws {
        let page = Page(find: LedgerFind())
        try await withPage(page) { stack, update in
            let web = stack.current
            _ = try await web.evaluateJavaScript("scrollBy(0,-12); window.__ymuxPin.end = false")
            let y = try await windowY(web, "last")
            update(Page())
            try await waitFor { web.frame == stack.bounds }
            let after = try await windowY(web, "last")
            XCTAssertEqual(after, y)
        }
    }

    func testPreparedGoalSwitchWhileFindIsClosing() async throws {
        let page = Page(find: LedgerFind(), handle: DiscussionHandle())
        try await withPage(page) { stack, update in
            let old = stack.current
            try await readHistory(old)
            let next = Page(goal: "prepared", handle: page.handle)
            XCTAssertTrue(stack.prepare(identity: next.goal, thread: next.thread, entryCount: 3, assets: nil) {})
            try await waitFor { stack.spareBridge?.ready == true }
            update(Page(handle: page.handle))
            update(next)
            XCTAssertFalse(stack.current === old)
            XCTAssertEqual(old.frame, stack.bounds)
            try await waitFor { stack.current.alphaValue == 1 && stack.current.frame == stack.bounds }
            let gap = try await stack.current.evaluateJavaScript("document.documentElement.scrollHeight-innerHeight-scrollY") as? Double
            XCTAssertEqual(gap, 0)
        }
    }

    func testGoalSwitchWhileFindIsOpening() async throws {
        var page = Page(handle: DiscussionHandle())
        try await withPage(page) { stack, update in
            let web = stack.current
            try await readHistory(web)
            page.find = LedgerFind()
            update(page)
            page.find = nil
            page.goal = "second"
            update(page)
            try await waitFor { stack.current.alphaValue == 1 && stack.current.frame == stack.bounds }
            XCTAssertEqual(stack.currentBridge.identity, "second")
            let gap = try await stack.current.evaluateJavaScript("document.documentElement.scrollHeight-innerHeight-scrollY") as? Double
            XCTAssertEqual(gap, 0)
        }
    }
}
