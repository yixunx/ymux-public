import SwiftUI
import WebKit
import XCTest
import YmuxCore
import YmuxProtocol
@testable import YmuxApp

@MainActor final class InlineAppPanelTests: XCTestCase {
    private let goal = UUID().uuidString
    private func block() -> InlineApp.Block {
        .init(path: "/example.html", title: "A & <B>", height: 1600, snapshot: "assets/\(goal)/\(UUID())/app.html")
    }

    func testOnlyAvailableAppsInSavedAgentEntriesGetButtons() {
        var entry = GoalLedgerEntry(author: "Lead", authorID: "lead", kind: "message", body: "")
        let app = block()
        let missing = InlineApp.Block(path: "/gone.html", error: "No <file>")
        entry.body = [app.json, "invalid", missing.json].map { "```ymux-app\n\($0)\n```" }.joined(separator: "\n\n")
        let html = InlineAppMarkup.body(entry, surface: .goal(goal))
        XCTAssertEqual(html.components(separatedBy: "<button").count, 2)
        XCTAssertTrue(html.contains("A &amp; &lt;B&gt;"))
        XCTAssertTrue(html.contains("Open in Panel"))
        XCTAssertFalse(html.contains("1600px"))
        XCTAssertTrue(html.contains("isn't valid JSON"))
        XCTAssertTrue(html.contains("No &lt;file&gt;"))
        XCTAssertEqual(InlineAppMarkup.apps([entry], surface: .goal(goal)).count, 1)
        XCTAssertFalse(InlineAppMarkup.body(entry, surface: .goal("another")).contains("<button"))
        entry.authorID = "human"
        XCTAssertFalse(InlineAppMarkup.body(entry, surface: .goal(goal)).contains("<button"))
    }

    @MainActor private final class Host: InlineAppHost {
        var supportsInlineApps = true
        var saves: [String] = []
        func inlineAppSnapshot(_ ref: InlineApp.Ref, snapshot: String) async throws -> Data { Data("<p>App</p>".utf8) }
        func inlineAppState(_ ref: InlineApp.Ref) async throws -> String? { nil }
        func setInlineAppState(_ ref: InlineApp.Ref, snapshot: String, state: String?) async throws { saves.append(snapshot) }
        func reloadInlineApp(_ ref: InlineApp.Ref) async throws {}
    }

    func testSwitchingAndDismissingStopAndFlushOnlyTheSelectedApp() async throws {
        let host = Host(), panel = AgentPanelSelection()
        let page = InlineAppPage(host: host, apps: [:], theme: .init(.classic, fontSize: 15), send: { _, _ in }, compose: { _ in })
        func make(_ index: Int) -> InlineAppController {
            let app = block()
            return InlineAppController(ref: .init(surface: .goal(goal), entryID: "entry", index: index), block: app, snapshot: app.snapshot!, page: page)
        }
        let first = make(0), second = make(1)
        let initial = InlineAppRuntime.shared.count
        panel.select(.app(first))
        first.inlineAppSaveState("true")
        panel.select(.app(second))
        XCTAssertFalse(first.isRunning)
        XCTAssertTrue(second.isRunning)
        XCTAssertEqual(InlineAppRuntime.shared.count, initial + 1)
        for mode in [AgentPanelMode.goalManager, .newGoal, .agent] {
            panel.select(.app(second))
            panel.select(mode)
            panel.dismissApp()
            XCTAssertEqual(panel.mode, mode)
            XCTAssertFalse(second.isRunning)
        }
        panel.select(.app(first))
        panel.dismissApp()
        XCTAssertEqual(panel.mode, .agent)
        XCTAssertEqual(InlineAppRuntime.shared.count, initial)
        for _ in 0..<50 where host.saves.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(host.saves, [first.snapshot])
        XCTAssertNil(first.app)
        XCTAssertNil(second.app)
    }

    func testWebViewFillsResizedPanelAndRunRestartsAfterStop() async throws {
        _ = NSApplication.shared
        let host = Host(), block = block()
        let page = InlineAppPage(host: host, apps: [:], theme: .init(.classic, fontSize: 15), send: { _, _ in }, compose: { _ in })
        let controller = InlineAppController(ref: .init(surface: .goal(goal), entryID: "entry", index: 0),
                                             block: block, snapshot: try XCTUnwrap(block.snapshot), page: page)
        let view = InlineAppPanelView(controller: controller)
        defer { controller.stop() }
        controller.run()
        for _ in 0..<150 where controller.status == .loading { try await Task.sleep(for: .milliseconds(20)) }
        let web = try XCTUnwrap(controller.app?.webView)
        for size in [NSSize(width: 300, height: 400), NSSize(width: 1180, height: 2000)] {
            view.setFrameSize(size)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(web.frame.width, size.width)
            XCTAssertEqual(web.frame.height, size.height - 38)
        }
        let run = try XCTUnwrap(view.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }.first { $0.title == "Stop" })
        run.performClick(nil)
        XCTAssertNil(web.superview)
        XCTAssertEqual(run.title, "Run")
        run.performClick(nil)
        for _ in 0..<150 where controller.status == .loading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(run.title, "Stop")
        XCTAssertEqual(controller.status, .running)
        XCTAssertFalse(controller.app?.webView === web)
    }

    func testButtonClickValidatesSnapshotAndFollowsReloadAndDeletion() async throws {
        _ = NSApplication.shared
        let panel = AgentPanelSelection(), handle = DiscussionHandle()
        let host = Host()
        host.supportsInlineApps = false
        var entry = GoalLedgerEntry(author: "Lead", authorID: "lead", kind: "message", body: "")
        func page(_ app: InlineApp.Block?) -> some View {
            entry.body = app.map { "```ymux-app\n\($0.json)\n```" } ?? "Removed"
            let body = InlineAppMarkup.body(entry, surface: .goal(goal))
            let apps = InlineAppMarkup.apps([entry], surface: .goal(goal))
            let thread = NextThreadHTML.Thread(head: NextThreadHTML.head(theme: .classic),
                blocks: [.init(id: "entry-example", html: "<article id='entry-example'>\(body)</article>")])
            return LedgerWebView(html: thread.html, patchable: (thread.head, thread.blocks), assetDirectory: nil, identity: goal,
                entryCount: 1, handle: handle, apps: apps.isEmpty ? nil : InlineAppPage(host: host, apps: apps, theme: .init(.classic, fontSize: 15), send: { _, _ in }, compose: { _ in }),
                onAction: { _, _, _ in }).environment(\.agentPanelSelection, panel)
        }
        let app = block(), replacement = block()
        let view = NSHostingView(rootView: page(app))
        view.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 420), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.layoutSubtreeIfNeeded()
        let stack = try XCTUnwrap(handle.stack)
        for _ in 0..<150 where stack.currentBridge.loading { try await Task.sleep(for: .milliseconds(20)) }
        let web = stack.current
        _ = try await web.evaluateJavaScript("const b=document.querySelector('[data-app]'); const saved=b.dataset.snapshot; b.dataset.snapshot='stale'; b.click(); b.dataset.snapshot=saved; 1")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(panel.mode, .agent)
        _ = try await web.evaluateJavaScript("b.querySelector('.app-title').click(); 1")
        for _ in 0..<100 where panel.mode.app == nil { try await Task.sleep(for: .milliseconds(10)) }
        let original = try XCTUnwrap(panel.mode.app)
        XCTAssertEqual(original.snapshot, app.snapshot)
        guard case .unsupported = original.status else { return XCTFail("Old remote should show an update note") }
        view.rootView = page(replacement)
        view.layoutSubtreeIfNeeded()
        for _ in 0..<100 where panel.mode.app === original { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(panel.mode.app?.snapshot, replacement.snapshot)
        let marked = try await web.evaluateJavaScript("document.querySelector('[aria-current=true][data-app]')?.dataset.snapshot")
        XCTAssertEqual(marked as? String, replacement.snapshot)
        view.rootView = page(nil)
        view.layoutSubtreeIfNeeded()
        for _ in 0..<100 where panel.mode != .agent { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(panel.mode, .agent)
    }
}
