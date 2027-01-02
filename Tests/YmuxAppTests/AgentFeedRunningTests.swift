import XCTest
import YmuxCore
import YmuxProtocol
@testable import YmuxApp

final class AgentFeedRunningTests: XCTestCase {
    private func command(_ id: String, _ status: AgentFeedItem.ToolStatus = .inProgress) -> AgentFeedItem {
        AgentFeedItem(id: id, kind: .tool, text: "run_command", title: "Run tests",
                      subtitle: "swift test", toolStatus: status, output: "needle")
    }

    private func build(_ items: [AgentFeedItem], active: Bool = true, query: String = "") -> FeedBuildResult {
        FeedPresentation.build(items: items, options: .init(isActiveTurn: active, filterQuery: query))
    }

    func testOnlyGroupsOpenAutomaticallyUntilTurnEndsOrNextPromptArrives() {
        let items: [AgentFeedItem] = [
            command("history"), .init(id: "prompt", kind: .user, text: "Run checks"),
            command("a", .completed), command("b", .failed),
            .init(kind: .assistant, text: "Retrying"), command("c", .cancelled),
            .init(kind: .assistant, text: "Again"), command("d"), command("e", .pending),
            .init(kind: .assistant, text: "Still checking")
        ]
        let active = build(items)
        XCTAssertEqual(active.activeTurnID, "turn:prompt")
        XCTAssertEqual(active.activeTurnRowIDs, ["a", "b", "c", "d", "e"])
        XCTAssertEqual(active.activeTurnGroupIDs, ["group:a", "group:d"])
        XCTAssertTrue(active.autoExpandedGroupIDs.isEmpty)
        XCTAssertTrue(active.autoExpandedRowIDs.isEmpty)
        let state = AgentFeedSessionStore.SessionUIState()
        XCTAssertEqual(state.automaticGroups(in: active), ["group:a", "group:d"])
        XCTAssertTrue(state.automaticRows(in: active).isEmpty)
        XCTAssertTrue(active.hasInProgressToolInActiveTurn)
        let finished = build(items, active: false)
        XCTAssertNil(finished.activeTurnID)
        XCTAssertTrue(finished.activeTurnRowIDs.isEmpty)
        XCTAssertTrue(finished.activeTurnGroupIDs.isEmpty)
        XCTAssertFalse(finished.hasInProgressToolInActiveTurn)

        let next = build(items + [.init(id: "new", kind: .user, text: "Next"), command("f", .completed)])
        XCTAssertEqual(next.activeTurnID, "turn:new")
        XCTAssertEqual(next.activeTurnRowIDs, ["f"])
        XCTAssertTrue(next.activeTurnGroupIDs.isEmpty)
        XCTAssertFalse(next.hasInProgressToolInActiveTurn)
        let window = FeedPresentation.build(items: items, options: .init(isActiveTurn: true, maxTailBlocks: 1))
        XCTAssertEqual(window.activeTurnID, active.activeTurnID)
        XCTAssertTrue(window.hasInProgressToolInActiveTurn)
    }

    func testThoughtsAndToolsWithoutDetails() {
        let items: [AgentFeedItem] = [
            .init(id: "t1", kind: .thought, text: "Considering\nhidden match"),
            .init(id: "t2", kind: .thought, text: "Checking"),
            .init(kind: .assistant, text: "Progress"),
            .init(id: "t3", kind: .thought, text: "Planning"),
            .init(id: "pending", kind: .tool, toolStatus: .pending)
        ]
        let active = build(items)
        XCTAssertTrue(active.activeTurnRowIDs.isEmpty)
        XCTAssertEqual(active.activeTurnGroupIDs, ["group:t3"])
        XCTAssertTrue(active.hasInProgressToolInActiveTurn)
        let search = build(items, query: "hidden match")
        XCTAssertEqual(search.autoExpandedRowIDs, ["t1"])
        XCTAssertEqual(search.autoExpandedGroupIDs, ["group:t1"])
    }

    @MainActor
    func testManualRowAndGroupOverridesAcrossCompletionAndFurtherUpdates() {
        let store = AgentFeedSessionStore()
        let first = build([command("a")])
        store.toggleExpanded("a", for: "s", in: first)
        let second = build([command("a", .completed), command("b")])
        XCTAssertTrue(store.state(for: "s").automaticRows(in: second).isEmpty)
        XCTAssertTrue(store.isExpanded("a", for: "s"))
        store.toggleExpanded("a", for: "s", in: second)
        XCTAssertFalse(store.isExpanded("a", for: "s"))
        store.toggleExpanded("group:a", for: "s", in: second)
        let items = [command("a", .completed), command("b", .completed), command("c")]
        let third = build(items)
        XCTAssertTrue(store.state(for: "s").automaticGroups(in: third).isEmpty)
        XCTAssertTrue(store.state(for: "s").automaticRows(in: third).isEmpty)
        guard case .workGroup(let group) = third.turns.last?.blocks.last else { return XCTFail() }
        XCTAssertTrue(group.collapsedRows(expandedIDs: []).isEmpty)
        store.toggleExpanded("group:a", for: "s", in: third)
        store.toggleExpanded("a", for: "s", in: third)
        let done = build(items, active: false)
        store.clearTurnOverrides(for: "s")
        let state = store.state(for: "s")
        XCTAssertTrue(state.automaticRows(in: done).isEmpty)
        XCTAssertTrue(state.automaticGroups(in: done).isEmpty)
        XCTAssertTrue(state.expandedIDs.contains("group:a"))
        XCTAssertTrue(state.expandedIDs.contains("a"))
        XCTAssertFalse(state.expandedIDs.contains("b"))
        guard case .workGroup(let finished) = done.turns.last?.blocks.last else { return XCTFail() }
        store.toggleExpanded("group:a", for: "s", in: done)
        XCTAssertEqual(finished.collapsedRows(expandedIDs: store.state(for: "s").expandedIDs).map(\.id), ["a"])
        store.toggleExpanded("a", for: "s", in: done)
        XCTAssertTrue(finished.collapsedRows(expandedIDs: store.state(for: "s").expandedIDs).isEmpty)
    }

    @MainActor
    func testSurfacedEditsUnderManuallyCollapsedGroupStillToggleOnFirstClick() {
        let edits = (1...4).map { index in
            AgentFeedItem(id: "edit\(index)", kind: .tool, toolStatus: .completed, diffOld: "a", diffNew: "b")
        }
        let store = AgentFeedSessionStore()
        let items = [command("a")] + edits.prefix(3)
        let active = build(items)
        guard case .workGroup(let group) = active.turns.last?.blocks.last else { return XCTFail() }
        store.toggleExpanded(group.id, for: "s", in: active)
        XCTAssertEqual(group.collapsedRows(expandedIDs: []).map(\.id), ["edit1", "edit2", "edit3"])
        store.toggleExpanded("edit1", for: "s", in: active)
        XCTAssertTrue(store.isExpanded("edit1", for: "s"))
        store.toggleExpanded("edit1", for: "s", in: active)
        XCTAssertFalse(store.isExpanded("edit1", for: "s"))
        store.toggleExpanded(group.id, for: "s", in: active)
        XCTAssertTrue(store.state(for: "s").automaticRows(in: active).isEmpty)
        let done = build(items, active: false)
        guard case .workGroup(let three) = done.turns.last?.blocks.last else { return XCTFail() }
        XCTAssertEqual(three.collapsedRows(expandedIDs: []).map(\.id), ["edit1", "edit2", "edit3"])
        guard case .workGroup(let four) = build(edits, active: false).turns.last?.blocks.last else { return XCTFail() }
        XCTAssertTrue(four.collapsedRows(expandedIDs: []).isEmpty)
    }

    @MainActor
    func testSearchTakesPrecedenceWithoutLosingTurnOverridesAndSwitchClearsThem() {
        let store = AgentFeedSessionStore()
        var items = [command("a", .completed), command("b")]
        let first = build(items)
        store.toggleExpanded("group:a", for: "s", in: first)
        items[1].output = "needle\nlatest"
        let miss = build(items, query: "absent")
        XCTAssertEqual(miss.activeTurnID, first.activeTurnID)
        XCTAssertTrue(miss.turns.isEmpty)
        let hit = build(items, query: "latest")
        XCTAssertEqual(store.state(for: "s").automaticRows(in: hit), ["b"])
        XCTAssertEqual(store.state(for: "s").automaticGroups(in: hit), ["group:a"])
        store.toggleExpanded("b", for: "s", in: hit)
        store.toggleExpanded("group:a", for: "s", in: hit)
        let next = build(items)
        XCTAssertTrue(store.state(for: "s").automaticRows(in: next).isEmpty)
        XCTAssertTrue(store.state(for: "s").automaticGroups(in: next).isEmpty)
        XCTAssertTrue(store.state(for: "s").expandedIDs.isEmpty)
        var key: String? = "s"
        store.switchActiveSession(from: &key, to: "other", scrollController: AgentFeedScrollController())
        XCTAssertTrue(store.state(for: "s").collapsedInTurn.isEmpty)
        XCTAssertTrue(store.state(for: "s").automaticRows(in: next).isEmpty)
        XCTAssertEqual(store.state(for: "other").automaticGroups(in: next), ["group:a"])
    }

    @MainActor
    func testDisclosureInvalidatesOnlyTheAffectedBlock() throws {
        let router = AgentFeedActionRouter()
        func view(_ block: FeedBlock, rows: Set<String> = [], groups: Set<String> = []) -> FeedBlockView {
            FeedBlockView(block: block, events: [:], onInspect: { _ in }, markdown: [:], fontSize: 13,
                          theme: WorkspaceTheme.midnight, highlightQuery: "", expandedIDs: [],
                          autoExpandedGroupIDs: groups, autoExpandedRowIDs: rows, isWaitingForApproval: false,
                          reduceMotion: true, router: router, onToggle: { _ in })
        }
        for items in [[command("live")], [command("old", .completed), command("live")]] {
            let result = build(items)
            let block = try XCTUnwrap(result.turns.last?.blocks.last)
            let open = view(block, rows: result.activeTurnRowIDs, groups: result.activeTurnGroupIDs)
            XCTAssertNotEqual(open, view(block, groups: result.activeTurnGroupIDs))
            XCTAssertEqual(view(block), view(block, rows: ["unrelated"], groups: ["group:other"]))
            if case .workGroup = block {
                XCTAssertNotEqual(open, view(block, rows: result.activeTurnRowIDs))
            }
        }
    }

    func testPreviewThresholdAndBlankLines() throws {
        var item = command("live")
        let lines = (1...12).map { $0 == 6 ? "" : "日志 \($0)" }
        item.output = lines.joined(separator: "\n")
        let short = try XCTUnwrap(ToolOutputPresentation(item: item, isRemote: false).preview)
        XCTAssertEqual(short.text, item.output)
        XCTAssertEqual(short.hiddenLines, 0)
        item.output! += "\n尾行"
        let long = try XCTUnwrap(ToolOutputPresentation(item: item, isRemote: false).preview)
        XCTAssertEqual(long.hiddenLines, 3)
        XCTAssertEqual(long.text, lines.dropFirst(3).joined(separator: "\n") + "\n尾行")
    }

    func testBoundedLiveTailAndCompletedHead() throws {
        var item = command("live")
        let lines = (1...200).map { "line \($0)" }
        item.output = lines.joined(separator: "\r\n") + "\r\n"
        let live = try XCTUnwrap(ToolOutputPresentation(item: item, isRemote: false).preview)
        XCTAssertEqual(live.hiddenLines, 190)
        XCTAssertEqual(live.text, lines.suffix(10).joined(separator: "\r\n"))
        XCTAssertTrue(live.hiddenMatch(in: item.output!, query: "line 78"))
        item.toolStatus = .completed
        let done = try XCTUnwrap(ToolOutputPresentation(item: item, isRemote: false).preview)
        XCTAssertEqual(done.hiddenLines, 190)
        XCTAssertEqual(done.text, lines.prefix(10).joined(separator: "\r\n"))
        XCTAssertTrue(done.hiddenMatch(in: item.output!, query: "line 199"))

        item.toolStatus = .pending
        item.output = String(repeating: "x", count: 100_000) + "last"
        let huge = try XCTUnwrap(ToolOutputPresentation(item: item, isRemote: false).preview)
        XCTAssertTrue(huge.clipped)
        XCTAssertTrue(huge.text.hasSuffix("last"))
        XCTAssertEqual(huge.text.count, 4096)
    }

    func testStreamingPreviewWithCachedGroup() {
        let cache = FeedPresentationCache()
        var items = (0..<80).map { command("old\($0)", .completed) }
        items += (0..<4).map { command("live\($0)") }
        let prefix = String(repeating: "Progress\n", count: 200)
        for revision in 1...100 {
            for index in 80..<84 { items[index].output = prefix + "update \(revision)" }
            let result = FeedPresentation.build(items: items, options: .init(isActiveTurn: true), cache: cache)
            guard case .workGroup(let group) = result.turns.last?.blocks.last else { return XCTFail() }
            XCTAssertEqual(result.activeTurnRowIDs.count, 84)
            XCTAssertEqual(result.activeTurnGroupIDs, ["group:old0"])
            for row in group.surfacedCollapsedRows {
                XCTAssertEqual(row.outputPresentation.preview?.hiddenLines, 191)
                XCTAssertEqual(row.outputPresentation.preview?.text.hasSuffix("update \(revision)"), true)
            }
        }
    }
}
