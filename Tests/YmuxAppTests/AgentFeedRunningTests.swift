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

    @MainActor
    func testOnlyToolsWithDetailsAtTheActiveTailOpen() {
        let live = command("live")
        let result = build([live])
        guard case .singleWork = result.turns.last?.blocks.last else { return XCTFail() }
        let state = AgentFeedSessionStore.SessionUIState()
        XCTAssertEqual(state.automaticRows(in: result), ["live"])
        XCTAssertTrue(result.autoExpandedRowIDs.isEmpty)
        XCTAssertTrue(build([live], active: false).runningRowIDs.isEmpty)
        XCTAssertTrue(build([live, .init(kind: .assistant, text: "Done")]).runningRowIDs.isEmpty)
        let history = build([live, .init(kind: .user, text: "Next"), command("new", .pending)])
        XCTAssertEqual(history.runningRowIDs, ["new"])
        let noDetails = build([.init(kind: .thought, text: "Considering"), .init(kind: .tool, toolStatus: .pending)])
        XCTAssertTrue(noDetails.runningRowIDs.isEmpty)
        XCTAssertTrue(noDetails.hasInProgressToolInActiveTurn)
    }

    @MainActor
    func testParallelToolsAndManualDisclosureAcrossCompletion() {
        for end in [AgentFeedItem.ToolStatus.completed, .failed, .cancelled] {
            let store = AgentFeedSessionStore()
            let history = (0..<80).map { command("old\($0)", .completed) }
            let result = build(history + [command("a"), command("b", .pending)])
            guard case .workGroup(let group) = result.turns.last?.blocks.last else { return XCTFail() }
            XCTAssertEqual(group.surfacedCollapsedRowIDs, ["a", "b"])
            XCTAssertTrue(result.autoExpandedGroupIDs.isEmpty)
            XCTAssertEqual(store.state(for: "s").automaticRows(in: result), ["a", "b"])

            store.toggleExpanded("a", for: "s", running: true)
            XCTAssertEqual(store.state(for: "s").automaticRows(in: result), ["b"])
            store.toggleExpanded("a", for: "s", running: true)
            XCTAssertTrue(store.isExpanded("a", for: "s"))
            let done = build(history + [command("a", end), command("b", end)])
            guard case .workGroup(let finished) = done.turns.last?.blocks.last else { return XCTFail() }
            store.retainRunningOverrides(done.runningRowIDs, for: "s")
            let state = store.state(for: "s")
            XCTAssertTrue(state.automaticRows(in: done).isEmpty)
            XCTAssertTrue(state.expandedIDs.contains("a"))
            XCTAssertFalse(state.expandedIDs.contains(finished.id))
            XCTAssertEqual(finished.collapsedRows(expandedIDs: state.expandedIDs).map(\.id), ["a"])
            store.toggleExpanded("a", for: "s")
            XCTAssertTrue(finished.collapsedRows(expandedIDs: store.state(for: "s").expandedIDs).isEmpty)
        }
    }

    @MainActor
    func testManualCollapseSurvivesStreamingAndFilteringUntilEndOrSwitch() {
        let store = AgentFeedSessionStore()
        var item = command("live")
        store.toggleExpanded(item.id, for: "s", running: true)
        item.output = "needle\nlatest"
        let next = build([item])
        let miss = build([item], query: "absent")
        store.retainRunningOverrides(miss.runningRowIDs, for: "s")
        XCTAssertTrue(store.state(for: "s").automaticRows(in: next).isEmpty)
        let hit = build([item], query: "needle")
        XCTAssertEqual(hit.autoExpandedRowIDs, [item.id])
        XCTAssertEqual(store.state(for: "s").automaticRows(in: hit), [item.id])
        XCTAssertTrue(store.state(for: "s").automaticRows(in: next).isEmpty)
        store.retainRunningOverrides(build([item], active: false).runningRowIDs, for: "s")
        XCTAssertEqual(store.state(for: "s").automaticRows(in: next), [item.id])

        store.toggleExpanded(item.id, for: "s", running: true)
        var key: String? = "s"
        store.switchActiveSession(from: &key, to: "other", scrollController: AgentFeedScrollController())
        XCTAssertTrue(store.state(for: "s").collapsedRunningIDs.isEmpty)
        XCTAssertEqual(store.state(for: "other").automaticRows(in: next), [item.id])
    }

    @MainActor
    func testDisclosureInvalidatesOnlyTheAffectedBlock() throws {
        let router = AgentFeedActionRouter()
        func view(_ block: FeedBlock, open: Set<String>) -> FeedBlockView {
            FeedBlockView(block: block, events: [:], onInspect: { _ in }, markdown: [:], fontSize: 13,
                          theme: WorkspaceTheme.midnight, highlightQuery: "", expandedIDs: [],
                          autoExpandedGroupIDs: [], autoExpandedRowIDs: open, isWaitingForApproval: false,
                          reduceMotion: true, router: router, onToggle: { _ in })
        }
        for items in [[command("live")], [command("old", .completed), command("live")]] {
            let result = build(items)
            let block = try XCTUnwrap(result.turns.last?.blocks.last)
            XCTAssertNotEqual(view(block, open: result.runningRowIDs), view(block, open: []))
            XCTAssertEqual(view(block, open: []), view(block, open: ["unrelated"]))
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
            XCTAssertEqual(result.runningRowIDs.count, 4)
            for row in group.surfacedCollapsedRows {
                XCTAssertEqual(row.outputPresentation.preview?.hiddenLines, 191)
                XCTAssertEqual(row.outputPresentation.preview?.text.hasSuffix("update \(revision)"), true)
            }
        }
    }
}
