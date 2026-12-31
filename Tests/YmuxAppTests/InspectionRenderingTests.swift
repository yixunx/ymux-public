import SwiftUI
import XCTest
@testable import YmuxCore
import YmuxProtocol
@testable import YmuxApp

@MainActor final class InspectionRenderingTests: XCTestCase {
    func testActivityRequiresAgentFocusAndAllowsReducedMotion() async {
        for region in FocusRegion.allCases {
            XCTAssertEqual(FeedActivityIndicator.spins(region: region, reduceMotion: false), region == .agent)
            XCTAssertFalse(FeedActivityIndicator.spins(region: region, reduceMotion: true))
        }
        XCTAssertFalse(FeedActivityIndicator.spins(region: nil, reduceMotion: false))
    }

    func testPanelAndMarkdownCachesFollowResolvedColors() async throws {
        let cache = AgentPanelThemeCache()
        var theme = WorkspaceTheme.githubLight
        let panel = cache.resolve(theme, increasedContrast: false).theme
        XCTAssertEqual(cache.resolve(theme, increasedContrast: false).composer, "f7f8fa")
        XCTAssertEqual(cache.resolve(.catppuccinMocha, increasedContrast: false).composer, "20202f")
        XCTAssertEqual(cache.resolve(theme, increasedContrast: true).theme.color(.text) as String, theme.color(.text))
        theme.roles?["agentPanel"] = "eeeeee"
        XCTAssertEqual(cache.resolve(theme, increasedContrast: false).theme.background, "eeeeee")

        let markdown = FeedMarkdownCache()
        func render(_ theme: WorkspaceTheme) -> (identity: Int, segments: [FeedMarkdownCache.RenderedSegment]) {
            markdown.renderFixture(for: "Same text", fontSize: 14, theme: theme, highlightQuery: "")
        }
        let page = render(.githubLight)
        let chat = render(panel)
        guard case .prose(let original) = page.segments.first, case .prose(let recessed) = chat.segments.first,
              case .prose(let again) = render(panel).segments.first else { return XCTFail("Missing prose") }
        XCTAssertNotEqual(original, recessed)
        XCTAssertTrue(again === recessed)
        XCTAssertNotEqual(page.identity, chat.identity)
        for key in [\WorkspaceTheme.code, \WorkspaceTheme.surface] {
            var edited = panel
            edited[keyPath: key] = "aaaaaa"
            let changed = render(edited)
            XCTAssertNotEqual(changed.identity, chat.identity)
            guard case .prose(let updated) = changed.segments.first else { return XCTFail("Missing prose") }
            XCTAssertFalse(updated === recessed)
        }
    }

    func testQuietMetricsAndSplit() async throws {
        var item = AgentFeedItem(id: "b", kind: .tool, text: "run_command", toolStatus: .completed)
        item.durationMs = 9999
        XCTAssertNil(item.exceptionMetric())
        item.durationMs = 72000
        XCTAssertEqual(item.exceptionMetric(), "1m 12s")
        item.contextDelta = 31800
        XCTAssertEqual(item.exceptionMetric(), "+31.8k tokens")
        item.exitCode = 3
        XCTAssertEqual(item.exceptionMetric(), "exit 3")
        item.exitCode = 0
        item.contextDeltaTools = 2
        var first = AgentFeedItem(id: "a", kind: .tool, text: "read_file", toolStatus: .completed)
        first.outputBytes = 100
        item.outputBytes = 200
        let result = FeedPresentation.build(items: [first, item])
        guard case .workGroup(let group) = result.turns.first?.blocks.first else { return XCTFail("Expected group") }
        let metrics = GroupMetrics(group.rows)
        XCTAssertEqual(metrics.label, "+31.8k tokens")
        XCTAssertEqual(metrics.split["a"], 10600)
        XCTAssertEqual(metrics.split["b"], 21200)
        XCTAssertEqual(item.exceptionMetric(split: metrics.split["b"]), "≈21.2k")
    }

    func testOrderedSummaryAndObservedOutputSort() throws {
        var call = InspectionCall(id: "step", turnID: "turn", prompt: 500, output: 2)
        call.tools = ["read_file", "call_mcp_tool", "read_file", "run_command", "call_mcp_tool"]
        call.toolID = "last"
        let legacy = ToolBatch(call)
        XCTAssertEqual(legacy.summary, "2× read_file, 2× call_mcp_tool, run_command")
        XCTAssertEqual(legacy.entries.compactMap(\.destination), ["last"])
        call.toolEntries = [
            .init(id: "a", name: "read_file", title: "Read SKILL.md", outputBytes: 0, canJump: true),
            .init(id: "b", name: "read_file", argumentBytes: 99999, canJump: false),
            .init(id: "c", name: "read_file", outputBytes: 18200, canJump: true),
            .init(id: "d", name: "read_file", outputBytes: 18200, canJump: true)
        ]
        let batch = ToolBatch(call)
        XCTAssertEqual(batch.byOutput.compactMap(\.id), ["c", "d", "a", "b"])
        XCTAssertEqual(batch.byOutput.map(\.sizeLabel), ["18.2 KB", "18.2 KB", "0 B", nil])
        XCTAssertEqual(batch.byOutput.compactMap(\.destination), ["c", "d", "a"])
        call.toolEntries = [batch.entries[0]]
        XCTAssertEqual(ToolBatch(call).summary, "Read SKILL.md")
        call.toolEntries = [batch.entries[1]]
        XCTAssertEqual(ToolBatch(call).summary, "read_file")
    }

    private func visit(tab: String = "calls") throws -> InspectionVisit {
        var call = InspectionCall(id: "batch", turnID: "t", prompt: 100, output: 1)
        call.turnNumber = 1
        call.callInTurn = 5
        call.toolEntries = [
            .init(id: "small", name: "read_file", outputBytes: 4, canJump: true),
            .init(id: "gone", name: "read_file", outputBytes: 10000, canJump: false),
            .init(id: "large", name: "read_file", outputBytes: 18200, canJump: true),
            .init(id: "tie", name: "run_command", outputBytes: 18200, canJump: true),
            .init(id: nil, name: "run_command", canJump: true)
        ]
        XCTAssertNil(InspectionVisit(call, tab: tab, toolID: "gone"))
        return try XCTUnwrap(InspectionVisit(call, tab: tab, toolID: "large"))
    }

    func testStepOnlyThroughJumpableToolsInDrawerOrder() throws {
        let first = try visit(tab: "context")
        XCTAssertEqual(first.context, "Turn 1 · Call 5")
        XCTAssertEqual(first.tools.map(\.id), ["large", "tie", "small"])
        XCTAssertEqual(first.tool.size, "18.2 KB")
        XCTAssertEqual(first.stepping(by: 1).tool.id, "tie")
        XCTAssertEqual(first.stepping(by: -1).tool.id, "small")
        XCTAssertEqual(first.stepping(by: -1).stepping(by: 1), first)
        var single = InspectionCall(id: "single", turnID: "t", prompt: 1, output: 2)
        single.tools = ["read_file", "run_command"]
        single.toolID = "only"
        let visit = try XCTUnwrap(InspectionVisit(single, tab: "calls", toolID: "only"))
        XCTAssertEqual(visit.tools.count, 1)
        XCTAssertEqual(visit.stepping(by: 1), visit)
    }

    func testDrawerSurvivesReopenAndSessionSwitchButResetsForANewThread() throws {
        let store = AgentFeedSessionStore()
        let nav = InspectionNavigation()
        store.selectThread("one", for: "s")
        store.update("s") { $0.draft = "keep" }
        let drawer = store.inspection(for: "s", threadID: "one")
        nav.isOpen = true
        drawer.wrappedValue.expandedBatches.insert("batch")
        drawer.wrappedValue.expandedMetrics.insert("stats")
        drawer.wrappedValue.expandedDocuments.insert("doc")
        drawer.wrappedValue.earlier = 12
        drawer.wrappedValue.later = 24
        let last = try visit().stepping(by: 1)
        nav.jump(last)
        drawer.wrappedValue.remember(last)
        nav.dismiss()
        store.selectThread("one", for: "other")
        XCTAssertEqual(store.state(for: "other").inspection, .init(threadID: "one"))
        store.selectThread("one", for: "s")
        let restored = store.inspection(for: "s", threadID: "one")
        XCTAssertEqual(restored.wrappedValue.tab, "calls")
        XCTAssertEqual(restored.wrappedValue.expandedBatches, ["batch"])
        XCTAssertEqual(restored.wrappedValue.expandedMetrics, ["stats"])
        XCTAssertEqual(restored.wrappedValue.expandedDocuments, ["doc"])
        XCTAssertEqual(restored.wrappedValue.earlier, 12)
        XCTAssertEqual(restored.wrappedValue.later, 24)
        XCTAssertEqual(restored.wrappedValue.scrollTargetCallID, "batch")
        XCTAssertEqual(restored.wrappedValue.lastVisitedToolID, "tie")
        restored.wrappedValue.focus(.init(tab: "calls", turn: "old"))
        XCTAssertEqual(restored.wrappedValue.focusTurn, "old")
        XCTAssertNil(restored.wrappedValue.scrollTargetCallID)
        restored.wrappedValue.focus(.init(tab: "instructions", document: "summary"))
        XCTAssertEqual(restored.wrappedValue.tab, "instructions")
        XCTAssertEqual(restored.wrappedValue.expandedDocuments, ["doc", "summary"])
        store.selectThread("two", for: "s")
        restored.wrappedValue.tab = "calls" // A closing drawer cannot overwrite the new thread.
        XCTAssertEqual(store.state(for: "s").inspection, .init(threadID: "two"))
        XCTAssertEqual(store.state(for: "s").draft, "keep")
    }

    func testLocalInspectionHistoryFallsThroughAndExpiresWithItsOwner() throws {
        let keyboard = WorkspaceKeyboard()
        let nav = InspectionNavigation()
        let tool = try visit()
        XCTAssertFalse(keyboard.moveLocally(forward: false))
        nav.jump(tool)
        keyboard.localHistory = nav
        XCTAssertFalse(keyboard.moveLocally(forward: true))
        XCTAssertTrue(keyboard.moveLocally(forward: false))
        XCTAssertTrue(nav.isOpen)
        XCTAssertNil(nav.activeVisit)
        XCTAssertFalse(keyboard.moveLocally(forward: false))
        XCTAssertTrue(keyboard.moveLocally(forward: true))
        XCTAssertEqual(nav.activeVisit, tool)
        nav.jump(tool.stepping(by: -1))
        XCTAssertTrue(keyboard.moveLocally(forward: false))
        XCTAssertTrue(keyboard.moveLocally(forward: true))
        XCTAssertEqual(nav.activeVisit?.tool.id, "small")
        keyboard.clearLocalHistory(owner: nav)
        XCTAssertFalse(keyboard.moveLocally(forward: false))
        XCTAssertNil(nav.visit)
        let replacement = InspectionNavigation()
        replacement.jump(tool)
        keyboard.localHistory = replacement
        keyboard.clearLocalHistory(owner: nav)
        XCTAssertTrue(keyboard.moveLocally(forward: false))
        keyboard.clearLocalHistory()
        XCTAssertFalse(keyboard.moveLocally(forward: true))
        XCTAssertFalse(replacement.isOpen)
        XCTAssertNil(replacement.visit)
    }

    func testInspectionDrawerRendersBatchesAtNarrowWidth() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Coordinator(directory: root)
        let session = Session(projectID: root.path, title: "Worker", workspace: root.path)
        model.state.sessions = [session]
        model.projection.applyIfStale()
        let log = model.ledger(session.id)
        log.record(.init(id: "one", turnID: "t", prompt: 1000, output: 10))
        for n in 1...6 {
            for i in 0..<10 { log.tool("\(n)-\(i)", i < 6 ? "read_file" : "call_mcp_tool") }
            log.record(.init(id: String(n), turnID: "t", prompt: 1000 + n * 24310, output: 10))
        }
        let drawer = InspectionDrawer(host: model, session: session, channel: log.channel, fallback: log.meter,
                                      fresh: nil, state: .constant(.init()), close: {}, jump: { _ in })
        let host = NSHostingView(rootView: drawer)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 290),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        // Wait for the drawer's async inspection. Six rows must scroll vertically
        // while the summary and trailing delta fit in the horizontal viewport.
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if let scroll = WorkspaceKeyboard.descendants(host).compactMap({ $0 as? NSScrollView }).first,
               let document = scroll.documentView, document.frame.height > scroll.contentSize.height {
                XCTAssertEqual(host.bounds.width, 340, accuracy: 1)
                XCTAssertLessThanOrEqual(document.frame.width, scroll.contentSize.width + 1)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("The drawer never loaded the six batches")
    }

    func testMeterAndBoundedPaging() async {
        var meter = ContextMeter(used: 160000, basis: "input")
        meter.compactAt = 360000
        XCTAssertEqual(MeterReading(sample: meter, fresh: nil).label, "160k tokens")
        meter.ceiling = 400000
        let reading = MeterReading(sample: meter, fresh: 200000)
        XCTAssertEqual(reading.label, "160k / 400k")
        XCTAssertEqual(reading.remaining, "40k before fresh lead")
        XCTAssertTrue(reading.warning)
        let calls = (0..<200).map { InspectionCall(id: "\($0)", turnID: "\($0 / 2)", prompt: $0 + 1, output: 10) }
        XCTAssertEqual(CallPage(calls, focus: nil, earlier: 0, later: 0).range, 88..<100)
        let page = CallPage(calls, focus: "20", earlier: 0, later: 0)
        XCTAssertEqual(page.range, 14..<26)
        XCTAssertEqual(page.scale, 200)
        XCTAssertEqual(CallPage(calls, focus: "20", earlier: 12, later: 0).range, 2..<26)
    }

    func testStampCacheAndExpandedDiagnostics() async throws {
        let start = try Date("2026-12-30T14:00:05Z", strategy: .iso8601)
        var tool = AgentFeedItem(id: "cmd", kind: .tool, text: "run_command", toolStatus: .completed, timestamp: start)
        tool.durationMs = 12000
        tool.exitCode = 1
        tool.argumentBytes = 15
        let items = [AgentFeedItem(id: "th", kind: .thought, text: "Think", timestamp: start), tool]
        let builder = AgentFeedBuilder()
        var key = AgentFeedBuilder.Key(revision: 1, itemCount: 2, isActiveTurn: false, isRemote: false,
                                       canOpenRemoteInVSCode: false, filterQuery: "", visibleTurns: 3, maxBlocks: 9)
        key.locale = Locale(identifier: "en_GB")
        key.timeZone = TimeZone(secondsFromGMT: 0)!
        key.today = start
        let built = try await builder.build(key: key, items: items, directories: [], fullOutputs: [:])
        guard case .workGroup(let group) = built.result.turns.first?.blocks.first else { return XCTFail() }
        let stamp = try XCTUnwrap(built.stamps[group.id])
        XCTAssertEqual(group.rows[0].diagnostics(remote: false, stamp: try XCTUnwrap(stamp.rows["th"])), "Started 14:00:05")
        XCTAssertEqual(group.rows[1].diagnostics(remote: true, stamp: try XCTUnwrap(stamp.rows["cmd"])),
                       "Started 14:00:05 · Ended 14:00:17 · 12s · exit 1 · Arguments 15 B (JSON)")
        key.timeZone = TimeZone(secondsFromGMT: 3600)!
        let next = try await builder.build(key: key, items: items, directories: [], fullOutputs: [:])
        XCTAssertEqual(next.stamps[group.id]?.short, "15:00:05")
        key.locale = Locale(identifier: "en_US_POSIX")
        let last = try await builder.build(key: key, items: items, directories: [], fullOutputs: [:])
        XCTAssertEqual(last.stamps[group.id]?.short, "15:00:05")
        XCTAssertEqual(last.stamps[group.id]?.full, "15:00:05")
        key.locale = Locale(identifier: "en_US")
        let us = try await builder.build(key: key, items: items, directories: [], fullOutputs: [:])
        XCTAssertEqual(us.stamps[group.id]?.short, "15:00:05")
        XCTAssertEqual(us.stamps[group.id]?.full, "15:00:05")
        XCTAssertEqual(group.rows[1].diagnostics(remote: true, stamp: try XCTUnwrap(us.stamps[group.id]?.rows["cmd"])),
                       "Started 15:00:05 · Ended 15:00:17 · 12s · exit 1 · Arguments 15 B (JSON)")
    }

    func testEqualityForDiagnosticsStreamingAndIdleRows() async {
        let router = AgentFeedActionRouter()
        let cache = FeedPresentationCache()
        let panel = WorkspaceTheme.githubLight.agentPanelTheme()
        func render(_ items: [AgentFeedItem]) -> [FeedBlockView] {
            let result = FeedPresentation.build(items: items, options: .init(maxTailTurns: 3, maxTailBlocks: 9), cache: cache)
            return result.turns.flatMap(\.blocks).map { block in
                FeedBlockView(block: block, events: result.events, onInspect: { _ in }, markdown: [:], fontSize: 13,
                              theme: panel, highlightQuery: "", expandedIDs: [], autoExpandedGroupIDs: [],
                              autoExpandedRowIDs: [], isWaitingForApproval: false, reduceMotion: true, router: router, onToggle: { _ in })
            }
        }
        var items = (0..<397).map { AgentFeedItem(kind: .user, text: "\($0)") }
        items += [.init(kind: .tool, text: "read_file"), .init(kind: .status, text: "Receipt"), .init(kind: .assistant, text: "Hello")]
        let initial = render(items)
        XCTAssertLessThanOrEqual(initial.count, 9)
        var changedStamp = initial[0]
        let turn = FeedTurn(id: "t", blocks: [changedStamp.block], isActiveTurn: false)
        changedStamp.stamp = FeedStampFormatter().stamps(for: [turn])[changedStamp.block.id]!
        XCTAssertNotEqual(initial[0], changedStamp)
        func changed() -> Int { zip(initial, render(items)).filter { $0.0 != $0.1 }.count }
        XCTAssertEqual(changed(), 0)
        items[399].text += " world"
        XCTAssertEqual(changed(), 1)
        items[399].text = "Hello"
        let original = items[397]
        let edits: [(inout AgentFeedItem) -> Void] = [
            { $0.exitCode = 1 }, { $0.durationMs = 10001 }, { $0.contextDelta = 14000 }, { $0.contextDeltaTools = 2 },
            { $0.argumentBytes = 10 }, { $0.outputBytes = 20 }, { $0.readLimit = 5 }, { $0.readOffset = 4 },
            { $0.bypassRequested = true }, { $0.decision = FeedDecision("Allowed") }
        ]
        for edit in edits {
            items[397] = original
            edit(&items[397])
            XCTAssertEqual(changed(), 1)
        }
        items[397] = original
        items[398].receipt = TurnReceipt(turnID: "t")
        XCTAssertEqual(changed(), 1)
        items[398].receipt = nil
        items[398].cacheDrop = .init(turnID: "t", uncached: 11000, observation: nil, creationTokens: nil)
        XCTAssertEqual(changed(), 1)
    }
}
