import SwiftUI
import WebKit
import XCTest
import YmuxCanvas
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

    func testIncomingRequestKeepsTheLastFrameInPlaceAndFollowsTheMessage() async throws {
        try await checkArrival(reading: false)
    }

    func testIncomingRequestKeepsHistoryAtTheSameWindowPosition() async throws {
        try await checkArrival(reading: true)
    }

    private func checkArrival(reading: Bool) async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 450),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let handle = DiscussionHandle()
        func page(request: Bool) -> some View {
            var blocks = [
                DiscussionPatch.Block(id: "history", html: "<div id='history' style='height:1100px'></div>"),
                .init(id: "reading", html: "<div id='reading' style='height:600px'>Selected text</div>")
            ]
            if request { blocks.append(.init(id: "request", html: "<div id='request' style='height:120px'>Confirm</div>")) }
            let thread = NextThreadHTML.Thread(head: NextThreadHTML.head(theme: .graphite), blocks: blocks)
            return VStack(spacing: 0) {
                if request { Color.clear.frame(height: 66) }
                LedgerWebView(html: thread.html, patchable: (thread.head, blocks), assetDirectory: nil,
                              identity: "goal", entryCount: blocks.count, opensAtBottom: true,
                              opensTallIncomingAtStart: true, handle: handle, onAction: { _, _, _ in })
            }
        }
        let host = NSHostingView(rootView: page(request: false))
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try await waitFor { handle.stack?.spareBridge?.loading == false }
        let web = try XCTUnwrap(handle.stack?.current)
        func top() -> CGFloat { web.convert(web.bounds, to: nil).maxY }
        let oldTop = top()
        let offset = try await web.evaluateJavaScript("""
            const post=document.getElementById('reading');
            getSelection().selectAllChildren(post);
            if (\(reading)) scrollBy(0,post.getBoundingClientRect().top-160);
            else scrollTo(0,document.documentElement.scrollHeight);
            post.getBoundingClientRect().top
            """) as? Double

        host.rootView = page(request: true)
        host.layoutSubtreeIfNeeded()
        // AppKit has laid out the panel, but WebKit is still showing the last frame.
        XCTAssertEqual(top(), oldTop)
        try await waitFor { top() == oldTop - 66 }
        let state = try await web.evaluateJavaScript("""
            [document.getElementById('reading').getBoundingClientRect().top,
             document.documentElement.scrollHeight-innerHeight-scrollY]
            """) as? [Double]
        let metrics = try XCTUnwrap(state)
        if reading {
            XCTAssertEqual(metrics[0] - top(), try XCTUnwrap(offset) - oldTop, accuracy: 1)
        } else {
            XCTAssertEqual(metrics[1], 0, accuracy: 1)
        }
        let selection = try await web.evaluateJavaScript("String(getSelection())") as? String
        XCTAssertEqual(selection, "Selected text")
    }

    func testTypedAnswerUpdatesDiscussionInTheLayoutThatClearsItsReplyTarget() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Coordinator(directory: root)
        let manager = Session(projectID: root.path, title: "Manager", workspace: root.path, manager: true)
        model.state.sessions = [manager]
        let action = "Confirm the date"
        let goal = try model.updateGoal(managerID: manager.id, args: [
            "title": "Schedule", "work_state": "human", "human_actions": [action],
            "ledger_message": String(repeating: "History\n\n", count: 50)
        ])
        let workspace = WorkspaceWindow(primary: false)
        let page = NextGoalPage(model: model, terminals: TerminalPool(model: model), goalID: goal.id,
                                tab: .constant(.discussion), discussionReveal: .constant(nil), pendingDoneAction: nil)
        let host = NSHostingView(rootView: page.environment(\.workspaceWindow, workspace))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 800),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try await waitFor { workspace.commands.discussion.stack?.spareBridge?.loading == false }
        let stack = try XCTUnwrap(workspace.commands.discussion.stack)
        let editor = try XCTUnwrap(WorkspaceKeyboard.descendants(host).compactMap { $0 as? AttachmentTextView }.first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        try await waitFor { model.goalLedgerDraft(goal.id).action == action }
        editor.insertText("Friday", replacementRange: editor.selectedRange())
        host.layoutSubtreeIfNeeded()
        let bridge = stack.currentBridge
        let count = bridge.entryCount, patches = bridge.patches
        let frame = stack.convert(stack.bounds, to: nil)

        // Send the current text through the composer's Send handler. Force the first layout
        // before the run-loop observers or WebKit can catch up.
        DictationDelivery(editor: editor, text: nil).post()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor.string, "")
        XCTAssertEqual(model.goalLedger(goal.id).last?.quotedAction, action)
        XCTAssertEqual(bridge.entryCount, count + 1)
        XCTAssertEqual(bridge.patches, patches + 1)
        XCTAssertGreaterThan(stack.convert(stack.bounds, to: nil).maxY, frame.maxY)
        XCTAssertEqual(stack.convert(stack.bounds, to: nil).minY, frame.minY)
        XCTAssertEqual(model.projection.goals[goal.id]?.needsYouCount, 0)
        XCTAssertEqual(stack.current.convert(stack.current.bounds, to: nil).maxY, frame.maxY)

        try await waitFor { stack.current.frame == stack.bounds }
        let bottom = try await stack.current.evaluateJavaScript("document.documentElement.scrollHeight - innerHeight - scrollY") as? Double
        XCTAssertEqual(try XCTUnwrap(bottom), 0, accuracy: 1)
        XCTAssertEqual(bridge.patches, patches + 1)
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
