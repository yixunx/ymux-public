import SwiftUI
import WebKit
import XCTest
import YmuxCore
@testable import YmuxApp

@MainActor final class ChoiceViewportTests: XCTestCase {
    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            guard Date() < deadline else { throw YmuxError.message("Discussion update timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testChoiceShowsReplyWithoutMovingThePreviousFrameBeforeWebKitPaints() async throws {
        try await checkReply(scrolledUp: false)
    }

    func testChoiceShowsReplyEvenWhenReadingHistory() async throws {
        try await checkReply(scrolledUp: true)
    }

    private func checkReply(scrolledUp: Bool) async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 450),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let handle = DiscussionHandle()
        var sent = false
        func page(answered: Bool) -> some View {
            var blocks = [
                DiscussionPatch.Block(id: "history", html: "<div id='history' style='height:1800px'>Selected text</div>"),
                .init(id: "entry-question", html: answered ? "<div id='entry-question'>Answered</div>" : """
                    <div id="entry-question" data-choice-goal="goal" data-choice-entry="question" data-choice-index="0">
                    <button class="choice-option" value="Yes">Yes</button></div>
                    """)
            ]
            if answered { blocks.append(.init(id: "entry-answer", html: "<div id='entry-answer' style='height:200px'>Yes</div>")) }
            let thread = NextThreadHTML.Thread(head: NextThreadHTML.head(theme: .graphite), blocks: blocks)
            return VStack(spacing: 0) {
                if !answered { Color.clear.frame(height: 110) }
                LedgerWebView(html: thread.html, patchable: (thread.head, blocks), assetDirectory: nil,
                              identity: "goal", entryCount: blocks.count, opensAtBottom: true,
                              revealNewEntry: answered, handle: handle, onChoice: { entry, _, values in
                                  sent = entry == "question" && values == ["Yes"]
                              },
                              onAction: { _, _, _ in })
            }
        }
        let host = NSHostingView(rootView: page(answered: false))
        host.sizingOptions = []
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await waitFor { handle.stack?.spareBridge?.loading == false }
        let stack = try XCTUnwrap(handle.stack)
        let web = stack.current
        func top() -> CGFloat { web.convert(web.bounds, to: nil).maxY }
        let oldTop = top()
        _ = try await web.evaluateJavaScript("""
            getSelection().selectAllChildren(document.getElementById('history'));
            scrollTo(0,document.documentElement.scrollHeight);
            if (\(scrolledUp)) scrollBy(0,-240);
            document.querySelector('button.choice-option').click()
            """)
        try await waitFor { sent }

        host.rootView = page(answered: true)
        host.layoutSubtreeIfNeeded()
        // Before control returns to the run loop WebKit is still showing its old frame.
        XCTAssertEqual(web.frame.height, 450)
        XCTAssertEqual(top(), oldTop)

        try await waitFor { top() == oldTop + 110 }
        let metrics = try await web.evaluateJavaScript("""
            (() => {
                const reply = document.getElementById('entry-answer').getBoundingClientRect();
                return [reply.top, innerHeight - reply.bottom, document.documentElement.scrollHeight - innerHeight - scrollY];
            })()
            """) as? [Double]
        let distances = try XCTUnwrap(metrics)
        XCTAssertGreaterThanOrEqual(distances[0], 0)
        XCTAssertGreaterThanOrEqual(distances[1], 0)
        XCTAssertEqual(distances[2], 0, accuracy: 1)
        let state = try await web.evaluateJavaScript("[String(getSelection()),document.getElementById('entry-answer').textContent]") as? [String]
        XCTAssertEqual(state, ["Selected text", "Yes"])
    }
}
