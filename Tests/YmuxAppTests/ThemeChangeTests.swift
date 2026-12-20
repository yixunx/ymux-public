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

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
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
}
