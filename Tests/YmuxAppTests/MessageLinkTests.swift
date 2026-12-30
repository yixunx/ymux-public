import SwiftUI
import WebKit
import XCTest
import YmuxCanvas
import YmuxCore
import YmuxProtocol
@testable import YmuxApp

@MainActor final class MessageLinkTests: XCTestCase {
    private func model() throws -> Coordinator {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = try Coordinator(directory: root)
        let lead = Session(projectID: root.path, title: "Lead", workspace: root.path, manager: true)
        model.state.sessions = [lead]
        model.state.goals = ["First", "Second"].map { title in
            var goal = Goal(managerID: lead.id, title: title)
            goal.ledgerEntries = [
                .init(author: "Goal", authorID: "goal", kind: "description", body: title),
                .init(author: "You", authorID: "human", kind: "reply", body: "Check this"),
                .init(author: "Lead", authorID: lead.id, kind: "message", body: "Checked"),
                .init(author: "ymux", authorID: "ymux", kind: "event", body: "Moved"),
                .init(author: "You", authorID: "human", kind: "reply", body: "Gone", deletedAt: Date())
            ]
            return goal
        }
        return model
    }

    func testCopyClickUsesLiveTitleAndDoesNotRequireEditPermission() throws {
        let model = try model(), goal = try XCTUnwrap(model.state.goals?.last)
        let entries = model.view.goalLedger(goal.id)
        let thread = NextThreadHTML.thread(model, goal: goal, entries: entries, discussion: .init(entries: entries, openActions: []))
        XCTAssertEqual(thread.blocks.count, 4)
        let bridge = LedgerWebView.Bridge()
        bridge.identity = goal.id
        bridge.mentionHost = model
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.state.goals?[1].title = "[New]"
        for (entry, block) in zip(entries, thread.blocks) {
            let html = block.html
            XCTAssertEqual(html.contains(">Edit</a>"), entry.canModify)
            XCTAssertEqual(html.contains(">Delete</a>"), entry.canDelete)
            let start = try XCTUnwrap(html.range(of: #"class="copy-link" href=""#)).upperBound
            let link = try XCTUnwrap(html[start...].split(separator: "\"").first)
            let action = try XCTUnwrap(URL(string: String(link).replacingOccurrences(of: "&amp;", with: "&")))
            bridge.open(action, copyBoard: board)
            let url = "ymux://goal?id=\(goal.id)&entry=\(entry.id)"
            XCTAssertEqual(board.string(forType: .string), "[&#91;New&#93; · message](\(url))")
            XCTAssertEqual(board.string(forType: .URL), url)
        }
    }

    func testRemoteHistoryArrivingDuringTheFirstLoadKeepsItsAnchor() async throws {
        _ = NSApplication.shared
        let handle = DiscussionHandle()
        func page(history: Bool) -> LedgerWebView {
            let newest = DiscussionPatch.Block(id: "entry-new", html: "<article id='entry-new' style='height:1400px'>New</article>")
            let old = DiscussionPatch.Block(id: "entry-old", html: "<article id='entry-old'>Old</article>")
            let thread = NextThreadHTML.Thread(head: NextThreadHTML.head(theme: .classic), blocks: history ? [old, newest] : [newest])
            return LedgerWebView(html: thread.html, patchable: (thread.head, thread.blocks), assetDirectory: nil, identity: "remote",
                                 entryCount: thread.blocks.count, opensAtBottom: true, scrollTarget: history ? .init(entryID: "old") : nil,
                                 handle: handle, onAction: { _, _, _ in })
        }
        let host = NSHostingView(rootView: page(history: false))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let stack = try XCTUnwrap(handle.stack)
        XCTAssertTrue(stack.currentBridge.loading)
        host.rootView = page(history: true)
        host.layoutSubtreeIfNeeded()
        for _ in 0..<150 {
            try await Task.sleep(for: .milliseconds(25))
            if stack.currentBridge.loading { continue }
            let hit = try await stack.current.evaluateJavaScript("!!document.querySelector('#entry-old.reveal-target') && scrollY < 50")
            if hit as? Bool == true { return }
        }
        XCTFail("The first snapshot consumed the anchor of the watched discussion")
    }

    func testSameAndCrossGoalLinksRevealHistoryAndIgnoreDeletedOrMissingEntries() async throws {
        let model = try model(), goals = try XCTUnwrap(model.state.goals)
        for i in goals.indices {
            model.state.goals?[i].ledgerEntries?.append(contentsOf: (0..<50).map {
                GoalLedgerEntry(author: "Lead", authorID: goals[i].managerID, kind: "message", body: "Later post \($0)")
            })
        }
        let workspace = WorkspaceWindow(primary: false), commands = workspace.commands
        workspace.activate(model)
        model.projection.applyIfStale()
        let host = NSHostingView(rootView: NextWorkspaceView(commands: commands, workspace: workspace, model: model,
            terminals: TerminalPool(model: model), inbox: commands.inbox).environment(\.workspaceWindow, workspace))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1380, height: 850), styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        func check(_ goal: Goal, _ entryID: String?, visible: Bool = true) async throws {
            let url = try XCTUnwrap(GoalReference.url(goal.id, entryID: entryID))
            if let bridge = commands.discussion.stack?.currentBridge { bridge.open(url) }
            else { XCTAssertTrue(ReviewLinks.open(url)) }
            let expected = visible ? entryID.map { "entry-" + $0 } ?? "" : ""
            for _ in 0..<150 {
                try await Task.sleep(for: .milliseconds(25))
                host.layoutSubtreeIfNeeded()
                guard commands.destination == .goal(goal.id), let stack = commands.discussion.stack,
                      stack.currentBridge.identity == goal.id, !stack.currentBridge.loading else { continue }
                let value = try await stack.current.evaluateJavaScript("""
                    (()=>{const el=document.querySelector('.reveal-target');
                    return !el?'':el.getBoundingClientRect().top < innerHeight && el.getBoundingClientRect().bottom > 0 ? el.id : 'offscreen'})()
                    """) as? String
                if value == expected { return }
            }
            XCTFail("Expected \(goal.title) with reveal '\(expected)', got \(String(describing: commands.destination))")
        }
        let first = try XCTUnwrap(goals[0].ledgerEntries), second = try XCTUnwrap(goals[1].ledgerEntries)
        try await check(goals[0], nil)
        try await check(goals[0], first[1].id)
        try await check(goals[0], first[2].id)
        try await check(goals[1], second[2].id)
        try await check(goals[0], first[4].id, visible: false)
        try await check(goals[1], UUID().uuidString, visible: false)
        XCTAssertNil(model.ui.errorMessage)
    }
}
